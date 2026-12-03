resource "random_password" "grafana_admin" {
  length  = 24
  special = false
}

# Fetched by the instance at deploy time; never placed in user_data or the release bundle.
resource "aws_ssm_parameter" "grafana_admin_password" {
  name        = "/${var.project_name}/${var.environment}/grafana/admin_password"
  description = "Grafana admin password for CloudOps Sentinel"
  type        = "SecureString"
  value       = random_password.grafana_admin.result
}
