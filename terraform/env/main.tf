# Environment stack: everything one environment needs in AWS, except IAM.
#
# One state per environment: terraform init -backend-config=envs/<env>.s3.tfbackend
# Applied by the GitHub pipeline (role exam-github-terraform). It holds no IAM
# resources and no Kubernetes/Helm provider, so that role never needs IAM or
# cluster access. Roles come from ../account and are referenced by name.

terraform {
  required_version = ">= 1.5.7"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.0"
    }
  }

  backend "s3" {} # filled from envs/<env>.s3.tfbackend
}

provider "aws" {
  region = var.region

  default_tags {
    tags = {
      Project     = "exam-hello"
      Environment = var.env
      ManagedBy   = "terraform"
      Stack       = "env"
    }
  }
}

data "aws_caller_identity" "current" {}

data "aws_availability_zones" "available" {
  state = "available"
}

locals {
  name    = "exam-hello-${var.env}"
  account = data.aws_caller_identity.current.account_id
  azs     = slice(data.aws_availability_zones.available.names, 0, 2)

  # Built from names on purpose: reading the roles would need IAM access.
  role_arn = {
    for r in ["eks-cluster", "eks-node", "lb-controller", "external-secrets"] :
    r => "arn:aws:iam::${local.account}:role/${local.name}-${r}"
  }
}

# ---------------------------------------------------------------- network

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 6.9"

  name = local.name
  cidr = var.vpc_cidr
  azs  = local.azs

  # Nodes and pods live in private subnets; only the ALB and NAT are public.
  private_subnets = [cidrsubnet(var.vpc_cidr, 3, 0), cidrsubnet(var.vpc_cidr, 3, 1)]   # 10.0.0.0/19, 10.0.32.0/19
  public_subnets  = [cidrsubnet(var.vpc_cidr, 8, 96), cidrsubnet(var.vpc_cidr, 8, 97)] # 10.0.96.0/24, 10.0.97.0/24

  enable_nat_gateway = true
  single_nat_gateway = true # ponytail: one NAT is a single point of failure; one per AZ for production

  public_subnet_tags  = { "kubernetes.io/role/elb" = 1 }
  private_subnet_tags = { "kubernetes.io/role/internal-elb" = 1 }
}

# ---------------------------------------------------------------- cluster

resource "aws_cloudwatch_log_group" "eks" {
  name              = "/aws/eks/${local.name}/cluster"
  retention_in_days = 7
}

resource "aws_eks_cluster" "this" {
  name     = local.name
  version  = var.kubernetes_version
  role_arn = local.role_arn["eks-cluster"]

  enabled_cluster_log_types = ["api", "audit", "authenticator"]

  # IAM access entries only: no aws-auth ConfigMap, and whoever runs Terraform
  # (a person or the pipeline) does not silently become cluster admin.
  access_config {
    authentication_mode                         = "API"
    bootstrap_cluster_creator_admin_permissions = false
  }

  vpc_config {
    subnet_ids              = module.vpc.private_subnets
    endpoint_private_access = true            # nodes talk to the API inside the VPC
    endpoint_public_access  = true            # ...and the public side is allowlisted
    public_access_cidrs     = var.admin_cidrs # ponytail: IP allowlist; private-only + VPN for production
  }

  depends_on = [aws_cloudwatch_log_group.eks]
}

# The single human with access to the Kubernetes API.
resource "aws_eks_access_entry" "admin" {
  cluster_name  = aws_eks_cluster.this.name
  principal_arn = var.admin_principal_arn
}

resource "aws_eks_access_policy_association" "admin" {
  cluster_name  = aws_eks_cluster.this.name
  principal_arn = aws_eks_access_entry.admin.principal_arn
  policy_arn    = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"

  access_scope {
    type = "cluster"
  }
}

# Optional read-only reviewers (maps to the built-in `view` permissions).
resource "aws_eks_access_entry" "viewer" {
  for_each      = var.readonly_principal_arns
  cluster_name  = aws_eks_cluster.this.name
  principal_arn = each.value
}

resource "aws_eks_access_policy_association" "viewer" {
  for_each      = var.readonly_principal_arns
  cluster_name  = aws_eks_cluster.this.name
  principal_arn = aws_eks_access_entry.viewer[each.key].principal_arn
  policy_arn    = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSViewPolicy"

  access_scope {
    type = "cluster"
  }
}

# IMDSv2 only, hop limit 1: a pod cannot reach the node's credentials.
resource "aws_launch_template" "node" {
  name_prefix = "${local.name}-node-"

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  tag_specifications {
    resource_type = "instance"
    tags          = { Name = "${local.name}-node" }
  }
}

