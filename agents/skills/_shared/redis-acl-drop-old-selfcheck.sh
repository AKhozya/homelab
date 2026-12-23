#!/usr/bin/env bash
# The stub ACL lines have the format that the live pods printed on 2026-12-23. The stub kubectl comes
# first in PATH, and the script checks that before the first case, so no case can reach a cluster.
# The small work folder stays in TMPDIR for the system to clear.
set -uo pipefail
exec </dev/null

here="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
[ -x "$here/redis-acl-drop-old.sh" ] || {
  echo "no executable redis-acl-drop-old.sh next to this script" >&2
  exit 2
}
tmp="$(mktemp -d "${TMPDIR:-/tmp}/redis-acl-drop-old-selfcheck.XXXXXX")" || exit 2
secrets="$tmp/infrastructure/configs/databases/redis-ha"
mkdir -p "$tmp/bin" "$secrets" || exit 2
: >"$secrets/passwords-secret.yaml" || exit 2

cat >"$tmp/bin/sops" <<'STUB' || exit 2
#!/usr/bin/env bash
echo '{"stringData":{"immich-password":"new-immich","paperless-password":"new-paperless","blocky-password":"new-blocky","admin-password":"new-admin"}}'
STUB
# Per case: TOKENS the passwords (old, new) in each running ACL line; OLD_POD a pod that runs with the
# old admin password; PW_RC the exit status of a password read; ACL_REPLY the whole answer to ACL
# LIST; REFUSE a user whose removal gets an error reply.
cat >"$tmp/bin/kubectl" <<'STUB' || exit 2
#!/usr/bin/env bash
hash() { printf %s "$1" | shasum -a 256 | cut -d' ' -f1; }
a="$*"
new() { if [ "$1" = default ]; then hash new-admin; else hash "new-$1"; fi; }
case "$a" in
"get pod "*) printf 'redis-replication-0\nredis-replication-1\n' ;;
"exec -n databases "*sha256sum*)
  pod="$4" want="redis-replication REDIS_PASSWORD"
  case "$pod" in redis-sentinel-*) want="redis-sentinel-sentinel MASTER_PASSWORD" ;; esac
  [ "$6 ${a##* }" = "$want" ] || exit 99
  if [ "$pod" = "${OLD_POD:-}" ]; then hash old; else new admin; fi
  exit "${PW_RC:-0}"
  ;;
"exec -i -n databases "*)
  pod="$5"
  in="$(cat)"
  if [ "$in" != "ACL LIST" ]; then
    echo "remove $pod" >>"$ST/log"
    while read -r verb sub u token; do
      if [ "$verb $sub $token" != "ACL SETUSER !$(hash old)" ] || [ "$u" = "${REFUSE:-}" ] || [ -e "$ST/dropped.$pod.$u" ]; then
        echo "ERR $u"
      else
        : >"$ST/dropped.$pod.$u"
        echo OK
      fi
    done <<<"$in"
    exit 0
  fi
  if [ -n "${ACL_REPLY:-}" ]; then echo "$ACL_REPLY" && exit 0; fi
  for u in admin blocky default immich paperless; do
    line="user $u on sanitize-payload"
    for t in ${TOKENS:-old new}; do
      if [ "$t" = old ] && [ -e "$ST/dropped.$pod.$u" ]; then continue; fi
      if [ "$t" = old ]; then line="$line #$(hash old)"; else line="$line #$(new "$u")"; fi
    done
    echo "$line ~* &* +@all"
  done
  ;;
*) echo "stub kubectl: unexpected call: $a" >&2 && exit 99 ;;
esac
STUB
chmod +x "$tmp/bin/sops" "$tmp/bin/kubectl" || exit 2
path="$tmp/bin:$PATH"
[ "$(PATH="$path" type -P kubectl)" = "$tmp/bin/kubectl" ] || exit 2

cases=0 ok=0
run() {
  local name="$1" wantrc="$2" wantlog="$3" pattern="$4" rc=0 log st
  shift 4
  cases=$((cases + 1))
  st="$tmp/case$cases"
  mkdir "$st" || return
  : >"$st/log" || return
  (cd "$tmp" && exec env -i "$@" ST="$st" PATH="$path" "$here/redis-acl-drop-old.sh") >"$st/out" 2>&1 || rc=$?
  log="$(paste -sd, - <"$st/log")"
  if [ "$rc" = "$wantrc" ] && [ "$log" = "$wantlog" ] && grep -q -- "$pattern" <<<"$(paste -sd' ' - <"$st/out")"; then
    ok=$((ok + 1))
    echo "ok   $name"
  else
    printf 'FAIL %s: rc=%s log=%s\n' "$name" "$rc" "$log"
    sed 's/^/     /' "$st/out"
  fi
}
both='remove redis-replication-0,remove redis-replication-1'
run "every pod runs with NEW: OLD goes from every user" 0 "$both" 'every user on every pod holds only'
run "nothing left to remove" 0 '' '^every user on every pod holds only' TOKENS=new
run "a refused removal is an error" 1 "$both" 'redis-replication-1: 4 of 5 removals OK' REFUSE=blocky
run "a running ACL without NEW changes nothing" 1 '' 'could not find the NEW hash .* nothing changed. Restart nothing until you know why$' TOKENS=old
run "an error reply to ACL LIST changes nothing" 1 '' 'could not find the NEW hash .* nothing changed. Restart nothing until you know why$' ACL_REPLY="NOPERM no permission"
run "a failed password read changes nothing" 1 '' '^$' PW_RC=1
for p in redis-replication-{0,1}; do
  run "$p with OLD changes nothing" 1 '' "^$p: .* is not the NEW admin password; nothing changed.*SHA: sentinel, then replication, then sentinel again\. Go on only after each run prints settled:\$" OLD_POD="$p"
done
for p in redis-sentinel-sentinel-{0,1,2}; do
  run "$p with OLD changes nothing" 1 '' "^$p: .* is not the NEW admin password; nothing changed.*SHA: sentinel only\. Go on only after each run prints settled:\$" OLD_POD="$p"
done
echo "$ok of $cases cases pass"
[ "$ok" = "$cases" ]
