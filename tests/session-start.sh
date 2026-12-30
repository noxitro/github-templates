#!/bin/bash
# templates/.claude/hooks/session-start.sh (入口) の手元の分岐の回帰テスト。self-check から呼ぶ。手元でも bash tests/session-start.sh で動く。
# 一時的な「origin」と共有の clone を作り、global の core.hooksPath をその clone の git-hooks/ に向けて試す。
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
S="$ROOT/templates/.claude/hooks/session-start.sh"
T=$(mktemp -d)
trap 'rm -rf -- "$T"' EXIT

export HOME="$T/home" GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
unset CLAUDE_CODE_REMOTE
mkdir -p "$HOME"
git config --global user.name test
git config --global user.email test@example.invalid
git config --global init.defaultBranch main

# origin: git-hooks/ だけの版 (claude-hooks/ がまだ無い)
git init -q "$T/src"
mkdir -p "$T/src/git-hooks"
echo v1 > "$T/src/git-hooks/pre-push"
git -C "$T/src" add -A && git -C "$T/src" commit -qm v1
git clone -q --bare "$T/src" "$T/origin.git"
C="$HOME/.config/nox/github-templates"
git clone -q "$T/origin.git" "$C"
git config --global core.hooksPath "$C/git-hooks"

advance() { # origin を 1 コミット進める ($1 = 版の名前)
  mkdir -p "$T/src/claude-hooks"
  echo "$1" > "$T/src/claude-hooks/push-guard.sh"
  git -C "$T/src" add -A && git -C "$T/src" commit -qm "$1" && git -C "$T/src" -c core.hooksPath="$T/no-hooks" push -q "$T/origin.git" main # 偽の共通フックを通さない
}
start() { (cd "$T" && bash "$S"); }
version() { cat "$C/claude-hooks/push-guard.sh" 2>/dev/null || echo none; }

fails=0
check() { # $1 = 説明, $2 = 期待, $3 = 実際
  if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s (want %s, got %s)\n' "$1" "$2" "$3"; fails=$((fails + 1)); fi
}

out=$(start)
check "claude-hooks/ が無いと標準出力で知らせる" yes "$(printf '%s' "$out" | grep -q 'claude-hooks/ が無く' && echo yes || echo no)"

rm -f "$C/.git/nox-session-start-fetch" # 上の実行で取得した記録を消す
advance v2
start >/dev/null
check "main で変更が無ければ fast-forward する" v2 "$(version)"
out=$(start)
check "本体があれば何も知らせない" "" "$out"

advance v3
start >/dev/null
check "6 時間以内は取りに行かない" v2 "$(version)"

rm -f "$C/.git/nox-session-start-fetch"
echo local > "$C/git-hooks/pre-push"
start >/dev/null
check "追跡しているファイルに変更があれば更新しない" v2 "$(version)"
git -C "$C" checkout -q -- git-hooks/pre-push

git -C "$C" checkout -q -b other
start >/dev/null
check "main 以外をチェックアウトしていれば更新しない" v2 "$(version)"
git -C "$C" checkout -q main

start >/dev/null
check "条件が揃えば次の版まで進む" v3 "$(version)"

# Claude Code on the web の分岐は ~/.config/nox/github-templates を clone するので、ここでは試さない (ネットワークが要る)。
# clone した後に呼ぶ本体は tests/session-start-cloud.sh で試す。

echo "failures: $fails"
[ "$fails" -eq 0 ]
