# CloudOps Sentinel

**AWS infrastructure monitoring and incident management platform.** It runs a small production-style workload on AWS. It watches the workload's health, sends alerts, fixes common failures on its own, and keeps a record of every incident.

The application is kept simple on purpose. The point of the project is running AWS infrastructure: provisioning, monitoring, troubleshooting, automation and reliability.

| Category | Technology | Used for |
|---|---|---|
| Cloud | AWS | Everything below |
| Compute | EC2 (Ubuntu 24.04, t3.micro on the Free Tier, t3.small for the full set) | Hosts the app, Grafana and the CloudWatch agent |
| Storage | S3 | Release bundles, daily backups, incident reports |
| Networking | VPC, subnet, IGW, Security Groups, VPC Flow Logs | Network isolation, least-privilege ingress |
| Backend | Python, FastAPI | Demo app with deep health checks and failure injection |
| Containers | Docker, Docker Compose | Runs the app and Grafana |
| Monitoring | CloudWatch (metrics, agent, logs, alarms, dashboard), SNS | Metrics, logs, alerting, EC2 auto-recovery |
| Dashboard | Grafana 11 (19 panels) | Visual system overview, backed by CloudWatch |
| Automation | Bash, Python | Health checks, self-healing, incident logging, backup and restore |
| IaC | Terraform | Provisions all of the above |

---

## Architecture

```mermaid
flowchart LR
    U[Users] -->|HTTP :80| SG

    subgraph VPC["VPC 10.20.0.0/16"]
      subgraph PUB["Public subnet"]
        SG[Security group<br/>80: world, 3000: admin IP only] --> EC2
        subgraph EC2["EC2 - Ubuntu + Docker"]
          APP[FastAPI app<br/>container]
          GRAF[Grafana<br/>container]
          CWA[CloudWatch agent]
          HC[health_check.sh<br/>cron, every minute]
          BK[backup.sh<br/>cron, daily]
        end
      end
    end

    HC -->|probe /health| APP
    HC -->|restart / cleanup| APP
    HC -->|incident events| INC[(incidents.jsonl)]
    HC -->|AppHealthy, ResponseTimeMs,<br/>AutoRestarts| CW
    APP -->|awslogs driver| CWL
    CWA -->|mem, disk, swap metrics| CW
    CWA -->|health, incident, backup,<br/>system logs| CWL
    INC --> CWA

    CW[CloudWatch Metrics] --> AL[CloudWatch Alarms<br/>+ composite SERVICE-DOWN]
    CWL[CloudWatch Logs] -->|metric filters| CW
    AL -->|notify| SNS[SNS topic] --> MAIL[Email]
    AL -->|ec2:recover / ec2:reboot| EC2
    GRAF -->|instance role| CW
    GRAF -->|Logs Insights| CWL
    BK -->|SQLite snapshot, incidents, config| S3[(S3: versioned,<br/>encrypted, lifecycle)]
    S3 -->|releases/latest.zip| EC2
```

**How detection and recovery are layered.** Each layer handles a different kind of failure:

| Layer | Detects | Automatic response | Time to recover |
|---|---|---|---|
| Docker restart policy | Process crash or exit | Restart the container | Seconds |
| `health_check.sh` (cron) | App running but not working (failed `/health`, timeout, stopped container), disk pressure, memory pressure | Restart or start the container, clean up disk, open, act on and resolve incidents | About 1–2 min |
| Restart budget | Restart loop (3 restarts in 30 min) | Stop restarting, escalate the incident to **critical**, page a human | Needs a human |
| CloudWatch alarms | Thresholds on CPU, memory, disk, latency, errors, missing heartbeat, missing backup | SNS email | Alert only |
| EC2 status-check alarms | AWS hardware or host failure, OS failure | `ec2:recover` (moves to healthy hardware, keeps IP and EBS), or `ec2:reboot` | About 5 min |

More detail is in [docs/architecture.md](docs/architecture.md).

---

## Repository layout

