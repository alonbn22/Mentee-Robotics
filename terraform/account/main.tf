# Account-level stack: every IAM role, plus the shared image registry.
#
# Applied by a human, never by the pipeline. The exam permissions boundary limits
# roles to eu-west-2, and IAM is a global (us-east-1) API, so no role can create or
# even read IAM. That doubles as a separation of duties: a pipeline cannot grant
# itself permissions.

terraform {
  required_version = ">= 1.5.7"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  backend "s3" {
    bucket         = "exam-hello-tfstate-030454160336"
    key            = "account/terraform.tfstate"
    region         = "eu-west-2"
    dynamodb_table = "exam-hello-tflock"
    encrypt        = true
  }
}

provider "aws" {
  region = "eu-west-2"

  default_tags {
    tags = {
      Project   = "exam-hello"
      ManagedBy = "terraform"
      Stack     = "account"
    }
  }
}

variable "envs" {
  description = "Environments that get their own cluster roles."
  type        = set(string)
  default     = ["dev"]
}

variable "github_subject_prefix" {
  description = "Prefix of the GitHub OIDC `sub` claim for this repo (immutable owner/repo IDs)."
  type        = string
  default     = "repo:alonbn22@70883346/Mentee-Robotics@1488291416"
}

variable "ecr_repository" {
  type    = string
  default = "exam-hello-world"
}

data "aws_caller_identity" "current" {}

# Already present in the exam account; candidates cannot create OIDC providers.
data "aws_iam_openid_connect_provider" "github" {
  url = "https://token.actions.githubusercontent.com"
}

locals {
  account  = data.aws_caller_identity.current.account_id
  region   = "eu-west-2"
  boundary = "arn:aws:iam::${local.account}:policy/candidate-exam-boundary"

  # role key -> AWS managed policies, expanded per environment below
  node_policies = ["AmazonEKSWorkerNodePolicy", "AmazonEKS_CNI_Policy", "AmazonEC2ContainerRegistryPullOnly"]
  node_attachments = {
    for pair in setproduct(var.envs, local.node_policies) : "${pair[0]}/${pair[1]}" => { env = pair[0], policy = pair[1] }
  }
}

# ---------------------------------------------------------------- image registry

resource "aws_ecr_repository" "app" {
  name                 = var.ecr_repository
  image_tag_mutability = "IMMUTABLE" # a version can never be overwritten
  force_delete         = true        # clean teardown for the exam

  image_scanning_configuration {
    scan_on_push = true
  }
}

resource "aws_ecr_lifecycle_policy" "app" {
  repository = aws_ecr_repository.app.name
  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "Keep the last 50 images"
      selection    = { tagStatus = "any", countType = "imageCountMoreThan", countNumber = 50 }
      action       = { type = "expire" }
    }]
  })
}

# ---------------------------------------------------------------- GitHub Actions

data "aws_iam_policy_document" "github_trust" {
  for_each = {
    ecr = ["${var.github_subject_prefix}:ref:refs/heads/main"]
    # The apply job runs in a GitHub environment, which replaces the branch in the
    # subject. One entry per environment; restrict each environment to `main` in GitHub.
    terraform = [for env in var.envs : "${var.github_subject_prefix}:environment:${env}"]
  }

  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [data.aws_iam_openid_connect_provider.github.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringLike"
      variable = "token.actions.githubusercontent.com:sub"
      values   = each.value
    }
  }
}

# Release pipeline: push images to one repository, nothing else.
resource "aws_iam_role" "github_ecr" {
  name                 = "exam-github-ecr"
  permissions_boundary = local.boundary
  assume_role_policy   = data.aws_iam_policy_document.github_trust["ecr"].json
}

