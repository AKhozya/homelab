# shellcheck shell=bash
# Shared helpers for the node-maintenance scripts, installed by base_config as
# /usr/local/lib/node-maintenance/node-script-lib.sh. Sourced, never run.
#
# Only function definitions and the UFW_* paths. A caller sources this file inside an `if`, where
# errexit is off, so any other top-level command here could fail unnoticed
# (lib/tests/test-node-script-lib.sh fails the build if one appears).

# Reads stdin into a temp file beside PATH, sets MODE, then renames it over PATH. The temp
# name does not end in .prom, so node-exporter never reads a half-written file. If any step
# fails it reads the rest of stdin (so the writer upstream gets no SIGPIPE under pipefail),
# removes the temp file, leaves PATH as it was, and returns 1.
_nsl_atomic_write() { # PATH MODE
	local path=$1 mode=$2 tmp
	if ! tmp="$(mktemp "${path}.XXXXXX")"; then
		cat >/dev/null
		return 1
	fi
	if ! cat >"$tmp"; then
		cat >/dev/null
		rm -f "$tmp"
		return 1
	fi
	if ! chmod "$mode" "$tmp" || ! mv -f "$tmp" "$path"; then
		rm -f "$tmp"
		return 1
	fi
}

# A node-exporter textfile metric: mode 0644, because node-exporter scrapes as a non-root user.
# Returns 1 on failure; the heal watchdogs call it with `|| true` so a full disk never stops them.
textfile_write() { # PATH < metric text
	_nsl_atomic_write "$1" 0644
}

# A watchdog state file ("field field ..." on one line), mode 0600 as mktemp creates it.
# Returns 1 if the write fails. A watchdog saves its restart count before it acts and skips the
# action on 1, because a count it cannot save cannot enforce the restart cap.
state_write() { # PATH FIELD...
	local path=$1
	shift
	local IFS=' '
	printf '%s\n' "$*" | _nsl_atomic_write "$path" 0600
}

# sha256 of the ufw/ufw6 chain declarations and rules only. kube-router and kube-proxy rewrite
# the kube-* chains all the time, so a whole-ruleset hash never settles on a worker.
# The caller sets IPTABLES_SAVE and IP6TABLES_SAVE.
ufw_chains_hash() {
	: "${IPTABLES_SAVE:?set by the caller}" "${IP6TABLES_SAVE:?set by the caller}"
	{
		"$IPTABLES_SAVE" 2>/dev/null | grep -E '^:ufw-|^-A ufw-' || true
		"$IP6TABLES_SAVE" 2>/dev/null | grep -E '^:ufw6-|^-A ufw6-' || true
	} | sha256sum | awk '{print $1}'
}

# The two files below are in /run, so a boot clears them.
UFW_REPAIR_LOCK="${UFW_REPAIR_LOCK:-/run/ufw-repair.lock}"
# This file exists from the moment a chain is created or a reload starts until a reload succeeds, so
# an interrupted repair, or an empty chain that could not be deleted, is never taken for a healthy
# firewall. It holds the uptime in seconds of the last failed reload, or 0 if none failed yet.
UFW_RELOAD_DUE="${UFW_RELOAD_DUE:-/run/ufw-reload-due}"

# ufw_repair_lock SECONDS: waits for the lock that every script takes before it creates chains,
# reloads UFW or flushes it. The caller holds it on fd 8 until it exits or closes the fd. Mode 0600:
# if any account could open the file, any account could block every repair.
# Returns 1 if another repair still holds the lock, and 2 if the file cannot be opened or locked.
ufw_repair_lock() {
	(umask 077 && : >>"$UFW_REPAIR_LOCK") 2>/dev/null || return 2
	exec 8>>"$UFW_REPAIR_LOCK" || return 2
	flock -w "$1" 8 || return $(($? == 1 ? 1 : 2))
}

# Reloads UFW and leaves its output in UFW_RELOAD_OUT. Returns 0 only if UFW reloaded: with
# ENABLED=no it skips the reload and still exits 0. A failed reload itself writes ENABLED=no, so this
# function writes ENABLED=yes back; else every later reload skips, and UFW stays off after a boot.
# The caller sets UFW_BIN and UFW_CONF.
ufw_reload() {
	local up _
	[ -e "$UFW_RELOAD_DUE" ] || echo 0 >"$UFW_RELOAD_DUE"
	if UFW_RELOAD_OUT="$("$UFW_BIN" reload 2>&1)" &&
		! grep -qi 'skipping reload\|not enabled' <<<"$UFW_RELOAD_OUT"; then
		rm -f "$UFW_RELOAD_DUE"
		return 0
	fi
	read -r up _ </proc/uptime
	echo "${up%.*}" >"$UFW_RELOAD_DUE"
	ufw_pin_enabled
	return 1
}

ufw_pin_enabled() {
	grep -q '^ENABLED=yes' "$UFW_CONF" 2>/dev/null || sed -i 's/^ENABLED=.*/ENABLED=yes/' "$UFW_CONF"
}

# Creates each chain that UFW's rule files declare and the kernel lacks, and prints one
# "<iptables binary> <chain>" line for it. iptables exits 1 for a missing chain. Any other failure,
# such as a busy lock, says nothing about the chain, so this function skips it. Returns 1 if it left
# a missing chain alone because it could not write UFW_RELOAD_DUE.
# The new chain is empty: it filters nothing, but passes every check that only lists it. If this
# function prints a line, the caller must call ufw_reload, and if that fails, pass the lines to
# ufw_drop_created_chains.
# The caller sets IPTABLES and IP6TABLES. UFW_RULES_DIR lets the offline tests use their own files.
ufw_create_missing_chains() {
	: "${IPTABLES:?set by the caller}" "${IP6TABLES:?set by the caller}"
	local dir=${UFW_RULES_DIR:-/etc/ufw} v bin chain rc failed=0
	for v in "" 6; do
		bin=$IPTABLES
		[ -z "$v" ] || bin=$IP6TABLES
		while read -r chain; do
			rc=0
			"$bin" -L "$chain" -n >/dev/null 2>&1 || rc=$?
			[ "$rc" -eq 1 ] || continue
			# Without the file, the new chain could hide the fault that the missing one shows.
			if [ ! -e "$UFW_RELOAD_DUE" ] && ! echo 0 >"$UFW_RELOAD_DUE"; then
				echo "cannot write $UFW_RELOAD_DUE, so $chain stays missing" >&2
				failed=1
				continue
			fi
			"$bin" -N "$chain" || true
			echo "$bin $chain"
		done < <(cat "$dir/before$v.rules" "$dir/after$v.rules" "$dir/user$v.rules" 2>/dev/null |
			sed -n "s/^:\(ufw$v-[A-Za-z0-9_-]*\).*/\1/p")
	done
	return "$failed"
}

# Deletes the chains named on stdin, in the format above. -X refuses a chain that holds a rule or
# that a rule jumps to, so a chain that UFW has refilled stays. If another failure keeps an empty
# chain in place, UFW_RELOAD_DUE still exists, and the watchdog reloads later.
ufw_drop_created_chains() {
	local bin chain
	while read -r bin chain; do
		[ -n "$chain" ] || continue
		"$bin" -X "$chain" >/dev/null 2>&1 || true
	done
}
