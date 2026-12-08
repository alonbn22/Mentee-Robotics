# Runbook

Commands run from the repository root. The Makefile defaults are `ENV=dev`, `AWS_REGION=eu-west-2` and a default AWS profile name; override with `AWS_PROFILE=<profile> make <target>`. The cluster is `exam-hello-dev`.

Local Terraform always goes through `./scripts/tf.sh` (the make targets do this). Terraform 1.5.7 cannot read an `aws login` session from the profile; the wrapper points it at a temporary profile whose `credential_process` asks the AWS CLI for fresh credentials.

None of these procedures had been run against a live stack when this was written.

## First-time bootstrap

Steps 1, 2 and 6 need a person's AWS credentials; step 2 cannot be done by any role. Step 8 needs the IAM principal named in `admin_principal_arn`, on a machine whose address is in the admin allowlist.

### 1. State

```bash
make state
```

Creates the bucket `exam-hello-tfstate-<account-id>` (versioned, public access blocked) and the lock table `exam-hello-tflock`. Safe to run again.

### 2. Account stack: roles and ECR

```bash
make account
```

### 3. Tell GitHub Actions where AWS is

```bash
make ci-vars
```

Needs `gh` logged in. It prints "ALB not ready yet" for `APP_URL`; that is expected at this point.

### 4. First release

Push to `main`. With no `v*` tag in the repository the pipeline releases `1.0.0`: image in ECR, git tag, and the tag committed to `gitops/apps/hello-world/kustomization.yaml`. If a run failed earlier because the variables were missing, use "Re-run failed jobs".

### 5. The admin allowlist

Create `terraform/env/secrets.auto.tfvars` (gitignored):

```hcl
admin_cidrs = ["<cidr-1>", "<cidr-2>"]
```

Store the same list for the Terraform pipeline, as JSON. Put it in a file so it stays out of shell history:

```bash
echo '["<cidr-1>","<cidr-2>"]' > /tmp/admin-cidrs.json
gh secret set ADMIN_CIDRS < /tmp/admin-cidrs.json && rm /tmp/admin-cidrs.json
```

The workflow's `apply` job uses the GitHub environment `dev`. GitHub creates it on first use. Add required reviewers there if a person should approve each apply.

### 6. Environment stack

```bash
make infra                          # or: make infra TF_FLAGS=-auto-approve
```

Expect 15 to 20 minutes, most of it the EKS cluster. Check `terraform/env/envs/dev.tfvars` first: `admin_principal_arn` must be the IAM principal that will use `kubectl`.

### 7. Publish Terraform outputs to Git

```bash
make outputs
git add gitops/bootstrap/values-dev.yaml
git commit -m "chore(gitops): publish dev outputs"
git pull --rebase && git push
```

Argo CD cannot render the root Application without this file.

### 8. Install Argo CD and hand over to Git

```bash
make argocd
```

This updates kubeconfig, installs the Argo CD chart with `gitops/argocd/values.yaml` and applies `gitops/root-app.yaml`. Then watch the Applications appear and settle:

```bash
kubectl -n argocd get applications -w
```

Expected order of events: the Load Balancer Controller starts, the ALB is created (a few minutes), External Secrets creates the `grafana-admin` Secret, Grafana starts. Several Applications show `Progressing` or a sync error for the first minutes and recover through retries.

### 9. Finish CI configuration

```bash
make ci-vars        # now sets APP_URL
make urls
make live
```

## Daily operations

### Which version is live

```bash
git pull --rebase   # "in git" reads the local file
make live
```

| Line | Source |
|---|---|
| `serving` | `GET /version` on the ALB |
| `running` | Image of the `hello-world` Deployment |
| `in git` | `newTag` in the local `gitops/apps/hello-world/kustomization.yaml` |
| `argo cd` | Sync and health status of the `hello-world` Application |

