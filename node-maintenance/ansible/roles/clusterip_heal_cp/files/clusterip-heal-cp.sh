#!/usr/bin/env bash
# clusterip-heal-cp.sh — CONTROL-PLANE self-heal for the post-reboot kube-proxy ClusterIP DNAT wedge.
#
# CP counterpart of clusterip-heal.sh (workers). The CP runs k3s.service (not k3s-agent) and its
# host-netns ClusterIP probe false-reads wedged, so this uses the POD-NETNS probe
# (clusterip-probe-cp.sh) and restarts k3s. A manual `systemctl restart k3s` on 2026-06-29 returned in
# ~30-60s and reprogrammed the DNAT. The restart still runs under `timeout`: if it hangs, the run
# reports wedged (ClusterIPHealWedged fires after 8 min) and the attempt counts toward the cap.
#
# Same guard model as the worker heal: act only when POSITIVELY wedged, with a cooldown between
# restarts and a max-per-window cap; past the cap, back off and emit a give-up metric (alert) — a
# persistent wedge is a deeper fault, and repeating `restart k3s` on the CP is worse than surfacing it.

set -euo pipefail

PROBE="/usr/local/sbin/clusterip-probe-cp.sh"
STATE="/var/lib/node-maintenance/clusterip-heal-cp.state" # "window_start count total last_restart"
METRIC_DIR="/var/lib/node_exporter/textfile"
METRIC="${METRIC_DIR}/clusterip_heal_cp.prom"

COOLDOWN=300        # min seconds between restarts (let the last one settle)
WINDOW=1800         # cap window (s)
MAX_RESTARTS=3      # max restarts within WINDOW before giving up + alerting
RESTART_TIMEOUT=120 # hard cap on `systemctl restart k3s` (a clean restart takes ~30-60s)
REPROBE_WAIT=30     # k3s + kube-proxy take longer than k3s-agent to come up + reprogram
# Each route read and each evidence save gets CMD_TIMEOUT, then KILL after CMD_KILL more. Pruning starts
# no removal after CMD_TIMEOUT, so it takes at most 7 s plus one directory scan, including per-entry
# checks. The unit's 6 min timeout covers the restart path, 2 route reads, 5 evidence saves and pruning.
CMD_TIMEOUT=5
CMD_KILL=2
EVIDENCE_DIR="/var/log/node-maintenance/clusterip-heal-cp"
EVIDENCE_KEEP=5 # sets kept, the new one included

log() {
	logger -t clusterip-heal-cp -- "$*" 2>/dev/null || true
	echo "clusterip-heal-cp: $*"
}

# Shared helpers. NODE_SCRIPT_LIB lets the offline tests point at the repo copy.
NODE_SCRIPT_LIB="${NODE_SCRIPT_LIB:-/usr/local/lib/node-maintenance/node-script-lib.sh}"
# shellcheck source=../../base_config/files/node-script-lib.sh
if ! . "$NODE_SCRIPT_LIB" || ! declare -F textfile_write state_write >/dev/null; then
	log "cannot load $NODE_SCRIPT_LIB — exiting."
	exit 1
fi

emit_metric() { # $1 wedged(0/1)  $2 restarts-total  $3 giveup(0/1)
	[ -d "$METRIC_DIR" ] || return 0
	{
		printf '# HELP node_clusterip_heal_wedged ClusterIP DNAT wedge detected (1=wedged).\n'
		printf '# TYPE node_clusterip_heal_wedged gauge\n'
		printf 'node_clusterip_heal_wedged %s\n' "$1"
		printf '# HELP node_clusterip_heal_restarts_total k3s restarts issued by the heal watchdog.\n'
		printf '# TYPE node_clusterip_heal_restarts_total counter\n'
		printf 'node_clusterip_heal_restarts_total %s\n' "$2"
		printf '# HELP node_clusterip_heal_giveup Wedge persisted past MAX_RESTARTS (1=needs a human).\n'
		printf '# TYPE node_clusterip_heal_giveup gauge\n'
		printf 'node_clusterip_heal_giveup %s\n' "$3"
	} | textfile_write "$METRIC" || true
}

write_state() { # $1 win  $2 count  $3 total  $4 last
	state_write "$STATE" "$@"
}

