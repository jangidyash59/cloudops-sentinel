# ================================================================ log groups
resource "aws_cloudwatch_log_group" "app" {
  name              = "${local.log_group_prefix}/app"
  retention_in_days = var.log_retention_days
}

# Host-side logs shipped by the CloudWatch agent (see monitoring/cloudwatch-agent.json).
resource "aws_cloudwatch_log_group" "host" {
  for_each          = toset(["health-check", "incidents", "backup", "system", "bootstrap"])
  name              = "${local.log_group_prefix}/${each.key}"
  retention_in_days = each.key == "incidents" ? 90 : var.log_retention_days
}

# ================================================================ notifications
resource "aws_sns_topic" "alerts" {
  name = "${local.name}-alerts"
}

resource "aws_sns_topic_subscription" "email" {
  count     = var.alert_email == "" ? 0 : 1
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

locals {
  notify      = [aws_sns_topic.alerts.arn]
  instance_id = aws_instance.app.id
}

# ================================================================ log metric filters
# App logs are JSON (one object per line), so filters can match on fields.
resource "aws_cloudwatch_log_metric_filter" "app_errors" {
  name           = "${local.name}-app-errors"
  log_group_name = aws_cloudwatch_log_group.app.name
  pattern        = "{ $.level = \"ERROR\" || $.level = \"CRITICAL\" }"

  metric_transformation {
    name          = "AppErrorCount"
    namespace     = local.metric_namespace
    value         = "1"
    default_value = "0"
  }
}

# Free Tier allows 10 custom metrics: these two "nice to have" counters are dropped there.
resource "aws_cloudwatch_log_metric_filter" "http_5xx" {
  count          = var.free_tier ? 0 : 1
  name           = "${local.name}-http-5xx"
  log_group_name = aws_cloudwatch_log_group.app.name
  pattern        = "{ $.status_code >= 500 }"

  metric_transformation {
    name          = "Http5xxCount"
    namespace     = local.metric_namespace
    value         = "1"
    default_value = "0"
  }
}

resource "aws_cloudwatch_log_metric_filter" "incidents_opened" {
  count          = var.free_tier ? 0 : 1
  name           = "${local.name}-incidents-opened"
  log_group_name = aws_cloudwatch_log_group.host["incidents"].name
  pattern        = "{ $.event = \"opened\" }"

  metric_transformation {
    name          = "IncidentsOpened"
    namespace     = local.metric_namespace
    value         = "1"
    default_value = "0"
  }
}

resource "aws_cloudwatch_log_metric_filter" "critical_incidents" {
  name           = "${local.name}-critical-incidents"
  log_group_name = aws_cloudwatch_log_group.host["incidents"].name
  pattern        = "{ ($.event = \"opened\" && $.severity = \"critical\") || $.event = \"escalated\" }"

  metric_transformation {
    name          = "CriticalIncidents"
    namespace     = local.metric_namespace
    value         = "1"
    default_value = "0"
  }
}

# ================================================================ alarms: instance
resource "aws_cloudwatch_metric_alarm" "cpu_high" {
  alarm_name          = "${local.name}-cpu-high"
  alarm_description   = "CPU above ${var.cpu_alarm_threshold}% - see docs/runbooks.md#high-cpu"
  namespace           = "AWS/EC2"
  metric_name         = "CPUUtilization"
  dimensions          = { InstanceId = local.instance_id }
  statistic           = "Average"
  period              = local.ec2_period
  evaluation_periods  = 5
  datapoints_to_alarm = 3
  threshold           = var.cpu_alarm_threshold
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "missing"
  alarm_actions       = local.notify
  ok_actions          = local.notify
}

resource "aws_cloudwatch_metric_alarm" "memory_high" {
  alarm_name          = "${local.name}-memory-high"
  alarm_description   = "Memory above ${var.memory_alarm_threshold}% - see docs/runbooks.md#high-memory"
  namespace           = "CWAgent"
  metric_name         = "mem_used_percent"
  dimensions          = { InstanceId = local.instance_id }
  statistic           = "Average"
  period              = 60
  evaluation_periods  = 5
  datapoints_to_alarm = 3
  threshold           = var.memory_alarm_threshold
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "missing"
  alarm_actions       = local.notify
  ok_actions          = local.notify
}

resource "aws_cloudwatch_metric_alarm" "disk_high" {
  alarm_name          = "${local.name}-disk-high"
  alarm_description   = "Root volume above ${var.disk_alarm_threshold}% - see docs/runbooks.md#disk-full"
  namespace           = "CWAgent"
  metric_name         = "disk_used_percent"
  dimensions          = { InstanceId = local.instance_id }
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 1
  threshold           = var.disk_alarm_threshold
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "missing"
  alarm_actions       = local.notify
  ok_actions          = local.notify
}

# Underlying AWS hardware/host problem -> EC2 auto-recovery moves the instance to healthy
# hardware, keeping instance ID, private IP, EIP and EBS volumes.
resource "aws_cloudwatch_metric_alarm" "system_status" {
  alarm_name          = "${local.name}-system-status-failed"
  alarm_description   = "AWS system status check failed - EC2 auto-recovery triggered. See docs/runbooks.md#status-check-failed"
  namespace           = "AWS/EC2"
  metric_name         = "StatusCheckFailed_System"
  dimensions          = { InstanceId = local.instance_id }
  statistic           = "Maximum"
  period              = 60
  evaluation_periods  = 2
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  alarm_actions       = concat(["arn:aws:automate:${local.region}:ec2:recover"], local.notify)
  ok_actions          = local.notify
}

# OS-level problem (kernel panic, exhausted memory, broken networking) -> reboot.
resource "aws_cloudwatch_metric_alarm" "instance_status" {
  alarm_name          = "${local.name}-instance-status-failed"
  alarm_description   = "Instance status check failed - automatic reboot triggered. See docs/runbooks.md#status-check-failed"
  namespace           = "AWS/EC2"
  metric_name         = "StatusCheckFailed_Instance"
  dimensions          = { InstanceId = local.instance_id }
  statistic           = "Maximum"
  period              = 60
  evaluation_periods  = 3
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  alarm_actions       = concat(["arn:aws:automate:${local.region}:ec2:reboot"], local.notify)
  ok_actions          = local.notify
}

# ================================================================ alarms: application
# Published every minute by scripts/health_check.sh. Missing data = breaching: if the
# checker itself (or the whole host) dies, we still get paged.
resource "aws_cloudwatch_metric_alarm" "app_unhealthy" {
  alarm_name          = "${local.name}-app-unhealthy"
  alarm_description   = "Application health check failing for 3 minutes - see docs/runbooks.md#app-down"
  namespace           = local.metric_namespace
  metric_name         = "AppHealthy"
  dimensions          = { InstanceId = local.instance_id }
  statistic           = "Minimum"
  period              = 60
  evaluation_periods  = 3
  datapoints_to_alarm = 3
  threshold           = 1
  comparison_operator = "LessThanThreshold"
  treat_missing_data  = "breaching"
  alarm_actions       = local.notify
  ok_actions          = local.notify
}

resource "aws_cloudwatch_metric_alarm" "app_latency" {
  alarm_name          = "${local.name}-app-latency-high"
  alarm_description   = "Health endpoint slower than ${var.latency_alarm_threshold_ms}ms - see docs/runbooks.md#high-latency"
  namespace           = local.metric_namespace
  metric_name         = "ResponseTimeMs"
  dimensions          = { InstanceId = local.instance_id }
  statistic           = "Average"
  period              = 60
  evaluation_periods  = 5
  datapoints_to_alarm = 3
  threshold           = var.latency_alarm_threshold_ms
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "missing"
  alarm_actions       = local.notify
  ok_actions          = local.notify
}

resource "aws_cloudwatch_metric_alarm" "app_errors" {
  alarm_name          = "${local.name}-app-errors"
  alarm_description   = "5+ application errors in 5 minutes - see docs/runbooks.md#error-spike"
  namespace           = local.metric_namespace
  metric_name         = aws_cloudwatch_log_metric_filter.app_errors.metric_transformation[0].name
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 5
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.notify
  ok_actions          = local.notify
}

resource "aws_cloudwatch_metric_alarm" "critical_incident" {
  alarm_name          = "${local.name}-critical-incident"
  alarm_description   = "Automation opened or escalated a critical incident (auto-remediation failed or suppressed) - see docs/runbooks.md#critical-incident"
  namespace           = local.metric_namespace
  metric_name         = aws_cloudwatch_log_metric_filter.critical_incidents.metric_transformation[0].name
  statistic           = "Sum"
  period              = 60
  evaluation_periods  = 1
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.notify
}

resource "aws_cloudwatch_metric_alarm" "backup_failed" {
  alarm_name          = "${local.name}-backup-missing"
  alarm_description   = "No successful S3 backup in the last 24h - see docs/runbooks.md#backup-failure"
  namespace           = local.metric_namespace
  metric_name         = "BackupSuccess"
  dimensions          = { InstanceId = local.instance_id }
  statistic           = "Maximum"
  period              = 86400
  evaluation_periods  = 1
  threshold           = 1
  comparison_operator = "LessThanThreshold"
  treat_missing_data  = "breaching"
  alarm_actions       = local.notify
  ok_actions          = local.notify
}

# Single "is the service up?" signal for paging: app down OR host-level failure.
# Composite alarms are billed ($0.50/month) and not in the Free Tier, so free_tier skips it
# unless enable_composite_alarm = true.
resource "aws_cloudwatch_composite_alarm" "service_down" {
  count             = local.composite_alarm ? 1 : 0
  alarm_name        = "${local.name}-SERVICE-DOWN"
  alarm_description = "Customer-facing outage: application unhealthy or instance failing status checks - see docs/runbooks.md#app-down"
  alarm_rule = join(" OR ", [
    "ALARM(\"${aws_cloudwatch_metric_alarm.app_unhealthy.alarm_name}\")",
    "ALARM(\"${aws_cloudwatch_metric_alarm.system_status.alarm_name}\")",
    "ALARM(\"${aws_cloudwatch_metric_alarm.instance_status.alarm_name}\")",
  ])
  alarm_actions = local.notify
  ok_actions    = local.notify
}

# ================================================================ native dashboard
# Grafana is the primary dashboard; this one works even when the instance (and Grafana) is down.
resource "aws_cloudwatch_dashboard" "main" {
  dashboard_name = local.name

  dashboard_body = jsonencode({
    widgets = [
      {
        type = "alarm", x = 0, y = 0, width = 24, height = 3
        properties = {
          title = "Alarm status"
          alarms = concat(aws_cloudwatch_composite_alarm.service_down[*].arn, [
            aws_cloudwatch_metric_alarm.app_unhealthy.arn,
            aws_cloudwatch_metric_alarm.app_latency.arn,
            aws_cloudwatch_metric_alarm.app_errors.arn,
            aws_cloudwatch_metric_alarm.cpu_high.arn,
            aws_cloudwatch_metric_alarm.memory_high.arn,
            aws_cloudwatch_metric_alarm.disk_high.arn,
            aws_cloudwatch_metric_alarm.system_status.arn,
            aws_cloudwatch_metric_alarm.instance_status.arn,
            aws_cloudwatch_metric_alarm.backup_failed.arn,
          ])
        }
      },
      {
        type = "metric", x = 0, y = 3, width = 8, height = 6
        properties = {
          title   = "Application health (1 = healthy)"
          region  = local.region
          stat    = "Minimum"
          period  = 60
          metrics = [[local.metric_namespace, "AppHealthy", "InstanceId", local.instance_id]]
          yAxis   = { left = { min = 0, max = 1 } }
        }
      },
      {
        type = "metric", x = 8, y = 3, width = 8, height = 6
        properties = {
          title   = "Health check latency (ms)"
          region  = local.region
          stat    = "Average"
          period  = 60
          metrics = [[local.metric_namespace, "ResponseTimeMs", "InstanceId", local.instance_id]]
          annotations = {
            horizontal = [{ label = "alarm", value = var.latency_alarm_threshold_ms }]
          }
        }
      },
      {
        type = "metric", x = 16, y = 3, width = 8, height = 6
        properties = {
          title  = "Auto-remediation & incidents"
          region = local.region
          stat   = "Sum"
          period = 300
          metrics = [
            [local.metric_namespace, "AutoRestarts", "InstanceId", local.instance_id],
            [local.metric_namespace, "IncidentsOpened"],
            [local.metric_namespace, "Http5xxCount"],
          ]
        }
      },
      {
        type = "metric", x = 0, y = 9, width = 12, height = 6
        properties = {
          title  = "CPU / memory / disk (%)"
          region = local.region
          period = 60
          stat   = "Average"
          metrics = [
            ["AWS/EC2", "CPUUtilization", "InstanceId", local.instance_id, { label = "CPU" }],
            ["CWAgent", "mem_used_percent", "InstanceId", local.instance_id, { label = "Memory" }],
            ["CWAgent", "disk_used_percent", "InstanceId", local.instance_id, { label = "Disk /" }],
          ]
          yAxis = { left = { min = 0, max = 100 } }
        }
      },
      {
        type = "metric", x = 12, y = 9, width = 12, height = 6
        properties = {
          title  = "Network (bytes)"
          region = local.region
          period = local.ec2_period
          stat   = "Sum"
          metrics = [
            ["AWS/EC2", "NetworkIn", "InstanceId", local.instance_id],
            ["AWS/EC2", "NetworkOut", "InstanceId", local.instance_id],
          ]
        }
      },
      {
        type = "log", x = 0, y = 15, width = 24, height = 7
        properties = {
          title  = "Incident events"
          region = local.region
          view   = "table"
          query  = "SOURCE '${aws_cloudwatch_log_group.host["incidents"].name}' | fields @timestamp, incident_id, event, severity, category, title, text, resolution | sort @timestamp desc | limit 50"
        }
      },
    ]
  })
}