```
cloudops-sentinel/
├── app/                        FastAPI app, Dockerfile, tests
├── terraform/                  VPC, EC2, IAM, S3, SSM, CloudWatch, SNS
│   └── templates/user_data.sh.tftpl
├── monitoring/
│   ├── cloudwatch-agent.json   memory, disk, swap metrics + log shipping
│   └── grafana/                data source + 19-panel dashboard (provisioned as code)
├── scripts/
│   ├── health_check.sh         health check + auto-remediation (cron, every minute)
│   ├── incident.py             incident lifecycle CLI + reports
│   ├── backup.sh / restore.sh  S3 backup and verified restore
│   ├── simulate_failure.sh     failure injection for demos
│   ├── demo_docker.sh          failure-injection demo on Docker (CI-checked)
│   ├── demo_backup.sh          backup -> tamper check -> restore demo on Docker (CI-checked)
│   ├── demo_local.sh           same self-healing loop without Docker
│   ├── install.sh              on-instance install / redeploy (idempotent)
│   └── deploy.sh               ship a release from your laptop over SSM
├── docs/                       architecture, runbooks, post-incident template
├── docker-compose.yml          production stack (app + Grafana)
└── docker-compose.local.yml    local development and the Docker demos (+ optional Grafana)
```

---

## Deploy to AWS

**Prerequisites:** an AWS account, Terraform 1.5 or newer, AWS CLI v2 with credentials (`aws sts get-caller-identity` works), and the [Session Manager plugin](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html) for shell access.

```bash
cd terraform
cp terraform.tfvars.example terraform.tfvars
# edit: admin_cidrs = ["<your-ip>/32"], alert_email = "<you>"
terraform init
terraform plan -out tfplan
terraform apply tfplan
```

Apply takes about 2 minutes. Bootstrap on the instance takes another 3–5 minutes: packages, Docker build, CloudWatch agent. Next:

1. **Confirm the SNS subscription** in the email AWS sends you. Until you do, no alerts arrive.
2. Open the outputs:
   ```bash
   terraform output
   curl "$(terraform output -raw app_url)/health"
   ```
3. Open Grafana at `terraform output -raw grafana_url`. The user is `admin`. Get the password with:
   ```bash
   eval "$(terraform output -raw grafana_password_command)"
   ```
4. Get a shell on the instance (no SSH key or port 22 needed):
   ```bash
   eval "$(terraform output -raw ssm_session_command)"
   ```

### Ship a new version

```bash
make deploy        # zip -> s3://.../releases/ -> SSM Run Command -> install.sh
```

Each release is also stored under a timestamped key. To roll back, copy an older `releases/release-*.zip` over `releases/latest.zip` and run the SSM step again.

### Tear down

```bash
cd terraform && terraform destroy
```

---

## Failure scenarios (demo script)

Run these on the instance through an SSM session (`sudo -i` first). Watch progress with:

```bash
tail -f /var/log/cloudops-sentinel/health-check.log
python3 /opt/cloudops-sentinel/scripts/incident.py list
```

| # | Command | What happens | What detects and fixes it |
|---|---|---|---|
| 1 | `simulate_failure.sh crash` | The process exits | Docker `restart: unless-stopped` brings it back in seconds |
| 2 | `simulate_failure.sh hang` | Liveness passes, `/health` returns 503 | `health_check.sh` fails twice, opens a **high** incident, restarts the container and resolves the incident with its MTTR. `AutoRestarts` metric goes to 1 |
| 3 | `simulate_failure.sh stop` | Container stopped (no restart policy applies) | `health_check.sh` sees the container is not running and runs `docker compose up -d app` |
| 4 | `simulate_failure.sh restart-loop` | The app breaks again after every restart | After 3 restarts in 30 min, the budget is used up. The incident is **escalated to critical** and the `critical-incident` alarm sends email. No more restarts |
| 5 | `simulate_failure.sh latency 3000` | Slow responses | A latency incident opens. The `app-latency-high` alarm fires |
| 6 | `simulate_failure.sh errors 20` | A burst of HTTP 500s | The log metric filter `AppErrorCount` fires the `app-errors` alarm |
| 7 | `simulate_failure.sh cpu 600` | All vCPUs at 100% | The `cpu-high` alarm sends email. The Grafana gauge turns red |
| 8 | `simulate_failure.sh memory 600` | A simulated memory leak | `memory-high` alarm. After 5 high checks, `health_check.sh` restarts the app to free memory |
| 9 | `simulate_failure.sh disk 90` | Root volume fills up | A disk incident opens. Cleanup runs. The incident resolves on its own, or escalates if cleanup is not enough |
| 10 | `systemctl stop cron` | The monitoring itself stops | `AppHealthy` treats missing data as breaching, so the `app-unhealthy` alarm still fires. A dead watchdog still pages someone |
| 11 | `restore.sh latest` | Restore from S3 | Download, verify SHA-256, keep a copy of current data, restore, health check. Recorded as a recovery incident |

