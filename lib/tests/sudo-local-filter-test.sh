#!/usr/bin/env bash
# Behaviour test for modules/infra/sudo-local-filter.sh.
#
# Run: bash lib/tests/sudo-local-filter-test.sh
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
filter="$here/../../modules/infra/sudo-local-filter.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
touch "$work/present.so"

input="auth sufficient $work/missing.so
# a comment mentioning /no/such/file.so
auth       optional     $work/present.so ignore_ssh
auth sufficient pam_tid.so
"
expected="# a comment mentioning /no/such/file.so
auth       optional     $work/present.so ignore_ssh
auth sufficient pam_tid.so"

out=$(printf '%s' "$input" | bash "$filter" 2>"$work/err")
fails=0
check() {
  local desc=$1; shift
  if "$@"; then echo "ok   $desc"; else echo "FAIL $desc"; fails=$((fails + 1)); fi
}
check "drops only the line with a missing absolute module" test "$out" = "$expected"
check "warns about the missing module" grep -q "missing.so" "$work/err"
check "keeps a last line without a newline" \
  test "$(printf 'auth sufficient pam_tid.so' | bash "$filter")" = "auth sufficient pam_tid.so"
check "empty input gives empty output" test -z "$(printf '' | bash "$filter")"

[ "$fails" -eq 0 ] || { echo "$fails check(s) failed"; exit 1; }
echo "all checks passed"
