data "aws_ami" "ubuntu" {
  most_recent = true
  owners      = ["099720109477"] # Canonical

  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-*"]
  }

  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }
}

resource "aws_instance" "app" {
  ami                    = data.aws_ami.ubuntu.id
  instance_type          = var.instance_type
  subnet_id              = aws_subnet.public.id
  vpc_security_group_ids = [aws_security_group.app.id]
  iam_instance_profile   = aws_iam_instance_profile.instance.name
  key_name               = var.key_name
  monitoring             = var.detailed_monitoring

  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required" # IMDSv2 only
    # 2 hops so containers (Grafana's CloudWatch data source, awslogs) can reach IMDS.
    http_put_response_hop_limit = 2
  }

  root_block_device {
    volume_type           = "gp3"
    volume_size           = var.root_volume_size
    encrypted             = true
    delete_on_termination = true
  }

  user_data = templatefile("${path.module}/templates/user_data.sh.tftpl", {
    aws_region       = local.region
    project_name     = var.project_name
    environment      = var.environment
    s3_bucket        = aws_s3_bucket.ops.id
    release_key      = aws_s3_object.release.key
    log_group_prefix = local.log_group_prefix
    metric_namespace = local.metric_namespace
    grafana_param    = aws_ssm_parameter.grafana_admin_password.name
    enable_chaos     = var.enable_chaos
    free_tier        = var.free_tier
  })

  tags = { Name = "${local.name}-app" }

  lifecycle {
    # A newer Ubuntu AMI should not silently replace the running instance.
    ignore_changes = [ami]
  }

  # Log groups must exist before the agent and awslogs driver start shipping to them.
  depends_on = [
    aws_s3_object.release,
    aws_cloudwatch_log_group.app,
    aws_cloudwatch_log_group.host,
  ]
}

resource "aws_eip" "app" {
  domain   = "vpc"
  instance = aws_instance.app.id
  tags     = { Name = "${local.name}-eip" }

  depends_on = [aws_internet_gateway.main]
}
