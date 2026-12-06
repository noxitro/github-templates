#!/bin/bash
# check-external-names.py --allow-published と .githooks-allow-commits の回帰テスト。
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
CHECK="$ROOT/git-hooks/check-external-names.py"
PY=$(command -v python3 || command -v python)
T=$(mktemp -d)
trap 'rm -rf -- "$T"' EXIT
export HOME="$T/home" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
mkdir -p "$HOME"
# 手元の非公開リストに左右されないよう、空のものを明示する。
: > "$T/private-names"
: > "$T/private-terms"
export NOX_PRIVATE_NAMES="$T/private-names" NOX_PRIVATE_TERMS="$T/private-terms"
# 禁止語はテストのためだけの造語にし、ハッシュの一覧で渡す。
"$PY" "$CHECK" --hash Zorblaxian > "$T/names"

failures=0
fail() { echo "FAIL: $*" >&2; failures=$((failures + 1)); }
check() { "$PY" "$CHECK" --list "$T/names" "$@" > "$T/out" 2>&1; }
expect() {
  local want=$1 label=$2 got=0
  shift 2
  check "$@" || got=$?
  [ "$got" = "$want" ] || { cat "$T/out" >&2; fail "$label (exit $got, want $want)"; }
}

git init -q "$T/repo"
cd "$T/repo"
git config user.name Tester
git config user.email tester@users.noreply.github.com
git commit -q --allow-empty -m base
git commit -q --allow-empty -m "merge Zorblaxian branch"
published=$(git rev-parse HEAD)
git commit -q --allow-empty -m tip
git branch -f published-main HEAD
git switch -q -c work
git commit -q --allow-empty -m "Zorblaxian again"
unpublished=$(git rev-parse HEAD)

expect 1 "a hit is reported without the allowlist" --allow-published published-main --commits published-main

printf '# reason\n%s  # already public\n' "$published" > .githooks-allow-commits
expect 0 "a published, listed commit is skipped" --allow-published published-main --commits published-main
grep -q '飛ばした' "$T/out" || fail "skipping is not reported"
expect 1 "the allowlist is ignored without --allow-published" --commits published-main

printf '%s\n%s\n' "$published" "$unpublished" > .githooks-allow-commits
expect 1 "a listed commit that is not on the published ref is still checked" \
  --allow-published published-main --commits work --not published-main
grep -q "${unpublished:0:10} のメッセージ" "$T/out" || fail "the unpublished commit was not reported"

printf '%s\n' "${published:0:12}" > .githooks-allow-commits
expect 2 "an abbreviated SHA is rejected" --allow-published published-main --commits published-main

printf '%s\n' "$published" > .githooks-allow-commits
expect 2 "a missing published ref is rejected" --allow-published no-such-ref --commits published-main
expect 2 "--allow-published needs --commits" --allow-published published-main --message /dev/null

# BOM 付き・CRLF の一覧も読める。
printf '\357\273\277%s\r\n' "$published" > .githooks-allow-commits
expect 0 "a BOM and CRLF are accepted" --allow-published published-main --commits published-main

# 公開済みと未公開が混ざった全履歴では、未公開のものだけを報告する。
printf '%s\n%s\n' "$published" "$unpublished" > .githooks-allow-commits
expect 1 "only the unpublished commit is reported in a mixed range" --allow-published published-main --commits work
grep -q "${unpublished:0:10} のメッセージ" "$T/out" || fail "the unpublished commit was not reported in a mixed range"
if grep -q "${published:0:10} のメッセージ" "$T/out"; then fail "the published commit was reported in a mixed range"; fi

printf '\377\376%s\n' "$published" > .githooks-allow-commits
expect 2 "an unreadable list stops the check" --allow-published published-main --commits published-main

rm .githooks-allow-commits
expect 1 "without the file, nothing is skipped" --allow-published published-main --commits published-main

echo "failures: $failures"
[ "$failures" -eq 0 ]
