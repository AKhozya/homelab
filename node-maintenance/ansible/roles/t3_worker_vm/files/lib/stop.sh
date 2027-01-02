#!/bin/bash
# ExecStop of t3vm.service: presses the power button, waits for QEMU, kills it after STOP_WAIT seconds. Root.
# systemd runs this also after QEMU has gone by itself, and then it must succeed at once.
pid=${MAINPID:-}
{ [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; } || exit 0

# A time, not a flag: the alert ends by itself, and a later clean stop does not hide the forced one.
forced() {
  local prom=/var/lib/node_exporter/textfile/t3vm_stop.prom
  printf 't3vm_forced_stop_last_timestamp_seconds %(%s)T\n' -1 >"$prom.tmp" && mv "$prom.tmp" "$prom"
}

# QEMU serves one control client at a time, so a busy socket must not cost the clean stop. And a guest that still boots
# misses the button. So press until QEMU accepts, and then again every 20 s.
next=$SECONDS
end=$((SECONDS + STOP_WAIT))
while kill -0 "$pid" 2>/dev/null; do
  if [ "$SECONDS" -ge "$end" ]; then
    forced
    echo "the guest did not stop in $STOP_WAIT s: killing QEMU"
    kill -KILL "$pid"
    exit 0
  fi
  if [ "$SECONDS" -ge "$next" ] && timeout 10 /usr/local/lib/t3vm/qmp system_powerdown >/dev/null 2>&1; then next=$((SECONDS + 20)); fi
  sleep 1
done
