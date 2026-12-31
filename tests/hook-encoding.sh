#!/bin/bash
# 既定の文字コードが UTF-8 でない環境 (日本語の Windows は cp932) でも、フックがパスを読み違えず、UTF-8 で出力することの回帰テスト。
# CI の Linux でも同じ状態を作れるように、Python の標準入出力の既定を PYTHONIOENCODING で cp932 にする。
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
PY=$(command -v python3 || command -v python)
SH=$(command -v sh)
T=$(mktemp -d)
trap 'rm -rf -- "$T"' EXIT
# Windows の Python は HOME ではなく USERPROFILE を見るので両方を差し替える。
export HOME="$T/home" USERPROFILE="$T/home" LOCALAPPDATA="$T" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GITHUB_ACTIONS=true NOX_PRIVATE_REPOS="$T/no-private-repos" NOX_PRIVATE_REPOS_NO_SYNC=1
unset PYTHONUTF8 NOX_ALLOW_PRIVATE_TERMS NOX_PRIVATE_NAMES NOX_PRIVATE_TERMS_ALLOWED NOX_FIX_FORMAT NOX_PUSH_URL
export PYTHONIOENCODING=cp932
mkdir -p "$HOME" "$T/bin" "$T/repo"
printf '#!/bin/sh\nexit 0\n' > "$T/bin/gitleaks"
chmod +x "$T/bin/gitleaks"
export PATH="$T/bin:$PATH"
# 語はテストのためだけの造語にする。
printf 'zorblax\n' > "$T/terms"
export NOX_PRIVATE_TERMS="$T/terms"

failures=0
fail() { echo "FAIL: $*" >&2; failures=$((failures + 1)); }
# run <期待する終了コード> <説明> <出力に含まれる文字列 (空なら見ない)> <コマンド...>
run() {
  local want=$1 label=$2 text=$3 got=0
  shift 3
  "$@" > "$T/out" 2>&1 || got=$?
  [ "$got" = "$want" ] || { cat "$T/out" >&2; fail "$label (exit $got, want $want)"; }
  "$PY" -c 'import sys; open(sys.argv[1], "rb").read().decode("utf-8")' "$T/out" 2> /dev/null || fail "$label: the output is not UTF-8"
  [ -z "$text" ] || grep -qF -- "$text" "$T/out" || { cat "$T/out" >&2; fail "$label: the output does not contain: $text"; }
}

cd "$T/repo"
git init -q
git remote add origin https://github.com/noxitro/example.git
git config user.name Tester
git config user.email tester@users.noreply.github.com
git config core.hooksPath /dev/null
printf 'a\nb\nc\n' > list.txt
git add .
git commit -qm base

printf 'd\r\n' >> list.txt
git add .
run 0 "fix-format reports the mended line endings" "pre-commit: list.txt: 混在していた改行を LF に揃えた" "$SH" "$ROOT/git-hooks/pre-commit"
git commit -qm mended

mkdir docs
printf 'safe\n' > "docs/日本語の説明.md"
git add .
run 0 "a file with a Japanese name can be committed" "" "$SH" "$ROOT/git-hooks/pre-commit"
printf 'zorblax\n' > "docs/日本語の説明.md"
git add .
run 1 "a file with a Japanese name is scanned" "[PRIVATE-TERM] docs/日本語の説明.md:1" "$SH" "$ROOT/git-hooks/pre-commit"
git reset -q --hard

printf 'fix: zorblax\n' > "$T/msg"
run 1 "commit-msg reports a listed word" "手元の追加の禁止語" "$SH" "$ROOT/git-hooks/commit-msg" "$T/msg"

run 1 "push-objects reports a failure" "push 対象を列挙できません" "$PY" "$ROOT/git-hooks/push-objects.py" missing 0000000000000000000000000000000000000000

# 「ら」の最後のバイトと n が、cp932 では 1 文字になる並び。読み違えると、名前を見落とす。
printf 'noxitro/solo\n' | "$PY" "$ROOT/git-hooks/private_repos.py" import
printf 'これらnoxitro/solo\n' > "$T/text"
check_repo() { "$PY" "$ROOT/git-hooks/private_repos.py" check < "$T/text"; }
run 1 "private_repos finds a name right after Japanese text" "非公開リポジトリの名前" check_repo

echo "failures: $failures"
[ "$failures" -eq 0 ]
