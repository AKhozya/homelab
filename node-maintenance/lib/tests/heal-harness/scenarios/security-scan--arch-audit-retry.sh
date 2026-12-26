# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/security_scan/files/security-scan.sh
OUT_FILES=(/var/log/node-maintenance/security-scan-2026-10.log)
behave date <<'EOF'
case "$*" in "-u +%Y-%m") echo 2026-10 ;; *) echo "2026-10-01 04:00:00 UTC" ;; esac
EOF
stub_at /usr/bin/lynis
stub_at /usr/bin/rkhunter
stub_at /usr/bin/arch-audit
# Reports of an earlier month: none of their numbers may appear in this month's summary.
sed 's/^hardening_index=.*/hardening_index=11/' /harness-src/inputs/lynis-report.dat >/var/log/lynis-report.dat
sed -E 's/(Possible rootkits: ).*/\199/' /harness-src/inputs/rkhunter-log >/var/log/rkhunter.log
behave lynis <<'EOF'
case "$1" in --version) echo 3.1.7 ;; audit) cat /harness-src/inputs/lynis-report.dat >/var/log/lynis-report.dat ;; esac
EOF
behave rkhunter <<'EOF'
case "$1" in
--version) echo 'Rootkit Hunter 1.4.6' ;;
--update) cat /harness-src/inputs/rkhunter-log >/var/log/rkhunter.log ;;
--check) cat /harness-src/inputs/rkhunter-log >/var/log/rkhunter.log ;;
esac
EOF
# Only the third try reads the advisories. The errors of the first two may not appear in the summary.
behave arch-audit <<'EOF'
n=$(( $(cat /harness/seq-arch-audit 2>/dev/null || echo 0) + 1 )); echo "$n" >/harness/seq-arch-audit
if [ "$n" -lt 3 ]; then
echo 'Error: failed to get AVG json' >&2
echo 'Because: failed to fetch AVGs from URL' >&2
rc=1
else
cat /harness-src/inputs/arch-audit
fi
EOF
