# Ship it: hello_world.py to EKS with GitOps

A small Python service that reports its own version, and everything needed to ship it. A push to `main` is tested, versioned with SemVer, built into a container image, scanned, pushed to ECR and recorded in Git. Argo CD, running inside an EKS cluster, pulls that Git state and rolls the new version out behind an ALB. Terraform creates the AWS side. CI never talks to the cluster.

Status: the code is complete; the cluster had not been deployed when this documentation was written. Nothing below is a record of a live run. URLs are shown as `<alb-hostname>`; get the real ones with `make urls`.

## Architecture

```mermaid
flowchart LR
  dev["Developer"]
  repo["GitHub repo, branch main"]
  ci["GitHub Actions: pipeline.yml"]
  tfci["GitHub Actions: terraform.yml"]
  ecr["ECR exam-hello-world<br/>immutable tags, scan on push"]
  env["terraform/env<br/>VPC, EKS, ALB security group,<br/>certificate, Grafana secret"]
  users["Internet"]
  admins["Admin allowlist"]
  api["EKS API endpoint<br/>public, allowlisted"]
  sm["Secrets Manager"]

  subgraph vpc["VPC, eu-west-2, two AZs"]
    subgraph pubnet["Public subnets"]
      alb["ALB"]
      nat["NAT gateway"]
    end
    subgraph privnet["Private subnets: EKS managed nodes"]
      argo["Argo CD"]
      app["hello-world, 2 replicas"]
      mon["Prometheus and Grafana"]
      eso["External Secrets"]
      lbc["AWS Load Balancer Controller"]
    end
  end

  dev -->|"git push"| repo
  repo --> ci
  repo --> tfci
  ci -->|"OIDC, role exam-github-ecr"| ecr
  ci -->|"commit new image tag under gitops/"| repo
  tfci -->|"OIDC, role exam-github-terraform"| env
  users -->|"443, and 80 redirects"| alb
  admins -->|"8443 and 9443"| alb
  admins -->|"Kubernetes API"| api
  alb --> app
  alb --> argo
  alb --> mon
  argo -->|"poll every 60 s"| repo
  argo -->|"sync"| app
  app -.->|"image pull"| ecr
  mon -.->|"scrape /metrics"| app
  eso -->|"reads, via Pod Identity"| sm
  lbc -.->|"creates, via Pod Identity"| alb
```

Details: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## Repository layout

| Path | What it is |
|---|---|
| `app/` | `hello_world.py` (standard library only), its unit tests, the Dockerfile |
| `scripts/next-version.sh` | Conventional Commits to next SemVer; has a `--self-test` |
| `scripts/bootstrap-state.sh` | Creates the Terraform state bucket and lock table |
| `scripts/tf.sh` | Local wrapper around `terraform` that feeds it refreshable AWS CLI credentials |
| `scripts/publish-outputs.sh` | Writes Terraform outputs Argo CD needs to `gitops/bootstrap/values-<env>.yaml` |
| `scripts/destroy.sh` | Ordered teardown of one environment |
| `.github/workflows/pipeline.yml` | Release pipeline: test, version, image, deploy, verify |
| `.github/workflows/rollback.yml` | Manual rollback (or pin) to an existing version |
| `.github/workflows/terraform.yml` | Terraform checks on PRs, plan and apply for `dev` on `main` |
| `.github/dependabot.yml` | Weekly base-image digest and action SHA updates |
| `terraform/account/` | All IAM roles and the ECR repository. Applied by a person |
| `terraform/env/` | VPC, EKS, ALB security group, certificate, secret. One state per environment |
| `gitops/argocd/values.yaml` | Helm values for the one manual Argo CD install |
| `gitops/root-app.yaml` | The only manifest applied by hand; app-of-apps root |
| `gitops/bootstrap/` | Helm chart: Argo CD projects and one Application per component |
| `gitops/platform-config/` | Ingresses for the admin UIs, secret store, Grafana secret |
| `gitops/apps/hello-world/` | Kustomize manifests for the service; CI writes the image tag here |
| `Makefile` | Bootstrap and day-2 helper targets |

## How a change reaches production

1. A developer pushes to `main` (tests, build and scans also run on every pull request).
2. `pipeline.yml` runs the unit tests, then `scripts/next-version.sh` reads the commits since the last `vX.Y.Z` tag and decides the next version, or that no release is needed because nothing under `app/` changed.
3. The image is built with the version baked in, smoke-tested, and scanned with Trivy. Any failure stops here.
4. The same image is pushed to ECR as `X.Y.Z` and the commit is tagged `vX.Y.Z`.
5. The pipeline commits the new tag into `gitops/apps/hello-world/kustomization.yaml`.
6. Argo CD sees the commit within about a minute and rolls the Deployment; the pipeline polls `/version` on the ALB until it reports `X.Y.Z`.

Job-by-job description and versioning rules: [docs/PIPELINE.md](docs/PIPELINE.md).

## Quick start

