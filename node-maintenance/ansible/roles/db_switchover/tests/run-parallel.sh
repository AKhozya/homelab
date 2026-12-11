#!/usr/bin/env bash
# Runs test-db-switchover.sh as up to N concurrent harness processes and reports one result.
# Usage: run-parallel.sh [-j N] [TEST...]. Without TEST it runs every registered test
# (`test-db-switchover.sh --list`). Each sweep (t_abort_sweep, t_signal_sweep) becomes N jobs, one
# per SWEEP_SHARD=k/N, and the sweep shards start first because they are the longest jobs. Each
# harness makes its own temp root, so the jobs share no files. Needs bash 5.2 (the harness does).
# Exit 0 only if every job printed its summary line, its status matches that line, and no check
# failed. See tests/fixtures/README.md for the options and the environment variables.
set -uo pipefail

if [ "${BASH_VERSINFO[0]:-0}" -lt 5 ] || { [ "${BASH_VERSINFO[0]}" -eq 5 ] && [ "${BASH_VERSINFO[1]:-0}" -lt 2 ]; }; then
  echo "run-parallel.sh needs bash 5.2 or later, not ${BASH_VERSION:-unknown}" >&2
  exit 2
fi
HERE="$(cd "$(dirname "$0")" && pwd)"
HARNESS=${RP_HARNESS:-$HERE/test-db-switchover.sh}
RUN_BASH=${RP_BASH:-$BASH}
unset SWEEP_SHARD

usage() {
  echo "usage: run-parallel.sh [-j N] [TEST...]" >&2
  exit 2
}

n=''
while (($#)); do
  case $1 in
  -j)
    (($# >= 2)) || usage
    n=$2
    shift 2
    ;;
  -h | --help) usage ;;
  --)
    shift
    break
    ;;
  -*) usage ;;
  *) break ;;
  esac
done
if [[ -z $n ]]; then n=$(getconf _NPROCESSORS_ONLN 2>/dev/null) || n=''; fi
if [[ ! $n =~ ^[1-9][0-9]{0,3}$ ]]; then
  echo "run-parallel.sh: -j wants a whole number from 1 to 9999, not '$n'" >&2
  exit 2
fi

if ! out=$(mktemp -d); then
  echo "run-parallel.sh: mktemp -d failed" >&2
  exit 2