# ufw-heal-post-k3s.sh writes this stamp each time its phase H deletes kube-proxy's canary to request
# a full sync. If the heal probes before that sync runs, it can confirm a wedge the sync is about to repair
# (2026-11-23: this heal logged its restart 1.4 s before phase H logged the jumps present).
RESYNC_STAMP=/run/ufw-heal-kube-proxy-resync
RESYNC_MAX_AGE=90 # phase H's 75 s window and a 15 s allowance
# kube-proxy looks for its deleted mangle canary once per iptables syncPeriod (30 s on the CP), waits
# up to 5 s for the nat and filter canaries to disappear, then syncs (0.48 s at p99 on the CP).
# 40 s is the operator's allowance over those, not a bound.
RESYNC_SETTLE=40
# Phase H deletes at most 3 times per family, at least 15 s apart, inside its own 75 s window.
RESYNC_WAIT_MAX=75
resync_age=""

# If phase H writes a stamp between a clock read and a stamp read, the new stamp looks future, so
# the stamp comes first.
resync_stamp_fresh() {
	local stamp="" clock age
	# If the path names a FIFO with no writer, opening it for reading blocks the heal.
	[ -f "$RESYNC_STAMP" ] && [ -r "$RESYNC_STAMP" ] || return 1
	IFS= read -r stamp <"$RESYNC_STAMP" 2>/dev/null || [ -n "$stamp" ] || return 1
	[[ $stamp =~ ^[0-9]{1,12}$ ]] || return 1
	clock=$(date +%s) || return 1
	[[ $clock =~ ^[0-9]+$ ]] || return 1
	age=$((clock - 10#$stamp))
	((age >= 0 && age <= RESYNC_MAX_AGE)) || return 1
	resync_age=$age
}

# If the CP lacks an IPv4 default route, flannel cannot start ("unable to find default route", the CP
# on 2026-11-27 after a carrier loss), and the failed K3s restart still counts toward the cap.
# Returns 0 if `ip` lists a default route, 1 if it lists none, 2 if `ip` fails; route_rc holds its rc.
# If LAN_IFACE is empty (no environment file, as in a manual run), a route on any interface counts.
route_rc=0
lan_default_route() {
	local out
	route_rc=0
	if [ -n "${LAN_IFACE:-}" ]; then
		out=$(timeout -k "$CMD_KILL" "$CMD_TIMEOUT" ip -4 route show default dev "$LAN_IFACE" 2>/dev/null) || route_rc=$?
	else
		out=$(timeout -k "$CMD_KILL" "$CMD_TIMEOUT" ip -4 route show default 2>/dev/null) || route_rc=$?
	fi
	[ "$route_rc" -eq 0 ] || return 2
	[ -n "$out" ] || return 1
}

# Writes no state and no metric, as the UNKNOWN branch: a skipped restart must not count toward the cap.
route_gate() {
	local rc=0
	lan_default_route || rc=$?
	case $rc in
	0) return 0 ;;
	1) log "no IPv4 default route on ${LAN_IFACE:-any interface} — not restarting k3s (metrics and state unchanged)." ;;
	*) log "cannot read the IPv4 routes (ip rc=$route_rc) — not restarting k3s (metrics and state unchanged)." ;;
	esac
	exit 0
}

