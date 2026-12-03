data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

locals {
  name             = "${var.project_name}-${var.environment}"
  log_group_prefix = "/${var.project_name}/${var.environment}"
  metric_namespace = "CloudOpsSentinel"
  account_id       = data.aws_caller_identity.current.account_id
  region           = data.aws_region.current.name

  # 1-minute alarm periods need detailed monitoring for AWS/EC2 metrics.
  ec2_period = var.detailed_monitoring ? 60 : 300

  tags = {
    Project     = var.project_name
    Environment = var.environment
    ManagedBy   = "terraform"
  }
}
