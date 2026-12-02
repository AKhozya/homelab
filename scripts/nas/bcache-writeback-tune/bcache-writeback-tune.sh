#!/bin/sh
# sysfs resets the pool's bcache writeback values at boot, and ZettOS never sets
# them, so a timer runs this script. README.md.
set -eu

pool="${BCACHE_TUNE_POOL:-/zettos/pool/1}"  # override only for tests
percent=1          # dirty-data target: 1% of the cache (9.3 GB on 1 TB). Not a cap
rate_minimum=8192  # 512-byte sectors/s = 4 MiB/s minimum requested flush rate

die() { echo "ERROR: $*" >&2; exit 2; }

# Prints the bcache sysfs dir of the pool, or nothing if the pool is absent,
# not mounted or not on a whole bcache device. Any probe error exits 2.
pool_dir() {
	[ -d "$pool" ] || return 0
	rc=0
	mountpoint -q "$pool" || rc=$?
	[ "$rc" -eq 32 ] && return 0
	[ "$rc" -eq 0 ] || die "mountpoint $pool exited $rc"
	# ZettOS stacks a tmpfs and the pool on this path. findmnt lists the visible mount last.
	src="$(findmnt -rno SOURCE --mountpoint "$pool")" || die "findmnt $pool failed"
	src="$(printf '%s\n' "$src" | tail -1)"
	n="${src#/dev/bcache}"
	[ "$n" != "$src" ] || return 0
	case "$n" in '' | *[!0-9]*) return 0 ;; esac
	d="/sys/block/bcache$n/bcache"
	[ -f "$d/writeback_percent" ] || die "$src has no $d/writeback_percent"
	echo "$d"
}

read_value() {
	cat "$1" || die "cannot read $1"
}

set_value() { # dir name value
	cur="$(read_value "$1/$2")" || return 2
	[ "$cur" = "$3" ] && return 0
	echo "$3" >"$1/$2" || return 1
	logger -t bcache-writeback-tune "$1/$2: $cur -> $3" || true
}

case "${1:-apply}" in
apply)
	d="$(pool_dir)"
	[ -n "$d" ] || { echo "$pool is not on bcache; nothing to do"; exit 0; }
	set_value "$d" writeback_percent "$percent" || die "cannot set writeback_percent"
	set_value "$d" writeback_rate_minimum "$rate_minimum" || die "cannot set writeback_rate_minimum"
	;;
check)
	d="$(pool_dir)"
	timer="$(systemctl is-active bcache-writeback-tune.timer)" || [ -n "$timer" ] || die "systemctl is-active failed"
	boot="$(systemctl is-enabled bcache-writeback-tune.timer)" || [ -n "$boot" ] || die "systemctl is-enabled failed"
	result="$(systemctl show -p Result --value bcache-writeback-tune.service)" || die "systemctl show failed"
	head="timer=$timer boot=$boot result=$result"
	[ -n "$d" ] || { echo "$head; $pool is not on bcache"; exit 1; }
	cache="$(read_value "$d/state")"
	case "$cache" in clean | dirty) ;; *) echo "$head cache=$cache"; exit 1 ;; esac
	pct="$(read_value "$d/writeback_percent")"
	min="$(read_value "$d/writeback_rate_minimum")"
	dirty="$(read_value "$d/dirty_data")"
	echo "$head cache=$cache dirty_data=$dirty writeback_percent=$pct writeback_rate_minimum=$min"
	[ "$timer" = active ] && [ "$boot" = enabled ] && [ "$result" = success ] && [ "$pct" = "$percent" ] && [ "$min" = "$rate_minimum" ] && exit 0
	exit 1
	;;
*) die "unknown mode '$1' (apply, check)" ;;
esac