Use `simulate_failure.sh reset` to undo everything.

---

## Alarms

| Alarm | Signal | Condition | Action |
|---|---|---|---|
| `*-SERVICE-DOWN` (composite) | app-unhealthy OR system-status OR instance-status | any | SNS |
| `*-app-unhealthy` | `CloudOpsSentinel/AppHealthy` | < 1 for 3 min; **missing data = breaching** | SNS |
| `*-app-latency-high` | `ResponseTimeMs` | > 1000 ms, 3 of 5 min | SNS |
| `*-app-errors` | `AppErrorCount` (log metric filter) | ≥ 5 in 5 min | SNS |
| `*-critical-incident` | `CriticalIncidents` (log metric filter) | ≥ 1 | SNS |
| `*-cpu-high` | `AWS/EC2 CPUUtilization` | > 80%, 3 of 5 min | SNS |
| `*-memory-high` | `CWAgent mem_used_percent` | > 85%, 3 of 5 min | SNS |
| `*-disk-high` | `CWAgent disk_used_percent` | > 80% | SNS |
| `*-system-status-failed` | `StatusCheckFailed_System` | 2 min | **EC2 auto-recover** + SNS |
| `*-instance-status-failed` | `StatusCheckFailed_Instance` | 3 min | **EC2 reboot** + SNS |
| `*-backup-missing` | `BackupSuccess` | no success in 24 h | SNS |

Every alarm description links to its runbook in [docs/runbooks.md](docs/runbooks.md).

---

## Incident management

`scripts/incident.py` stores incidents as an **append-only JSON-lines event log** (`opened → action* → escalated* → resolved`):

- **Automation writes to it.** The health checker, backup script and restore script all log their incidents, so each automated fix has a timeline.
- **Shipped to CloudWatch Logs** by the agent. Metric filters count opened and critical incidents for alarms and dashboards.
- **Queryable** from the CLI (`list`, `show`), the app API (`GET /api/incidents`, `/api/incidents/summary`) and Grafana (Logs Insights table).
- **Reported daily.** A cron job writes a Markdown report (counts, MTTR, auto-remediated share, timelines) to `s3://<bucket>/incident-reports/YYYY/MM/DD/`.
- **Post-incident reviews** for human-handled incidents use [docs/incident-template.md](docs/incident-template.md).

```bash
incident.py open --severity high --category infrastructure --title "Elevated 5xx after deploy"
incident.py action --id INC-... --text "Rolled back to release-20261203"
incident.py resolve --id INC-... --resolution "Error rate normal after rollback"
incident.py report --days 7
```

---

## Backup and recovery

- **What:** a consistent SQLite snapshot (online backup API, safe while the app writes), the incident log, and the runtime config. No secrets: the Grafana password lives in SSM Parameter Store.
- **Where:** `s3://<bucket>/backups/<host>/`, as a tarball plus `.sha256` plus a manifest. The bucket uses SSE-S3 encryption, versioning, blocked public access and TLS-only access. Backups move to Standard-IA at 30 days and expire at 90.
- **When:** daily at 02:00 UTC, plus once at install. Each run publishes `BackupSuccess`. If 24 hours pass with no success, an alarm fires.
- **Least privilege:** the instance role can *put* backups but cannot *delete* them. A compromised host cannot wipe backup history.
- **Restore:** `restore.sh --list`, then `restore.sh latest`. To restore onto a replacement instance, use `restore.sh --from-host <old-hostname> latest`.

