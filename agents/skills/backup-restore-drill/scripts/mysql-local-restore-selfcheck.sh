#!/usr/bin/env bash
# Test mysql-local-restore.sh against a stub `docker`. It starts no container.
# Its small work folder stays in TMPDIR.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
# In the chezmoi source tree the file name has the prefix `executable_`.
SCRIPT="$HERE/mysql-local-restore.sh"
[ -f "$SCRIPT" ] || SCRIPT="$HERE/executable_mysql-local-restore.sh"

WORK=$(mktemp -d)
# The special characters prove that the printed commands quote the socket path.
export HOME="$WORK/home (dir)"
D="$WORK/two dumps"
mkdir "$HOME" "$WORK/bin" "$D" "$WORK/one" "$WORK/empty"
echo 'good-a' >"$D/a.sql"
echo 'good-b' >"$D/b.sql"
echo 'good-a' >"$WORK/one/a.sql"
# The real archive holds this file beside the dumps.
echo 'not a dump' | tee "$D/MANIFEST.txt" >"$WORK/empty/MANIFEST.txt"

# The `|` keeps the arguments apart: `mysql -e "CREATE DATABASE" a` must not pass for one statement.
cat >"$WORK/bin/docker" <<'STUB'
#!/usr/bin/env bash
[ "$1 $2" = "--host unix://$HOME/.rd/docker.sock" ] || echo "NOT THE LOCAL SOCKET" >>"$LOG"
shift 2
IFS='|'
case "$*" in
"exec|-i|"*)
  data=$(cat)
  echo "$* < $data" >>"$LOG"
  [ "$data" != "${BAD_DATA:-none}" ] || { echo "stub: load error" >&2 && exit 1; }
  ;;
*)
  echo "$*" >>"$LOG"
  case "$*" in
  "run|"*) [ "${RUN_RC:-0}" -eq 0 ] || { echo "stub: run error" >&2 && exit "$RUN_RC"; } ;;
  *"|ping") [ "$(grep -c '|ping$' "$LOG")" -ge "${UP_AFTER:-1}" ] ;;
  *"CREATE DATABASE"*) [[ "$*" != *"\`${BAD_CREATE:-none}\`"* ]] ;;
  esac
  ;;
esac
STUB
cat >"$WORK/bin/sleep" <<'STUB'
#!/usr/bin/env bash
echo "$1" >>"$LOG.sleeps"
STUB
chmod +x "$WORK/bin/docker" "$WORK/bin/sleep"

pass=0 fail=0
# same <name> <expected> <actual>
same() {
  if [ "$2" = "$3" ]; then
    pass=$((pass + 1))
    echo "ok   $1"
  else
    fail=$((fail + 1))
    printf 'FAIL %s\n--- expected\n%s\n--- got\n%s\n' "$1" "$2" "$3"
  fi
}
# run [VAR=value ...] -- [script argument ...]: sets rc, out and calls
run() {
  local vars=()
  while [ "$1" != -- ]; do
    vars+=("$1")
    shift
  done
  shift
  export LOG="$WORK/log"
  : >"$LOG"
  : >"$LOG.sleeps"
  rc=0
  out=$(env PATH="$WORK/bin:$PATH" "${vars[@]}" bash "$SCRIPT" "$@" 2>&1) || rc=$?
  calls=$(cat "$LOG")
}

PING='exec|drill-mysql|mysqladmin|-h127.0.0.1|-uroot|ping'
START="run|-d|--rm|--network|none|--name|drill-mysql|-e|MYSQL_ALLOW_EMPTY_PASSWORD=yes|img:1
$PING"
create() { echo "exec|drill-mysql|mysql|-uroot|-e|CREATE DATABASE \`$1\`"; }
load() { echo "exec|-i|drill-mysql|mysql|-uroot|$1 < good-$1"; }
printf -v CLIENT 'docker --host %q' "unix://$WORK"
CLIENT+='/home\ \(dir\)/.rd/docker.sock'
HELP="Read the data:   $CLIENT exec drill-mysql mysql -uroot <database> -e '<query>'
Delete the data: $CLIENT stop drill-mysql"
BOTH="$START
$(create a)
$(load a)
$(create b)
$(load b)"

run DOCKER_CONTEXT=remote -- img:1 "$D"
same "restores each dump into its own database, on the local Docker" "$BOTH" "$calls"
same "reports each database and how to read and delete the data" "$HELP
[PASS] a
[PASS] b" "$out"
same "exits 0 if each restore passes" 0 "$rc"

run DOCKER_HOST=ssh://remote -- img:1 "$WORK/one"
same "restores a folder with one dump" "0 $START
$(create a)
$(load a)" "$rc $calls"

run UP_AFTER=5 -- img:1 "$D"
same "waits until the server answers, and no longer" "0 5" "$rc $(grep -cxF "$PING" "$LOG")"

run UP_AFTER=999 -- img:1 "$D"
same "stops if the server never answers" \
  "1 ERROR: MySQL did not start in 2 minutes. Read: $CLIENT logs drill-mysql" "$rc $out"
same "waits two minutes, as the message says" 120 "$(awk '{s += $1} END {print s}' "$LOG.sleeps")"

run BAD_DATA=good-a -- img:1 "$D"
same "restores the other dump after a failed load" "1 $BOTH" "$rc $calls"
same "names a failed load and shows its error" "$HELP
stub: load error
[FAIL] a
[PASS] b
RESTORE FAILED: a" "$out"

run BAD_CREATE=a -- img:1 "$D"
same "does not load a dump if it cannot create its database" "1 $START
$(create a)
$(create b)
$(load b)" "$rc $calls"

run BAD_CREATE=a BAD_DATA=good-b -- img:1 "$D"
same "names each dump that fails" "1 RESTORE FAILED: a b" "$rc ${out##*$'\n'}"

run RUN_RC=125 -- img:1 "$D"
same "stops if docker cannot start the container, and shows why" \
  "125 stub: run error ${START%%$'\n'*}" "$rc $out $calls"

run A=1 -- img:1 "$WORK/empty"
same "refuses a folder with no dump, and starts nothing" \
  "1 ERROR: no .sql file in $WORK/empty " "$rc $out $calls"

run A=1 -- "" "$D"
same "refuses an empty image, and starts nothing" "yes " "$([ "$rc" -ne 0 ] && [[ $out == *usage:* ]] && echo yes) $calls"

run A=1 -- img:1
same "refuses a missing folder argument, and starts nothing" "yes " "$([ "$rc" -ne 0 ] && [[ $out == *usage:* ]] && echo yes) $calls"

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
