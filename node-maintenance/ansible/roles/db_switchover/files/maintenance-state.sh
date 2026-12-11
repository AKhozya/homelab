#!/usr/bin/env bash
# maintenance-state.sh: is a node-maintenance reboot run in progress? Runs as any user.
# Prints one word. A caller proceeds only on exit 0 with stdout exactly "idle".
#   idle     0  phase1 and phase2 are inactive or failed, and phase2-pending is absent
#   busy     1  a unit is active, activating, reloading or deactivating, or the flag exists
#   unknown  2  any read failed or gave another value, even if another read says busy
# Callers: db-switchover.sh (dispatch check 7) and db-primary-pin's cnpg path over SSH.
# DBSW_STATE_DIR (default /var/lib/node-maintenance) holds phase2-pending; the harness sets it.
set -euo pipefail

flag="${DBSW_STATE_DIR:-/var/lib/node-maintenance}/phase2-pending"
busy=0
unknown=0

# phase1 is a oneshot unit: it shows "activating" between its separately locked commands.
for unit in node-maintenance-phase1 node-maintenance-phase2; do
  if ! state="$(systemctl show -p ActiveState --value "$unit" 2>/dev/null)"; then
    echo "maintenance-state: cannot read the ActiveState of $unit" >&2
    unknown=1
    continue
  fi
  case $state in
  inactive | failed) ;;
  active | activating | reloading | deactivating) busy=1 ;;
  *)
    echo "maintenance-state: $unit has ActiveState '$state'" >&2
    unknown=1
    ;;
  esac
done

# /var/lib/node-maintenance is 0751: the operator can look the flag up but cannot list the
# directory, so only lstat's errno tells "absent" (ENOENT) from a failed lookup.
if perl -e 'lstat $ARGV[0] ? exit 0 : $!{ENOENT} ? exit 1 : exit 2' "$flag" 2>/dev/null; then
  rc=0
else
  rc=$?
fi
case $rc in
0) busy=1 ;;
1) ;;
*)
  echo "maintenance-state: cannot look up $flag (status $rc)" >&2
  unknown=1
  ;;
esac

if ((unknown)); then
  echo unknown
  exit 2
fi
if ((busy)); then
  echo busy
  exit 1
fi
echo idle
