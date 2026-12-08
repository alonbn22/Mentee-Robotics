# Decisions

Answers to the seven "be ready to explain" topics of the exercise. Each has a short answer, the trade-off accepted, and the alternative that was rejected. The last section lists what would be added before real traffic.

Facts are in [ARCHITECTURE.md](ARCHITECTURE.md) and [PIPELINE.md](PIPELINE.md); this document is about why.

## 1. Architecture

**Answer.** GitHub Actions builds, scans and pushes a versioned image to ECR, then commits the new tag to Git. Argo CD inside an EKS cluster pulls that commit and rolls the Deployment. An ALB, created by the AWS Load Balancer Controller, is the only entry point. Terraform creates the AWS side in two stacks. Secrets Manager holds the one secret; External Secrets copies it into the cluster. GitHub Actions and the pods get AWS credentials through OIDC and EKS Pod Identity, so no access key exists anywhere.

The connection that matters most: CI and the cluster never talk to each other. They meet in Git and in ECR. CI writes, the cluster reads.

**Trade-off.** EKS is the expensive and slow choice for one small service: about $73 a month for the control plane alone, 15 to 20 minutes to create, and a platform (controllers, monitoring) that is much larger than the app. In return the delivery model, the access model and the monitoring are the ones a team would keep as the number of services grows.

**Rejected.**

- *ECS on Fargate or App Runner.* Fewer moving parts and cheaper for a single container. Rejected because the brief asked for GitOps with Argo CD and in-cluster monitoring, which are Kubernetes tools.
- *Push-based deploys (`kubectl` or `helm` from CI).* Simpler to explain. Rejected because CI would need cluster credentials and a Kubernetes API reachable from GitHub's runners. With pull-based delivery the API stays closed to everyone except the admin allowlist, and Git is a complete record of what was deployed and when.

## 2. Builds

**Answer.** They are fast today mostly because there is little to do: one source file, no dependencies, a single-stage Dockerfile on a digest-pinned base, a build context of exactly one file, one target platform, and a BuildKit layer cache kept in the GitHub Actions cache. The image is built once; the scanned image is the pushed image. Superseded pull-request runs are cancelled. A rollback builds nothing.

