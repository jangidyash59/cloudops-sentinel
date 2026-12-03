output "app_url" {
  description = "Public URL of the application."
  value       = "http://${aws_eip.app.public_ip}"
}

output "grafana_url" {
  description = "Grafana dashboard (reachable from admin_cidrs only). User: admin."
  value       = "http://${aws_eip.app.public_ip}:3000"
}

output "grafana_password_command" {
  description = "Command to read the Grafana admin password."
  value       = "aws ssm get-parameter --region ${local.region} --name ${aws_ssm_parameter.grafana_admin_password.name} --with-decryption --query Parameter.Value --output text"
}

output "instance_id" {
  value = aws_instance.app.id
}

output "public_ip" {
  value = aws_eip.app.public_ip
}

output "ssm_session_command" {
  description = "Open a shell on the instance without SSH."
  value       = "aws ssm start-session --region ${local.region} --target ${aws_instance.app.id}"
}

output "s3_bucket" {
  value = aws_s3_bucket.ops.id
}

output "sns_topic_arn" {
  value = aws_sns_topic.alerts.arn
}

output "aws_region" {
  value = local.region
}

output "cloudwatch_dashboard_url" {
  value = "https://${local.region}.console.aws.amazon.com/cloudwatch/home?region=${local.region}#dashboards:name=${aws_cloudwatch_dashboard.main.dashboard_name}"
}

output "log_group_prefix" {
  value = local.log_group_prefix
}
