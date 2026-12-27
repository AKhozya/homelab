#!/usr/bin/env bash
# Print log lines from Loki, oldest first, through a port-forward of its own.
#
# Usage: loki-logs.sh [--since <duration> | --from <time> [--to <time>]] [--limit <n>] '<LogQL query>'
#   --since   how far back, such as 30m, 6h or 2d (default 1h)
#   --from    RFC3339, such as 2026-12-26T05:00:00Z; --to defaults to now
#   --limit   1-5000 lines (default 1000; 5000 is the server's maximum)
#
#   loki-logs.sh --since 12h '{namespace="databases", pod=~"mysql-backup-.*"}'
#
# Each line: UTC time, the pod or the node and unit, a "|", the log line.
# Exit 0: it printed every matching line
#      1: the query ran and found nothing
#      2: usage
#      3: Loki gave no usable answer
#      4: it printed as many lines as the limit allows, so there may be later ones
set -euo pipefail

usage() {
  sed -n '2,16p' "$0" >&2
  exit 2
}
die() {
  echo "loki-logs: $1" >&2
  exit 3
}

since="" from="" to="" limit=1000
while [ "$#" -gt 1 ]; do
  [ -n "$2" ] || usage
  case "$1" in
  --since) since=$2 ;;
  --from) from=$2 ;;
  --to) to=$2 ;;
  --limit) limit=$2 ;;
  *) usage ;;
  esac
  shift 2
done
[[ $# -eq 1 && $1 == *"{"* ]] || usage
query=$1
[[ $limit =~ ^([1-4]?[0-9]{1,3}|5000)$ && ! $limit =~ ^0 ]] || usage
[ -z "$since" ] || [[ $since =~ ^[0-9]+[smhdw]$ && -z $from$to ]] || usage
[ -z "$to" ] || [ -n "$from" ] || usage
if [ -n "$from" ]; then
  range=(--data-urlencode "start=$from")
  [ -z "$to" ] || range+=(--data-urlencode "end=$to")
else
  range=(--data-urlencode "since=${since:-1h}")
fi

tmp=$(mktemp -d "${TMPDIR:-/tmp}/loki-logs.XXXXXX")
pf=""
cleanup() {
  [ -z "$pf" ] || kill "$pf" 2>/dev/null || true
  rm -rf "$tmp"
}
trap cleanup EXIT

# If the call names no local port, kubectl picks a free one, so two runs at once do not collide.
kubectl port-forward -n loki svc/loki :3100 >"$tmp/pf" 2>&1 &
pf=$!
port=""
for _ in $(seq 1 75); do
  port=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) .*/\1/p' "$tmp/pf")
  [ -z "$port" ] || break
  kill -0 "$pf" 2>/dev/null || break
  sleep 0.2
done
[ -n "$port" ] || die "the port-forward did not start: $(tr '\n' ' ' <"$tmp/pf")"

code=$(curl -sS -G --max-time 60 -o "$tmp/reply" -w '%{http_code}' \
  "http://127.0.0.1:$port/loki/api/v1/query_range" "${range[@]}" \
  -d "limit=$limit" -d direction=forward --data-urlencode "query=$query" 2>"$tmp/err") ||
  die "the request failed: $(cat "$tmp/err")"
[ "$code" = 200 ] || die "HTTP $code: $(head -c 500 "$tmp/reply")"
jq -e '.status == "success" and .data.resultType == "streams"' "$tmp/reply" >/dev/null 2>&1 ||
  die "the reply holds no log lines. Give a log query, not a metric query"

# The nanosecond time is a string of fixed length, so it sorts as text.
jq -r '[.data.result[] | .stream as $s
    | (if $s.pod then "\($s.namespace // "-")/\($s.pod)" else "\($s.node_name // $s.instance // "-") \($s.unit // "")" end) as $src
    | .values[] | {t: .[0], src: $src, line: .[1]}]
  | sort_by(.t)[]
  | "\(.t[0:10] | tonumber | strftime("%Y-%m-%dT%H:%M:%SZ")) \(.src) | \(.line | rtrimstr("\n"))"' "$tmp/reply" >"$tmp/lines"
cat "$tmp/lines"

n=$(jq '[.data.result[].values | length] | add // 0' "$tmp/reply")
if [ "$n" -eq 0 ]; then
  echo "loki-logs: no line matches in this time range" >&2
  exit 1
fi
if [ "$n" -ge "$limit" ]; then
  echo "loki-logs: stopped at the limit of $limit lines, so there may be later ones. Raise --limit, or start later" >&2
  exit 4
fi
