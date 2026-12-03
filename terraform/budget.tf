# Billing safety net: email when actual or forecast monthly spend passes monthly_budget_usd.
# The first two AWS Budgets are free. Skipped when there is no alert_email or the budget is 0
# (some training sandboxes deny the Budgets API).
resource "aws_budgets_budget" "monthly" {
  count        = var.alert_email != "" && var.monthly_budget_usd > 0 ? 1 : 0
  name         = "${local.name}-monthly-cost"
  budget_type  = "COST"
  limit_amount = format("%.2f", var.monthly_budget_usd)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    notification_type          = "ACTUAL"
    subscriber_email_addresses = [var.alert_email]
  }

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    notification_type          = "FORECASTED"
    subscriber_email_addresses = [var.alert_email]
  }
}
