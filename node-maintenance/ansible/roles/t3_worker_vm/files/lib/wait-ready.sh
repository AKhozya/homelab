#!/bin/bash
# Start guard of t3vm.service: waits for the disk, and until the limit on all pods leaves NEED_BYTES for the rest of the
# node. Never gives up, because k3s can come up late.
set -uo pipefail
total=$(awk '/^MemTotal/{print $2 * 1024}' /proc/meminfo)
until [ -f "$DISK" ] && limit=$(cat "$KUBEPODS/memory.max") && [ "$limit" != max ] &&
  [ $((total - limit)) -ge "$NEED_BYTES" ]; do
  sleep "${POLL:-30}"
done
