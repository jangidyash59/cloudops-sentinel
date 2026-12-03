# Runbooks

Every CloudWatch alarm description links here. Run commands on the instance through an SSM session (`aws ssm start-session --target <instance-id>`, then `sudo -i`) unless noted otherwise.

Paths you will use often:

```bash
cd /opt/cloudops-sentinel
tail -50 /var/log/cloudops-sentinel/health-check.log
python3 scripts/incident.py list --status open
docker compose ps
docker compose logs --tail 100 app        # (also in CloudWatch Logs: /<project>/<env>/app)
```

---

## app-down

**Alarm:** `*-app-unhealthy` / `*-SERVICE-DOWN`. `AppHealthy < 1` for 3 minutes, or no data.

1. **Is the health checker reporting at all?** If `AppHealthy` has *no data* (rather than 0), check the checker before the app:
   ```bash
   systemctl status cron; tail -5 /var/log/cloudops-sentinel/health-check.log
   ```
   If the instance is unreachable, go to [status-check-failed](#status-check-failed).
2. **What does the app say?**
   ```bash
   curl -s localhost/health | jq .        # which check fails: database / disk / memory / application
   docker compose ps; docker inspect sentinel-app --format '{{.State.Status}} restarts={{.RestartCount}} oom={{.State.OOMKilled}}'
   ```
3. **Was auto-remediation suppressed?** Look for `ESCALATED` in `incident.py show <id>`. If so, the restart budget is used up and restarting again will not help. Find the root cause in `docker compose logs app`.
4. **Common causes:**
   - `OOMKilled=true`: see [high-memory](#high-memory).
   - `database` check failing: check that the data dir is writable (`ls -ln data/`, owner must be 10001) and the disk is not full.
   - Bad release: roll back (see README, "Ship a new version").
5. After fixing, run `docker compose up -d app`, confirm `curl localhost/health` returns 200, then resolve the incident:
   `python3 scripts/incident.py resolve --id INC-... --resolution "<what fixed it>"`

## high-latency

**Alarm:** `*-app-latency-high`. Average health-check latency is above the threshold.

1. Check CPU, steal and iowait in Grafana. High **steal** on a t3 instance usually means CPU credits ran out: check `CPUCreditBalance` in CloudWatch.
2. `curl -s localhost/metrics | jq .chaos`: make sure no latency injection is active (`simulate_failure.sh reset`).
3. `top`, `iostat -x 1 5`: look for a runaway process or slow disk.
4. If credits ran out regularly, move to `t3.medium`, or turn on unlimited mode with `credit_specification` in Terraform.

## error-spike

**Alarm:** `*-app-errors`. Five or more ERROR log lines in 5 minutes.

1. CloudWatch Logs Insights on `/<project>/<env>/app`:
   ```
   fields @timestamp, path, status_code, message, exception
   | filter level = "ERROR" | sort @timestamp desc | limit 50
   ```
2. Group by `path` to find the failing endpoint. Check whether it lines up with a deploy (`ls -lt /opt/cloudops-sentinel`, SSM command history).
3. Roll back if a release caused it. Open an incident if users are affected.

## high-cpu

**Alarm:** `*-cpu-high`. CPU above 80% in 3 of the last 5 minutes.

1. `top -o %CPU` or `docker stats --no-stream`: is it the app, Grafana, or a host process?
2. Chaos test still running? `curl -s localhost/metrics | jq .chaos.cpu_burners`, then `simulate_failure.sh reset`.
3. Short spike that cleared: annotate it and move on. Lasting load: scale up (instance type) or out (ASG; see the production notes).

## high-memory

**Alarm:** `*-memory-high`. Memory above 85%.

1. `free -m`, `docker stats --no-stream`, `ps aux --sort=-%mem | head`.
2. The app container is capped at 768 MB. If it is the one growing, `health_check.sh` restarts it after 5 high checks (look for a `memory_pressure` incident).
3. If it keeps happening, treat it as a leak: get heap and RSS trends from `/metrics` before restarting, and file a bug.
4. user_data creates a 1 GB swapfile (`swapon --show`). If memory is still tight, move to a larger instance type.

## disk-full

**Alarm:** `*-disk-high`. Root volume above 80%. `health_check.sh` starts cleanup on its own at 85%.

1. `df -h /`, `du -xh / --max-depth=2 2>/dev/null | sort -rh | head -20`.
2. Usual causes: Docker images or build cache (`docker system df`), journal (`journalctl --disk-usage`), app data growth.
3. Safe cleanup: `docker image prune -af`, `docker builder prune -af`, `journalctl --vacuum-size=200M`.
4. Expand the volume with no downtime: raise `root_volume_size` in Terraform and apply. Then on the instance: `growpart /dev/nvme0n1 1 && resize2fs /dev/nvme0n1p1`.

## status-check-failed

**Alarm:** `*-system-status-failed` (auto-recover) or `*-instance-status-failed` (auto-reboot).

1. **System check (AWS side):** EC2 moves the instance to healthy hardware on its own. The ID, private IP, EIP and EBS volumes stay the same. Watch the instance in the console. The app comes back through Docker restart policies.
2. **Instance check (OS side):** the alarm reboots the instance. If it keeps failing:
   - EC2 console → *Monitor and troubleshoot* → **Get system log** / **Get instance screenshot** (kernel panic, full disk, fstab errors).
   - Common causes: memory exhausted (even with the 1 GB swapfile), full root disk, a broken network config after an update.
3. If the instance cannot be saved: `terraform apply -replace=aws_instance.app`, then `restore.sh --from-host <old-hostname> latest` on the new instance.

## backup-failure

**Alarm:** `*-backup-missing`. No `BackupSuccess=1` in 24 hours.

1. `tail -50 /var/log/cloudops-sentinel/backup.log`
2. Run it by hand: `scripts/backup.sh`. Common errors:
   - `AccessDenied`: instance role or bucket policy changed. Check `aws sts get-caller-identity` and the IAM policy.
   - `No space left`: see [disk-full](#disk-full).
3. Confirm the upload: `aws s3 ls s3://<bucket>/backups/$(hostname)/ | tail -3`.

## restore

Use this when data is lost or corrupted, or when moving to a replacement instance.

```bash
scripts/restore.sh --list
scripts/restore.sh latest                         # or a specific file from --list
scripts/restore.sh --from-host ip-10-20-1-23 latest   # backups from a previous instance
```

The script verifies the checksum, keeps the current data at `data.pre-restore-<ts>`, restores, checks health, and records it all as a `recovery` incident.
