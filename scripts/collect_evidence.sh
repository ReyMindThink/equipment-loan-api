#!/usr/bin/env bash
# Runs the tests in order and saves each output to evidence/ (ignored by git).
# The API key, account id and session user (an email) are replaced in the saved logs.
set -uo pipefail
cd "$(dirname "$0")/.."
# shellcheck disable=SC1091
source .env.deploy
ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
rm -rf evidence
mkdir -p evidence

run() {
  local name="$1"
  shift
  echo "=================== ${name} ==================="
  { echo "# $(date -u '+%F %T') UTC  $*"; "$@" 2>&1; } |
    sed -e "s/${API_KEY}/<API_KEY>/g" -e "s/${ACCOUNT_ID}/<ACCOUNT_ID>/g" \
      -e 's/user[0-9]*=[A-Za-z0-9._@-]*/<SESSION_USER>/g' |
    tee "evidence/${name}.log"
  echo
}

run 01_connectivity ./scripts/connectivity_check.sh
run 02_crud ./scripts/smoke_test.sh
run 03_security ./scripts/security_test.sh
run 04_persistence ./scripts/persistence_test.sh
run 05_failure_recovery ./scripts/failure_recovery_test.sh
run 06_backup_restore ./scripts/backup_restore_test.sh

echo "Logs saved in evidence/:"
ls -1 evidence
grep -h -E 'ALL CHECKS PASSED|SOME CHECKS FAILED' evidence/*.log | sort | uniq -c
