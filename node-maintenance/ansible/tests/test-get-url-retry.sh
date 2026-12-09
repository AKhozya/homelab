#!/usr/bin/env bash
# Offline check of tasks/get-url-retry.yml against fake-release-server.py.
# Needs ansible-playbook and python3. The test starts a local HTTP server and needs no internet
# access, inventory or cluster.
# Run: bash node-maintenance/ansible/tests/test-get-url-retry.sh
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
TMP="$(mktemp -d)"
server_pid=""
stop_server() {
	if [ -n "$server_pid" ]; then
		kill "$server_pid" 2>/dev/null || true
		wait "$server_pid" 2>/dev/null || true
		server_pid=""
	fi
}
cleanup() {
	stop_server
	rm -rf "$TMP"
}
trap cleanup EXIT

failed=0
fail() {
	echo "FAIL: $case_name: $*"
	failed=$((failed + 1))
}

# Seconds before the first retry. "default" leaves get_url_retry_base_delay unset, so the helper's
# own default (5) applies.
base=1

# run_case <name> <fail count> <sums|asset> <ok|fail> <attempts> <present|absent> [ansible-playbook args]
#   fail count, sums|asset: how many signed requests for that file answer 618 before it succeeds
#   attempts:   requests the helper must make to the unsigned checksum URL; each attempt makes one
#   present:    whether the downloaded file must exist afterwards, with the server's bytes
# If $TMP/<name>/asset.bin exists before the call, the case starts with a cached download.
run_case() {
	case_name=$1
	local fails=$2 target=$3 want=$4 want_attempts=$5 want_file=$6
	shift 6
	local dir="$TMP/$case_name"
	mkdir -p "$dir"

	python3 -I "$HERE/fake-release-server.py" "$fails" "$target" "$dir/requests" "$dir/port" &
	server_pid=$!
	for _ in $(seq 50); do
		[ -s "$dir/port" ] && break
		sleep 0.1
	done
	if [ ! -s "$dir/port" ]; then
		stop_server
		fail "fake server did not start"
		return
	fi

	local want_base=$base
	if [ "$base" = default ]; then
		want_base=5
	else
		set -- "$@" -e "get_url_retry_base_delay=$base"
	fi

	local rc=0
	ANSIBLE_LOCALHOST_WARNING=False ANSIBLE_INVENTORY_UNPARSED_WARNING=False ANSIBLE_NOCOLOR=1 \
		ansible-playbook -i localhost, "$HERE/get-url-retry-test.yml" "$@" \
		-e "port=$(cat "$dir/port")" -e "dest=$dir/asset.bin" \
		-e "owner=$(id -un)" -e "group=$(id -gn)" >"$dir/out" 2>&1 || rc=$?
	stop_server

	if [ "$want" = ok ] && [ "$rc" -ne 0 ]; then
		fail "ansible-playbook exited $rc"
		tail -n 20 "$dir/out"
	fi
	if [ "$want" = fail ]; then
		[ "$rc" -ne 0 ] || fail "ansible-playbook succeeded"
		grep -q '^TASK \[Download failed after 4 attempts: asset.bin\]' "$dir/out" ||
			fail "the final failure task did not run"
		# The alert reads the last fatal line, so it must carry GitHub's message, not a generic one.
		local last_fatal
		last_fatal=$(grep -E '^fatal:' "$dir/out" | tail -n 1 || true)
		grep -q 'HTTP Error 618: jwt:expired' <<<"$last_fatal" ||
			fail "the last fatal line lacks the 618 message"
	fi

	local attempts
	attempts=$(grep -c ' GET /sums.txt$' "$dir/requests" || true)
	[ "$attempts" -eq "$want_attempts" ] || fail "$attempts attempts, want $want_attempts"

	# The task header gives the planned delay. Request timestamps give the minimum spacing check.
	local waits
	waits=$(awk '/^TASK \[Wait before the retry \(seconds\): / { planned = $0
		sub(/^TASK \[Wait before the retry \(seconds\): /, "", planned); sub(/\].*/, "", planned)
		getline; if ($0 ~ /^ok: /) print planned }' "$dir/out")
	local n=0 planned want_wait
	for planned in $waits; do
		n=$((n + 1))
		want_wait=$((want_base * 2 ** (n - 1)))
		[ "$planned" = "$want_wait" ] || fail "retry $n planned ${planned}s, want ${want_wait}s"
	done
	[ "$n" -eq $((want_attempts - 1)) ] || fail "$n waits, want $((want_attempts - 1))"

	# Each retry's request to the unsigned URL must come after its wait.
	local early
	early=$(awk -v base="$want_base" '/ GET \/sums.txt$/ {
		if (n++) { want = base * 2 ^ (n - 2); if ($1 - prev < want) printf "retry %d came %.2fs after the last attempt; ", n - 1, $1 - prev }
		prev = $1 }' "$dir/requests")
	[ -z "$early" ] || fail "$early"

	if [ "$want_file" = present ]; then
		printf 'fake release asset\n' | cmp -s - "$dir/asset.bin" ||
			fail "the downloaded file is missing or wrong"
	else
		[ ! -e "$dir/asset.bin" ] || fail "the file exists"
	fi
	echo "ran: $case_name"
}

# The header check reads the planned delay from the task name, so wait_for must use that value.
case_name=static
grep -qxF '        timeout: "{{ _get_url_retry_wait }}"' "$HERE/../tasks/get-url-attempt.yml" ||
	fail "wait_for.timeout is not exactly _get_url_retry_wait"

run_case first-try 0 sums ok 1 present
run_case two-618s 2 sums ok 3 present
run_case all-618s 4 sums fail 4 absent
run_case check-mode 1 sums ok 2 absent --check
run_case second-call 0 sums ok 1 present -e second=true
[ -f "$TMP/second-call/asset.bin.second" ] || fail "the second call downloaded nothing"

# The checksum succeeds and the archive download gets the 618. The retry must request the
# unsigned archive URL again.
run_case asset-618 1 asset ok 2 present
archive_requests=$(grep -c ' GET /asset.bin$' "$TMP/asset-618/requests" || true)
[ "$archive_requests" -eq 2 ] || fail "$archive_requests requests for the unsigned archive URL, want 2"

# The 2026-12-01 failure: the archive was cached, and only the checksum fetch got the 618.
case_name=cached
mkdir -p "$TMP/cached"
printf 'fake release asset\n' >"$TMP/cached/asset.bin"
run_case cached 1 sums ok 2 present
grep -qE '^localhost +: .* changed=0 ' "$TMP/cached/out" || fail "a cached download reported a change"

base=default
run_case default-delay 1 sums ok 2 present

[ "$failed" -eq 0 ] || {
	echo "$failed check(s) failed"
	exit 1
}
echo "all get-url-retry cases passed"