# Evidence of each wedge for the operator (group adm reads it). If the clock moves backward, an unused
# name keeps earlier evidence. If you keep notes here, use a name outside the timestamp format: pruning
# removes only names of that form.
save_evidence() {
	local LC_COLLATE=C name evset n=0 d old_umask rc i drop prune_end left
	local -a others=()
	if ! install -d -m 2750 -o root -g adm "$EVIDENCE_DIR" 2>/dev/null; then
		log "evidence: cannot create $EVIDENCE_DIR — restarting without it"
		return 0
	fi
	name=$(date -u +%Y%m%dT%H%M%SZ 2>/dev/null) || name=""
	if [ -z "$name" ]; then
		log "evidence: cannot get the time for the set name — restarting without it"
		return 0
	fi
	evset="$EVIDENCE_DIR/$name"
	while ! mkdir -m 2750 "$evset" 2>/dev/null; do
		if [ ! -e "$evset" ] || [ "$n" -ge 9 ]; then
			log "evidence: cannot create $evset — restarting without it"
			return 0
		fi
		n=$((n + 1))
		evset="$EVIDENCE_DIR/$name-$n"
	done
	old_umask=$(umask)
	umask 027
	rc=0
	timeout -k "$CMD_KILL" "$CMD_TIMEOUT" journalctl -b -u k3s.service --no-pager -n 5000 >"$evset/k3s-journal.txt" 2>&1 || rc=$?
	[ "$rc" -eq 0 ] || log "evidence: k3s-journal.txt not saved (rc=$rc)"
	for d in iptables-nft-save ip6tables-nft-save iptables-legacy-save ip6tables-legacy-save; do
		rc=0
		timeout -k "$CMD_KILL" "$CMD_TIMEOUT" "$d" >"$evset/$d.txt" 2>&1 || rc=$?
		[ "$rc" -eq 0 ] || log "evidence: $d.txt not saved (rc=$rc)"
	done
	umask "$old_umask"
	# The budget starts before the directory scan, so a slow scan leaves less time for removals.
	prune_end=$((SECONDS + CMD_TIMEOUT))
	# Keep the new set by name, not by sort position: after a clock change, older names can sort after it.
	# If the glob ends in `/`, `<name>/` sorts after `<name>-1/`.
	for d in "$EVIDENCE_DIR"/*; do
		[ -d "$d" ] || continue
		[[ ${d##*/} =~ ^[0-9]{8}T[0-9]{6}Z(-[1-9])?$ ]] || continue
		[ "$d" = "$evset" ] || others+=("$d")
	done
	drop=$((${#others[@]} - (EVIDENCE_KEEP - 1)))
	for ((i = 0; i < drop; i++)); do
		left=$((prune_end - SECONDS))
		if [ "$left" -le 0 ]; then
			log "evidence: pruning budget expired with sets still pending"
			break
		fi
		timeout -k "$CMD_KILL" "$left" rm -rf -- "${others[i]:?}" 2>/dev/null || log "evidence: cannot remove ${others[i]##*/}"
	done
	return 0
}

# k3s.service must exist + be active. This also makes the script a safe no-op off the CP (no k3s.service).
if ! systemctl is-active --quiet k3s.service; then
	log "k3s.service not active here — nothing to heal (no-op off the CP)."
	exit 0
fi

if [ ! -x "$PROBE" ]; then
	log "probe $PROBE missing/not executable — cannot verify; skipping."
	exit 0
fi

win=0 count=0 total=0 last=0
if [ -r "$STATE" ]; then
	read -r win count total last <"$STATE" 2>/dev/null || true
	win="${win:-0}" count="${count:-0}" total="${total:-0}" last="${last:-0}"
fi
now="$(date +%s)"

# Three-state probe contract: 0=healthy, 1=confirmed wedged, 2=unknown (could not probe).
prc=0
"$PROBE" >/dev/null 2>&1 || prc=$?
if [ "$prc" -eq 0 ]; then
	# Confirmed healthy → clear the wedge metric.
	emit_metric 0 "$total" 0
	exit 0
fi
if [ "$prc" -ne 1 ]; then
	# UNKNOWN (or any non-{0,1}) → could not confirm a wedge → do NOTHING: no restart, and do NOT
	# touch metrics (preserve any prior wedged/give-up so a real alert is not silently cleared).
	log "pod-netns probe returned UNKNOWN (rc=$prc) — skipping (no restart, metrics preserved)."
	exit 0
fi

log "ClusterIP DNAT WEDGED on $(hostname) (pod-netns probe)."

route_gate

# Roll the cap window if it has elapsed.
if [ "$((now - win))" -gt "$WINDOW" ]; then
	win="$now"
	count=0
fi

# Cap reached → give up, alert via metric, do NOT restart again.
if [ "$count" -ge "$MAX_RESTARTS" ]; then
	log "still wedged after ${count} k3s restart(s) in $((WINDOW / 60))min — giving up, NOT restarting. Deeper fault than the iptables-restore wedge; investigate."
	write_state "$win" "$count" "$total" "$last" || true
	emit_metric 1 "$total" 1
	exit 1
fi

# Cooldown → wait one cycle so the previous restart can settle.
if [ "$last" -ne 0 ] && [ "$((now - last))" -lt "$COOLDOWN" ]; then
	log "within ${COOLDOWN}s cooldown ($((now - last))s since last restart) — waiting a cycle."
	emit_metric 1 "$total" 0
	exit 1
fi

# After the cap and cooldown checks, so the second probe never hides a give-up or shortens a
# cooldown. Rejected: a second probe on every wedge, because if connectivity is intermittent, one
# connected sample would end the run without a restart.
if resync_stamp_fresh; then
	waited=0
	wait_ok=1
	# If phase H deletes the canary again during a wait, the re-read finds the newer request.
	while [ "$resync_age" -lt "$RESYNC_SETTLE" ] && [ "$waited" -lt "$RESYNC_WAIT_MAX" ]; do
		settle=$((RESYNC_SETTLE - resync_age))
		[ "$settle" -le $((RESYNC_WAIT_MAX - waited)) ] || settle=$((RESYNC_WAIT_MAX - waited))
		log "ufw-heal requested a kube-proxy resync ${resync_age} s ago — waiting ${settle} s for it."
		# If sleep fails, set -e would end the run before the restart checks.
		if ! sleep "$settle"; then
			wait_ok=0
			break
		fi
		waited=$((waited + settle))
		if ! resync_stamp_fresh; then
			resync_age=""
			break
		fi
	done
	if [ "$wait_ok" -eq 0 ]; then
		log "the wait failed — continuing to the usual restart checks."
	else
		log "probing once more before a restart (waited ${waited} s${resync_age:+, ufw-heal resync ${resync_age} s ago})."
		rprc=0
		"$PROBE" >/dev/null 2>&1 || rprc=$?
		if [ "$rprc" -eq 0 ]; then
			log "ClusterIP DNAT healthy on the second probe — no k3s restart."
			emit_metric 0 "$total" 0
			exit 0
		fi
		log "second probe rc=$rprc — continuing to the usual restart checks."
	fi
fi

# If the LAN loses its default route during the resync wait, skip the restart.
route_gate

# Save the incremented count before the restart, so a failed or timed-out restart still counts
# toward the cap. If the save fails, skip the restart: the next run can enforce the cap only from the
# state file.
if ! write_state "$win" "$((count + 1))" "$((total + 1))" "$(date +%s)"; then
	log "cannot save state to $STATE — skipping the k3s restart, so the restart cap still holds."
	emit_metric 1 "$total" 0
	exit 1
fi
count="$((count + 1))"
total="$((total + 1))"

save_evidence

# Heal: timeout-guarded `systemctl restart k3s` to rebuild kube-proxy chains from a clean slate.
log "restarting k3s (timeout ${RESTART_TIMEOUT}s) to rebuild kube-proxy chains."
rc=0
timeout "$RESTART_TIMEOUT" systemctl restart k3s.service || rc=$?
# If this save succeeds, the next run measures the cooldown from when systemctl returns or times out.
last="$(date +%s)"
write_state "$win" "$count" "$total" "$last" || true

if [ "$rc" -eq 0 ]; then
	sleep "$REPROBE_WAIT"
	rprc=0
	"$PROBE" >/dev/null 2>&1 || rprc=$?
	if [ "$rprc" -eq 0 ]; then
		log "ClusterIP DNAT recovered after k3s restart #${count} this window."
		emit_metric 0 "$total" 0
		exit 0
	fi
	# Only a CONFIRMED-healthy reprobe (rc=0) counts as recovered; rc 1 (still wedged) or 2 (unknown)
	# → leave wedged so the next cycle re-evaluates under the cap.
	log "not confirmed-healthy after k3s restart #${count} (probe rc=$rprc) — will re-evaluate next cycle."
	emit_metric 1 "$total" 0
	exit 1
fi

if [ "$rc" -eq 124 ]; then
	# `timeout` kills only the systemctl client; systemd keeps restarting k3s. The 2026-06-29 test
	# records a clean restart at 30-60s, so a restart past RESTART_TIMEOUT is a fault: log it and report wedged.
	log "k3s restart exceeded ${RESTART_TIMEOUT}s and was killed (timeout) — surfacing as wedged."
	emit_metric 1 "$total" 0
	exit 1
fi

log "k3s restart FAILED (rc=$rc)."
emit_metric 1 "$total" 0
exit 1
