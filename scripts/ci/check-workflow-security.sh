#!/usr/bin/env bash
# Usage: check-workflow-security.sh [root]   (default: the current folder)
# .github/workflows/README.md, "zizmor", says why it runs offline and at medium severity.
set -euo pipefail

exec zizmor --offline --no-progress --min-severity medium "${1:-.}/.github"
