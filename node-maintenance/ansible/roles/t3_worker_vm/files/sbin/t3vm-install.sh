#!/bin/bash
# Installs T3OS into the worker VM. Root.
#   t3vm-install T3OS.iso     a new disk. The ISO is moved away and deleted in the end, because it holds the VM's host key
#   t3vm-install --keep-disk  takes the disk that is there back into use, without an install
# It never overwrites a VM disk.
set -u
# shellcheck source=node-maintenance/ansible/roles/t3_worker_vm/files/lib/common.sh
. /usr/local/lib/t3vm/common
# For the tests only.
install_limit=${INSTALL_LIMIT:-10800} ssh_limit=${SSH_LIMIT:-900} least=${LEAST_BYTES:-2147483648}

disk=$DIR/disk.raw iso=$DIR/install.iso vars=$DIR/vars.fd
[ $# = 1 ] || die "usage: t3vm-install T3OS.iso | --keep-disk"
refuse_if_marked
[ ! -e "$etc/installed" ] || die "the VM is installed already"
[ ! -e "$DIR/test" ] || die "the validation's test guest is still here. First: sudo t3vm-validate remove"
if [ "$1" = --keep-disk ]; then
  [ -e "$disk" ] || die "there is no disk to keep: $disk"
else
  [ -r "$1" ] || die "cannot read $1"
  [ ! -e "$disk" ] || die "a VM disk exists: $disk. Choose one:
  take it back into use:  sudo t3vm-install --keep-disk
  start from nothing:     move that file away, then run this again"
fi
need_reserve

# Nothing half installed keeps running, whatever ends this script.
trap 'trap "" INT TERM HUP; systemctl stop t3vm.service; rm -f "$etc/extra"' EXIT
trap 'exit 1' INT TERM HUP

rm -f "$etc"/skip-phase2-stop* "$etc/test.env" "$etc/extra"
stop_vm
# The user t3vm owns this folder. If QEMU was ever broken into, a link here could send root's writes elsewhere.
for f in "$disk" "$iso" "$vars"; do
  if [ -L "$f" ] || [ -d "$f" ]; then die "$f is not a file. Look at it, then delete it"; fi
done
repair_blocks
systemctl start t3vm-state.timer
[ -e "$vars" ] && [ "$1" = --keep-disk ] || install -o t3vm -g t3vm -m 600 /usr/share/edk2/x64/OVMF_VARS.4m.fd "$vars" ||
  die "could not write $vars"

if [ "$1" != --keep-disk ]; then
  [ "$1" -ef "$iso" ] || mv "$1" "$iso" || die "could not move the ISO"
  truncate -s "$DISK_SIZE" "$disk" && chown t3vm: "$iso" "$disk" && chmod 600 "$iso" "$disk" || die "could not create the disk"
  # T3OS's installer restarts the machine when it is done. QEMU then exits with 0 instead, and systemd leaves it off.
  printf '%s\n' -action reboot=shutdown -device qemu-xhci \
    -drive if=none,id=usb,format=raw,readonly=on,file=/var/lib/t3vm/install.iso \
    -device usb-storage,drive=usb,removable=on,bootindex=2 >"$etc/extra"
  for try in 1 2 3; do
    echo "installing, start $try of at most 3. If the disk stops growing, look at the guest's screen: see the runbook"
    start_vm || die "the VM does not start. See: systemctl status t3vm"
    end=$((SECONDS + install_limit)) tell=$((SECONDS + 300))
    until [ "$(systemctl is-active t3vm.service)" = inactive ]; do
      [ "$SECONDS" -lt "$end" ] || die "the installer did not end in $install_limit s. Disk and ISO stay in $DIR"
      if [ "$SECONDS" -ge "$tell" ]; then
        echo "$(date +%T) $(($(du -B1 "$disk" | cut -f1) / 1048576)) MiB on the disk"
        tell=$((SECONDS + 300))
      fi
      sleep 3
    done
    # A restart before the install is done leaves a nearly empty disk.
    used=$(du -B1 "$disk" | cut -f1)
    [ "$used" -lt "$least" ] || break
    echo "the guest restarted with only $((used / 1048576)) MiB on its disk, so nothing is installed yet"
    [ "$try" -lt 3 ] || die "three starts, and still nothing installed. Disk and ISO stay in $DIR"
  done
  rm "$etc/extra"
fi

echo "starting the VM from its disk"
start_vm && wait_ssh "$ssh_limit" || die "the VM does not answer over SSH. Its disk stays in $DIR"
systemctl start t3vm-ssh.socket || die "the SSH port did not open"
rm -f "$iso" && touch "$etc/installed" || die "could not finish: see $DIR and $etc"
trap - EXIT
echo "The VM runs and answers on port 65322. T3OS may still be busy with its first start.
Next: the checks over SSH, then on the control plane: sudo systemctl start node-maintenance-config.service
Until then a reboot of this node leaves the VM off, and no alert says so."