To go faster: run tests and the image build in parallel and gate only the push; skip the build when neither `app/` nor the workflow changed; use a registry-backed cache shared by all branches; and, once there are dependencies, order the Dockerfile so the dependency layer caches and use cache mounts. The full list is in [PIPELINE.md](PIPELINE.md#build-speed).

**Trade-off.** The jobs run in series (test, version, image) and there is no path filter, so a documentation change still runs tests, a build and two scans. That costs a few minutes per run and buys a pipeline whose rule is easy to state: every job needs the one before it, and everything is checked on every change.

**Rejected.** *Path filters on the workflow trigger.* They save the most time, but a required check that does not run on some changes complicates branch protection, and "did this change matter" would be decided in two places (the trigger and `next-version.sh`).

## 3. Versioning

The question: a base-image security fix ships with no code change. What version does the new image get, and how does the pipeline decide?

**Answer.** It gets the next patch version: `1.4.2` becomes `1.4.3`. The base image is pinned by digest in `app/Dockerfile`. Dependabot opens a pull request that changes the digest, with a `fix:` commit prefix. Once merged, `scripts/next-version.sh` sees that something under `app/` differs from the last `vX.Y.Z` tag, finds no `feat` and no breaking-change marker in the commits, and bumps the patch number. The version identifies the shipped artifact: different bytes, different version.

The general rule is the same for every release: Conventional Commits since the last tag, restricted to commits touching `app/`. Breaking means major, `feat` means minor, anything else means patch, and no change under `app/` means no release.

**Trade-off.** The app's version number moves although the app's code did not. Someone reading the changelog sees a patch release with no source change. In return there is exactly one number, and it answers "what is running" without a second lookup. A further cost: the Dockerfile lives under `app/`, so the app and its packaging cannot be versioned separately.

**Rejected.**

- *Rebuild and overwrite the same tag.* The version would no longer say which image is running, and a rollback could not return to the old bytes. ECR tag immutability forbids it on purpose.
- *A build suffix such as `1.4.2+build.2`.* Correct SemVer for "same source, new build", but `+` is not allowed in an image tag.
- *A revision suffix such as `1.4.2-2`.* In SemVer a hyphen marks a pre-release, which sorts before `1.4.2`. Tools that order versions would treat the fixed image as older.
- *Separate app and image versions.* Two numbers to keep in step, and the exercise asks to tell the app version from the running image.

**What is still manual.** A person merges the Dependabot pull request. Nothing rebuilds on a schedule, so the fix arrives when Dependabot notices the digest moved (weekly check).

## 4. Exposing the service

**Answer.** Users reach the service over HTTPS on port 443 of an internet-facing ALB; port 80 redirects to 443. The ALB sends traffic straight to pod IPs in private subnets. Nothing else in the cluster has a public address.

Who should be able to reach what:

| Endpoint | Who | How it is enforced |
|---|---|---|
| hello-world, 443 | Anyone. It is the product, and it has no authentication | ALB security group: open |
| Argo CD, 8443; Grafana, 9443 | Operators | Same ALB, separate listeners; security group rules limited to the admin allowlist; then each tool's own login |
| Kubernetes API | Operators | Endpoint allowlist, then IAM access entries |
| The cluster, from CI | Nobody | No access entry, no network path needed |

**Trade-off.** Three things follow from having no domain. The certificate is self-signed, so browsers warn and clients must either skip verification or be given the certificate. The admin UIs share the public ALB on other ports instead of living on a private one. And the hostname is whatever AWS assigns, so it changes if the ALB is recreated. An IP allowlist is also brittle: it breaks when an operator's address changes, which is why the runbook has a break-glass procedure.

**Rejected.**

- *A second, internal ALB for the admin UIs, reached over a VPN.* The right production shape. Rejected here for cost and time: a VPN endpoint and another load balancer for an exercise.
- *`kubectl port-forward` for the admin UIs, no listeners at all.* The smallest exposure. Rejected because a URL per tool is easier to demonstrate and to hand to a reviewer whose address is on the allowlist.
- *CloudFront in front of the ALB for a trusted certificate.* Not available: CloudFront is a global API and the account allows only `eu-west-2`.
- *A `LoadBalancer` Service with an NLB.* No HTTP routing, no redirect, and one load balancer per service.

## 5. The hard parts

Three real constraints, each of which changed the design.

**The region-only boundary makes IAM unreachable from any role.** Every role must carry a boundary that allows everything in `eu-west-2` and nothing elsewhere. IAM is a global API served from us-east-1. So no role, including the pipeline's own, can create, change or even read a role. The usual layout, one Terraform stack applied by CI, cannot work: any `aws_iam_role` resource or data source fails. The way past it was to split by who can act. `terraform/account` holds every role and is applied by a person. `terraform/env` holds everything else, contains no IAM resource or lookup, and builds role ARNs from a naming convention. That is why EKS is written as plain resources rather than a module that manages or reads roles itself. The same wall explains three more things: Pod Identity instead of per-cluster OIDC providers, no budget alerts, and no CloudFront. The split turned out to be a useful control: the pipeline cannot grant itself permissions.

**Keeping the cluster API closed while still automating delivery.** The Kubernetes API accepts connections only from the admin allowlist. GitHub's runners are not on it and should not be. That rules out anything in CI that talks to the cluster: no `kubectl`, no Helm provider in Terraform, no Argo CD CLI, no webhook into Argo CD. The way past it was to turn the direction around. Argo CD pulls from Git. Terraform has no Kubernetes provider, and the two values the cluster needs from Terraform (VPC ID, certificate ARN) travel through a generated file committed to Git. The price is one manual step: Argo CD is installed once from an allowlisted laptop with `make argocd`. After that the cluster follows Git.

**No domain for TLS.** A public certificate needs a name you control. The ALB only has an AWS-assigned hostname. The way past it was a self-signed certificate created by Terraform and imported into ACM, issued for `*.eu-west-2.elb.amazonaws.com` so that it matches the ALB's hostname. Traffic is encrypted, and a client given the certificate (`certificate_pem` output) can verify it; a browser cannot know it and warns. This is the weakest of the three answers and the first thing to replace.

## 6. Production

**Answer.** By area, what exists and what is missing:

| Area | In place | Missing |
|---|---|---|
| Testing | Unit tests, a self-test of the version logic, an image smoke test, a post-deploy check of `/version` | Integration tests against a deployed environment; load tests; a staging environment to run them in |
| Security | See the [security model](ARCHITECTURE.md#security-model) | Network policies and Pod Security enforcement are present, switched off. Image signing and admission checks are not built. Trusted certificate, WAF, private API endpoint |
| Rollback | Manual workflow that re-points Git at an existing image; no rebuild | Automatic rollback on a failed verify or on alerts |
| Blue/green | Argo Rollouts manifests with a Prometheus-based promotion gate: present, switched off | Enabling it, and richer analysis (error rate, latency) once the app has such metrics |
| Orchestration | EKS with managed nodes, 2 replicas, PodDisruptionBudget, zone spread, rolling update with no unavailable pods, ALB readiness gates | Autoscaling of pods and nodes; a termination delay so the ALB drains a pod before it exits |

**Trade-off.** The optional controls were written but left off so that the app and the controls were never debugged at the same time. A reviewer sees the intent; the running system does not have the protection until each is switched on.

**Rejected.** *Building everything on at once.* On a two-hour clock a default-deny network policy that blocks the health check looks the same as a broken app.

The concrete list is below.

## 7. Infrastructure as code

**Answer.** Terraform, in two stacks with remote state in S3 and a DynamoDB lock, one state file per environment. An environment is a backend file plus a variables file. A pipeline checks every change and applies `dev` on merge to `main`. What runs inside the cluster is not Terraform's job: Argo CD owns it, from manifests and chart versions in Git. Three things are created by hand, once: the state bucket (`make state`), the account stack (`make account`), and the Argo CD install (`make argocd`).

**Trade-off.** Two tools and a hand-off file between them (`values-<env>.yaml`). And the account stack depends on a person, which is a constraint of this account turned into a rule.

**Rejected.**

- *Terraform's Helm or Kubernetes provider for the in-cluster parts.* One tool for everything, but the role applying Terraform would need network access and permissions in the cluster. That reopens the API to CI.
- *A community EKS module.* Less code, but by default it creates and looks up IAM resources, which the pipeline role cannot do here.
- *CloudFormation or CDK.* No state to manage. Rejected because Terraform was requested, and applying a saved plan file fits the pipeline: what was planned is exactly what is applied.
- *One state for everything.* Simpler, but a mistake in one environment could then damage another, and roles could not be separated from the pipeline.

## Before real traffic

In rough order of importance.

| Add | Why | Where it would go |
|---|---|---|
| A domain, DNS records and a trusted ACM certificate | Removes the browser warning and `curl -k`; gives a stable name | `terraform/env`; `certificateArn` already flows to the controller |
| Private API endpoint, reached over VPN or a bastion | An IP allowlist is not an identity control and is brittle | `aws_eks_cluster.this`, `vpc_config` |
| Admin UIs off the public load balancer, with single sign-on | Shared `admin` passwords do not scale or audit | Internal ALB; Argo CD Dex and RBAC |
| WAF on the ALB, with rate limiting | The app is open to the internet | The controller can attach a web ACL; it is disabled today |
| Network policies and Pod Security enforcement switched on | Already written | [RUNBOOK.md](RUNBOOK.md#switch-on-optional-controls) |
| Image signing with cosign, an SBOM, and signature verification at admission | Only images built by this pipeline should run | `pipeline.yml`; a policy engine such as Kyverno |
| Staging environment with promotion | Test a release before production gets it | [ARCHITECTURE.md](ARCHITECTURE.md#adding-staging) |
| Blue/green or canary switched on, with automatic rollback | A bad release should not reach all users | Argo Rollouts files are present |
| Autoscaling: HPA for the app, a node autoscaler, and CPU requests sized from measurements | Fixed at 2 replicas and 2 nodes today | `gitops/apps/hello-world`; `terraform/env` |
| A real application server and a termination delay | `http.server` is fine for hello-world only; pods exit before the ALB stops sending | `app/`, `deployment.yaml` |
| One NAT gateway per AZ | A single NAT is a single point of failure for all egress | `single_nat_gateway` in `terraform/env/main.tf` |
| Persistent metrics storage and alert routing | Metrics live 24 hours on `emptyDir`; alerts notify nobody | EBS CSI driver and a role for it; Alertmanager receivers |
| A read-only plan role for pull requests; reviewers on the `dev` environment; trust narrowed to named environments | See the plan before merge; a person before apply | `terraform/account`, GitHub environment settings |
| Branch protection on `main`, with a GitHub App identity for the deploy commit | Direct pushes to `main` are how releases happen today | [PIPELINE.md](PIPELINE.md#behaviours-worth-knowing) |
| Budget alerts and cost allocation tags | Not possible in this account | [COSTS.md](COSTS.md) |
| Customer-managed KMS key for Kubernetes secrets; scheduled image rescans | Defence in depth | `terraform/env`, a scheduled workflow |
