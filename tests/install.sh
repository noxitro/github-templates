#!/bin/bash
# git-hooks/install.sh が、共有の clone に「手元の変更」を作らないかの回帰テスト。self-check から呼ぶ。
# 手元でも bash tests/install.sh で動く。git の記録と違う実行権限を付けると、次の git pull が止まる。
# 一時的な clone 元を作って試し、global の git 設定は一時ファイルに書かせる。
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf -- "$T"' EXIT
export HOME="$T/home" GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
mkdir -p "$HOME"
git config --global user.name test
git config --global user.email test@example.invalid
git config --global init.defaultBranch main

# clone 元: 権限は git の記録どおり、install.sh はいまの作業ツリーの版
mkdir -p "$T/src"
git -C "$ROOT" checkout-index -a --prefix="$T/src/"
cp "$ROOT/git-hooks/install.sh" "$T/src/git-hooks/install.sh"
echo '#!/bin/sh' > "$T/src/git-hooks/日本語.sh"   # ASCII でない名前も、ほかと同じに扱う
git init -q "$T/src"
git -C "$T/src" add -A && git -C "$T/src" commit -qm v1
C="$T/clone"
git clone -q "$T/src" "$C"

fails=0
check() { # $1 = 説明, $2 = 期待, $3 = 実際
  if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s (want %s, got %s)\n' "$1" "$2" "$3"; fails=$((fails + 1)); fi
}
# install.sh が書く core.hooksPath は別の一時ファイルに入れる (このテストのコミットで共通のフックを動かさない)
install() { (cd "$T" && GIT_CONFIG_GLOBAL="$T/installed" sh "$1/git-hooks/install.sh" >/dev/null 2>"$T/err"); }
changed() { git -C "$C" status --porcelain | tr '\n' ' '; }
hooks_ready() { # git が直接実行するフックに、実行権限があるか
  for h in pre-commit commit-msg pre-push post-checkout post-commit post-merge; do [ -x "$1/git-hooks/$h" ] || { echo "$h"; return; }; done
  echo yes
}
advance() { # clone 元で、共有フックを全部書き換える
  for f in "$T"/src/git-hooks/*.sh "$T"/src/git-hooks/*.py; do echo "# $1" >> "$f"; done
  git -C "$T/src" commit -qam "$1"
}

install "$C"
check "終了コード" 0 "$?"
check "clone に変更を作らない" "" "$(changed)"
check "フックを実行できる" yes "$(hooks_ready "$C")"
check "core.hooksPath を設定する" yes "$(git config --file "$T/installed" core.hooksPath | grep -q '/clone/git-hooks$' && echo yes || echo no)"
advance v2
git -C "$C" pull -q --ff-only 2>/dev/null
check "install.sh の後でも更新できる" 0 "$?"

# 以前の install.sh は *.sh と *.py のすべてに実行権限を付けていた。そのままの clone も、実行し直せば直る
chmod +x "$C"/git-hooks/*.sh "$C"/git-hooks/*.py
install "$C"
check "余計に付いた権限を戻す" "" "$(changed)"
advance v3
git -C "$C" pull -q --ff-only 2>/dev/null
check "権限を戻した後は更新できる" 0 "$?"

# 中身を手で直しているときに、それを消さない
echo '# local' >> "$C/git-hooks/require-templates.sh"
install "$C"
check "中身の変更は残す" '# local' "$(tail -1 "$C/git-hooks/require-templates.sh")"

# git の clone でない写しで、権限が落ちていても動く
mkdir -p "$T/copy"
cp -R "$T/src/git-hooks" "$T/copy/"
chmod a-x "$T"/copy/git-hooks/*
install "$T/copy"
check "clone でない写し: 終了コード" 0 "$?"
check "clone でない写し: フックを実行できる" yes "$(hooks_ready "$T/copy")"

echo "failures: $fails"
[ "$fails" -eq 0 ]
