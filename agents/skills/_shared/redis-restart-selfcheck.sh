#!/usr/bin/env bash
# Runs redis-restart.sh against a stub kubectl. The INFO replies are lines that the live pods
# printed on 2026-12-23, with only the pod's role and the link status set per case.
# PATH holds only the stubs and links to the tools the script needs, so no case can reach a real
# kubectl.
set -uo pipefail
exec </dev/null

here="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
[ -x "$here/redis-restart.sh" ] || {
  echo "no executable redis-restart.sh next to this script" >&2
  exit 2
}
tmp="$(mktemp -d "${TMPDIR:-/tmp}/redis-restart-selfcheck.XXXXXX")" || exit 2
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin" "$tmp/notimeout" || exit 2

# Each case sets these; the defaults describe a healthy cluster.
#   REPLICA MASTER   the pods that carry each role label (empty: no pod carries it)
#   LINK_UP_AFTER    INFO reads of the replica that still show the link down
#   INFO_RC MASTER_INFO_RC IP_RC ADDR_RC
#                    exit status of an INFO read of the replica or of the master, of the master-IP
#                    read and of the sentinels' answer; each still prints a good reply
#   LISTED           pod names in the final listing
#   SENTINEL_IP      the master IP that sentinel ODD_SENTINEL (default 0) names
#   STUCK            if 1, a deleted pod keeps its UID
cat >"$tmp/bin/kubectl" <<'STUB' || exit 2
#!/usr/bin/env bash
a="$*"
pods="redis-replication-0 redis-replication-1"
case "$a" in *redis-sentinel-sentinel*) pods="redis-sentinel-sentinel-0 redis-sentinel-sentinel-1 redis-sentinel-sentinel-2" ;; esac
last="${a%% -o *}" && last="${last##* }"
case "$a" in
*"get kustomization"*) printf 'main@sha1:abc123' ;;
*"delete --raw"*)
  p="${a%% -f -*}" && p="${p##*/}"
  grep -q "\"uid\":\"$(cat "$ST/uid.$p")\"" || exit 1
  echo "delete $p" >>"$ST/log"
  [ "${STUCK:-0}" = 1 ] || echo "new-$p" >"$ST/uid.$p"
  ;;
*" wait "*) ;;
*redis-role=slave*metadata.name*) printf '%s' "$REPLICA" ;;
*redis-role=master*metadata.name*) printf '%s' "$MASTER" ;;
*redis-role=master*podIP*) printf '10.42.1.138' && exit "${IP_RC:-0}" ;;
*"-l "*metadata.uid*) for p in $pods; do cat "$ST/uid.$p"; done ;;
*"-l "*metadata.name*) printf '%s\n' ${LISTED:-$pods} ;;
*metadata.uid*) tr -d '\n' <"$ST/uid.$last" ;;
*conditions*) printf True ;;
*"get-master-addr-by-name myMaster"*)
  ip=10.42.1.138
  case "$a" in *"redis-sentinel-sentinel-${ODD_SENTINEL:-0} "*) ip="${SENTINEL_IP-$ip}" ;; esac
  [ -z "$ip" ] || printf '%s\n6379\n' "$ip"
  exit "${ADDR_RC:-0}"
  ;;
*"ckquorum myMaster"*) echo "OK 3 usable Sentinels. Quorum and failover authorization can be reached" ;;
*"exec "*"$REPLICA -c "*INFO*)
  n=$(($(cat "$ST/probes") + 1)) && echo "$n" >"$ST/probes"
  link=down
  if [ "$n" -gt "${LINK_UP_AFTER:-0}" ]; then link=up && echo "in sync" >>"$ST/log"; fi
  printf 'role:slave\r\nmaster_host:10.42.1.138\r\nmaster_link_status:%s\r\nconnected_slaves:0\r\n' "$link"
  exit "${INFO_RC:-0}"
  ;;
*"exec "*INFO*) printf 'role:master\r\nconnected_slaves:1\r\n' && exit "${MASTER_INFO_RC:-0}" ;;
*) echo "stub kubectl: unexpected call: $a" >&2 && exit 99 ;;
esac
STUB
cat >"$tmp/bin/sleep" <<'STUB' || exit 2
#!/usr/bin/env bash
[ "$1" -le 5 ] || echo "sleep $1" >>"$ST/log"
exec "$REAL_SLEEP" "${STUB_SLEEP:-0}"
STUB
chmod +x "$tmp/bin/kubectl" "$tmp/bin/sleep" || exit 2
REAL_SLEEP="$(type -P sleep)" || exit 2
for t in env bash cat grep tr timeout; do
  src="$(type -P "$t")" && ln -s "$src" "$tmp/bin/$t" || exit 2
done
for t in "$tmp/bin"/*; do
  [ "${t##*/}" = timeout ] || ln -s "$t" "$tmp/notimeout/" || exit 2
done
for d in bin notimeout; do
  [ "$(PATH="$tmp/$d" type -P kubectl)" = "$tmp/$d/kubectl" ] || exit 2
done

