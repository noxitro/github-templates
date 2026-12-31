#!/bin/bash
# 共通の Secret scan (.github/workflows/secret-scan.yml) の「Repo-specific scan」が、どんな名前のファイルも検査することの回帰テスト。
# 手順をワークフローから取り出し、模擬リポジトリの中で動かす。手元でも bash tests/secret-scan.sh で動く。
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf -- "$T"' EXIT
# CI と同じ条件にする (手元の一覧は無く、Python は標準入出力を UTF-8 で扱う)。
# Windows の Python は HOME ではなく USERPROFILE を見るので、両方を差し替える。
export HOME="$T/home" USERPROFILE="$T/home" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GITHUB_ACTIONS=true PYTHONUTF8=1
unset NOX_PRIVATE_NAMES NOX_PRIVATE_TERMS NOX_ALLOW_PRIVATE_TERMS NOX_PUSH_URL
mkdir "$HOME"

awk '
  /^      - name: Repo-specific scan$/ { step = 1; next }
  step && /^      [-#]/ { exit }
  run { print substr($0, 11) }
  step && /^        run: \|$/ { run = 1 }
' "$ROOT/.github/workflows/secret-scan.yml" > "$T/step.sh"
grep -q 'scan\.sh' "$T/step.sh" || { echo "ワークフローから手順を取り出せない" >&2; exit 1; }

fails=0
# scan <説明> <期待する終了コード> <出力に含まれる文字列 (空なら見ない)> <イベント> [<push 前のコミット>]
scan() {
  local got=0
  EVENT=$4 BEFORE=${5:-} SHA=$(git rev-parse HEAD) \
    bash --noprofile --norc -eo pipefail "$T/step.sh" > "$T/out" 2>&1 || got=$?
  if [ "$got" = "$2" ] && { [ -z "$3" ] || grep -qF -- "$3" "$T/out"; }; then
    printf 'ok   %s\n' "$1"
  else
    printf 'FAIL %s (終了コード %s、期待 %s「%s」)\n' "$1" "$got" "$2" "$3"
    sed 's/^/       | /' "$T/out"
    fails=$((fails + 1))
  fi
}
# add <名前 (printf の書式)> <中身> [<モード>]: OS が作れない名前もあるので、作業ツリーを通さずにステージする。
add() {
  local blob
  blob=$(printf '%s\n' "$2" | git hash-object -w --stdin)
  # shellcheck disable=SC2059
  { printf '%s %s\t' "${3:-100644}" "$blob"; printf "$1"; printf '\0'; } | git update-index -z --index-info
}
commit() { git commit -qm "$1"; git rev-parse HEAD; }
restart() { git reset -q --soft "$base"; git read-tree "$base"; }

# scan.sh が止める文言。このファイル自身が検査に当たらないように、実行時に組み立てる。
BAD="All rights $(printf reserved)"
JA='docs/\346\227\245\346\234\254\350\252\236.md'   # docs/日本語.md

git init -q "$T/repo"
cd "$T/repo"
mkdir .nox-hooks
cp -R "$ROOT/git-hooks" .nox-hooks/
git config user.name Tester
git config user.email tester@users.noreply.github.com
git config core.protectNTFS false   # Windows でも、Linux で作れる名前を扱う
add README.md safe
add old.md "$BAD"
add "$JA" safe
base=$(commit base)

# 差分の検査 (push)。old.md は変えていないので見ない。
add "$JA" 'safe 2'
commit ja > /dev/null
scan "差分: 日本語の名前のファイルを数える" 0 "検査対象: 1" push "$base"
add "$JA" "$BAD"
bad=$(commit ja-bad)
scan "差分: 日本語の名前のファイルを検査する" 1 "[LICENSE] docs/日本語.md" push "$base"
git rm -q --cached docs/日本語.md
commit ja-removed > /dev/null
scan "差分: 消したファイルは見ない" 0 "対象ファイルなし" push "$bad"

restart
git rm -q --cached old.md
add '\346\226\260.md' "$BAD"   # 新.md
commit renamed > /dev/null
scan "差分: 日本語の名前に変えたファイルを検査する" 1 "[LICENSE] 新.md" push "$base"

# 全ツリーの検査 (pull_request と、最初の push)。
restart
git rm -q --cached old.md
clean=$(commit clean)
scan "全ツリー: 問題が無ければ通る" 0 "検査対象: 2" pull_request
add "$JA" "$BAD"
commit ja-bad > /dev/null
scan "全ツリー: 日本語の名前のファイルを検査する" 1 "[LICENSE] docs/日本語.md" pull_request
scan "最初の push: 日本語の名前のファイルを検査する" 1 "[LICENSE] docs/日本語.md" push 0000000000000000000000000000000000000000

# ほかの、引用符が付く名前と、UTF-8 でない名前 (「日本」の Shift_JIS のバイト列と、途中で切れた UTF-8)。
base=$clean
for name in 'a "b".md' '\223\372\226\173.md' 'x\346\227'; do
  restart
  add "$name" "$BAD"
  commit name > /dev/null
  scan "差分: $name を検査する" 1 "[LICENSE] " push "$base"
  scan "全ツリー: $name を検査する" 1 "[LICENSE] " pull_request
done

# 1 行に 1 つの一覧で渡せない名前は、外さずに止める。
for name in 'a\tb.md' 'a\nb.md' 'a\rb.md'; do
  restart
  add "$name" safe
  commit name > /dev/null
  scan "差分: $name は止める" 1 "検査できない" push "$base"
  scan "全ツリー: $name は止める" 1 "検査できない" pull_request
done

# シンボリックリンク (120000) と、ふつうのファイルからそれに変えたものも見る。
restart
add link.md "$BAD" 120000
add README.md "$BAD" 120000
commit link > /dev/null
scan "差分: シンボリックリンクを検査する" 1 "[LICENSE] link.md" push "$base"
scan "差分: 種類を変えたファイルを検査する" 1 "[LICENSE] README.md" push "$base"
scan "全ツリー: シンボリックリンクを検査する" 1 "[LICENSE] link.md" pull_request

# サブモジュールの中身は別のリポジトリにあるので見ない。
restart
git update-index --add --cacheinfo "160000,$base,sub"
commit submodule > /dev/null
scan "差分: サブモジュールは見ない" 0 "対象ファイルなし" push "$base"
scan "全ツリー: サブモジュールは見ない" 0 "検査対象: 2" pull_request

# 中身を読めないファイルと、一覧を取れないフォルダは、外さずに止める。
lose() { # $1 = 無いオブジェクトのモードと種類
  local tree
  restart
  tree=$({ git ls-tree "$base"; printf '%s 1111111111111111111111111111111111111111\tlost\n' "$1"; } | git mktree --missing)
  git update-ref HEAD "$(git commit-tree -p "$base" -m lost "$tree")"
}
lose '100644 blob'
scan "差分: 中身を読めないファイルは止める" 1 "オブジェクトが見つからない" push "$base"
scan "全ツリー: 中身を読めないファイルは止める" 1 "オブジェクトが見つからない" pull_request
lose '040000 tree'
scan "差分: 一覧を取れないフォルダは止める" 128 "" push "$base"
scan "全ツリー: 一覧を取れないフォルダは止める" 128 "" pull_request

echo "failures: $fails"
[ "$fails" -eq 0 ]
