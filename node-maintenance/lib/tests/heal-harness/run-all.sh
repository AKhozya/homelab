#!/usr/bin/env bash
# Whole-script regression harness for the node heal, firewall and security-scan scripts.
#   run-all.sh record [NAME...]   run scenarios and save their outputs as fixtures
#   run-all.sh check  [NAME...]   run scenarios and diff each output against its fixture
# A run of every scenario (no NAME) then lists each call of a shared helper (write_state,
# emit_metric, ufw_chains_hash, state_write, textfile_write) that no scenario executed.
# NAME is a scenario file name without .sh; no NAME means every scenario.
# Each scenario runs in a fresh privileged archlinux container under the local Docker (Rancher
# Desktop). The output is the script's exit code, stdout, stderr, every .prom file, the state
# files the scenario names, a listing of files left behind, and the ordered log of stubbed calls.
# HARNESS_JOBS scenarios run at once. The default of 2 leaves resources for other work on the Mac.
# Exit: 0 all equal (check) or recorded; 1 a difference; 2 usage or Docker error, or a failed comparison.
set -euo pipefail

IMAGE="archlinux:base-20260927.0.600689"
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(git -C "$HERE" rev-parse --show-toplevel)"
mode="${1:-}"
case "$mode" in record | check) shift ;; *)
	echo "usage: $0 record|check [NAME...]" >&2
	exit 2
	;;
esac
docker info >/dev/null 2>&1 || {
	echo "docker is not running (start Rancher Desktop)" >&2
	exit 2
}

full=0
mapfile -t all < <(cd "$HERE/scenarios" && ls -- *.sh | sed 's/\.sh$//')
wait "$!" || exit
if [ "$#" -eq 0 ]; then
	full=1
	set -- "${all[@]}"
fi

jobs_max="${HARNESS_JOBS:-2}"
[[ $jobs_max =~ ^[1-9][0-9]?$ ]] || {
	echo "HARNESS_JOBS must be a number from 1 to 99" >&2
	exit 2
}

# Two runs of one scenario would write the same folders at the same time. Only the exact names pass,
# because "./x" names the same folder, and so does "X" if the disk ignores case.
declare -A uses
for name in "${all[@]}"; do uses["=$name"]=0; done
for name in "$@"; do
	if [ "${uses["=$name"]-1}" -ne 0 ]; then
		printf 'not a scenario, or named twice: %q\n' "$name" >&2
		exit 2
	fi
	uses["=$name"]=1
done

work="$(mktemp -d)"
# After an interrupt, a scenario still in the background could record a fixture from a deleted folder. So
# stop them all before the delete. Their containers can run on for a few seconds, and --rm removes them.
cleanup() {
	local pids
	pids="$(jobs -p)"
	# shellcheck disable=SC2086 # one process id per word
	[ -z "$pids" ] || kill $pids 2>/dev/null || true
	wait
	rm -rf "$work"
}
trap cleanup EXIT

# run_one NAME returns 0 for a match or a recording, 1 for a difference, and 2 if it cannot run, compare
# or save the scenario.
run_one() {
	local name="$1" out="$work/out/$1" rc=0
	mkdir -p "$out" "$work/trace/$name" || return 2
	if ! docker run --rm --privileged --platform linux/amd64 \
		-v "$REPO:/repo:ro" -v "$HERE:/harness-src:ro" -v "$out:/out" -v "$work/trace/$name:/trace" \
		"$IMAGE" bash /harness-src/in-container.sh "/harness-src/scenarios/$name.sh"; then
		echo "ERROR $name: the container run failed"
		return 2
	fi
	# Git keeps no empty directory, so a fresh checkout has none in its fixtures either.
	find "$out" -mindepth 1 -depth -type d -empty -exec rmdir {} + || return 2
	if [ "$mode" = record ]; then
		# An interrupt between rm and cp would lose the fixture. cleanup waits for this process.
		trap '' INT TERM
		{ rm -rf "$HERE/fixtures/$name" && mkdir -p "$HERE/fixtures" && cp -R "$out" "$HERE/fixtures/$name"; } || return 2
		echo "RECORDED $name (rc=$(cat "$out/rc"))"
	else
		diff -r "$HERE/fixtures/$name" "$out" >"$work/$name.diff" || rc=$?
		case "$rc" in
		0) echo "SAME     $name" ;;
		1) echo "DIFFERS  $name" ;;
		*)
			echo "ERROR $name: diff could not compare with the recorded result"
			rc=2
			;;
		esac
		cat "$work/$name.diff"
		return "$rc"
	fi
}

# report: print each finished scenario once, whole, and keep the worst result in status.
status=0
report() {
	local f name rc
	for f in "$work"/done/*; do
		[ -e "$f" ] || continue
		name="${f##*/}"
		rc="$(cat "$f")"
		cat "$work/log/$name"
		[ "$rc" -le "$status" ] || status="$rc"
		rm "$f"
		reported=$((reported + 1))
	done
}

started=0
reported=0
mkdir "$work/done" "$work/log"
for name in "$@"; do
	while [ $((started - reported)) -ge "$jobs_max" ]; do
		# 127 means that no job is left: one ended without a result, and the count below reports it.
		wait -n || [ $? -ne 127 ] || break
		report
	done
	{
		rc=0
		run_one "$name" >"$work/log/$name" 2>&1 </dev/null || rc=$?
		# The rename makes the result appear whole.
		echo "$rc" >"$work/log/$name.rc" && mv "$work/log/$name.rc" "$work/done/$name"
	} &
	started=$((started + 1))
done
wait
report
if [ "$reported" -ne "$#" ]; then
	echo "ERROR: $reported of $# scenarios gave a result" >&2
	status=2
fi
# Call-site coverage: a helper call line counts as covered if any scenario of its script traced it.
# Only a full run can judge coverage; a subset leaves other branches untraced by design.
[ "$full" -eq 1 ] || exit "$status"
scripts=()
for name in "$@"; do scripts+=("$(sed -n 's/^SCRIPT=//p' "$HERE/scenarios/$name.sh")"); done
mapfile -t scripts < <(printf '%s\n' "${scripts[@]}" | sort -u)
wait "$!" || exit
for s in "${scripts[@]}"; do
	base="${s##*/}"
	cat "$work"/trace/*/xtrace 2>/dev/null | sed -n "s/^+*${base}:\([0-9]*\): .*/\1/p" | sort -u >"$work/covered"
	{ grep -nE '(write_state|emit_metric|ufw_chains_hash|state_write|textfile_write)\b' "$REPO/$s" || true; } |
		{ grep -vE '^[0-9]+:[[:space:]]*(#|(write_state|emit_metric|ufw_chains_hash)\(\))' || true; } | cut -d: -f1 |
		while read -r line; do
			grep -qx "$line" "$work/covered" || echo "UNCOVERED $s:$line: $(sed -n "${line}p" "$REPO/$s" | sed 's/^[[:space:]]*//')"
		done
done | tee "$work/uncovered"
[ -s "$work/uncovered" ] && [ "$status" -eq 0 ] && status=1
exit "$status"
