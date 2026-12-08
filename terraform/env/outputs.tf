output "cluster_name" {
  value = aws_eks_cluster.this.name
}

output "region" {
  value = var.region
}

output "vpc_id" {
  value = module.vpc.vpc_id
}

output "certificate_arn" {
  value = aws_acm_certificate.alb.arn
}

output "certificate_pem" {
  description = "Public certificate, for `curl --cacert`."
  value       = tls_self_signed_cert.alb.cert_pem
}

output "grafana_secret_name" {
  value = aws_secretsmanager_secret.grafana.name
}
