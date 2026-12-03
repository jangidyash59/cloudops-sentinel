# Post-Incident Review: <INC-ID> <short title>

> Blameless. The goal is to improve systems and processes, not to assign fault.

| Field | Value |
|---|---|
| Incident ID | INC-YYYYMMDD-HHMMSS-xxxx |
| Severity | low / medium / high / critical |
| Status | resolved |
| Detected at (UTC) | |
| Resolved at (UTC) | |
| Time to detect | |
| Time to resolve (MTTR) | |
| Detected by | CloudWatch alarm `<name>` / health_check.sh / user report |
| Responders | |

## Summary
Two or three sentences: what broke, who was affected, how it was fixed.

## Impact
- User-facing: (error rate, latency, downtime minutes)
- Data: (any loss or corruption? restored from which backup?)

## Timeline (UTC)
Copy the automated part from `incident.py show <id>`, then add the human steps.

| Time | Event |
|---|---|
| | Alarm fired / incident opened |
| | Auto-remediation: ... |
| | Escalated: ... |
| | Human action: ... |
| | Resolved |

## Root cause
What actually caused it. Use "5 whys" if helpful.

## What went well
-

## What went poorly
-

## Action items
| Action | Type (prevent / detect / mitigate) | Owner | Due |
|---|---|---|---|
| | | | |