---

## Local development

```bash
make test          # unit tests (venv in .venv)
make lint          # shell syntax, shellcheck, JSON validation
make tf-test       # terraform test with a mocked AWS provider: free vs full mode, runbook links
make run-local     # uvicorn on :8000 with chaos enabled
make demo-docker   # failure injection + self-healing on Docker (~30 s)
make demo-backup   # SHA-256-verified backup, tamper check, restore on Docker (~10 s)
make grafana-local # Grafana on :3000 with the 19-panel dashboard (panels show "No data" without AWS)
make demo-local    # self-healing demo without Docker (uvicorn process)
```

**`make demo-docker`** builds the app image, runs it with Docker Compose, and drives the real `health_check.sh` in
its production mode (`docker compose restart` / `up -d`), with only the CloudWatch push turned off:

| Scenario | Injected with | Outcome checked |
|---|---|---|
| crash | `POST /chaos/crash` (`os._exit`) | Docker restart policy brings it back, no incident needed |
| hang | `POST /chaos/unhealthy` | 2 failed checks -> **high** incident -> container restarted -> resolved with MTTR |
| stop | `docker compose stop app` | "container not running" -> `docker compose up -d app` -> resolved |
| latency | `POST /chaos/latency?ms=2500` | **medium** latency incident, resolved after reset |
| restart loop | hang again after every restart | 3 restarts in 30 min use up the budget -> incident **escalated to critical**, no 4th restart |
| operator fix | `POST /chaos/reset` | checker resolves the incident; `incident.py report` prints MTTR |

**`make demo-backup`** runs the real `backup.sh` and `restore.sh` against the container: it writes data, backs it
up (SQLite online snapshot + incident log + config -> `tar.gz` + `.sha256`), deletes the data, shows that a corrupted
archive is **refused** (checksum mismatch), then restores the latest backup and checks that every row is back. The
`aws` CLI is the one stand-in: a shim maps `aws s3 cp/ls` to a local folder, so no AWS account is needed. On EC2 the
same scripts write to the encrypted S3 bucket.

Both demos exit non-zero if any expected outcome is missing, and CI runs them on every push.

## Verify it yourself (5 minutes, no AWS account)

```bash
make tf-init && make tf-test   # 2 runs pass: Free Tier mode (47 resources) and full mode (53 resources)
make test lint                 # 12 app tests, shell + JSON checks
make demo-docker               # ends with 7 PASS lines
make demo-backup               # ends with 5 PASS lines
make grafana-local             # open http://localhost:3000/d/cloudops-sentinel
```

| Area | Where to look |
|---|---|
| ~50 AWS resources: VPC, subnet, IGW, routes, security group + per-port rules, least-privilege IAM role (scoped inline policy + instance profile), encrypted S3, EC2, SSM, SNS, alarms | `terraform/*.tf` |
| Free Tier mode checked by `terraform test` | `terraform/tests/free_tier.tftest.hcl` |
| CloudWatch agent, log metric filters | `monitoring/cloudwatch-agent*.json`, `terraform/cloudwatch.tf` |
| 10 metric alarms + composite `SERVICE-DOWN`, SNS, EC2 auto-recover / reboot | `terraform/cloudwatch.tf` |
| 19-panel Grafana dashboard | `monitoring/grafana/dashboards/cloudops-sentinel.json` |
| Per-minute health checks, restart budget, escalation | `scripts/health_check.sh`, cron written by `scripts/install.sh` |
| Incident log + MTTR reports | `scripts/incident.py` |
| Backup / restore with SHA-256 | `scripts/backup.sh`, `scripts/restore.sh` |
| A runbook for every alarm, RCA template | `docs/runbooks.md`, `docs/incident-template.md` |