cases=0
# run <name> <want exit> <want log> <want output pattern> <VAR=value...> -- <script args...>
run() {
  cases=$((cases + 1))
  one "$tmp/case$cases" "$@" >"$tmp/result$cases" 2>&1 &
}
one() {
  local st="$1" name="$2" wantrc="$3" wantlog="$4" pattern="$5" rc=0 log p dir=bin
  local -a vars=(ST="$st" REAL_SLEEP="$REAL_SLEEP" REPLICA=redis-replication-0 MASTER=redis-replication-1 SETTLE_SECS=20)
  shift 5
  while [ "$1" != -- ]; do
    if [ "$1" = NO_TIMEOUT=1 ]; then dir=notimeout; else vars+=("$1"); fi
    shift
  done
  shift
  mkdir "$st" || return
  for p in redis-replication-{0,1} redis-sentinel-sentinel-{0,1,2}; do echo "old-$p" >"$st/uid.$p" || return; done
  echo 0 >"$st/probes" && : >"$st/log" || return
  env -i "${vars[@]}" PATH="$tmp/$dir" "$here/redis-restart.sh" "$@" >"$st/out" 2>&1 || rc=$?
  log="$(uniq "$st/log" | paste -sd, -)"
  if [ "$rc" = "$wantrc" ] && [ "$log" = "$wantlog" ] && grep -q -- "$pattern" "$st/out"; then
    echo "ok   $name"
  else
    printf 'FAIL %s: rc=%s log=%s\n' "$name" "$rc" "$log"
    sed 's/^/     /' "$st/out"
  fi
}
r0='delete redis-replication-0' r1='delete redis-replication-1'
sentinels='delete redis-sentinel-sentinel-0,delete redis-sentinel-sentinel-1,delete redis-sentinel-sentinel-2'

run "the master restarts only after the replica is in sync" 0 "$r0,in sync,$r1,in sync" \
  '^settled: one master' LINK_UP_AFTER=3 -- replication abc123
run "the roles come from the labels, not from the pod numbers" 0 "$r1,in sync,$r0,in sync" \
  '^settled: one master' LINK_UP_AFTER=3 REPLICA=redis-replication-1 MASTER=redis-replication-0 -- replication abc123
# SECONDS starts at 1000, so a limit counted from the start of the script would end the wait.
run "the wait lasts SETTLE_SECS from its own start" 0 "$r0,in sync,$r1,in sync" \
  '^settled: one master' LINK_UP_AFTER=3 STUB_SLEEP=1 SECONDS=1000 -- replication abc123
run "a replica that never syncs keeps the master running" 1 "$r0" \
  '^the master was not restarted' LINK_UP_AFTER=999999 SETTLE_SECS=1 -- replication abc123
run "a failed INFO read of the replica does not count as in sync" 1 "$r0,in sync" \
  '^the master was not restarted' INFO_RC=1 SETTLE_SECS=1 -- replication abc123
run "a failed INFO read of the master does not count as in sync" 1 "$r0,in sync" \
  '^the master was not restarted' MASTER_INFO_RC=1 SETTLE_SECS=1 -- replication abc123
run "if the master label names the restarted pod, the other pod is reported" 1 "$r0,in sync" \
  '^NOT done: redis-replication-1' MASTER=redis-replication-0 -- replication abc123
run "a missing role label restarts nothing" 1 '' 'no pod carries redis-role=slave' REPLICA= -- replication abc123
run "a pod missing from the last listing is an error" 1 "$r0,in sync,$r1" \
  '^NOT done: expected 2 pods' LISTED=redis-replication-0 -- replication abc123
run "a pod that is not recreated stops the run" 1 "$r0" 'was not recreated' STUCK=1 -- replication abc123
run "the default SETTLE_SECS is valid" 0 "$r0,in sync,$r1,in sync" '^settled: one master' SETTLE_SECS= -- replication abc123
run "sentinels restart in order and settle" 0 "$sentinels" '^settled: all 3 sentinels' -- sentinel abc123
for n in 0 1 2; do
  run "sentinel $n on a dead IP does not settle" 1 "$sentinels" '^NOT settled' \
    ODD_SENTINEL=$n SENTINEL_IP=10.42.9.9 SETTLE_SECS=1 -- sentinel abc123
done
run "an empty answer of a sentinel does not settle" 1 "$sentinels" '^NOT settled' SENTINEL_IP= SETTLE_SECS=1 -- sentinel abc123
run "a failed read of the master IP does not count as settled" 1 "$sentinels" '^NOT settled' IP_RC=1 SETTLE_SECS=1 -- sentinel abc123
run "a failed answer of a sentinel does not count as settled" 1 "$sentinels" '^NOT settled' ADDR_RC=1 SETTLE_SECS=1 -- sentinel abc123
run "an unapplied commit restarts nothing" 1 '' 'reconcile first' -- replication fff999
for v in 3m 0 10000; do
  run "SETTLE_SECS=$v restarts nothing" 2 '' 'SETTLE_SECS must be' "SETTLE_SECS=$v" -- replication abc123
done
run "without coreutils timeout nothing restarts" 1 '' 'needs coreutils timeout' NO_TIMEOUT=1 -- replication abc123
wait

ok=0
for ((i = 1; i <= cases; i++)); do
  cat "$tmp/result$i"
  if grep -q '^ok ' "$tmp/result$i"; then ok=$((ok + 1)); fi
done
echo "$ok of $cases cases pass"
[ "$ok" = "$cases" ]
