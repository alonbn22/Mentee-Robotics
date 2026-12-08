# Architecture

The diagram is in the [README](../README.md#architecture). This document explains the parts, how they are created, and how access is controlled. The reasoning behind the main choices is in [DECISIONS.md](DECISIONS.md).

## Constraints that shaped the design

The exercise account has two rules: everything is in `eu-west-2`, and every IAM role is named `exam-*` and carries the permissions boundary `candidate-exam-boundary`. The boundary allows a role everything, but only in `eu-west-2`, and allows passing or assuming only `exam-*` roles.

| Consequence | Effect on the design |
|---|---|
| No role can call IAM (a global API served from us-east-1) | A pipeline role cannot create or read roles. All IAM is in `terraform/account`, applied by a person. `terraform/env` has no IAM resources and builds role ARNs from names |
| AWS Budgets is denied (global API) | No budget alerts. See [COSTS.md](COSTS.md) |
| CloudFront is unavailable (global API), and there is no domain | HTTPS on the ALB uses a self-signed certificate imported into ACM |
| The GitHub OIDC provider already existed; candidates cannot create OIDC providers | Roles trust the existing provider. Pods use EKS Pod Identity, which needs no per-cluster OIDC provider |

## Components

| Component | AWS service or tool | Why this one |
|---|---|---|
| Image registry | ECR repository `exam-hello-world` | Same region as the cluster, IAM-authenticated, immutable tags, scan on push. Lifecycle rule keeps the last 50 images |
| Compute | EKS, one managed node group (2 x `t3.large`, AL2023, private subnets) | The brief asked for GitOps with Argo CD and in-cluster monitoring, which means Kubernetes. Managed control plane and managed nodes keep operations small |
| Network | VPC, two AZs, two private `/19` and two public `/24` subnets, one NAT gateway | Nodes and pods have no public addresses. The NAT gateway gives them outbound access to pull images and charts and lets Argo CD reach GitHub |
| Entry point | One ALB, created by the AWS Load Balancer Controller from three Ingresses in one group | Layer 7, TLS termination, one load balancer for the app and both admin UIs on separate listener ports. Targets are pod IPs |
| TLS | ACM, imported self-signed certificate | No domain, so no public certificate can be issued. The certificate is a wildcard for `*.eu-west-2.elb.amazonaws.com`, valid for 365 days |
| Secrets | Secrets Manager, read by External Secrets Operator | Nothing secret is stored in Git. Terraform generates the Grafana admin password |
| Delivery | Argo CD in the cluster | Pulls desired state from Git. CI needs no cluster credentials |
| Monitoring | kube-prometheus-stack (Prometheus, Alertmanager, Grafana) | In-cluster, no extra AWS cost. Metrics are kept 24 hours on `emptyDir` |
| Control-plane logs | CloudWatch Logs, 7-day retention | `api`, `audit` and `authenticator` logs |
| Terraform state | S3 bucket and DynamoDB lock table | Created by `scripts/bootstrap-state.sh`; the one thing created outside Terraform |
| CI | GitHub Actions | Free for a public repository; logs in to AWS with OIDC |

Pinned versions, as written in the code: Kubernetes `1.37`; Argo CD chart `10.20.6`; AWS Load Balancer Controller chart `3.7.1`; External Secrets chart `2.15.0`; kube-prometheus-stack chart `94.5.0`; Argo Rollouts chart `2.43.12` (switched off). EKS add-on versions are not pinned; EKS picks its default for the cluster version.

## The service

`app/hello_world.py` uses only the Python standard library.

| Path | Response |
|---|---|
| `/` | `Hello, World! (version X.Y.Z)` |
| `/version` | `{"version": "X.Y.Z"}` |
| `/healthz` | `ok` (used by Kubernetes probes and the ALB health check) |
| `/metrics` | Prometheus text: `app_info{version="X.Y.Z"} 1` and `hello_requests_total{path="..."}` |

`python3 hello_world.py --version` prints the version and exits. The version comes from the `APP_VERSION` environment variable, which the Dockerfile sets from a build argument. `SIGTERM` stops the listener and waits for in-flight requests. Only the four known paths are counted, so a scanner cannot create unbounded metric labels.

The image is `gcr.io/distroless/python3-debian13:nonroot`, pinned by digest: no shell, no package manager, one application file owned by root with mode `0444`, user `65532`.

## Two Terraform stacks

| Stack | State key | Applied by | Contains |
|---|---|---|---|
| `terraform/account` | `account/terraform.tfstate` | A person (`make account`) | ECR repository and lifecycle rule; roles `exam-github-ecr`, `exam-github-terraform`; per environment: `exam-hello-<env>-eks-cluster`, `-eks-node`, `-lb-controller`, `-external-secrets`. Every role has the boundary |
| `terraform/env` | `<env>/terraform.tfstate` | `terraform.yml` with role `exam-github-terraform` (or `make infra`) | VPC, EKS cluster, access entries, launch template, node group, add-ons, Pod Identity associations, ALB security group, self-signed certificate in ACM, Grafana secret |

Points worth knowing:

- `terraform/env` has no Kubernetes or Helm provider. The role that applies it never needs to reach the cluster API.
- EKS is written as plain resources. `terraform/env` refers to roles by a name pattern (`exam-hello-<env>-<role>`) instead of looking them up, because a lookup is an IAM call.
- The split is also a separation of duties: a pipeline cannot grant itself permissions.
- The state holds the Grafana password and the certificate's private key. Access to the state bucket is access to those secrets.
- The ALB is not in Terraform. The Load Balancer Controller creates it. Terraform owns its security group, so the allowlist has one source of truth.

### State per environment

An environment is a backend file plus a variables file:

```
terraform/env/envs/dev.s3.tfbackend   # bucket, key = dev/terraform.tfstate, lock table
terraform/env/envs/dev.tfvars         # env name, CIDR, Kubernetes version, node size and count, admin principal
```

```bash
terraform -chdir=terraform/env init -reconfigure -backend-config=envs/dev.s3.tfbackend
terraform -chdir=terraform/env plan -var-file=envs/dev.tfvars
```

`make infra ENV=<env>` runs exactly this through `scripts/tf.sh`. Every resource name contains the environment: `exam-hello-<env>-*`.

### Adding `staging`

The Terraform side is parameterised. The GitOps and CI side is written for `dev` only; the last three steps are work that is not built.

1. Add the environment to `var.envs` in `terraform/account/main.tf` (`default = ["dev", "staging"]`) and run `make account`. This creates the four `exam-hello-staging-*` roles.
2. Add `terraform/env/envs/staging.s3.tfbackend` (same bucket and table, `key = "staging/terraform.tfstate"`) and `staging.tfvars` (`env = "staging"`, and a different `vpc_cidr` if the VPCs will ever be peered).
3. `make infra ENV=staging`, then `make outputs ENV=staging`. This writes `gitops/bootstrap/values-staging.yaml`.
4. Not built: a root Application for the staging cluster. `gitops/root-app.yaml` names `values-dev.yaml`, and `make argocd` always applies that file.
5. Not built: per-environment manifests. These places contain `dev` literally and need a kustomize overlay or a Helm value: the `group.name` and `security-groups` annotations on the three Ingresses (`exam-hello-dev`, `exam-hello-dev-alb`), the secret key `exam/hello-dev/grafana-admin` in `gitops/platform-config/grafana-admin.yaml`, the image tag in `gitops/apps/hello-world/kustomization.yaml` (one tag, so one environment), and the subnet CIDRs in the network policy files.
6. Not built: CI. `terraform.yml` hard-codes `dev` (backend file, tfvars, GitHub environment, concurrency group). `pipeline.yml` writes one image tag. Promotion would mean writing the tag to the staging overlay first and to production in a second, gated commit.

## GitOps structure

Argo CD is installed once by hand (`make argocd`). It is not managed by itself: to upgrade it, change `ARGOCD_VER` in the `Makefile` and run `make argocd` again. Everything else comes from Git.

```
gitops/root-app.yaml                 Application "root" (project default), applied by hand
└── gitops/bootstrap/                Helm chart, values.yaml + values-dev.yaml
    ├── AppProject platform          add-ons; listed chart repos; any namespace
    ├── AppProject apps              this repo only; namespace hello-world only
    ├── aws-load-balancer-controller Helm chart   -> kube-system
    ├── external-secrets             Helm chart   -> external-secrets
    ├── kube-prometheus-stack        Helm chart   -> monitoring
    ├── platform-config              gitops/platform-config (kustomize)
    │     monitoring namespace, ClusterSecretStore, ExternalSecret grafana-admin,
    │     Ingress for Argo CD (8443), Ingress for Grafana (9443)
    ├── hello-world                  gitops/apps/hello-world (kustomize), project apps
    │     Namespace, ServiceAccount, Deployment, Service, Ingress (80, 443), PDB,
    │     ServiceMonitor, PrometheusRule, Grafana dashboard ConfigMap
    └── argo-rollouts                Helm chart; rendered only if argoRollouts.enabled
```

- Every Application syncs automatically with `prune` and `selfHeal`, and retries up to 10 times with backoff. Manual changes in the cluster are reverted.
- There are no sync waves between Applications. Ordering problems (a `ServiceMonitor` before its CRD, an Ingress before its controller) are absorbed by retries and by `SkipDryRunOnMissingResource` on the custom resources.
- Argo CD polls Git every 60 seconds (`timeout.reconciliation`). No webhook: GitHub cannot reach an allowlisted endpoint.
- `gitops/bootstrap/values-dev.yaml` is generated from Terraform outputs by `make outputs` and committed. It is how the VPC ID and certificate ARN reach the Load Balancer Controller without Terraform touching the cluster. Run `make outputs` and commit again after any apply that changes those two outputs.
- The certificate is configured in one place: the `IngressClassParams` of class `alb`. Every HTTPS listener gets it.
- The three Ingresses share the group `exam-hello-dev`, so the controller builds one ALB. Each Ingress's rules apply only to its own listener ports.

## AWS access without keys

No long-lived AWS key exists in GitHub, in Git or in the cluster.

### GitHub Actions: OIDC

A workflow asks GitHub for a signed token and exchanges it with STS for role credentials. The role's trust policy decides which workflows may do that. Two conditions: the audience is `sts.amazonaws.com`, and the `sub` claim matches a pattern.

For this repository GitHub issues `sub` claims with immutable owner and repository IDs: `repo:<owner>@<id>/<repo>@<id>:ref:refs/heads/main`. The trust policies are built on that prefix (`var.github_subject_prefix`), so a different repository or account that later takes the same name does not inherit the trust.

| Role | Trusted `sub` | Permissions | Used by |
|---|---|---|---|
| `exam-github-ecr` | `<prefix>:ref:refs/heads/main` | Push, pull and describe images in the one repository; `ecr:GetAuthorizationToken` | `pipeline.yml` (release steps), `rollback.yml` |
| `exam-github-terraform` | `<prefix>:ref:refs/heads/main` and `<prefix>:environment:*` | `AdministratorAccess`, capped by the boundary to `eu-west-2` and to no IAM | `terraform.yml`, job `apply` |

A job that declares a GitHub environment gets `sub = <prefix>:environment:<name>` instead of the branch ref; that is why the Terraform role trusts `environment:*`. Pull-request runs get a different `sub` and cannot assume either role.

### Pods: EKS Pod Identity

The role trusts the service principal `pods.eks.amazonaws.com`. An association in `terraform/env` binds a namespace and ServiceAccount to the role. The `eks-pod-identity-agent` add-on hands credentials to matching pods. No role ARN is stored in Git and no ServiceAccount annotation is needed.

| ServiceAccount | Role | Permissions |
|---|---|---|
| `kube-system/aws-load-balancer-controller` | `exam-hello-<env>-lb-controller` | The upstream controller policy, unmodified |
| `external-secrets/external-secrets` | `exam-hello-<env>-external-secrets` | `GetSecretValue` and `DescribeSecret` on `exam/hello-<env>/*` |

The hello-world pods have no AWS identity and no Kubernetes API token. Nodes pull images with the node role (`AmazonEC2ContainerRegistryPullOnly`).

### People

`aws eks update-kubeconfig` produces a kubeconfig that calls `aws eks get-token`. The cluster maps the caller's IAM identity to Kubernetes permissions through access entries.

## Security model

| Control | Where it is implemented | File |
|---|---|---|
| Kubernetes API endpoint allowlist | Public endpoint restricted to `var.admin_cidrs`; private endpoint on, so nodes reach the API inside the VPC | `terraform/env/main.tf` (`aws_eks_cluster.this`, `vpc_config`) |
| Cluster access: entries and RBAC | Authentication mode `API` only (no `aws-auth` ConfigMap). The creator gets no implicit admin. One admin entry (`var.admin_principal_arn`, cluster admin policy). Optional read-only entries (`var.readonly_principal_arns`, view policy; empty today). No entry for either GitHub role | `terraform/env/main.tf` (`aws_eks_access_entry`, `aws_eks_access_policy_association`) |
| Argo CD projects | `apps`: this repository only, namespace `hello-world` only, the only cluster-scoped kind allowed is `Namespace`. `platform`: this repository and four chart repositories, any namespace. The `root` Application runs in the built-in `default` project | `gitops/bootstrap/templates/projects.yaml`, `gitops/root-app.yaml` |
| Argo CD RBAC | Anonymous access off, no default role (`policy.default: ""`), Dex off. Only the built-in `admin` account can act | `gitops/argocd/values.yaml` |
| Private nodes | Node group and cluster ENIs in private subnets; only the ALB and NAT gateway are in public subnets | `terraform/env/main.tf` (`module.vpc`, `aws_eks_node_group.default`) |
| IMDS hop limit | Launch template: IMDSv2 required, hop limit 1. Pods on the pod network cannot reach the node's credentials | `terraform/env/main.tf` (`aws_launch_template.node`) |
| ALB security group per port | 80 and 443 from anywhere; 8443 (Argo CD) and 9443 (Grafana) from `var.admin_cidrs` only. The Ingresses select the group by its `Name` tag. The controller manages the rules from the ALB to the pods | `terraform/env/main.tf` (`aws_security_group.alb`); `gitops/apps/hello-world/ingress.yaml`, `gitops/platform-config/*-ingress.yaml` |
| Pod hardening | Non-root UID 65532, read-only root filesystem, all capabilities dropped, no privilege escalation, `RuntimeDefault` seccomp, no ServiceAccount token, memory limit, PodDisruptionBudget. Distroless image | `gitops/apps/hello-world/deployment.yaml`, `serviceaccount.yaml`, `pdb.yaml`; `app/Dockerfile` |
| Pod Security Standards | `restricted` in `warn` and `audit` mode on `hello-world`. `enforce` is present, switched off | `gitops/apps/hello-world/namespace.yaml` |
| Network policies | Present, switched off. The VPC CNI add-on already has `enableNetworkPolicy` on. `hello-world`: default deny both directions, allow port 8080 from the ALB subnets and from Prometheus. `argocd`, `monitoring`, `external-secrets`: default deny ingress with specific allows | `gitops/apps/hello-world/networkpolicy.yaml`, `gitops/platform-config/networkpolicies.yaml`; `terraform/env/main.tf` (`aws_eks_addon.before_nodes`) |
| Secrets | Grafana password generated by Terraform, stored in Secrets Manager, synced into the cluster by External Secrets (hourly refresh). The External Secrets role can read only `exam/hello-<env>/*`. `admin_cidrs` is a sensitive variable kept out of Git | `terraform/env/main.tf` (`aws_secretsmanager_secret.grafana`); `gitops/platform-config/cluster-secret-store.yaml`, `grafana-admin.yaml`; `terraform/account/main.tf` |
| Audit logs | EKS `api`, `audit` and `authenticator` logs to CloudWatch, 7 days | `terraform/env/main.tf` (`aws_cloudwatch_log_group.eks`, `enabled_cluster_log_types`) |
| Supply chain | Actions pinned by commit SHA; base image pinned by digest; Dependabot updates both weekly; Trivy scans the image (fixable HIGH and CRITICAL fail the build) and the Dockerfile before any push; ECR tags immutable; ECR scan on push; workflow token is read-only by default with per-job additions | `.github/workflows/*.yml`, `.github/dependabot.yml`, `app/Dockerfile`, `terraform/account/main.tf` (`aws_ecr_repository.app`) |

How to switch on the controls marked "switched off": [RUNBOOK.md](RUNBOOK.md#switch-on-optional-controls).

### Known limits

- CI has no cluster access by configuration, not by an unbreakable guard. `exam-github-terraform` is an administrator inside `eu-west-2`: a change to `terraform/env` could add an access entry or widen the allowlist. The controls are review of changes to `terraform/**` and to the workflows, and required reviewers on the GitHub environment `dev` (not configured).
- The `environment:*` trust on `exam-github-terraform` accepts any GitHub environment of this repository, from any branch. Narrow it to `environment:dev` and restrict the environment to `main` before more people get write access.
- Image signing and an SBOM are not in the pipeline. See [PIPELINE.md](PIPELINE.md#next-steps).
- Alertmanager has no receiver configured. Alerts are visible in Prometheus and Grafana but notify nobody.
- Pod readiness gates cover pod start-up. There is no `preStop` delay, so a few requests can fail while the ALB deregisters a terminating pod.
