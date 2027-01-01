#!/bin/bash
# pre-commit が、ステージした変更の種類 (追加・変更・名前の変更・種類の変更) と名前によらず、中身を検査することの回帰テスト。
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SH=$(command -v sh)
T=$(mktemp -d)
trap 'rm -rf -- "$T"' EXIT
# Windows の Python は HOME ではなく USERPROFILE を見るので両方を差し替える。
export HOME="$T/home" USERPROFILE="$T/home" LOCALAPPDATA="$T" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GITHUB_ACTIONS=true
unset NOX_ALLOW_PRIVATE_TERMS NOX_PRIVATE_NAMES NOX_PRIVATE_TERMS NOX_PRIVATE_TERMS_ALLOWED
mkdir -p "$HOME" "$T/bin"
# 見るのは scan.sh に渡す一覧。gitleaks は自分で差分を読むので、ここでは通るだけのものに替える。
printf '#!/bin/sh\nexit 0\n' > "$T/bin/gitleaks"
chmod +x "$T/bin/gitleaks"
export PATH="$T/bin:$PATH"

fails=0
# hook <説明> <期待する終了コード> [<出力に含まれる文字列>...]: pre-commit を動かし、ステージを HEAD に戻す。
hook() {
  local label=$1 want=$2 got=0 text bad=''
  shift 2
  "$SH" "$ROOT/git-hooks/pre-commit" > "$T/out" 2>&1 || got=$?
  [ "$got" = "$want" ] || bad=" (終了コード $got、期待 $want)"
  for text in "$@"; do
    grep -qF -- "$text" "$T/out" || bad="$bad (出力に「$text」が無い)"
  done
  if [ -z "$bad" ]; then
    printf 'ok   %s\n' "$label"
  else
    printf 'FAIL %s%s\n' "$label" "$bad"
    sed 's/^/       | /' "$T/out"
    fails=$((fails + 1))
  fi
  if git rev-parse -q --verify HEAD > /dev/null; then git read-tree HEAD; else git read-tree --empty; fi
}
# add <名前 (printf の書式)> <中身> [<モード>]: OS が作れない名前もあるので、作業ツリーを通さずにステージする。
add() {
  local blob
  blob=$(printf '%s\n' "$2" | git hash-object -w --stdin)
  # shellcheck disable=SC2059
  { printf '%s %s\t' "${3:-100644}" "$blob"; printf "$1"; printf '\0'; } | git update-index -z --index-info
}
drop() { git update-index --force-remove "$1"; }
submodule() { git update-index --add --cacheinfo "160000,1111111111111111111111111111111111111111,$1"; }

# scan.sh が止める文言。このファイル自身が検査に当たらないように、実行時に組み立てる。
BAD="All rights $(printf reserved)"
LONG=$(seq 1 40)

git init -q "$T/repo"
cd "$T/repo"
git remote add origin https://github.com/noxitro/example.git
git config user.name Tester
git config user.email tester@users.noreply.github.com
git config core.hooksPath /dev/null
git config core.protectNTFS false   # Windows でも、Linux で作れる名前を扱う

add first.txt "$BAD"
hook "最初のコミットを検査する" 1 "[LICENSE] first.txt"

add old.txt "$LONG"
add bad.txt "$BAD"
add file.txt safe
add to-link safe
add link target 120000
git commit -qm base
hook "ステージが空なら通る" 0

# 名前だけの変更、消したファイル、サブモジュール (追加と、ファイルから変えたもの)。
drop old.txt
add renamed.txt "$LONG"
drop bad.txt
submodule sub
drop file.txt
submodule file.txt
hook "止めるものが無い変更は通る" 0

drop old.txt
add renamed.txt "$LONG"$'\n'"$BAD"
[ "$(git diff --cached --name-status | cut -c1)" = R ] || { echo "名前の変更として検出されていない" >&2; exit 1; }
add new.txt "$BAD"
add file.txt "$BAD"
add to-link "$BAD" 120000
add link "$BAD"
submodule sub
hook "変更の種類によらず検査する (追加・変更・名前の変更・種類の変更)" 1 \
  "[LICENSE] new.txt" "[LICENSE] file.txt" "[LICENSE] renamed.txt" "[LICENSE] to-link" "[LICENSE] link"

# 日本語.md、引用符や空白のある名前、UTF-8 でない名前 (「日本」の Shift_JIS のバイト列)。
add '\346\227\245\346\234\254\350\252\236.md' "$BAD"
add 'a "b".md' "$BAD"
add ' c ' "$BAD"
add '\223\372\226\173.md' "$BAD"
hook "名前によらず検査する" 1 "[LICENSE] 日本語.md" '[LICENSE] a "b".md' "[LICENSE]  c " "[LICENSE] $(printf '\223\372\226\173.md')"

# 1 行に 1 つの一覧で渡せない名前は、外さずに止める。
for name in 'a\tb.md' 'a\nb.md' 'a\n' 'a\rb.md'; do
  add "$name" safe
  hook "$name は止める" 1 "検査できない"
done

# 出力の途中で落ちる git。1 件目の名前の途中 (99 バイトの見出しと 3 文字) で切る。
mkdir "$T/cut"
cat > "$T/cut/git" <<SH
#!/bin/sh
case "\$*" in
  "diff --cached --raw "*) "$(command -v git)" "\$@" | head -c 102; exit 137 ;;
esac
exec "$(command -v git)" "\$@"
SH
chmod +x "$T/cut/git"
add aaaa.txt safe
add bbbb.txt "$BAD"
PATH="$T/cut:$PATH" hook "変更の一覧が途中で切れたときは止める" 1 "一覧を読めない"

printf 'broken' > "$T/index"
GIT_INDEX_FILE="$T/index" hook "変更の一覧を取れないときは止める" 1 "一覧を読めない"

echo "failures: $fails"
[ "$fails" -eq 0 ]
