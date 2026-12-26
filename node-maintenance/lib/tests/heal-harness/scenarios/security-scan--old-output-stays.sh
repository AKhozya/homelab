# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/security_scan/files/security-scan.sh
OUT_FILES=(/var/log/node-maintenance/security-scan-2026-10.log)
behave date <<'EOF'
case "$*" in "-u +%Y-%m") echo 2026-10 ;; *) echo "2026-10-01 04:00:00 UTC" ;; esac
EOF
stub_at /usr/bin/lynis
stub_at /usr/bin/rkhunter
stub_at /usr/bin/arch-audit
# Reports of an earlier month that the script cannot delete, and both tools stop before they write a
# new one: none of their numbers may appear in this month's summary.
sed 's/^hardening_index=.*/hardening_index=11/' /harness-src/inputs/lynis-report.dat >/var/log/lynis-report.dat
sed -E 's/(Possible rootkits: ).*/\199/' /harness-src/inputs/rkhunter-log >/var/log/rkhunter.log
cp /usr/bin/rm /usr/bin/real-rm
stub_at /usr/bin/rm
behave rm <<'EOF'
case "$*" in *lynis-report.dat | *rkhunter.log) rc=1 ;; *) /usr/bin/real-rm "$@" ;; esac
EOF
behave lynis <<'EOF'
case "$1" in --version) echo 3.1.7 ;; audit) rc=1 ;; esac
EOF
behave rkhunter <<'EOF'
case "$1" in --version) echo 'Rootkit Hunter 1.4.6' ;; --check) rc=1 ;; esac
EOF
