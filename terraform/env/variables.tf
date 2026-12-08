variable "env" {
  description = "Environment name; part of every resource name and of the state key."
  type        = string
}

variable "region" {
  type    = string
  default = "eu-west-2"
}

variable "vpc_cidr" {
  type    = string
  default = "10.0.0.0/16"
}

variable "kubernetes_version" {
  type    = string
  default = "1.37"
}

variable "node_instance_type" {
  type    = string
  default = "t3.large"
}

variable "node_count" {
  type    = number
  default = 2
}

variable "admin_principal_arn" {
  description = "IAM principal that gets cluster-admin on the Kubernetes API."
  type        = string
}

variable "readonly_principal_arns" {
  description = "IAM principals that get read-only access to the Kubernetes API."
  type        = set(string)
  default     = []
}

variable "admin_cidrs" {
  description = "CIDRs allowed to reach the Kubernetes API and the admin UIs. Kept out of Git: local *.auto.tfvars, or the ADMIN_CIDRS secret in CI."
  type        = list(string)
  sensitive   = true
}
