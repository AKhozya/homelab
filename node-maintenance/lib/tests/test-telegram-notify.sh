#!/usr/bin/env bash
set -euo pipefail

dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"

# Keep the production script free of path overrides. Refuse to run a partial rewrite.
sed -e 's|^TOKEN_FILE=.*|TOKEN_FILE=token|' \
  -e 's|^CHAT_FILE=.*|CHAT_FILE=chat|' \
  -e 's|^METRIC_DIR=.*|METRIC_DIR=.|' "$dir/../telegram-notify.sh" > notify
grep -qx 'TOKEN_FILE=token' notify
grep -qx 'CHAT_FILE=chat' notify
grep -qx 'METRIC_DIR=\.' notify
echo fake-secret > token
echo 123 > chat
export PATH="$tmp:$PATH"
cat > curl << 'STUB'
#!/usr/bin/env bash
set -euo pipefail
echo "$*" >> calls
n=$(wc -l < calls | tr -d ' ')
[[ $# == 10 && $1 == -q && $2 == -fsS && $3 == --max-time && $5 == --config ]]
[[ $7 == -H && $8 == "Content-Type: application/json" && $9 == --data-binary && ${10} == @- ]]
grep -Fxq 'url = "https://api.telegram.org/botfake-secret/sendMessage"' "$6"
jq -es --arg msg "$message" '. == [{chat_id:"123",text:$msg}]' > /dev/null
echo "$4" >> timeouts
if [[ $n == 1 ]]; then exit "$first"; fi
exit "$second"
STUB
cat > ./logger << 'STUB'
#!/usr/bin/env bash
echo "$*" >> logs
STUB
cat > ./sleep << 'STUB'
#!/usr/bin/env bash
echo "$*" >> delays
exit "$pause_rc"
STUB
chmod +x curl logger sleep

export message=$'line one\n"quoted" *'
check_send() {
  export first=$1 second=$2 pause_rc=${3:-0}
  echo "curl $first then $second, sleep $pause_rc"
  local expected=$first rc=0 expected_times=10
  : > calls
  : > logs
  : > delays
  : > timeouts
  : > telegram_notify.prom
  bash notify "$message" > output 2>&1 || rc=$?
  if ((first == 35)); then
    grep -q 'user.warning.*exit 35' logs
    [[ $(cat delays) == 1 ]]
    if ((pause_rc == 0)); then
      expected=$second
      expected_times+=$'\n3'
      if ((second != 0)); then
        grep -q "user.err.*exit 35, retry exit $second" logs
      fi
    else
      grep -q 'user.err.*delay interrupted' logs
    fi
  else
    [[ ! -s delays ]]
    if grep -q user.warning logs; then exit 1; fi
  fi
  [[ $(cat timeouts) == "$expected_times" ]]
  [[ $(wc -l < calls) -eq $(wc -l < timeouts) ]]
  if grep -q fake-secret calls output logs; then exit 1; fi
  if ((expected == 0)); then
    [[ $rc == 0 ]]
    if grep -q user.err logs; then exit 1; fi
    grep -qx 'node_maintenance_telegram_notify_success 1' telegram_notify.prom
  else
    [[ $rc == 1 ]]
    grep -q "user.err.*curl exit $first" logs
    grep -qx 'node_maintenance_telegram_notify_success 0' telegram_notify.prom
  fi
}

check_send 0 0
check_send 35 0
check_send 35 35
check_send 35 28
check_send 35 0 1
check_send 28 0
check_send 22 0