---

## Security

- No SSH by default. Shell access goes through **SSM Session Manager**, which is IAM-authenticated and audited.
- **IMDSv2 only.** The hop limit is set to 2 so containers can use the instance role.
- Grafana is reachable only from `admin_cidrs`. Its password is generated by Terraform and stored as an SSM SecureString.
- Encrypted gp3 root volume. The S3 bucket is encrypted, versioned, private and TLS-only.
- The app container runs as a non-root user (UID 10001) with a memory limit.
- The instance role is scoped to this bucket's prefixes and one SSM parameter. CloudWatch read access is for Grafana only.
- VPC Flow Logs (rejected traffic) help troubleshoot security groups and NACLs.
- Set `enable_chaos = false` for anything that is not a demo.

## Cost: run it for $0

`free_tier = true` (the default) keeps every resource inside the AWS Free Tier / Always Free limits:

| Resource | Free setting | Free allowance it fits in |
|---|---|---|
| EC2 | `t3.micro`, basic 5-minute monitoring, 1 GiB swap | Free Tier eligible instance type |
| EBS | 20 GB gp3 | 30 GB |
| CloudWatch alarms | 10 metric alarms; composite alarm only with `enable_composite_alarm = true` (~$0.50/month) | 10 alarms |
| Custom metrics | exactly 10 (slim agent config, 2 log filters dropped, no `BackupSizeBytes`) | 10 metrics |
| CloudWatch Logs | 14-day retention, no VPC flow logs | 5 GB ingestion |
| Dashboards | 1 CloudWatch dashboard; Grafana auto-refresh off | 3 dashboards |
| S3, SNS email, SSM Parameter Store (standard) | small backups, a few emails | 5 GB / 1,000 emails / free |
| AWS Budgets | $1 alert to `alert_email` (set `monthly_budget_usd = 0` to skip) | first 2 budgets free |

Two charges are covered by Free Tier credits rather than an always-free allowance: the **public IPv4 address**
and Grafana's CloudWatch queries (`GetMetricData` is never free, so open the Grafana dashboard only while demoing).

To be sure you pay nothing, run it in one of these and destroy it when you are done:

1. **AWS Builder Center / Skill Builder sandbox:** a temporary AWS account from an eligible workshop or Builder Lab.
   No credit card. It is deleted automatically after the session (8 hours for Builder Center sandboxes).
   Copy the sandbox's temporary CLI credentials into your terminal, set `aws_region` to a region the sandbox allows
   and `monthly_budget_usd = 0` (sandboxes usually block the Budgets API).
2. **A new AWS account on the Free plan:** usage is paid from the sign-up credits and the account cannot be charged
   unless you upgrade to a paid plan.

```bash
make tf-init && make tf-plan && make tf-apply   # ~5 minutes; then demo
make tf-destroy                                  # always finish with this
```

`free_tier = false` turns on the full set (composite alarm, detailed monitoring, flow logs, all metrics, t3.small):
about $1/day.

## From demo to production

This build is a single instance in one AZ, which keeps cost and complexity down. The path to production:

1. **High availability:** an Auto Scaling Group across 2+ AZs behind an ALB. ALB target health checks replace the cron restart logic, and the ASG replaces unhealthy instances.
2. **Private subnets + NAT / VPC endpoints.** Only the ALB is public.
3. **Managed state:** RDS or DynamoDB instead of SQLite on the instance, with point-in-time recovery.
4. **Remote Terraform state** (S3 with locking, see `versions.tf`) and CI/CD (`terraform plan` on pull requests; the workflow in `.github/workflows/ci.yml` already does fmt, validate, lint and tests).
5. **Images in ECR**, built in CI, instead of building on the instance.
6. **Alert routing:** SNS to PagerDuty, Opsgenie or Slack, with severity-based escalation.
7. **Deeper observability:** Container Insights, X-Ray tracing, synthetic canaries (CloudWatch Synthetics).
