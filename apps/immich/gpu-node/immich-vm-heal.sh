#!/usr/bin/env sh
# immich-vm-heal.sh — host watchdog for the Immich GPU node.
#
# Runs in-cluster as a k8s CronJob scheduled OFF the GPU node, SSHes the zettOS
# NAS host and drives libvirt via `virsh` (akhozya is in the NAS `libvirt` group —
# no root). It keeps the immich-vm domain (a) defined from the Git canonical XML
# and (b) running.
#
# SAFETY — host-crash class (incident 2026-07-10):
#   * NEVER `virsh destroy`. Force-destroying this passthrough VM re-binds the
#     still-dirty iGPU to the host i915 (managed='yes') → host GuC wedge → NAS
#     crash. There is no line in this script that destroys.
#   * NEVER restart a *running* domain. The only start path is `virsh start` on a
#     `shut off` domain (a cold start cleanly resets the iGPU). A wedged-but-running
#     guest is left to NodeNotReady alerting + an operator (graceful shutdown or NAS
#     host reboot) — auto cold-restart is barred (kills live transcodes, risks the
#     host crash above).
#   * Heal actions are limited to: `virsh define` (from Git canonical XML) on
#     drift/missing, and `virsh start` on a shut-off domain. Everything else alerts.
#
# Exit 0 = healthy or fully healed. Non-zero = a fault the watchdog cannot fix
# (ImmichVMHealJobFailing and ImmichVMHealStale report it in Telegram).
set -eu

NAS_HOST="${NAS_HOST:-192.168.1.136}"
NAS_PORT="${NAS_PORT:-56634}"
NAS_USER="${NAS_USER:-akhozya}"
DOMAIN="${DOMAIN:-0398541a-c088-48cd-b16a-4b45d31a92f3}"
LIBRARY_SRC="${LIBRARY_SRC:-/home/akhozya/immich/library}" # virtiofs source on the NAS (lazy-mounted)
SSH_KEY="${SSH_KEY:-${HOME}/.ssh/id_nas}"
KNOWN_HOSTS="${KNOWN_HOSTS:-/ssh-known-hosts/known_hosts}"
CANONICAL_XML="${CANONICAL_XML:-/canonical/immich-vm-domain.xml}"

log() { echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] $*"; }
fail() {
  log "RESULT=FAIL reason=$1"
  exit "${2:-1}"
}

# The key comes from an env var, not a secret volume: the pod runs non-root (Kyverno
# require-non-root denies root in immich), so it cannot chmod a root-owned volume file.
# Writing the file itself lets the pod own it at mode 0400.
if [ -n "${SSH_PRIVATE_KEY:-}" ]; then
  mkdir -p "$(dirname "$SSH_KEY")"
  (umask 077 && printf '%s\n' "$SSH_PRIVATE_KEY" >"$SSH_KEY")
  chmod 400 "$SSH_KEY"
fi

# Pinned host key: if a firmware update rekeys the NAS, StrictHostKeyChecking fails and
# the run reports ssh_unreachable, which is the intended result.
ssh_nas() {
  ssh -i "$SSH_KEY" \
    -o IdentitiesOnly=yes \
    -o IdentityAgent=none \
    -o UserKnownHostsFile="$KNOWN_HOSTS" \
    -o GlobalKnownHostsFile=/dev/null \
    -o StrictHostKeyChecking=yes \
    -o BatchMode=yes \
    -o ConnectTimeout=10 \
    -p "$NAS_PORT" \
    "$NAS_USER@$NAS_HOST" "$@"
}

# virsh subcommand on the NAS (qemu:///system — non-root default is qemu:///session
# = an EMPTY domain list, which would look like the VM vanished).
vsh() { ssh_nas "virsh -c qemu:///system $1"; }

log "immich-vm-heal start domain=$DOMAIN nas=$NAS_HOST:$NAS_PORT"

# Its three causes (key wiped by an update, NAS down, NAS rekeyed) each need an operator.
if ! ssh_nas true 2>/tmp/ssh.err; then
  log "DIAGNOSE=ssh_unreachable detail=$(tr '\n' ' ' </tmp/ssh.err)"
  fail ssh_unreachable 3
fi

# A zettOS update can rewrite /etc/group. SSH then still works, but every virsh call
# fails silently.
if ! ssh_nas "getent group libvirt" | grep -qw "$NAS_USER"; then
  log "DIAGNOSE=libvirt_group_missing fix='usermod -aG libvirt $NAS_USER (needs NAS root)'"
  fail libvirt_group_missing 4
fi

if ! LIVE_XML="$(vsh "dumpxml --inactive $DOMAIN" 2>/tmp/virsh.err)"; then
  log "DIAGNOSE=domain_undefined detail=$(tr '\n' ' ' </tmp/virsh.err)"
  if vsh "define /dev/stdin" <"$CANONICAL_XML"; then
    log "HEAL=redefined_missing"
  else
    fail define_failed 5
  fi
  LIVE_XML="$(vsh "dumpxml --inactive $DOMAIN")"
fi

