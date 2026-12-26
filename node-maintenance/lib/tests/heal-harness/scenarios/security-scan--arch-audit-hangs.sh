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
# The harness calls timeout too, for the whole script, so the stub passes every other call on.
cp /usr/bin/timeout /usr/bin/real-timeout
stub_at /usr/bin/timeout
behave timeout <<'EOF'
case "$*" in *arch-audit*)
	n=$(( $(cat /harness/seq-timeout 2>/dev/null || echo 0) + 1 )); echo "$n" >/harness/seq-timeout
	rc=$(( n < 3 ? 124 : 137 ))
	;; *) /usr/bin/real-timeout "$@"; rc=$? ;; esac
EOF