Tools on the laptop: AWS CLI v2, Terraform 1.5.7, `kubectl`, `helm`, `gh`, `yq`, `jq`, `curl`. The Makefile defaults to `ENV=dev`, `AWS_REGION=eu-west-2` and an AWS profile name; override with `AWS_PROFILE=<profile> make <target>`.

| # | Command | What it does | Who runs it |
|---|---|---|---|
| 1 | `make state` | Creates the S3 state bucket (versioned, public access blocked) and the DynamoDB lock table. Idempotent | A person, once per account |
| 2 | `make account` | Applies `terraform/account`: every `exam-*` role and the ECR repository | A person. No role can call IAM in this account |
| 3 | `make ci-vars` | Sets the GitHub Actions variables `AWS_REGION`, `ECR_REPOSITORY`, `AWS_ROLE_ARN`, `TF_ROLE_ARN`. Also sets `APP_URL` if the ALB already exists | A person |
| 4 | push to `main` | First release: no `v*` tag exists, so the pipeline ships `1.0.0` to ECR and commits the tag to Git. This needs no cluster | The pipeline |
| 5 | create `terraform/env/secrets.auto.tfvars`; `gh secret set ADMIN_CIDRS` | The admin allowlist (`admin_cidrs`), once for the laptop (gitignored file) and once for the Terraform pipeline (JSON list) | A person |
| 6 | `make infra` | Applies `terraform/env` for `dev`: VPC, EKS, node group, add-ons, ALB security group, certificate, Grafana secret. EKS takes 15 to 20 minutes | A person the first time; afterwards `terraform.yml` on pushes to `main` |
| 7 | `make outputs`, then commit and push | Writes `gitops/bootstrap/values-dev.yaml` (cluster name, region, VPC ID, certificate ARN). Argo CD needs this file in Git | A person |
| 8 | `make argocd` | Updates kubeconfig, installs the Argo CD Helm chart, applies `gitops/root-app.yaml`. From here the cluster follows Git | A person on a machine in the admin allowlist, once |
| 9 | `make ci-vars` again | Sets `APP_URL` now that the ALB has a hostname. Without it the pipeline's `verify` job is skipped | A person |
| 10 | `make urls`, `make live`, `make passwords` | Where things are, which version is live, admin logins | Anyone with cluster access |

`make infra TF_FLAGS=-auto-approve` skips Terraform's confirmation prompt. Steps 3 and 4 are independent of steps 5 to 8: images can be released before the cluster exists. Full procedure with checks: [docs/RUNBOOK.md](docs/RUNBOOK.md).

Local checks that need no AWS access:

```bash
(cd app && python3 -m unittest -v)
bash scripts/next-version.sh --self-test
helm template gitops/bootstrap
kubectl kustomize gitops/apps/hello-world
terraform fmt -check -recursive terraform
```

## Five-minute demo

The pipeline commits to `main` after every release and rollback, so run `git pull --rebase` before each push and before `make live` (its "in git" line reads the local file).

**1. Show what is live.**

```bash
make live
```

Four lines: what the ALB serves (`/version`), the image the Deployment runs, the tag in Git, and the Argo CD sync and health status.

**2. Ship a feature and watch the minor version bump.** Change the greeting in the app and in its test, with a `feat:` subject:

```bash
sed -i '' 's/Hello, World!/Hello, London!/' app/hello_world.py app/test_hello_world.py   # macOS sed
git commit -am "feat: greet London"
git push
gh run watch            # pick the "pipeline" run
git pull --rebase && make live
```

Expect `X.(Y+1).0` on all three version lines.

**3. Show a failing test stopping a release.** Break the greeting without updating the test:

```bash
sed -i '' 's/Hello, London!/Goodbye!/' app/hello_world.py
git commit -am "fix: break the greeting (demo)"
git push
gh run watch            # the test job fails; version, image, deploy and verify are skipped
make live               # unchanged
git revert --no-edit HEAD && git push
```

After the revert, `app/` is identical to the last tag, so the pipeline runs green and releases nothing.

**4. Roll back.**

```bash
gh workflow run rollback.yml                 # empty input = the release before the live one
gh run watch
git pull --rebase && make live
gh workflow run rollback.yml -f version=<X.Y.Z>   # roll forward again to a named version
```

Nothing is rebuilt: the workflow re-points Git at an image that already exists in ECR.

## Documentation

| Document | Contents |
|---|---|
| [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) | Components, why each AWS service, Terraform stacks, GitOps structure, keyless AWS access, security model |
| [docs/PIPELINE.md](docs/PIPELINE.md) | Pipeline job by job, SemVer rules, reading the version, rollback, build speed, Terraform pipeline |
| [docs/RUNBOOK.md](docs/RUNBOOK.md) | Bootstrap, daily operations, allowlist changes, break-glass, switching on optional controls, teardown, troubleshooting |
| [docs/DECISIONS.md](docs/DECISIONS.md) | The seven "be ready to explain" topics and what to add before real traffic |
| [docs/COSTS.md](docs/COSTS.md) | Cost estimate, cost drivers, how to reduce them, why there are no budget alerts |
