#!/bin/bash
# Exit 0 only if both address blocks are proven, each one alone. Exit 3: this node has no route, so nothing can be
# proven. Runs as root, outside t3vm.slice.
set -euo pipefail
read -ra lan </etc/t3vm/lan-addresses
probe=/usr/local/lib/t3vm/probe rc=0

free=0
"$probe" free "${lan[@]}" || free=$?
if [ "$free" = 3 ]; then
  echo "no route: cannot check"
  exit 3
elif [ "$free" != 0 ]; then
  echo "control: something else refuses packets, so the checks below prove nothing"
  rc=1
fi
setpriv --reuid=t3vm --regid=t3vm --clear-groups "$probe" refused "${lan[@]}" || {
  echo "block missing: firewall rule for user t3vm"
  rc=1
}
systemctl start t3vm-probe.service || {
  echo "block missing: address block on t3vm.slice"
  rc=1
}
exit "$rc"
