variable "aws_region" {
  description = "AWS region to deploy into."
  type        = string
  default     = "ap-south-1"
}

variable "project_name" {
  description = "Short name used as a prefix for every resource."
  type        = string
  default     = "cloudops-sentinel"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{2,24}$", var.project_name))
    error_message = "project_name must be 3-25 chars of lowercase letters, digits and hyphens."
  }
}

variable "environment" {
  description = "Environment label (dev, staging, prod)."
  type        = string
  default     = "dev"
}

variable "alert_email" {
  description = "Email address subscribed to the alerts SNS topic. AWS sends a confirmation email that must be accepted. Leave empty to skip."
  type        = string
  default     = ""
}

variable "admin_cidrs" {
  description = "CIDR blocks allowed to reach Grafana (3000) and, if enabled, SSH (22). Use your own IP, e.g. [\"203.0.113.10/32\"]."
  type        = list(string)

  validation {
    condition     = length(var.admin_cidrs) > 0 && alltrue([for c in var.admin_cidrs : can(cidrhost(c, 0))])
    error_message = "admin_cidrs must contain at least one valid CIDR block."
  }
}

variable "app_ingress_cidrs" {
  description = "CIDR blocks allowed to reach the application on port 80."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "vpc_cidr" {
  description = "CIDR block for the VPC."
  type        = string
  default     = "10.20.0.0/16"
}

variable "public_subnet_cidr" {
  description = "CIDR block for the public subnet hosting the instance."
  type        = string
  default     = "10.20.1.0/24"
}

variable "free_tier" {
  description = <<-EOT
    Keep every resource inside the AWS Always Free / Free Tier limits: no composite alarm,
    at most 10 custom metrics, no detailed monitoring, no flow logs, smaller containers + swap.
    Set false for the full feature set (costs roughly $1/day).
  EOT
  type        = bool
  default     = true
}

variable "enable_composite_alarm" {
  description = <<-EOT
    Create the composite SERVICE-DOWN alarm. null (default) follows the mode: off when free_tier = true,
    on when false. Set true to add only this alarm to a Free Tier deployment (about $0.50/month; on the
    AWS Free plan it is paid from the sign-up credits).
  EOT
  type        = bool
  default     = null
}

variable "instance_type" {
  description = "EC2 instance type. t3.micro (1 GiB, Free Tier eligible) runs everything with free_tier = true; use t3.small for the full set."
  type        = string
  default     = "t3.micro"
}

variable "root_volume_size" {
  description = "Root EBS volume size in GiB."
  type        = number
  default     = 20
}

variable "key_name" {
  description = "Optional EC2 key pair name for SSH. Not needed: use SSM Session Manager instead."
  type        = string
  default     = null
}

variable "enable_ssh" {
  description = "Open port 22 to admin_cidrs. Off by default; SSM Session Manager is the access path."
  type        = bool
  default     = false
}

variable "detailed_monitoring" {
  description = "Enable 1-minute EC2 metrics (paid, not in the Free Tier) so alarms react within minutes."
  type        = bool
  default     = false
}

variable "enable_chaos" {
  description = "Expose the /chaos/* failure-injection endpoints. Keep true for demos, false for anything real."
  type        = bool
  default     = true
}

variable "enable_flow_logs" {
  description = "Capture rejected VPC traffic to CloudWatch Logs for network troubleshooting (log ingestion is billed)."
  type        = bool
  default     = false
}

variable "log_retention_days" {
  description = "CloudWatch Logs retention."
  type        = number
  default     = 14
}

variable "backup_retention_days" {
  description = "Days to keep backups in S3 before they expire."
  type        = number
  default     = 90
}

variable "s3_force_destroy" {
  description = "Allow terraform destroy to delete a non-empty backup bucket. Convenient for demos; set false for real data."
  type        = bool
  default     = true
}

variable "cpu_alarm_threshold" {
  description = "CPU utilisation (%) that triggers the high-CPU alarm."
  type        = number
  default     = 80
}

variable "memory_alarm_threshold" {
  description = "Memory used (%) that triggers the high-memory alarm."
  type        = number
  default     = 85
}

variable "disk_alarm_threshold" {
  description = "Root disk used (%) that triggers the disk alarm."
  type        = number
  default     = 80
}

variable "latency_alarm_threshold_ms" {
  description = "Average health-check response time (ms) that triggers the latency alarm."
  type        = number
  default     = 1000
}

variable "monthly_budget_usd" {
  description = "AWS Budgets cost alert: emails alert_email when actual or forecast spend passes this amount. 0 disables it (e.g. in sandboxes that block the Budgets API)."
  type        = number
  default     = 1
}
