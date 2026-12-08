# Costs

Approximate London (`eu-west-2`) on-demand list prices. They are estimates and should be confirmed in the AWS Pricing Calculator. They are not read from a bill: the stack had not run when this was written.

## Estimate

| Item | Per hour | Per month (730 h) |
|---|---|---|
| EKS control plane | $0.10 | $73 |
| 2 x `t3.large` nodes | $0.19 | $138 |
| NAT gateway, plus $0.05 per GB processed | $0.05 | $37 |
| ALB, plus a small usage charge | $0.03 | $19 |
| 3 public IPv4 addresses (1 NAT, 2 ALB) | $0.015 | $11 |
| Node disks, 2 x 20 GB gp3 | about $0.005 | about $4 |
| Control-plane logs, Secrets Manager, ECR, state | about $0.005 | about $4 |
| **Total** | **about $0.40** | **about $285** |

| Period | Cost |
|---|---|
| A 3-hour exam | about $1.20 |
| One day | about $9.50 |
| One week | about $66 |
| One month | about $285 |

Free: GitHub Actions for a public repository, the imported ACM certificate, the VPC itself, EKS add-ons, Pod Identity.

## What drives the cost

- **Time, not traffic.** Almost everything is billed per hour whether or not a request arrives. A hello-world service adds nothing measurable.
- **Nodes are about half.** Two `t3.large` are sized for the platform (Prometheus, Grafana, Argo CD, controllers), not for the app, which requests 25m CPU and 32Mi per replica.
- **The EKS control plane is a quarter**, fixed per cluster. Each extra environment with its own cluster adds it again.
- **NAT gateway and public IPv4 addresses** are the price of private nodes: about $48 a month before data.
- **Data through the NAT** is charged per GB. Here that is image and chart pulls at start-up and Argo CD polling Git; small. ECR pulls also go through the NAT because there are no VPC endpoints.

## How to reduce it

| Option | Saves (approx.) | What it costs you |
|---|---|---|
| Tear down when idle: `make destroy`, later `make infra` and `make argocd` | Everything except pennies for ECR and state | 15 to 20 minutes to come back. A new ALB hostname and certificate ARN: `make outputs`, commit, and `make ci-vars` again. Prometheus history is lost (it is on `emptyDir` anyway) |
| Smaller nodes, for example `t3.medium`, in `envs/dev.tfvars` | About $69 a month | Less memory headroom for the monitoring stack, and fewer pods per node because the VPC CNI limits pods by instance type |
| One node (`node_count = 1`) | About $69 a month | No redundancy. A node replacement is an outage. The PodDisruptionBudget and zone spread no longer mean anything |
| No NAT: nodes in public subnets | About $41 a month (NAT and its address) | Nodes get public addresses and rely on security groups alone. Weakens the "private nodes" control |
| No NAT: VPC endpoints instead | Little or nothing at this size | Each interface endpoint is billed hourly per AZ; several are needed (ECR, STS, Secrets Manager, logs, and more). Images from registries outside AWS and Argo CD's access to GitHub would still need an egress path |
| Spot instances for the node group | Up to about two thirds of the node cost | Nodes can be reclaimed with two minutes' notice |
| Graviton nodes (`t4g`) | About 20% of the node cost | The image must be built for `arm64`; the node group AMI type must change |
| Drop the monitoring stack | Allows the smaller-node options | No dashboards, no alerts, no blue/green analysis |

Not worth changing: log retention (already 7 days), ECR (lifecycle rule keeps 50 small images), Secrets Manager (one secret).

## Budget alerts: not possible in this account

AWS Budgets is a global API. It is denied in the exam account, so no budget or alert could be created. This is a property of the account, not a choice.

What would be added in an account that allows it:

- One monthly cost budget for the project, filtered by the `Project` tag.
- Notifications at 50%, 80% and 100% of the budget, on actual spend, plus one on forecast spend reaching 100%.
- Delivery to an email list or an SNS topic.
- Cost Anomaly Detection on the same tag filter.

## Tags for Cost Explorer

Both Terraform stacks set provider-level default tags, so every resource Terraform creates carries them:

| Stack | Tags |
|---|---|
| `terraform/env` | `Project=exam-hello`, `Environment=<env>`, `ManagedBy=terraform`, `Stack=env` |
| `terraform/account` | `Project=exam-hello`, `ManagedBy=terraform`, `Stack=account` (no `Environment`: these resources are shared) |

Gaps, as the code stands:

- The EC2 instances and their disks are launched by EKS from the launch template. Its tag specification sets only `Name`, and provider default tags do not flow into it. The largest cost line therefore does not carry `Project` or `Environment`. EKS adds its own `eks:cluster-name` tag, which can be used instead.
- The ALB is created by the Load Balancer Controller, which is not configured with default tags. It carries the controller's own cluster tag only.
- Tags appear in Cost Explorer only after they are activated as cost allocation tags in the Billing console. Billing is a global service; this has not been done and may be denied here.

Next steps: add `Project` and `Environment` to the launch template's instance and volume tag specifications, set the controller's default tags in `gitops/bootstrap/templates/aws-load-balancer-controller.yaml`, and activate the tags where Billing access allows.
