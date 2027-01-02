#!/bin/bash
# The Saturday step: stops the VM before phase 2 reboots the node. phase2-stop RUN_ID. Root.
# A skip file (check V11 of the design) counts once and for 4 hours only. This run renames it and notes what it left
# running, so neither a retry of the playbook nor a forgotten file can skip another stop.
set -u
skip=/etc/t3vm/skip-phase2-stop
pid() { systemctl show -p MainPID --value t3vm.service; }

if [ -e "$skip" ] && [ -z "$(find "$skip" -mmin -240)" ]; then
  rm "$skip"
  echo "skip file older than 4 hours: ignored"
fi
if [ -e "$skip" ]; then
  printf 'run=%s boot=%s qemu=%s time=%s\n' "${1:-none}" "$(tr -d - </proc/sys/kernel/random/boot_id)" "$(pid)" \
    "$(date +%s)" >"$skip.tmp"
  # Without the rename the file could skip a second stop, so then stop the VM after all.
  if rm "$skip" && mv "$skip.tmp" "$skip.used"; then
    sync
    echo "skipped: $(cat "$skip.used")"
    exit 0
  fi
fi
was=$(pid)
systemctl stop t3vm.service
if [ "$(pid)" = 0 ]; then
  echo "stopped: qemu was $was"
  exit 0
fi
echo "VM still running: $(pid)"
exit 1
