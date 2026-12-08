# Pipelines

Three workflows live in `.github/workflows/`:

| Workflow | Trigger | Purpose |
|---|---|---|
| `pipeline.yml` | Every pull request; every push to `main` | Test, version, build, scan, release, deploy, verify |
| `rollback.yml` | Manual (`workflow_dispatch`) | Point Git at an image version that already exists |
| `terraform.yml` | Pull requests touching `terraform/**`; pushes to `main` touching `terraform/env/**` | Check, plan and apply the `dev` environment |

How the workflows log in to AWS is in [ARCHITECTURE.md](ARCHITECTURE.md#aws-access-without-keys).

## Release flow

```mermaid
sequenceDiagram
  autonumber
  actor Dev as Developer
  participant GH as GitHub main
  participant CI as Actions pipeline
  participant ECR as ECR
  participant Argo as Argo CD
  participant K8s as EKS and ALB
  Dev->>GH: push a commit that touches app/
  GH->>CI: push event
  CI->>CI: test - unit tests and version script self-test
  CI->>CI: version - next-version.sh decides X.Y.Z and release=true
  CI->>CI: image - build, smoke test, Trivy image and Dockerfile scans
  CI->>ECR: push exam-hello-world X.Y.Z using the OIDC role
  CI->>GH: push git tag vX.Y.Z
  CI->>GH: deploy - commit newTag X.Y.Z to kustomization.yaml
  Argo->>GH: poll every 60 s
  Argo->>K8s: sync the Deployment with the new image
  K8s->>ECR: nodes pull the image
  CI->>K8s: verify - GET /version until it reports X.Y.Z
```

## Release pipeline, job by job

Each job `needs` the one before it. A failed test, build or scan means the later jobs do not run, so nothing is pushed and nothing is deployed. The workflow token is read-only by default; jobs add only what they need.

| Job | Runs on | What it does |
|---|---|---|
| `test` | PRs and `main` | `python -m unittest discover -s app` on Python 3.13, then `scripts/next-version.sh --self-test` |
| `version` | PRs and `main` | Full-history checkout, runs `scripts/next-version.sh`. Outputs `version` and `release`. `release` is true only for a push to `main` where the script says a release is needed. On a PR the version is a preview |
| `image` | PRs and `main` | Builds `app/` for `linux/amd64` with `APP_VERSION` and `GIT_SHA` build arguments and loads it into the runner's Docker daemon. Smoke test: `docker run <image> --version` must print the version. Trivy image scan: HIGH or CRITICAL findings that have a fix fail the job. Trivy config scan of the Dockerfile: HIGH or CRITICAL fail the job |
| `image`, release steps | `main`, `release == true` | Assumes `exam-github-ecr` through OIDC, logs in to ECR, tags and pushes the image that was just scanned (no rebuild), then pushes the git tag `vX.Y.Z` on the built commit. If the ECR tag already exists (a re-run), the push is skipped |
| `deploy` | `main`, `release == true` | Checks out `main`, sets `newName` and `newTag` for the `hello-world` image in `gitops/apps/hello-world/kustomization.yaml` with `yq`, commits `chore(deploy): hello-world X.Y.Z` as `github-actions[bot]`, pushes with up to five rebase-and-retry attempts. No change means no commit |
| `verify` | `main`, `release == true`, variable `APP_URL` set | Polls `$APP_URL/version` every 10 seconds, up to 60 attempts, until it reports the new version. Uses `curl -k` because the certificate is self-signed. Fails after about 10 minutes |

Other properties:

- Concurrency is one run per ref. On a PR a new push cancels the older run. On `main` a running release is never cancelled.
- There is no path filter. Tests, build and scans run for every change, including documentation. Whether a push becomes a release is decided only by `next-version.sh`.
- The pipeline never contacts the cluster except for the public `/version` request in `verify`.
- A failed `verify` does not roll back. It means the release is in Git but the ALB does not serve it yet. Look at Argo CD, then fix forward or run the rollback workflow.

Required repository configuration, all set by `make ci-vars`: variables `AWS_REGION`, `ECR_REPOSITORY`, `AWS_ROLE_ARN`, and `APP_URL` (only once the ALB exists). They are variables, not secrets; none is sensitive.

## SemVer rules

`scripts/next-version.sh` implements them. The last release is the nearest `vX.Y.Z` git tag. Only commits that touch `app/` are read.

| Situation | Result |
|---|---|
| No `v*` tag exists | `1.0.0`, release |
| Nothing under `app/` differs from the last tag | Last version, no release |
| Any commit subject has `!` before the colon, or a line starts with `BREAKING CHANGE:` | Major bump |
| Otherwise, any commit subject starts with `feat:` or `feat(scope):` | Minor bump |
| Otherwise, anything else that touches `app/` | Patch bump |

Examples from the script's self-test:

| Last version | Commits since, touching `app/` | Next |
|---|---|---|
| 1.2.3 | `fix: typo` | 1.2.4 |
| 1.2.3 | `chore: tidy` | 1.2.4 |
| 1.2.3 | `fix(deps): bump distroless digest` | 1.2.4 |
| 1.2.3 | `feat(api): add /metrics` | 1.3.0 |
| 1.2.9 | `fix: one`, `feat: two`, `chore: three` | 1.3.0 |
| 1.2.3 | `refactor(api)!: rename endpoint` | 2.0.0 |
| 1.2.3 | `fix: something` with body line `BREAKING CHANGE: response is JSON now` | 2.0.0 |
| 1.2.3 | `fix: mention feat: and BREAKING CHANGE: mid-line` | 1.2.4 |

Notes:

- Several commits in one push give one release with the highest bump among them.
- The decision is "did `app/` change", not "did the commit message say so". A `docs:` commit that edits a file under `app/`, or a test-only change, still produces a patch release.
- A commit followed by its revert leaves `app/` identical to the last tag, so no release is made.

```bash
bash scripts/next-version.sh --self-test   # the rule table above, executed
bash scripts/next-version.sh               # what the next version would be for HEAD
```

## Where the version lives

The version is decided once, in the `version` job, and passed down:

1. Build argument `APP_VERSION` becomes the environment variable `APP_VERSION` inside the image and the OCI label `org.opencontainers.image.version`. `GIT_SHA` becomes `org.opencontainers.image.revision`.
2. The same string is the ECR image tag. Tags are immutable, so a tag can never point at a different image later.
3. The same string, prefixed with `v`, is the git tag on the commit that was built.
4. The same string is written to `newTag` in `gitops/apps/hello-world/kustomization.yaml`.

The app does not contain a version number in its source. Run outside a release build, it reports `0.0.0-dev`.

### Reading it from a running system

```bash
# 1. Ask the service.
curl -sk https://<alb-hostname>/version
#    Without -k: verify against the certificate Terraform created.
./scripts/tf.sh -chdir=terraform/env output -raw certificate_pem > alb.pem
curl -s --cacert alb.pem https://<alb-hostname>/version

# 2. Read the image tag the cluster runs.
kubectl -n hello-world get deploy hello-world \
  -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'

# 3. Read the OCI labels of that image (needs Docker and an ECR login).
docker pull <account-id>.dkr.ecr.eu-west-2.amazonaws.com/exam-hello-world:<tag>
docker inspect --format '{{ index .Config.Labels "org.opencontainers.image.version" }} {{ index .Config.Labels "org.opencontainers.image.revision" }}' \
  <account-id>.dkr.ecr.eu-west-2.amazonaws.com/exam-hello-world:<tag>
```

`make live` prints the first two side by side with the tag in Git and the Argo CD status.

In Prometheus the metric `app_info{version="X.Y.Z"}` carries the version. The Grafana dashboard "Hello World" shows it in the panels "Live version" and "Replicas per version". The alert `HelloWorldVersionSkew` fires when more than one version has been serving for 10 minutes.

## A base-image security fix with no code change

It ships as a patch release: `1.4.2` becomes `1.4.3`.

1. The Dockerfile pins the base image by digest.
2. Dependabot checks weekly and opens a PR that changes the digest in `app/Dockerfile`. `dependabot.yml` sets the commit prefix to `fix`.
3. The PR runs tests, build and both scans like any other.
4. A person merges it. Auto-merge is not configured.
5. On `main`, `next-version.sh` sees a change under `app/` with no `feat` and no breaking marker: patch bump.
6. The rest is a normal release.

The version identifies the shipped artifact, not the source diff. Two images with different contents never share a version, so "which version is live" always answers "which bytes are live". The alternatives and why they were rejected are in [DECISIONS.md](DECISIONS.md#3-versioning).

Limits today: nothing rebuilds or rescans on a schedule. A vulnerability published after a release is found at the next build, or by looking at ECR scan results. Dependabot only reacts when the tag's digest moves.

## Rollback

`rollback.yml` is started by hand:

```bash
gh workflow run rollback.yml                    # the release before the live one
gh workflow run rollback.yml -f version=1.2.0   # a specific version
```

What it does:

1. Reads the current `newTag` from Git. With no input it picks the highest `v*` tag that sorts below it. With an input it validates `X.Y.Z`.
2. Fails if there is no older release or the target is already current.
3. Assumes `exam-github-ecr` and confirms the image tag exists in ECR.
4. Commits `revert(deploy): roll back hello-world A -> B` to `main`. Argo CD syncs it.
5. If `APP_URL` is set, polls `/version` until it reports the target.

Nothing is rebuilt. The image that ran before runs again, byte for byte.

Things to know:

- The input accepts any released version, newer ones too. The same workflow rolls forward again, or deploys a version whose deploy step was lost.
- Rollback changes what runs, not the source. The bad commit is still on `main`. The next change under `app/` releases a higher version that includes it unless it is reverted first.
- Version numbers never go backwards. After rolling back from 1.3.0 to 1.2.0, the next release is 1.3.1 or higher.
- ECR keeps the last 50 images. Older versions cannot be rolled back to.
- An alternative for an emergency is `git revert` of the deploy commit, which has the same effect.

## Build speed

What keeps it fast today:

| Technique | Where |
|---|---|
| BuildKit layer cache stored in the GitHub Actions cache (`type=gha`, `mode=max`) | `image` job |
| Build context is one file: `.dockerignore` excludes everything except `hello_world.py` | `app/.dockerignore` |
| No dependency installation: standard library only, single-stage Dockerfile | `app/` |
| One platform (`linux/amd64`), so no emulation | `image` job |
| Build once: the image that was scanned is the image that is pushed | `image` job |
| Superseded PR runs are cancelled | `concurrency` |
| Rollback rebuilds nothing | `rollback.yml` |

What else would speed it up, with the cost of each:

- Run `test` and the image build in parallel and gate only the push on both. Saves the test duration plus a runner start. The chain becomes less obvious.
- Skip the build on changes that touch neither `app/` nor the workflow. Saves most of the run for documentation changes. Costs the "everything is always checked" property.
- Fold `version` into another job. Each job costs a runner start and a checkout.
- Registry-backed build cache in ECR. The Actions cache is scoped per branch and capped in size; a registry cache is shared by all branches.
- When dependencies arrive: multi-stage build, copy the lock file before the source so the dependency layer caches, and use a BuildKit cache mount for the package manager.
- Runners in the same region as ECR for faster pushes.
- For deploy latency rather than build time: a Git webhook to Argo CD instead of the 60-second poll. Not possible while the Argo CD endpoint is restricted to the admin allowlist.

## Behaviours worth knowing

- **After a tag was pushed, use "Re-run failed jobs", not "Re-run all jobs".** A full re-run executes `version` again. The tag `vX.Y.Z` now exists on that commit, so the script reports "nothing changed since the last tag" and `release=false`. The run goes green and silently skips `deploy`. "Re-run failed jobs" keeps the original `version` outputs. The ECR push step is written for this: it skips the push when the tag is already there. If the deploy was lost anyway, run `gh workflow run rollback.yml -f version=X.Y.Z`.
- **Pushes made with `GITHUB_TOKEN` do not trigger workflows.** The deploy commit and the tag push start no new run. That prevents a loop. It also means the deploy commit itself is never tested by CI; it changes one line in one YAML file.
- **Branch protection would block the deploy commit.** `deploy` and `rollback` push straight to `main` as `github-actions[bot]`. If `main` requires pull requests or status checks, those pushes are rejected and the jobs fail after five attempts. Options: allow a GitHub App to bypass the rule and push with its token, or move the GitOps manifests to a separate repository.
- **The bot commits to `main` after every release.** Run `git pull --rebase` before pushing again.
- **Only one run can wait per branch.** If several pushes land on `main` while a release is running, GitHub keeps the newest waiting run and cancels the other waiting ones. No change is lost: the surviving run reads all commits since the last tag.
- **`verify` is skipped, not failed, when `APP_URL` is unset.** Run `make ci-vars` after the ALB exists.
- **A PR from a fork or from Dependabot cannot release.** Its token is read-only and its OIDC subject does not match the role trust. The release steps are also guarded by `release == true`.

## Terraform pipeline

`terraform.yml` manages `terraform/env` for `dev`. `terraform/account` is never applied by CI; see [ARCHITECTURE.md](ARCHITECTURE.md#two-terraform-stacks).

| Job | When | What it does |
|---|---|---|
| `checks` | PRs touching `terraform/**` or the workflow; pushes to `main` touching `terraform/env/**` or the workflow | `terraform fmt -check -recursive`; `init -backend=false` and `validate` for both stacks (no credentials needed); Trivy misconfiguration scan of `terraform/`, report only (it does not fail the job) |
| `apply` | Pushes to `main` only, after `checks` | Uses the GitHub environment `dev`. Assumes `exam-github-terraform` through OIDC. `init` with `envs/dev.s3.tfbackend`, `plan` with `envs/dev.tfvars` to a plan file, `apply` of exactly that plan file |

- Terraform is pinned to 1.5.7, the same version as the laptop. State written by a newer Terraform cannot be read by an older one.
- The admin allowlist reaches Terraform as `TF_VAR_admin_cidrs` from the secret `ADMIN_CIDRS` (a JSON list). The variable is marked sensitive, so plans do not print it.
- Concurrency group `terraform-dev` with no cancellation of running jobs: two applies never run against the same state. The DynamoDB lock is the second guard, and also covers a laptop apply. The group is set on the whole workflow, so pull-request check runs wait in the same queue, and GitHub keeps only the newest waiting run. If an apply run shows as cancelled while it was waiting, re-run it.
- There is no plan on pull requests. A plan needs AWS credentials, and the only role available is an administrator. See next steps.
- There is no approval before apply. Adding required reviewers to the GitHub environment `dev` puts a person between plan and apply without changing the workflow.
- After an apply that changes the VPC ID or certificate ARN, someone must run `make outputs` and commit the result. The pipeline does not do it.

## Next steps

| Item | Why it is not there yet |
|---|---|
| Sign images with cosign (keyless, GitHub OIDC) and attach an SBOM | Planned; not in `pipeline.yml`. Verification at admission comes after signing |
| Scheduled rescan of released images | Today images are scanned only when built and when pushed |
| Auto-merge for Dependabot digest PRs that pass the pipeline | Removes the one manual step in the base-image fix path |
| Plan on pull requests with a read-only role | Needs a second role in `terraform/account` |
| Make the Terraform misconfiguration scan a gate | Needs the deliberate findings (public ALB, allowlisted public endpoint) recorded in an ignore file first |
| Per-environment promotion | See [ARCHITECTURE.md](ARCHITECTURE.md#adding-staging) |
