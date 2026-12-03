#!/usr/bin/env bash
#
# CloudOps Sentinel - ship a new release from your machine (no SSH needed).
#   1. zip app/, monitoring/, scripts/, docker-compose.yml
#   2. upload to s3://<bucket>/releases/latest.zip (+ a timestamped copy for rollback)
#   3. run install.sh on the instance via SSM Run Command and print its output
#
# Usage: scripts/deploy.sh            (reads bucket/instance/region from terraform outputs)
#        S3_BUCKET=... INSTANCE_ID=... AWS_REGION=... scripts/deploy.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
tf_out() { terraform -chdir=terraform output -raw "$1"; }
S3_BUCKET="${S3_BUCKET:-$(tf_out s3_bucket)}"
INSTANCE_ID="${INSTANCE_ID:-$(tf_out instance_id)}"
AWS_REGION="${AWS_REGION:-$(tf_out aws_region)}"
VERSION="${VERSION:-$(git rev-parse --short HEAD 2>/dev/null || date -u +%Y%m%d%H%M%S)}"
TS="$(date -u +%Y%m%dT%H%M%SZ)"

mkdir -p dist
echo "$VERSION" > VERSION
python3 - <<'PY'
import pathlib, zipfile
root = pathlib.Path(".")
skip = {"__pycache__", ".pytest_cache", "tests", "data"}
with zipfile.ZipFile("dist/release.zip", "w", zipfile.ZIP_DEFLATED) as z:
    for top in ["app", "monitoring", "scripts", "docker-compose.yml", "VERSION"]:
        for p in [root / top] if (root / top).is_file() else sorted((root / top).rglob("*")):
            if p.is_file() and not skip.intersection(p.parts):
                z.write(p)
print("built dist/release.zip")
PY
rm -f VERSION

aws s3 cp dist/release.zip "s3://$S3_BUCKET/releases/release-$TS-$VERSION.zip" --region "$AWS_REGION" --only-show-errors
aws s3 cp dist/release.zip "s3://$S3_BUCKET/releases/latest.zip" --region "$AWS_REGION" --only-show-errors
echo "uploaded release $VERSION"

CMD_ID=$(aws ssm send-command --region "$AWS_REGION" \
  --instance-ids "$INSTANCE_ID" \
  --document-name AWS-RunShellScript \
  --comment "cloudops-sentinel deploy $VERSION" \
  --parameters "commands=[
    \"set -e\",
    \"aws s3 cp s3://$S3_BUCKET/releases/latest.zip /tmp/release.zip --only-show-errors\",
    \"unzip -oq /tmp/release.zip -d /opt/cloudops-sentinel\",
    \"bash /opt/cloudops-sentinel/scripts/install.sh\"
  ]" \
  --query Command.CommandId --output text)
echo "SSM command $CMD_ID sent; waiting..."

aws ssm wait command-executed --region "$AWS_REGION" --command-id "$CMD_ID" --instance-id "$INSTANCE_ID" || true
aws ssm get-command-invocation --region "$AWS_REGION" --command-id "$CMD_ID" --instance-id "$INSTANCE_ID" \
  --query '{Status:Status,Output:StandardOutputContent,Errors:StandardErrorContent}' --output text
