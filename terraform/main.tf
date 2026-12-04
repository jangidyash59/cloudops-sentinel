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

  # The composite alarm is billed, so Free Tier mode leaves it out unless asked for explicitly.
  composite_alarm = var.enable_composite_alarm == null ? !var.free_tier : var.enable_composite_alarm

  tags = {
    Project     = var.project_name
    Environment = var.environment
    ManagedBy   = "terraform"
  }
}
