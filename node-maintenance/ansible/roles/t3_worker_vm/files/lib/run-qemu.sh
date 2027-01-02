#!/bin/bash
# ExecStart of t3vm.service, as user t3vm. The values come from the unit's environment files.
# /etc/t3vm/extra holds more arguments, one per line: the install medium or the validation's test guest.
set -euo pipefail
dir=$(dirname "$DISK")
extra=()
[ ! -f /etc/t3vm/extra ] || mapfile -t extra </etc/t3vm/extra
# reconnect-ms: by default QEMU never connects again after passt was gone.
# free-page-reporting: memory that the guest frees goes back to the node. The default is off.
exec qemu-system-x86_64 -name t3vm -nodefaults -no-user-config -display none -vga std \
  -machine "q35,accel=$ACCEL" -cpu "$CPU" -smp "$CPUS" -m "$MEM" \
  -sandbox on,obsolete=deny,elevateprivileges=deny,spawn=deny,resourcecontrol=deny \
  -drive if=pflash,format=raw,readonly=on,file=/usr/share/edk2/x64/OVMF_CODE.4m.fd \
  -drive "if=pflash,format=raw,file=$dir/vars.fd" \
  -drive "if=none,id=disk,format=raw,cache=none,aio=native,discard=unmap,throttling.bps-total=500000000,throttling.iops-total=20000,file=$DISK" \
  -device nvme,drive=disk,serial=t3worker,bootindex=1 \
  -netdev stream,id=n0,server=off,addr.type=unix,addr.path=/run/t3vm/passt.sock,reconnect-ms=5000 \
  -device virtio-net-pci,netdev=n0,romfile= \
  -device virtio-balloon-pci,free-page-reporting=on -device virtio-rng-pci \
  -chardev ringbuf,id=con,size=1048576 -serial chardev:con \
  -qmp unix:/run/t3vm/qmp.sock,server=on,wait=off "${extra[@]}"
