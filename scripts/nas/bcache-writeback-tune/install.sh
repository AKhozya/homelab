#!/usr/bin/env bash
set -euo pipefail

[[ $EUID -eq 0 ]] || { echo "run with sudo" >&2; exit 1; }
src="$(cd "$(dirname "$0")" && pwd)"

install -D -m 0755 "$src/bcache-writeback-tune.sh" /etc/homelab/bcache-writeback-tune.sh
install -m 0644 "$src/bcache-writeback-tune.service" /etc/systemd/system/
install -m 0644 "$src/bcache-writeback-tune.timer" /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now bcache-writeback-tune.timer
# A oneshot start returns when the run ends, and fails if the run failed.
systemctl start bcache-writeback-tune.service

echo
/etc/homelab/bcache-writeback-tune.sh check