All three versions agree when a rollout has finished. More ways to read the version: [PIPELINE.md](PIPELINE.md#reading-it-from-a-running-system).

### Open the UIs

```bash
make urls
make passwords
```

| UI | URL | User | Reachable from |
|---|---|---|---|
| hello-world | `https://<alb-hostname>` | none | anywhere |
| Argo CD | `https://<alb-hostname>:8443` | `admin` | the admin allowlist |
| Grafana | `https://<alb-hostname>:9443` | `admin` | the admin allowlist |

The browser warns about the certificate; it is self-signed. `make passwords` reads the Argo CD password from the `argocd-initial-admin-secret` Secret and the Grafana password from Secrets Manager. Treat its output as secret.

Argo CD CLI through the ALB:

```bash
argocd login <alb-hostname>:8443 --username admin --grpc-web --insecure
```

In Grafana the dashboard is "Hello World". The alerts `HelloWorldDown` and `HelloWorldVersionSkew` are visible under Alerting; no notification channel is configured.

### Upgrade Argo CD

Change `ARGOCD_VER` in the `Makefile`, then `make argocd`. Every other component is upgraded by changing its `targetRevision` in `gitops/bootstrap/templates/` and pushing.

## Add an address to the allowlist

The allowlist controls three things at once: the Kubernetes API endpoint and ALB ports 8443 and 9443. It exists in two places that must hold the same list.

1. Edit `terraform/env/secrets.auto.tfvars`.
2. Update the GitHub secret with the same list (see bootstrap step 5).
3. Apply:

```bash
make infra
```

The plan should show an in-place update of the cluster's `public_access_cidrs` and of the ALB security group. The cluster update takes a few minutes. A change to the secret alone does not start the Terraform pipeline; either apply from the laptop as above or re-run the latest `terraform` workflow run.

If the two lists differ, the laptop and the pipeline will undo each other's change on every apply.

## Break-glass: your address changed and the API is unreachable

Symptom: `kubectl` times out; the admin UIs do not load. The AWS APIs still work, because they are not behind the allowlist.

Fast path, one AWS call. It replaces the whole list for the Kubernetes API:

```bash
aws eks update-cluster-config --region eu-west-2 --name exam-hello-dev \
  --resources-vpc-config publicAccessCidrs="$(curl -s https://checkip.amazonaws.com)/32"
aws eks wait cluster-active --region eu-west-2 --name exam-hello-dev
kubectl get nodes
```

Then make Terraform agree, or the next apply puts the old list back. This also fixes ports 8443 and 9443, which the command above does not touch: follow "Add an address to the allowlist".

Terraform alone also works: `terraform/env` has no Kubernetes provider, so `make infra` runs from any address. The CLI call is just quicker.

## Switch on optional controls

Each one is a small Git change; Argo CD applies it. Turn on one at a time and check the app after each.

### Network policies

The VPC CNI add-on is already installed with `enableNetworkPolicy` on.

1. In `gitops/apps/hello-world/kustomization.yaml`, uncomment `- networkpolicy.yaml`.
2. In `gitops/platform-config/kustomization.yaml`, uncomment `- networkpolicies.yaml`.
3. Commit, push, then check:

```bash
kubectl get networkpolicy -A
make live
kubectl run np-test --rm -it --restart=Never --image=busybox -- wget -qO- -T 5 http://hello-world.hello-world.svc/version
```

The last command runs from the `default` namespace and should time out. The policies assume the default VPC CIDR: `10.0.96.0/20` covers the public subnets where the ALB lives. Change the policies if `vpc_cidr` changes.

### Pod Security `restricted`, enforced

In `gitops/apps/hello-world/namespace.yaml`, uncomment the `pod-security.kubernetes.io/enforce: restricted` label. The namespace already runs in `warn` and `audit` mode and the pod spec is written to comply. Only `hello-world` is labelled.

### Blue/green with Argo Rollouts

1. In `gitops/bootstrap/values.yaml`, set `argoRollouts.enabled: true`. Push, and wait for the `argo-rollouts` Application to be healthy. Do not put the flag in `values-dev.yaml`: `make outputs` regenerates that file.
2. In `gitops/apps/hello-world/kustomization.yaml`, comment out `- deployment.yaml` and uncomment `- rollout.yaml`, `- preview-service.yaml` and `- analysis-template.yaml`. Push.

What changes: a new version starts next to the old one behind the Service `hello-world-preview`. An analysis checks for one minute that Prometheus scrapes every preview pod successfully. Only then does the `hello-world` Service switch. The old pods stay for 60 seconds.

Caveats:

- The switch replaces the Deployment with a Rollout. Argo CD prunes the Deployment in the same sync. Expect a short interruption; do it at a quiet time.
- `make live` reads the Deployment for its `running` line. After the switch, use `kubectl -n hello-world get rollout hello-world -o jsonpath='{.spec.template.spec.containers[0].image}'`.

## Rollback

```bash
gh workflow run rollback.yml                    # previous release
gh workflow run rollback.yml -f version=X.Y.Z   # a specific release, older or newer
gh run watch
git pull --rebase && make live
```

If GitHub Actions is unavailable, do the same by hand: set `newTag` in `gitops/apps/hello-world/kustomization.yaml` to a version that exists in ECR, commit and push. How it works and what it does not do: [PIPELINE.md](PIPELINE.md#rollback).

## Teardown

```bash
kubectl get nodes        # confirm the cluster is reachable first
make destroy             # asks you to type the environment name
```

`scripts/destroy.sh` does this, in this order:

| Step | Why |
|---|---|
| 1. Scale the Argo CD application controller to zero | Otherwise Argo CD recreates what is deleted next |
| 2. Delete every Ingress and wait up to 5 minutes for the ALB to disappear | The ALB and its target groups were created by the Load Balancer Controller, not by Terraform. Terraform does not know them, and the VPC cannot be deleted while they exist. The controller must still be running to remove them |
| 3. `terraform destroy` on `terraform/env` | Removes everything else in the environment |

If the cluster is not reachable (address not in the allowlist), step 2 does nothing and step 3 fails at the VPC. Fix access first.

The script leaves account-level resources in place. Remove them only when no environment is left, in this order:

```bash
./scripts/tf.sh -chdir=terraform/account destroy   # roles and ECR; the repository is deleted with all images
```

The roles go last because the cluster and nodes use them until the environment is gone. The state bucket and lock table are not in Terraform. Delete them by hand: empty the bucket including all object versions, delete the bucket, then delete the table `exam-hello-tflock`.

## Troubleshooting

| Symptom | Cause | What to do |
|---|---|---|
| `root` Application shows a comparison error about `values-dev.yaml` | The generated values file is not in Git | Bootstrap step 7 |
| Ingress has no address; `hello-world` Application stays `Progressing` | The Load Balancer Controller is not running yet, or it has no VPC ID or credentials | Wait for the `aws-load-balancer-controller` Application. Then check its logs: `kubectl -n kube-system logs deploy/aws-load-balancer-controller`. An empty `vpcId` means step 7 was skipped |
| hello-world pods are not created; the ReplicaSet reports a failed call to a webhook ending in `elbv2.k8s.aws` | The namespace asks the controller to inject readiness gates, and the controller's webhook is not up yet | Resolves when the controller is ready |
| Grafana pod in `CreateContainerConfigError`, Secret `grafana-admin` not found | External Secrets has not created the Secret yet | `kubectl -n monitoring get externalsecret grafana-admin` and `kubectl get clustersecretstore`. If the store is not ready, check the Pod Identity association and the `external-secrets` pods |
| hello-world pods in `ImagePullBackOff` | The tag in Git does not exist in ECR. Before the first release Git holds the placeholder `0.0.0` | Run the first release (bootstrap step 4), or set `newTag` to a tag that exists |
| Sync error "no matches for kind ServiceMonitor" (or ExternalSecret, Rollout) | The CRD's chart has not synced yet | Wait; the Applications retry |
| `argocd` CLI hangs or fails with a gRPC error | The ALB target group speaks HTTP/1.1 | Add `--grpc-web` (and `--insecure` for the self-signed certificate) |
| `kubectl` times out | Your address is not in the allowlist | Break-glass, above |
| Local Terraform fails with missing or expired credentials | Plain `terraform` was used | Use the make targets or `./scripts/tf.sh` |
| Pipeline green but nothing deployed after a re-run | "Re-run all jobs" after the tag existed | See [PIPELINE.md](PIPELINE.md#behaviours-worth-knowing); deploy the version with `rollback.yml -f version=X.Y.Z` |
| `verify` job skipped | `APP_URL` variable not set | `make ci-vars` |
| `deploy` job cannot push to `main` | Branch protection | See [PIPELINE.md](PIPELINE.md#behaviours-worth-knowing) |
| `terraform destroy` fails on the VPC or a subnet with a dependency error | A load balancer or a security group created by the controller is still there | Delete the leftover `k8s-*` load balancer and security groups in the VPC, then run `make destroy` again |
| Certificate errors after about a year | The self-signed certificate is valid for 365 days | `make infra` renews it. If the plan shows a new certificate ARN, run `make outputs` afterwards, commit and push so the controller uses it |