# Drift means the appliance UI regenerated the domain from its template and dropped the
# passthrough edits. libvirt re-emits dumpxml with runtime <address> elements, so a byte
# diff reports drift on every run; match the required markers instead.
drift=0
check_marker() {
  if ! printf '%s' "$LIVE_XML" | grep -q "$1"; then
    drift=1
    log "DRIFT=$2"
  fi
}
check_marker "machine='pc-q35" machine_not_q35
check_marker "type='memfd'" memfd_missing
check_marker "type='virtiofs'" virtiofs_missing
check_marker "immich-library" virtiofs_target_missing
check_marker "52:54:00:82:be:df" mac_changed
# Match the full host PCI source address as one marker: slot+function alone would pass
# a managed hostdev on a different bus, and a bare "<hostdev" passes any other hostdev.
# Inactive XML strips guest-side <address> elements, so this address is unique to the
# GPU hostdev.
check_marker "domain='0x0000' bus='0x00' slot='0x02' function='0x0'" hostdev_gpu_source_missing
check_marker "managed='yes'" hostdev_gpu_unmanaged
# QEMU accepts only destroy or restart for on_reboot (preserve is on_crash-only, and
# `define` rejects it). If the guest reboots itself, destroy can crash the NAS host when
# libvirt re-attaches the managed iGPU, while restart leaves the VM unresponsive until the
# NAS host reboots. So a regenerated domain with on_reboot=destroy counts as drift.
check_marker "<on_reboot>restart</on_reboot>" on_reboot_not_restart

STATE="$(vsh "domstate $DOMAIN" 2>/dev/null || echo unknown)"

if [ "$drift" -eq 1 ]; then
  if vsh "define /dev/stdin" <"$CANONICAL_XML"; then
    log "HEAL=redefined_drift prior_state=$STATE"
  else
    fail define_failed 5
  fi
  if [ "$STATE" = "running" ]; then
    # define only updates persistent config; the running (clobbered, GPU-less)
    # instance is untouched and Immich transcode is degraded until an operator
    # gracefully restarts it. Do NOT auto-restart: the iGPU reset bug can crash the
    # NAS host, and a restart kills live transcodes.
    log "WARN=drift_while_running operator='virsh shutdown --mode acpi $DOMAIN → poll domstate for shut off → virsh start (NEVER destroy/reset)'"
    fail drift_while_running 8
  fi
  # drift while shut off → fall through; the start below boots the canonical XML.
  STATE="$(vsh "domstate $DOMAIN" 2>/dev/null || echo unknown)"
fi

# `virsh start` holds the domain `paused` for a beat while QEMU sets up, and ACPI
# teardown holds it `in shutdown`. A 5-min tick landing inside either window read a
# transitional state, not a fault: on 2026-09-19 the 04:55 tick read `paused` 6s into
# the phase2 maintenance nudge's own `virsh start` and failed the Job, paging JobFailed.
# Re-read once. This does NOT auto-act — a domain still paused/in-shutdown 20s later
# falls through to the unchanged alert below, and no other state is re-read (a `shut off`
# domain must be started on THIS tick, not slept on).
case "$STATE" in
  paused | "in shutdown")
    sleep 20
    STATE="$(vsh "domstate $DOMAIN" 2>/dev/null || echo unknown)"
    ;;
esac

# Only a shut-off domain is started: a cold start resets the iGPU cleanly. After the
# 2026-10-03 NAS reboot this step started the VM, although the libvirt autostart flag
# is on. Never toggle autostart in the zettOS UI: a UI action regenerates the domain.
# The July 2026 incident notes (0a6e3dcd) record that the appliance's autostart
# restarts a running VM, which leaves the iGPU unresponsive.
case "$STATE" in
  running)
    log "OK=domain_running"
    ;;
  "shut off")
    # Autostart mount-gate: the virtiofs SOURCE on the NAS (a btrfs subvol on bcache) lazy-mounts LATE
    # after a NAS reboot — /home/akhozya is a ro tmpfs stub until the subvol mounts over it. Before
    # then `virsh start` fails "virtiofs export directory ... does not exist". Gate on the source dir
    # existing (virsh's own predicate) → skip this cycle if not ready; the next 5-min tick retries. A
    # persistently-down VM is independently caught by k3s NodeNotReady, so a skip needs no separate alert.
    if ! ssh_nas "test -d $LIBRARY_SRC"; then
      log "SKIP=library_source_not_ready path=$LIBRARY_SRC (NAS lazy-mount not up yet — retry next cycle)"
      log "RESULT=OK"
      exit 0
    fi
    if vsh "start $DOMAIN"; then
      log "HEAL=started_domain"
    else
      fail start_failed 6
    fi
    ;;
  *)
    # paused / pmsuspended / crashed / in-shutdown / unknown — never auto-act.
    log "DIAGNOSE=domain_unexpected_state state=$STATE"
    fail "domain_state_${STATE}" 7
    ;;
esac

# The NAS has no metrics exporter, so the nas-memory Loki rules
# (monitoring/controllers/loki-stack/alerting-rules.yaml) parse this line. Keep it after the heal:
# ConnectTimeout does not bound a session that connects and then hangs, so a hang here fails the Job
# at its deadline. A read error leaves the Job successful; NASMemoryReadingMissing warns if valid
# readings stop.
nas_mem="$(ssh_nas "cat /proc/meminfo" 2>/dev/null | awk '
  $1 == "MemTotal:" { total = int($2 / 1024) }
  $1 == "MemAvailable:" { avail = int($2 / 1024) }
  $1 == "SwapTotal:" { swap_total = $2 }
  $1 == "SwapFree:" { swap_free = $2 }
  END {
    if (total != "" && avail != "")
      printf "total_mib=%d available_mib=%d swap_used_mib=%d", total, avail, (swap_total - swap_free) / 1024
  }')" || nas_mem=""
log "NAS_MEM ${nas_mem:-unreadable}"

log "RESULT=OK"
