#!/bin/bash
# 手元の追加の禁止語 (private-terms.txt) と、その検査を外すリポジトリの一覧 (private-terms-allowed.txt) の回帰テスト。
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
CHECK="$ROOT/git-hooks/check-external-names.py"
PY=$(command -v python3 || command -v python)
T=$(mktemp -d)
trap 'rm -rf -- "$T"' EXIT
# Windows の Python は HOME ではなく USERPROFILE を見るので両方を差し替える。
export HOME="$T/home" USERPROFILE="$T/home" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
mkdir -p "$HOME"
: > "$T/names"
: > "$T/private-names"
export NOX_PRIVATE_NAMES="$T/private-names"
unset NOX_ALLOW_PRIVATE_TERMS NOX_PRIVATE_TERMS_ALLOWED
# 語はテストのためだけの造語にする。英数字の語・区切りのある 2 語・漢字の並び。
printf '# comment\r\nzorblax\r\nquib frell\r\n\r\n鷽鶲\r\n' > "$T/terms"
export NOX_PRIVATE_TERMS="$T/terms"

failures=0
fail() { echo "FAIL: $*" >&2; failures=$((failures + 1)); }
expect() {
  local want=$1 label=$2 text=$3 got=0
  printf '%s\n' "$text" > "$T/msg"
  "$PY" "$CHECK" --list "$T/names" --message "$T/msg" > "$T/out" 2>&1 || got=$?
  [ "$got" = "$want" ] || { cat "$T/out" >&2; fail "$label (exit $got, want $want)"; }
}

expect 1 "a listed word is reported" "fix: Zorblax handling"
grep -q 'PRIVATE-TERM' "$T/out" || fail "the hit is not tagged PRIVATE-TERM"
expect 1 "a plural is reported" "fix: two zorblaxes"
expect 1 "a hyphenated pair is reported" "fix: quib-frell case"
expect 1 "a joined pair is reported" "fix: quibfrell case"
expect 1 "a CJK term is reported as a substring" "fix: 説明の鷽鶲を直す"
expect 0 "a longer word containing the term is not reported" "fix: zorblaxian handling"
expect 0 "plain text passes" "fix: typo"

NOX_ALLOW_PRIVATE_TERMS=1 expect 0 "the check is skipped when allowed" "fix: Zorblax handling"

rm "$T/terms"
expect 2 "a missing list named by NOX_PRIVATE_TERMS is an error" "fix: typo"
unset NOX_PRIVATE_TERMS
expect 0 "without a list, nothing is checked" "fix: Zorblax handling"

# 検査を外すリポジトリの判定 (enabled.sh)。大文字・CRLF・前後の空白を許す。
# shellcheck source=/dev/null
. "$ROOT/git-hooks/enabled.sh"
printf '# comment\r\n  Example/Private-Repo  \r\n' > "$T/allowed"
export NOX_PRIVATE_TERMS_ALLOWED="$T/allowed"
nox_private_terms_allowed https://github.com/example/private-repo.git || fail "a listed repository is not allowed"
nox_private_terms_allowed git@github.com:Example/Private-Repo || fail "a listed repository over SSH is not allowed"
if nox_private_terms_allowed https://github.com/example/other-repo.git; then fail "an unlisted repository is allowed"; fi
NOX_PRIVATE_TERMS_ALLOWED="$T/missing"
if nox_private_terms_allowed https://github.com/example/private-repo.git 2> "$T/err"; then fail "a missing list allows a repository"; fi
grep -q 'hooks:' "$T/err" || fail "a missing list named by NOX_PRIVATE_TERMS_ALLOWED is not warned"

echo "failures: $failures"
[ "$failures" -eq 0 ]