fi
# A failed sweep run's copy stays beside the job logs, unless the caller chose another place.
if [[ -z ${SW_KEEP_DIR:-} ]]; then export SW_KEEP_DIR="$out/keep"; fi
if (($#)); then
  tests=("$@")
else
  # A listing that fails after a valid prefix would schedule only that prefix, so its status counts.
  "$RUN_BASH" "$HARNESS" --list >"$out/list" 2>"$out/list.err" </dev/null
  rc=$?
  if ((rc != 0)); then
    echo "run-parallel.sh: $HARNESS --list exited $rc; see $out/list.err" >&2
    exit 2
  fi
  mapfile -t tests <"$out/list"
  if ((${#tests[@]} == 0)); then
    echo "run-parallel.sh: $HARNESS --list gave no test names" >&2
    exit 2
  fi
fi

# A job is its test name plus a shard, empty for a test that is not a sweep.
names=() shards=()
for t in "${tests[@]}"; do
  if [[ $t == t_abort_sweep || $t == t_signal_sweep ]]; then
    for ((k = 0; k < n; k++)); do
      names+=("$t")
      shards+=("$k/$n")
    done
  fi
done
for t in "${tests[@]}"; do
  if [[ $t != t_abort_sweep && $t != t_signal_sweep ]]; then
    names+=("$t")
    shards+=('')
  fi
done

declare -A job_of=()
rcs=()
running=0

# term_jobs sends TERM, then CONT, through its job spec to every job that `jobs -l` lists, then
# waits for them. So it also reaches a job started but not yet in job_of, and never a PID that bash
# has reaped. A stopped job keeps a TERM pending until it gets CONT, and `jobs -l` lists it as
# Running, because the runner has no job control (bash 5.2.21 and 5.3.20). The listing comes from a command substitution, which lists this shell's running jobs and
# writes no file, so a full or read-only log directory cannot hide a job. A harness ended by TERM
# runs its EXIT trap, which ends its own jobs.
term_jobs() {
  local rest
  rest=$(jobs -l)
  while [[ -n $rest ]]; do
    if [[ $rest =~ ^\[([0-9]+)\] ]]; then
      kill -TERM "%${BASH_REMATCH[1]}" 2>/dev/null
      kill -CONT "%${BASH_REMATCH[1]}" 2>/dev/null
    fi
    if [[ $rest == *$'\n'* ]]; then rest=${rest#*$'\n'}; else rest=''; fi
  done
  wait
}
stop_jobs() {
  trap '' INT TERM
  term_jobs
  echo "run-parallel.sh: interrupted; partial logs in $out" >&2
  exit 130
}
trap stop_jobs INT TERM

label() {
  if [[ -n ${shards[$1]} ]]; then echo "${names[$1]} (shard ${shards[$1]})"; else echo "${names[$1]}"; fi
}
# reap_one collects the job that `wait -n` names, then every job in job_of that `jobs -rp` no
# longer lists as running, with a plain wait on its PID. Bash can drop a job that a signal ended,
# so that no later `wait -n` names it: on 5.2.21 when a `wait -n` returns another job, and on
# 5.2.21 and 5.3.20 when the job dies while the runner waits for a foreground command. A plain
# wait on the PID still returns the status that bash saved (README, "reap"). wait -n unsets p if
# it names no job. If it names no job, returns 127 (no child) and the call collects no job, the
# jobs counted in running are lost: the runner ends every job still listed, launches no more and
# reports. A helper job that a launch hook starts can exit 127 too; `wait -n` names it.
reap_one() {
  local p='' rc l got=0 named=0
  local -A live=()
  wait -n -p p
  rc=$?
  if [[ -n ${p:-} ]]; then named=1; fi
  if [[ -n ${p:-} && -n ${job_of[$p]+set} ]]; then
    rcs[${job_of[$p]}]=$rc
    unset 'job_of[$p]'
    running=$((running - 1))
    got=1
  fi
  l=$(jobs -rp)
  for p in $l; do live[$p]=1; done
  for p in "${!job_of[@]}"; do
    if [[ -z ${live[$p]:-} ]]; then
      wait "$p"
      rcs[${job_of[$p]}]=$?
      unset 'job_of[$p]'
      running=$((running - 1))
      got=1
    fi
  done
  if ((named == 0 && rc == 127 && got == 0)); then
    echo "PROBLEM: wait -n found no child (status 127) while $running jobs ran, and no job was collected"
    term_jobs
    lost=1 running=0
  fi
}

lost=0
t0=$SECONDS
for i in "${!names[@]}"; do
  while ((running >= n && lost == 0)); do reap_one; done
  if ((lost)); then break; fi
  if [[ -n ${shards[$i]} ]]; then
    SWEEP_SHARD=${shards[$i]} "$RUN_BASH" "$HARNESS" "${names[$i]}" >"$out/$i.log" 2>&1 </dev/null &
  else
    "$RUN_BASH" "$HARNESS" "${names[$i]}" >"$out/$i.log" 2>&1 </dev/null &
  fi
  launched=$!
  # RP_LAUNCH_HOOK: test only. The hook can start a job and so change $!, so $! is saved first.
  eval "${RP_LAUNCH_HOOK:-}"
  job_of[$launched]=$i
  running=$((running + 1))
done
while ((running > 0)); do reap_one; done

passed=0 failed=0 problems=0
for i in "${!names[@]}"; do
  line=$(grep -E '^---- [0-9]+ passed, [0-9]+ failed ----$' "$out/$i.log" 2>/dev/null | tail -n 1)
  if [[ -z $line ]]; then
    echo "PROBLEM: $(label "$i"): no summary line (status ${rcs[$i]-unknown}); log $out/$i.log"
    problems=$((problems + 1))
    continue
  fi
  read -r _ p _ f _ <<<"$line"
  passed=$((passed + p)) failed=$((failed + f))
  # The harness exits 0 if no check failed and 1 otherwise; any other status is unexplained.
  if { ((f == 0)) && [[ ${rcs[$i]-unknown} != 0 ]]; } || { ((f > 0)) && [[ ${rcs[$i]-unknown} != 1 ]]; }; then
    echo "PROBLEM: $(label "$i"): status ${rcs[$i]-unknown} with $f failed; log $out/$i.log"
    problems=$((problems + 1))
  fi
  if ((f > 0)); then
    echo "== $(label "$i"): $f failed; log $out/$i.log"
    grep '^FAIL' "$out/$i.log"
  fi
done
echo "run-parallel.sh: ${#names[@]} jobs, -j $n, $((SECONDS - t0)) s, $problems problem jobs; logs in $out"
echo "---- $passed passed, $failed failed ----"
((failed == 0 && problems == 0 && lost == 0))
