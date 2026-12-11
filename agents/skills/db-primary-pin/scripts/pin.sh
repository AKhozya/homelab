#!/usr/bin/env bash
# Pin homelab DB primary to a target node.
# Per-engine: cnpg|percona|redis. See SKILL.md.
# Exit codes: 0 done, 1 error, 2 bad target, 3 refused (maintenance), 4 run the printed command.

set -euo pipefail

ENGINE="${1:?engine: cnpg|percona|redis}"
TARGET="${2:?cluster spec — ns/name for cnpg+percona, ns for redis}"
NODE="${3-}"
[ -n "$NODE" ] || {
  echo "ERROR: target node missing, e.g. worker-node" >&2
  exit 2
}

die() {
  echo "ERROR: $*" >&2
  exit 1
}

wait_until() {
  local label="$1" timeout="$2" check="$3"
  local start
  start=$(date +%s)
  while ! eval "$check"; do
    if [ "$(($(date +%s) - start))" -ge "$timeout" ]; then
      die "$label: timed out after ${timeout}s"
    fi
    sleep 3
  done
  echo "OK: $label"
}

case "$ENGINE" in

cnpg)
  NS="${TARGET%/*}"
  CLUSTER="${TARGET#*/}"
  [ "$NS" = "$CLUSTER" ] && die "cnpg cluster must be ns/name"

  current=$(kubectl get cluster -n "$NS" "$CLUSTER" -o jsonpath='{.status.currentPrimary}')
  [ -z "$current" ] && die "no current primary on $NS/$CLUSTER"

  current_node=$(kubectl get pod -n "$NS" "$current" -o jsonpath='{.spec.nodeName}')
  echo "current: $current on $current_node"
  if [ "$current_node" = "$NODE" ]; then
    echo "already on target node $NODE — nothing to do"
    exit 0
  fi

  # Find a replica on the target node to promote.
  target_pod=$(kubectl get pod -n "$NS" \
    -l "cnpg.io/cluster=$CLUSTER,cnpg.io/instanceRole=replica" \
    -o json | jq -r --arg n "$NODE" 'first(.items[] | select(.spec.nodeName==$n) | .metadata.name) // ""')
  [ -z "$target_pod" ] && die "no replica on $NODE; check anti-affinity / availability"

  # If a reboot run starts after this check, it can drain the promotion target: this caller
  # cannot hold the control-plane lock.
  state=$(ssh -p 65300 -o BatchMode=yes -o ConnectTimeout=10 akhozya@gmk-k3s-control-plane \
    /etc/node-maintenance/bin/maintenance-state.sh </dev/null) || [ "$state" != idle ] || state=""
  case "$state" in
  idle) ;;
  busy | unknown)
    echo "ERROR: node maintenance is $state; not promoting" >&2
    exit 3
    ;;
  *)
    echo "ERROR: could not check the maintenance state on the control plane; not promoting" >&2
    exit 3
    ;;
  esac

  echo "promoting $target_pod ..."
  kubectl cnpg promote -n "$NS" "$CLUSTER" "$target_pod"

  wait_until "primary on $NODE" 120 \
    "[ \"\$(kubectl get cluster -n \"$NS\" \"$CLUSTER\" -o jsonpath='{.status.currentPrimary}')\" = \"$target_pod\" ]"
  # Non-empty + nonzero guards: a kubectl failure expands both sides to "" and
  # "" = "" would pass the health wait instantly (false OK).
  wait_until "cluster healthy 2/2" 180 \
    "r=\"\$(kubectl get cluster -n \"$NS\" \"$CLUSTER\" -o jsonpath='{.status.readyInstances}')\"; i=\"\$(kubectl get cluster -n \"$NS\" \"$CLUSTER\" -o jsonpath='{.status.instances}')\"; [ -n \"\$r\" ] && [ \"\$r\" != 0 ] && [ \"\$r\" = \"\$i\" ]"
  ;;

percona)
  if [ "$TARGET" != databases/main-mysql ]; then
    echo "ERROR: only databases/main-mysql is supported, not $TARGET" >&2
    exit 2
  fi
  pods=$(kubectl get pod -n databases -l app.kubernetes.io/instance=main-mysql,app.kubernetes.io/component=database -o json |
    jq -r '.items[] | [.spec.nodeName, .metadata.labels["mysql.percona.com/primary"] // "false"] | @tsv')
  node_role=$(awk -v n="$NODE" '$1 == n {print $2}' <<<"$pods")
  primary_node=$(awk '$2 == "true" {print $1}' <<<"$pods")
  if [ -z "$node_role" ]; then
    echo "ERROR: node '$NODE' runs no MySQL pod" >&2
    exit 2
  fi
  [ "$(wc -w <<<"$primary_node")" -eq 1 ] || die "expected one pod labelled as the MySQL primary, on nodes: '${primary_node//$'\n'/ }'"
  if [ "$primary_node" = "$NODE" ]; then
    echo "already on $NODE"
    exit 0
  fi
  # The move needs root on the CP: db-switchover.sh holds the maintenance lock there.
  echo "sudo /etc/node-maintenance/bin/db-switchover.sh mysql-move $primary_node"
  exit 4
  ;;

redis)
  # Redis pinning RETIRED 2026-07-04: the opstree redis-operator records RedisReplication
  # .status.masterNode and repairs topology — it reverses sentinel failovers within
  # seconds, and each one disrupts immich/paperless connections.
  # Placement report only; the CRD has no preferred-master setting.
  NS="$TARGET"
  master_name="${REDIS_MASTER_NAME:-myMaster}"
  sentinel_pod="redis-sentinel-sentinel-0"
  current_ip=$(kubectl exec -n "$NS" "$sentinel_pod" -c redis-sentinel-sentinel -- \
    redis-cli -p 26379 sentinel get-master-addr-by-name "$master_name" | awk 'NR==1{print; exit}')
  [ -z "$current_ip" ] && die "sentinel returned no master for $master_name"

  current_pod=$(kubectl get pod -n "$NS" -l app=redis-replication -o json |
    jq -r --arg ip "$current_ip" 'first(.items[] | select(.status.podIP==$ip) | .metadata.name) // ""')
  [ -z "$current_pod" ] && die "sentinel master IP $current_ip maps to no redis-replication pod (stale sentinel state?)"
  current_node=$(kubectl get pod -n "$NS" "$current_pod" -o jsonpath='{.spec.nodeName}')
  echo "current master: $current_pod ($current_ip) on $current_node"
  if [ "$current_node" = "$NODE" ]; then
    echo "master already on $NODE"
    exit 0
  fi
  die "redis pin RETIRED — operator repairs topology, failovers don't stick (see SKILL.md). Placement is cosmetic: apps use the master-following Service."
  ;;

*)
  die "unknown engine: $ENGINE (use cnpg|percona|redis)"
  ;;
esac