resource "aws_iam_role_policy" "github_ecr" {
  name = "ecr-push"
  role = aws_iam_role.github_ecr.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = "ecr:GetAuthorizationToken", Resource = "*" },
      {
        Effect = "Allow"
        Action = [
          "ecr:BatchCheckLayerAvailability", "ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer",
          "ecr:InitiateLayerUpload", "ecr:UploadLayerPart", "ecr:CompleteLayerUpload", "ecr:PutImage",
          "ecr:DescribeImages",
        ]
        Resource = aws_ecr_repository.app.arn
      },
    ]
  })
}

# Infrastructure pipeline. Broad on paper, but the boundary caps it to eu-west-2
# and it has no Kubernetes access entry, so it cannot read anything in the cluster.
resource "aws_iam_role" "github_terraform" {
  name                 = "exam-github-terraform"
  permissions_boundary = local.boundary
  assume_role_policy   = data.aws_iam_policy_document.github_trust["terraform"].json
}

resource "aws_iam_role_policy_attachment" "github_terraform" {
  role       = aws_iam_role.github_terraform.name
  policy_arn = "arn:aws:iam::aws:policy/AdministratorAccess"
}

# ---------------------------------------------------------------- cluster roles

data "aws_iam_policy_document" "service_trust" {
  for_each = { cluster = "eks.amazonaws.com", node = "ec2.amazonaws.com" }

  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = [each.value]
    }
  }
}

# EKS Pod Identity: the trust is on the EKS service, the binding to a
# ServiceAccount is an association created in the env stack.
data "aws_iam_policy_document" "pod_identity_trust" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "eks_cluster" {
  for_each             = var.envs
  name                 = "exam-hello-${each.key}-eks-cluster"
  permissions_boundary = local.boundary
  assume_role_policy   = data.aws_iam_policy_document.service_trust["cluster"].json
}

resource "aws_iam_role_policy_attachment" "eks_cluster" {
  for_each   = var.envs
  role       = aws_iam_role.eks_cluster[each.key].name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy"
}

resource "aws_iam_role" "eks_node" {
  for_each             = var.envs
  name                 = "exam-hello-${each.key}-eks-node"
  permissions_boundary = local.boundary
  assume_role_policy   = data.aws_iam_policy_document.service_trust["node"].json
}

resource "aws_iam_role_policy_attachment" "eks_node" {
  for_each   = local.node_attachments
  role       = aws_iam_role.eks_node[each.value.env].name
  policy_arn = "arn:aws:iam::aws:policy/${each.value.policy}"
}

resource "aws_iam_role" "lb_controller" {
  for_each             = var.envs
  name                 = "exam-hello-${each.key}-lb-controller"
  permissions_boundary = local.boundary
  assume_role_policy   = data.aws_iam_policy_document.pod_identity_trust.json
}

# Upstream policy for aws-load-balancer-controller v3.7.1, unmodified.
resource "aws_iam_role_policy" "lb_controller" {
  for_each = var.envs
  name     = "aws-load-balancer-controller"
  role     = aws_iam_role.lb_controller[each.key].id
  policy   = file("${path.module}/policies/aws-load-balancer-controller.json")
}

resource "aws_iam_role" "external_secrets" {
  for_each             = var.envs
  name                 = "exam-hello-${each.key}-external-secrets"
  permissions_boundary = local.boundary
  assume_role_policy   = data.aws_iam_policy_document.pod_identity_trust.json
}

resource "aws_iam_role_policy" "external_secrets" {
  for_each = var.envs
  name     = "read-env-secrets"
  role     = aws_iam_role.external_secrets[each.key].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
      Resource = "arn:aws:secretsmanager:${local.region}:${local.account}:secret:exam/hello-${each.key}/*"
    }]
  })
}

# ---------------------------------------------------------------- outputs

output "ecr_repository_url" {
  value = aws_ecr_repository.app.repository_url
}

output "github_ecr_role_arn" {
  value = aws_iam_role.github_ecr.arn
}

output "github_terraform_role_arn" {
  value = aws_iam_role.github_terraform.arn
}
