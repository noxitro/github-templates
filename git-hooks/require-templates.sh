#!/bin/sh
# 公開リポジトリに、共通の雛形 (required-templates.txt) が入っていることを必須にする。
#
#   require-templates.sh <push 先の URL> <リモート名> <local_sha> <remote_ref>   pre-push から呼ぶ
#   require-templates.sh --before-public <owner>/<repo>                          公開に切り替える前に name-guard.py から呼ぶ
#
# 足りなければ終了コード 1 と、標準エラーの理由。非公開リポジトリと、NOX_HOOKS_OWNER 以外のリポジトリは見ない。
#
# pre-push では、push するコミットに雛形があれば通す。既定ブランチ以外への push は、既定ブランチに入っていれば、
# 雛形を入れる前に分かれたブランチや、履歴のつながらないブランチ (gh-pages など) も通す。雛形を消したブランチは止める。
# 公開かどうかは、雛形が足りないときだけ GitHub に認証なしで聞く (手元の一覧は 1 日古いことがあり、
# 公開に切り替えた直後の push を見逃すため)。読めたときは gh でも聞き、非公開と答えたときだけ外す。
# 確かめられないときは止める。
set -u
DIR=$(dirname "$0")
. "$DIR/enabled.sh"

# このリポジトリは雛形の本体なので対象にしない。
target() {
  case "$1" in
    "$NOX_HOOKS_OWNER"/github-templates) return 1 ;;
    "$NOX_HOOKS_OWNER"/*) return 0 ;;
    *) return 1 ;;
  esac
}

required=$(tr -d '\r' < "$DIR/required-templates.txt" | grep -v -e '^#' -e '^[[:space:]]*$')
if [ -z "$required" ]; then
  echo "require-templates: $DIR/required-templates.txt を読めない" >&2
  exit 1
fi

how_to_add() {
  echo "  入れ方: リポジトリの中で次を実行し、増えたファイルをコミットする" >&2
  echo "    bash \"$(cd "$DIR/.." && { pwd -W 2>/dev/null || pwd; })/scripts/init-templates.sh\"" >&2
}

if [ "${1:-}" = --before-public ]; then
  slug=$(printf '%s\n' "${2:-}" | tr 'A-Z' 'a-z')
  target "$slug" || exit 0
  query='query($o:String!,$n:String!){repository(owner:$o,name:$n){'
  i=0
  for f in $required; do
    i=$((i + 1))
    query="$query f$i:object(expression:\"HEAD:$f\"){__typename}"
  done
  # 問い合わせは標準入力で渡す (Git Bash が引数の中のパスを書き換えることがあるため)。
  if ! absent=$(printf '%s' "$query}}" | gh api graphql -F query=@- -f o="${slug%%/*}" -f n="${slug#*/}" \
    --jq '.data.repository | to_entries[] | select(.value == null) | .key' 2>/dev/null); then
    echo "require-templates: $slug に雛形が入っているかを GitHub で確かめられないので止めた (gh のログインとリポジトリ名を確かめる)" >&2
    exit 1
  fi
  [ -n "$absent" ] || exit 0
  echo "require-templates: $slug を公開にする前に、共通の雛形を既定ブランチに入れる。足りないもの:" >&2
  i=0
  for f in $required; do
    i=$((i + 1))
    printf '%s\n' "$absent" | tr -d '\r' | grep -qx "f$i" && echo "    $f" >&2
  done
  how_to_add
  exit 1
fi

url=$1 remote=$2 sha=$3 remote_ref=$4
slug=$(nox_repo_slug "$url")
if [ -z "$slug" ]; then
  case "$url" in
    */*/*)
      echo "require-templates: push 先 ($url) のリポジトリ名を読み取れないので push を止めた。もう一度 push する" >&2
      exit 1
      ;;
  esac
fi
target "$slug" || exit 0

# $1 のツリーにある雛形を 1 行ずつ出す。
# shellcheck disable=SC2086
present() { git ls-tree --full-tree --name-only "$1" -- $required 2>/dev/null; }

# push 先と同じリモートの既定ブランチ。HEAD が無い (手で remote を足した) リポジトリでは main / master を見る。
def='' def_ref=''
for b in HEAD main master; do
  if def=$(git rev-parse -q --verify "refs/remotes/$remote/$b^{commit}" 2>/dev/null); then
    def_ref=refs/heads/$b
    [ "$b" != HEAD ] || def_ref=refs/heads/$(git symbolic-ref -q "refs/remotes/$remote/HEAD" | sed "s#^refs/remotes/$remote/##")
    break
  fi
done

in_tip=$(present "$sha")
in_def='' in_fork=''
if [ -n "$def" ] && [ "$remote_ref" != "$def_ref" ]; then
  in_def=$(present "$def")
  fork=$(git merge-base "$sha" "$def" 2>/dev/null) && in_fork=$(present "$fork")
fi
# $1 (1 行 1 つの一覧) に $2 があるか。push のたびに何度も見るので、grep を起動しない。
nl='
'
has() {
  case "$nl$1$nl" in
    *"$nl$2$nl"*) return 0 ;;
    *) return 1 ;;
  esac
}
absent=''
for f in $required; do
  has "$in_tip" "$f" && continue
  has "$in_def" "$f" && ! has "$in_fork" "$f" && continue
  absent="$absent $f"
done
[ -n "$absent" ] || exit 0

# 認証なしで読めれば公開。非公開と、存在しないリポジトリは 401 になる。
code=$(curl -q -s -L -m 15 -o /dev/null -w '%{http_code}' -H 'Git-Protocol: version=2' \
  "https://github.com/$slug.git/info/refs?service=git-upload-pack" 2>/dev/null) || code=000
case "$code" in
  200)
    # クラウドのセッションでは github.com への通信にプロキシが認証を付けるので、非公開でも読めてしまう。
    # gh が非公開とはっきり答えたときだけ外す。聞けないときは公開として扱う。
    [ "$(gh api "repos/$slug" --jq .private 2>/dev/null < /dev/null | tr -d '\r')" = true ] && exit 0
    ;;
  401 | 404) exit 0 ;;
  *)
    echo "require-templates: $slug が公開か非公開かを確かめられない (応答 $code) ので push を止めた。時間をおいて push し直す" >&2
    exit 1
    ;;
esac
# ほかの人のリポジトリのフォークには入れない。
curl -q -s -m 15 "https://api.github.com/repos/$slug" 2>/dev/null | grep -q '"fork": *true' && exit 0

echo "require-templates: $slug への push を止めた。公開リポジトリに必須の雛形が無い:" >&2
for f in $absent; do echo "    $f" >&2; done
how_to_add
if [ "$remote_ref" != "$def_ref" ]; then
  echo "  既定ブランチに入れたばかりなら、git fetch してから push し直す" >&2
fi
exit 1
