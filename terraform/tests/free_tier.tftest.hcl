# Runs the stack against a mocked AWS provider (no credentials, no cost) and checks
# that free_tier keeps everything inside the Free Tier.  Run: terraform test
mock_provider "aws" {
  mock_resource "aws_sns_topic" {
    defaults = { arn = "arn:aws:sns:ap-south-1:123456789012:mock-alerts" }
  }
  mock_resource "aws_cloudwatch_metric_alarm" {
    defaults = { arn = "arn:aws:cloudwatch:ap-south-1:123456789012:alarm:mock" }
  }
  mock_resource "aws_cloudwatch_composite_alarm" {
    defaults = { arn = "arn:aws:cloudwatch:ap-south-1:123456789012:alarm:mock-composite" }
  }
  mock_resource "aws_cloudwatch_log_group" {
    defaults = { arn = "arn:aws:logs:ap-south-1:123456789012:log-group:mock" }
  }
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::123456789012:role/mock" }
  }
  mock_resource "aws_iam_instance_profile" {
    defaults = { arn = "arn:aws:iam::123456789012:instance-profile/mock" }
  }
  mock_resource "aws_s3_bucket" {
    defaults = { arn = "arn:aws:s3:::mock-bucket" }
  }
  mock_resource "aws_ssm_parameter" {
    defaults = { arn = "arn:aws:ssm:ap-south-1:123456789012:parameter/mock" }
  }
  mock_resource "aws_instance" {
    defaults = { arn = "arn:aws:ec2:ap-south-1:123456789012:instance/i-0123456789abcdef0" }
  }
  mock_data "aws_region" {
    defaults = { name = "ap-south-1" }
  }
  mock_data "aws_availability_zones" {
    defaults = { names = ["ap-south-1a", "ap-south-1b"] }
  }
  mock_data "aws_caller_identity" {
    defaults = { account_id = "123456789012" }
  }
}

variables {
  admin_cidrs = ["203.0.113.10/32"]
  alert_email = "alerts@example.com"
}

run "free_tier_defaults" {
  command = apply # mocked provider: nothing is created

  assert {
    condition     = aws_instance.app.instance_type == "t3.micro" && aws_instance.app.monitoring == false
    error_message = "Free tier must use t3.micro with basic monitoring."
  }
  assert {
    condition     = length(aws_cloudwatch_composite_alarm.service_down) == 0
    error_message = "Composite alarms are billed; free tier must not create one."
  }
  assert {
    condition     = length(aws_flow_log.vpc) == 0
    error_message = "Flow logs must be off on the free tier."
  }
  assert {
    condition     = length(aws_cloudwatch_log_metric_filter.http_5xx) + length(aws_cloudwatch_log_metric_filter.incidents_opened) == 0
    error_message = "Optional metric filters must be dropped to stay within 10 custom metrics."
  }
  assert {
    condition     = length(aws_budgets_budget.monthly) == 1
    error_message = "A cost budget alert should exist when alert_email is set."
  }
  assert {
    condition     = strcontains(aws_instance.app.user_data, "FREE_TIER=true") && strcontains(aws_instance.app.user_data, "swapfile")
    error_message = "user_data must pass FREE_TIER=true and create swap."
  }
}

run "full_feature_set" {
  command = apply # mocked provider: nothing is created

  variables {
    free_tier           = false
    instance_type       = "t3.small"
    detailed_monitoring = true
    enable_flow_logs    = true
    monthly_budget_usd  = 0
  }

  assert {
    condition     = length(aws_cloudwatch_composite_alarm.service_down) == 1 && length(aws_flow_log.vpc) == 1
    error_message = "Full mode must create the composite alarm and flow logs."
  }
  assert {
    condition     = length(aws_budgets_budget.monthly) == 0
    error_message = "monthly_budget_usd = 0 must skip the budget."
  }
}
