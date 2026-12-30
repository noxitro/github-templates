#!/bin/bash
# claude-hooks/session-start.sh (Claude Code on the web の本体) が、push の前の検査に要る履歴と既定ブランチを揃えるかの
# 回帰テスト。self-check から呼ぶ。手元でも bash tests/session-start-cloud.sh で動く。
# GitHub の代わりに、手元に作ったリポジトリを origin にする。install.sh と gitleaks の取得は偽物に差し替える。
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf -- "$T"' EXIT
export HOME="$T/home" GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
mkdir -p "$HOME"
git config --global user.name test
git config --global user.email test@example.invalid
git config --global init.defaultBranch main

# 本体だけを写し、周りのスクリプトは何もしない偽物にする
mkdir -p "$T/shared/claude-hooks" "$T/shared/git-hooks"
cp "$ROOT/claude-hooks/session-start.sh" "$T/shared/claude-hooks/"
for f in install.sh install-gitleaks.sh; do echo 'exit 0' > "$T/shared/git-hooks/$f"; done

git init -q "$T/src"
for i in 1 2 3; do
  echo "$i" > "$T/src/a.txt"
  git -C "$T/src" add -A && git -C "$T/src" commit -qm "c$i"
done
git clone -q --bare "$T/src" "$T/origin.git"

fails=0
check() { # $1 = 説明, $2 = 期待, $3 = 実際
  if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s (want %s, got %s)\n' "$1" "$2" "$3"; fails=$((fails + 1)); fi
}
start() { # $1 = リポジトリ, $2 = CLAUDE_CODE_REMOTE
  (cd "$T" && CLAUDE_CODE_REMOTE="${2-true}" CLAUDE_PROJECT_DIR="$1" bash "$T/shared/claude-hooks/session-start.sh" 2>"$T/err")
}
cloud_clone() { # クラウドのコンテナの clone と同じ形: 浅く、origin/HEAD が無い
  rm -rf "$1"
  git clone -q --depth 1 "file://$T/origin.git" "$1"
  git -C "$1" symbolic-ref --delete refs/remotes/origin/HEAD
  git -C "$1" switch -q -c work
}
shallow() { git -C "$1" rev-parse --is-shallow-repository; }
head_of() { git -C "$1" symbolic-ref -q --short refs/remotes/origin/HEAD || echo none; }

R="$T/repo"
cloud_clone "$R"
start "$R" ""
check "手元 (web でない) では履歴を取らない" true "$(shallow "$R")"
check "手元 (web でない) では既定ブランチを設定しない" none "$(head_of "$R")"

start "$R"
check "終了コード" 0 "$?"
check "浅い clone の履歴を取る" false "$(shallow "$R")"
check "全部のコミットが揃う" 3 "$(git -C "$R" rev-list --count HEAD)"
check "既定ブランチを設定する" origin/main "$(head_of "$R")"
check "作業ブランチを変えない" work "$(git -C "$R" symbolic-ref --short HEAD)"
check "うまくいったら何も言わない" "" "$(cat "$T/err")"

git -C "$R" update-ref refs/remotes/origin/other HEAD
git -C "$R" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/other
start "$R"
check "設定済みの既定ブランチは変えない" origin/other "$(head_of "$R")"

# 取れないときもセッションを止めず、push が止まることと直し方を知らせる
cloud_clone "$R"
git -C "$R" remote set-url origin "file://$T/missing.git"
start "$R"
check "origin に届かなくても終了コードは 0" 0 "$?"
check "履歴を取れなかったことを知らせる" yes "$(grep -q 'git fetch --unshallow' "$T/err" && echo yes || echo no)"
check "既定ブランチを設定できなかったことを知らせる" yes "$(grep -q 'git remote set-head' "$T/err" && echo yes || echo no)"

git init -q "$T/no-remote"
start "$T/no-remote"
check "origin の無いリポジトリ: 終了コード" 0 "$?"
check "origin の無いリポジトリ: 何も言わない" "" "$(cat "$T/err")"
mkdir -p "$T/plain"
start "$T/plain"
check "git でないフォルダ: 終了コード" 0 "$?"
check "git でないフォルダ: 何も言わない" "" "$(cat "$T/err")"

echo "failures: $fails"
[ "$fails" -eq 0 ]
