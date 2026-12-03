# Architecture and design decisions

## Request and telemetry flow

1. **Users** reach the FastAPI app on the instance's Elastic IP, port 80. Docker maps it to container port 8000.
2. **Container logs** (JSON, one object per line) go to CloudWatch Logs through Docker's `awslogs` driver. Metric filters turn `level=ERROR` and `status_code>=500` into metrics.
3. **The CloudWatch agent** publishes metrics EC2 cannot see from outside the guest (memory, disk, swap, CPU steal and iowait). It also ships host logs: health check, incidents, backup, syslog, bootstrap.
4. **`health_check.sh`** runs every minute. It probes `/health`, checks disk and memory, fixes problems, records incidents and publishes `AppHealthy`, `ResponseTimeMs` and `AutoRestarts`.
5. **CloudWatch alarms** evaluate all of these signals and notify SNS. The status-check alarms also act on the instance (`recover` or `reboot`).
6. **Grafana** runs next to the app and reads CloudWatch through the instance role, so it needs no access keys.
7. **S3** holds release bundles (pulled at boot and on deploy), daily backups and daily incident reports.

## Key decisions

| Decision | Why | Trade-off |
|---|---|---|
| **Liveness vs readiness split** (`/health/live` vs `/health`) | Docker's HEALTHCHECK uses liveness, so a dependency problem doesn't kill a working process. The host checker uses the deep readiness check to decide whether a restart is needed. | Two endpoints to maintain |
| **Restart decision on the host, not in Docker** | Docker (without Swarm) never restarts a container just because it is *unhealthy*. A host-side checker can restart it, keep a restart budget, record incidents and publish metrics. | One more moving part. Its own failure is covered by the `AppHealthy` missing-data-as-breaching alarm. |
| **Restart budget (3 per 30 min)** | Restarting forever hides real faults and can make outages worse (thundering herd, corrupted state). After the budget is used up, a human gets paged. | Some failures that a 4th restart would fix need a human |
| **Missing heartbeat = breaching** | If the checker, cron, the instance or the network dies, metrics stop. Silence must alert. | False alarm if metric publishing breaks while the app is fine (still worth looking into) |
| **EC2 auto-recovery + reboot alarms** | Covers AWS host failures without an ASG. Recovery keeps the instance ID, IP and EBS volumes. | Single instance; an ASG is the production answer |
| **Append-only JSONL incident log** | Concurrency-safe with `flock`, readable by people, shipped to CloudWatch without changes, and an audit trail of every automated action. | Not a database; reports fold the events each time (fine at this scale) |
| **Grafana on the same instance** | No extra cost; shows how to use an IAM role from a container (IMDSv2 hop limit 2). | Grafana is down when the instance is down, which is why a native CloudWatch dashboard is also provisioned |
| **Release bundle via S3 + SSM Run Command** | No SSH, no inbound ports, no CI server needed; every deploy is audited in SSM. | Builds the image on the instance; ECR + CI is the production path |
| **Single public subnet, no NAT** | Saves the ~$32/month NAT Gateway; the security group allows only 80 (public) and 3000 (admin IP). | The instance has a public IP; production moves it behind an ALB in private subnets |
| **SQLite + S3 backups** | Gives the project real state to back up, verify and restore. | Production would use RDS with automated backups and PITR |

## Metrics reference

| Namespace | Metric | Source | Dimensions |
|---|---|---|---|
| AWS/EC2 | CPUUtilization, NetworkIn/Out, StatusCheckFailed_* | EC2 | InstanceId |
| CWAgent | mem_used_percent, disk_used_percent, swap_used_percent, cpu_usage_steal/iowait | CloudWatch agent | InstanceId (aggregated) |
| CloudOpsSentinel | AppHealthy, ResponseTimeMs, AutoRestarts, RemediationSuppressed | health_check.sh | InstanceId |
| CloudOpsSentinel | BackupSuccess, BackupSizeBytes | backup.sh | InstanceId |
| CloudOpsSentinel | AppErrorCount, Http5xxCount | log metric filter (app logs) | none |
| CloudOpsSentinel | IncidentsOpened, CriticalIncidents | log metric filter (incident log) | none |

## Log groups

All log groups are under `/<project>/<environment>/`:

| Group | Content | Retention |
|---|---|---|
| `app` | Application JSON logs (awslogs driver) | 14 d |
| `health-check` | health_check.sh decisions | 14 d |
| `incidents` | Incident events (JSONL) | 90 d |
| `backup` | Backup and report runs | 14 d |
| `system` | /var/log/syslog | 14 d |
| `bootstrap` | user_data / install output | 14 d |
| `vpc-flow-logs` | Rejected traffic | 7 d |