resource "aws_eks_node_group" "default" {
  cluster_name    = aws_eks_cluster.this.name
  node_group_name = "default"
  node_role_arn   = local.role_arn["eks-node"]
  subnet_ids      = module.vpc.private_subnets
  instance_types  = [var.node_instance_type]
  ami_type        = "AL2023_x86_64_STANDARD"

  scaling_config {
    desired_size = var.node_count
    min_size     = var.node_count
    max_size     = var.node_count + 1
  }

  update_config {
    max_unavailable = 1
  }

  launch_template {
    id      = aws_launch_template.node.id
    version = aws_launch_template.node.latest_version
  }

  depends_on = [aws_eks_addon.before_nodes]
}

# Daemonset add-ons go in before the nodes; CoreDNS needs nodes to become healthy.
resource "aws_eks_addon" "before_nodes" {
  for_each = {
    vpc-cni                = jsonencode({ enableNetworkPolicy = "true" }) # NetworkPolicy enforcement
    kube-proxy             = null
    eks-pod-identity-agent = null
  }

  cluster_name                = aws_eks_cluster.this.name
  addon_name                  = each.key
  configuration_values        = each.value
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"
}

resource "aws_eks_addon" "coredns" {
  cluster_name                = aws_eks_cluster.this.name
  addon_name                  = "coredns"
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"

  depends_on = [aws_eks_node_group.default]
}

# Pod Identity: ServiceAccount -> role, with no role ARN stored in Git.
resource "aws_eks_pod_identity_association" "this" {
  for_each = {
    lb-controller    = { namespace = "kube-system", service_account = "aws-load-balancer-controller" }
    external-secrets = { namespace = "external-secrets", service_account = "external-secrets" }
  }

  cluster_name    = aws_eks_cluster.this.name
  namespace       = each.value.namespace
  service_account = each.value.service_account
  role_arn        = local.role_arn[each.key]

  depends_on = [aws_eks_addon.before_nodes]
}

# ---------------------------------------------------------------- load balancer edge

# The ALB itself is created by the load balancer controller from Ingress objects.
# Its firewall is owned here, so the allowlist has exactly one source of truth.
resource "aws_security_group" "alb" {
  name        = "${local.name}-alb"
  description = "ALB: app open to the internet, admin UIs to the allowlist"
  vpc_id      = module.vpc.vpc_id
  tags        = { Name = "${local.name}-alb" } # Ingresses reference this Name

  dynamic "ingress" {
    for_each = { 80 = "http redirect", 443 = "hello-world" }
    content {
      description = ingress.value
      from_port   = ingress.key
      to_port     = ingress.key
      protocol    = "tcp"
      cidr_blocks = ["0.0.0.0/0"]
    }
  }

  dynamic "ingress" {
    for_each = { 8443 = "Argo CD UI", 9443 = "Grafana" }
    content {
      description = ingress.value
      from_port   = ingress.key
      to_port     = ingress.key
      protocol    = "tcp"
      cidr_blocks = var.admin_cidrs
    }
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

# No domain name, so no public certificate. A self-signed one still encrypts the
# traffic; the wildcard matches the ALB's AWS hostname so `curl --cacert` verifies.
resource "tls_private_key" "alb" {
  algorithm = "RSA"
  rsa_bits  = 2048
}

resource "tls_self_signed_cert" "alb" {
  private_key_pem       = tls_private_key.alb.private_key_pem
  validity_period_hours = 24 * 365
  dns_names             = ["*.${var.region}.elb.amazonaws.com"]
  allowed_uses          = ["key_encipherment", "digital_signature", "server_auth"]

  subject {
    common_name  = "*.${var.region}.elb.amazonaws.com"
    organization = local.name
  }
}

resource "aws_acm_certificate" "alb" {
  private_key      = tls_private_key.alb.private_key_pem
  certificate_body = tls_self_signed_cert.alb.cert_pem

  lifecycle {
    create_before_destroy = true
  }
}

# ---------------------------------------------------------------- secrets

resource "random_password" "grafana" {
  length  = 24
  special = false
}

resource "aws_secretsmanager_secret" "grafana" {
  name                    = "exam/hello-${var.env}/grafana-admin"
  recovery_window_in_days = 0 # immediate delete so the name is reusable after teardown
}

resource "aws_secretsmanager_secret_version" "grafana" {
  secret_id = aws_secretsmanager_secret.grafana.id
  secret_string = jsonencode({
    "admin-user"     = "admin"
    "admin-password" = random_password.grafana.result
  })
}
