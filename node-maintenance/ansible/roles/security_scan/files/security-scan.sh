#!/usr/bin/env bash
# security-scan.sh — Monthly lynis + rkhunter + arch-audit scan.
# Runs as root via systemd timer (node-maintenance-security-scan.timer).
# Writes a compact month-indexed summary to /var/log/node-maintenance/;
# full per-tool logs live at /var/log/{lynis.log,lynis-report.dat,rkhunter.log}.
# logrotate/security-tools keeps lynis.log and rkhunter.log for 6 months. Only the latest
# lynis-report.dat exists: each scan replaces it.
set -uo pipefail

LOG_DIR=/var/log/node-maintenance
install -d -m 0750 -o root -g adm "$LOG_DIR"

MONTH=$(date -u +%Y-%m)
SUMMARY="$LOG_DIR/security-scan-${MONTH}.log"
HOST=$(hostname)
START_TS=$(date -u +'%Y-%m-%d %H:%M:%S %Z')

RKHUNTER_TMP=$(mktemp -t rkhunter-scan.XXXXXX) || exit 1
trap 'rm -f "$RKHUNTER_TMP" "${ARCH_AUDIT_TMP:-}"' EXIT
ARCH_AUDIT_TMP=$(mktemp -t arch-audit.XXXXXX) || exit 1

# A scan tool that is missing or does not finish = hard failure (unit's ExecStopPost notifies).
# Tool WARNING exits stay benign: rkhunter also exits nonzero on normal monthly warnings, so the
# exit status cannot show a crash. Instead, delete each tool's old output before its scan, and
# look for the line it writes last.
FAIL=0
LYNIS_REPORT=/var/log/lynis-report.dat
RKHUNTER_LOG=/var/log/rkhunter.log

{
  echo "====================================================="
  echo "Host:      $HOST"
  echo "Started:   $START_TS"
  echo "Month tag: $MONTH"
  echo "====================================================="
  echo
  echo "── LYNIS ──"
  if command -v lynis >/dev/null 2>&1; then
    fresh=1
    rm -f "$LYNIS_REPORT" || fresh=0
    rc=0
    lynis audit system --quick --quiet --no-colors >/dev/null 2>&1 || rc=$?

    echo "# Version:"
    lynis --version 2>/dev/null | head -1 || true
    echo

    if [ "$fresh" -eq 1 ] && grep -qsx 'finish=true' "$LYNIS_REPORT"; then
      echo "# Hardening index:"
      grep -E '^hardening_index=' "$LYNIS_REPORT" | tail -1 || echo "(n/a)"
      echo

      echo "# Warnings:"
      WARN_COUNT=$(grep -cE '^warning\[\]=' "$LYNIS_REPORT" || true)
      echo "count=$WARN_COUNT"
      grep -E '^warning\[\]=' "$LYNIS_REPORT" || true
      echo

      echo "# Suggestions:"
      SUG_COUNT=$(grep -cE '^suggestion\[\]=' "$LYNIS_REPORT" || true)
      echo "count=$SUG_COUNT"
      grep -E '^suggestion\[\]=' "$LYNIS_REPORT" || true
    else
      echo "lynis did not finish (exit $rc): no complete $LYNIS_REPORT from this run — FAIL"
      FAIL=1
    fi
  else
    echo "lynis not installed — FAIL"
    FAIL=1
  fi

  echo
  echo "── RKHUNTER ──"
  if command -v rkhunter >/dev/null 2>&1; then
    echo "# Version:"
    rkhunter --version 2>/dev/null | head -1 || true
    echo

    # Refresh data files (mirrors/md5sums). Ignore failure — offline mirrors must not block scan.
    rkhunter --update --quiet >/dev/null 2>&1 || true

    # --sk: skip keypress. --rwo: report warnings only (skip OK lines).
    # Filter "egrep: warning: egrep is obsolescent" noise — rkhunter still spawns egrep
    # internally and Arch's grep emits a deprecation banner per call. Harmless but drowns
    # out real warnings.
    # The --update run above writes the same log.
    fresh=1
    rm -f "$RKHUNTER_LOG" || fresh=0
    rkhunter --check --sk --rwo --nocolors 2>&1 | grep -v '^egrep: warning: egrep is obsolescent' >"$RKHUNTER_TMP"
    rc=${PIPESTATUS[0]}
    RKHUNTER_DONE=0
    [ "$fresh" -eq 1 ] && grep -qs 'Info: End date is' "$RKHUNTER_LOG" && RKHUNTER_DONE=1
    echo "# Warnings:"
    if [ -s "$RKHUNTER_TMP" ]; then
      cat "$RKHUNTER_TMP"
    elif [ "$RKHUNTER_DONE" -eq 1 ]; then
      echo "(none — clean scan)"
    fi
    echo

    if [ "$RKHUNTER_DONE" -eq 1 ]; then
      echo "# Summary from $RKHUNTER_LOG:"
      grep -E 'Suspect files|Possible rootkits|Info:.*Warnings found|checks\.\.\..*clean' "$RKHUNTER_LOG" \
        | tail -10 || echo "(no summary lines)"
    else
      echo "rkhunter did not finish (exit $rc): no complete $RKHUNTER_LOG from this run — FAIL"
      FAIL=1
    fi
  else
    echo "rkhunter not installed — FAIL"
    FAIL=1
  fi

  echo
  echo "── ARCH-AUDIT ──"
  if command -v arch-audit >/dev/null 2>&1; then
    # arch-audit reads the advisories from security.archlinux.org and has no time limit of its own.
    # It exits 0 whether or not it lists a package, and 1 if it cannot read the advisories.
    for try in 1 2 3; do
      rc=0
      timeout 60 arch-audit --color never --show-cve >"$ARCH_AUDIT_TMP" 2>&1 || rc=$?
      [ "$rc" -eq 0 ] && break
      [ "$try" -eq 3 ] || sleep 60
    done
    if [ "$rc" -eq 0 ]; then
      echo "# Vulnerable packages (an update exists if the line says \"Update to at least\"):"
      echo "count=$(grep -c ' is affected by ' "$ARCH_AUDIT_TMP" || true)"
      cat "$ARCH_AUDIT_TMP" || FAIL=1
    else
      echo "arch-audit did not finish (exit $rc) in 3 tries — FAIL"
      cat "$ARCH_AUDIT_TMP"
      FAIL=1
    fi
  else
    echo "arch-audit not installed — FAIL"
    FAIL=1
  fi

  echo
  echo "====================================================="
  echo "Finished:  $(date -u +'%Y-%m-%d %H:%M:%S %Z')"
  echo "====================================================="
} >>"$SUMMARY" 2>&1 || FAIL=1

chown root:adm "$SUMMARY" 2>/dev/null || true
chmod 0640 "$SUMMARY" 2>/dev/null || true

# One file per month, so logrotate's `rotate` never removes an old month. Keep about 13 months.
find "$LOG_DIR" -maxdepth 1 -name 'security-scan-*.log*' -mtime +400 -delete 2>/dev/null || true

exit "$FAIL"
