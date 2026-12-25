#!/usr/bin/env bash
# Popeye scanner: trigger manual scan + show latest results.
#
# Flags:
#   --run     trigger new scan job
#   (default) show latest results only

set -euo pipefail

if [ "${1:-}" = "--run" ]; then
  JOB="popeye-manual-$(date +%s)"
  kubectl create job --from=cronjob/popeye "$JOB" -n popeye
  echo "started job: $JOB"
  echo "wait then re-run without --run for results"
  exit 0
fi

# CronJob runs weekly. The cluster's limit on finished pods (--terminated-pod-gc-threshold) can
# delete the pod days before the Job's TTL does. Find last by creation timestamp.
echo "=== latest scores + warnings ==="
LAST="$(kubectl get pods -n popeye --sort-by=.metadata.creationTimestamp \
  -o jsonpath='{.items[-1:].metadata.name}' 2>/dev/null || true)"
if [ -z "$LAST" ]; then
  LAST_RUN="$(kubectl get cronjob -n popeye popeye -o jsonpath='{.status.lastScheduleTime}' 2>/dev/null || echo unknown)"
  echo "(no pods present; last cron schedule: $LAST_RUN — the finished-pod limit or the Job TTL removed them)"
  cat <<'EOF'
Loki keeps the output. In one shell:
  kubectl port-forward -n loki svc/loki 3100:3100
In another, for the last 7 days (drop `|= "Score"` for the whole report):
  curl -sG http://127.0.0.1:3100/loki/api/v1/query_range --data-urlencode since=7d \
    --data-urlencode 'query={namespace="popeye"} |= "Score"' | jq -r '.data.result[] | .stream.pod, .values[][1]'
EOF
  echo "or trigger fresh scan: bash $0 --run"
else
  kubectl logs -n popeye "$LAST" --tail=200 2>/dev/null |
    grep -E "(Score|WARN|ERR)" || echo "(no Score/WARN/ERR lines in $LAST)"
fi
