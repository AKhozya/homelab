#!/usr/bin/env bash
# Restore the extracted MySQL dumps into a throwaway container on this machine.
#
# Usage: mysql-local-restore.sh <image> <dir with one <database>.sql per database>
#
# The container `drill-mysql` has no network. It keeps running so that you can check the data.
set -euo pipefail

IMAGE="${1:?usage: mysql-local-restore.sh <image> <dump-dir>}"
DIR="${2:?usage: mysql-local-restore.sh <image> <dump-dir>}"
NAME=drill-mysql
# The dumps hold production data. An inherited DOCKER_HOST or DOCKER_CONTEXT can name a remote machine;
# --host overrides both.
SOCKET="unix://$HOME/.rd/docker.sock"
local_docker() { docker --host "$SOCKET" "$@"; }
printf -v client 'docker --host %q' "$SOCKET"

shopt -s nullglob
dumps=("$DIR"/*.sql)
if [ "${#dumps[@]}" -eq 0 ]; then
  echo "ERROR: no .sql file in $DIR" >&2
  exit 1
fi

# If the name is taken, docker refuses here, so an earlier drill's container is never reused.
local_docker run -d --rm --network none --name "$NAME" -e MYSQL_ALLOW_EMPTY_PASSWORD=yes "$IMAGE" >/dev/null

# The image first runs a temporary server that listens on the socket only, so wait on 127.0.0.1.
up=0
for _ in $(seq 1 60); do
  if local_docker exec "$NAME" mysqladmin -h127.0.0.1 -uroot ping >/dev/null 2>&1; then
    up=1
    break
  fi
  sleep 2
done
if [ "$up" -ne 1 ]; then
  echo "ERROR: MySQL did not start in 2 minutes. Read: $client logs $NAME" >&2
  exit 1
fi

echo "Read the data:   $client exec $NAME mysql -uroot <database> -e '<query>'"
echo "Delete the data: $client stop $NAME"

failed=()
for dump in "${dumps[@]}"; do
  db=$(basename "$dump" .sql)
  if local_docker exec "$NAME" mysql -uroot -e "CREATE DATABASE \`$db\`" &&
    local_docker exec -i "$NAME" mysql -uroot "$db" <"$dump"; then
    echo "[PASS] $db"
  else
    echo "[FAIL] $db"
    failed+=("$db")
  fi
done
if [ "${#failed[@]}" -gt 0 ]; then
  echo "RESTORE FAILED: ${failed[*]}" >&2
  exit 1
fi
