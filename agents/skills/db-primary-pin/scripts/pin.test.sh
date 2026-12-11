#!/usr/bin/env bash
# The pod JSON has the labels that the live pods had on 2026-12-11.
set -uo pipefail
PIN="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/pin.sh"
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
fail=0
mkdir "$T/bin" || exit 1

cat >"$T/bin/kubectl" <<'STUB' || exit 1
#!/usr/bin/env bash
echo "kubectl $*" >>"$CALLS"
pod() { printf '{"metadata":{"name":"%s","labels":{%s}},"spec":{"nodeName":"%s"}}' "$1" "$3" "$2"; }
case "$*" in
"get pod -n databases -l app.kubernetes.io/instance=main-mysql,app.kubernetes.io/component=database -o json")
  [ $# -eq 8 ] || exit 1
  [ "${KUBE_FAIL:-}" ] && exit 1
  p='"mysql.percona.com/primary":"true"'
  printf '{"items":[%s,%s]}' "$(pod main-mysql-mysql-0 worker-node-2 "${W2_LABEL:-}")" "$(pod main-mysql-mysql-1 worker-node "${W1_LABEL-$p}")"
  ;;
"get pod -n databases -l cnpg.io/cluster=main-postgres,cnpg.io/instanceRole=replica -o json")
  [ $# -eq 8 ] || exit 1
  printf '{"items":[%s]}' "$(pod main-postgres-11 worker-node)" ;;
"get pod -n databases main-postgres-12 "*) printf worker-node-2 ;;
"cnpg promote "*) touch "$CALLS.promoted" ;;
*currentPrimary*) [ -e "$CALLS.promoted" ] && printf main-postgres-11 || printf main-postgres-12 ;;
*readyInstances* | *instances*) printf 2 ;;
*) exit 1 ;;
esac
STUB
cat >"$T/bin/ssh" <<'STUB' || exit 1
#!/usr/bin/env bash
echo "ssh $*" >>"$CALLS"
[ $# -eq 8 ] && [ "$*" = "-p 65300 -o BatchMode=yes -o ConnectTimeout=10 akhozya@gmk-k3s-control-plane /etc/node-maintenance/bin/maintenance-state.sh" ] || exit 255
printf '%s' "$SSH_OUT"
exit "${SSH_RC:-0}"
STUB
chmod +x "$T/bin/kubectl" "$T/bin/ssh" || exit 1

# t NAME WANT_RC WANT_TEXT WANT_PROMOTED ENV... -- ARGS...
t() {
  local name=$1 rc=$2 text=$3 promoted=$4 out got envs=()
  shift 4
  while [ "$1" != -- ]; do
    envs+=("$1")
    shift
  done
  shift
  rm -f "$T/calls" "$T/calls.promoted"
  out=$(env PATH="$T/bin:$PATH" KUBECONFIG=/nonexistent CALLS="$T/calls" SSH_OUT=idle "${envs[@]}" bash "$PIN" "$@" 2>&1 </dev/null)
  got=$?
  local was=no bad=''
  [ -e "$T/calls.promoted" ] && was=yes
  [ "$got" = "$rc" ] || bad="exit $got, want $rc"
  [[ "$out" == *"$text"* ]] || bad="$bad; no '$text'"
  [ "$was" = "$promoted" ] || bad="$bad; promoted=$was"
  if [ "$rc" = 4 ] && [ "$out" != "$text" ]; then bad="$bad; want exactly that text"; fi
  if [ "$rc" != 4 ] && [[ "$out" == *mysql-move* ]]; then bad="$bad; printed a mysql-move command"; fi
  if [ -z "$bad" ]; then
    echo "PASS: $name"
  else
    echo "FAIL: $name ($bad) output: $out"
    fail=1
  fi
}
M="databases/main-mysql"
P="databases/main-postgres"
PRIMARY='"mysql.percona.com/primary":"true"'

t percona_wrong_target 2 "only databases/main-mysql is supported" no -- percona databases/other worker-node
t percona_no_node 2 "target node missing" no -- percona "$M" ""
t percona_node_without_mysql 2 "runs no MySQL pod" no -- percona "$M" immich-vm
t percona_already_there 0 "already on worker-node" no -- percona "$M" worker-node
t percona_prints_command 4 "sudo /etc/node-maintenance/bin/db-switchover.sh mysql-move worker-node" no -- percona "$M" worker-node-2
t percona_no_primary 1 "expected one pod" no W1_LABEL= -- percona "$M" worker-node-2
t percona_two_primaries 1 "expected one pod" no "W2_LABEL=$PRIMARY" -- percona "$M" worker-node-2
t percona_read_fails 1 "" no KUBE_FAIL=1 -- percona "$M" worker-node-2
t cnpg_idle_promotes 0 "OK: primary on worker-node" yes -- cnpg "$P" worker-node
t cnpg_busy 3 "maintenance is busy" no SSH_OUT=busy SSH_RC=1 -- cnpg "$P" worker-node
t cnpg_unknown 3 "maintenance is unknown" no SSH_OUT=unknown SSH_RC=2 -- cnpg "$P" worker-node
t cnpg_ssh_fails 3 "could not check the maintenance state" no SSH_OUT= SSH_RC=255 -- cnpg "$P" worker-node
t cnpg_idle_but_ssh_fails 3 "could not check the maintenance state" no SSH_RC=255 -- cnpg "$P" worker-node
t cnpg_empty_reply 3 "could not check the maintenance state" no SSH_OUT= -- cnpg "$P" worker-node
t cnpg_other_reply 3 "could not check the maintenance state" no "SSH_OUT=idle now" -- cnpg "$P" worker-node
t cnpg_already_there 0 "already on target" no SSH_OUT=busy SSH_RC=1 -- cnpg "$P" worker-node-2
exit "$fail"
