#!/bin/bash
# Claude Code の PreToolUse フックの本体。エージェントの push が、共通の pre-push を通らずに外へ出るのを止める。
# 各リポジトリの .claude/hooks/push-guard.sh (入口) が、core.hooksPath の隣の claude-hooks/ にあるこのファイルを呼ぶ。
# 入力は標準入力、結果は終了コード・標準出力・標準エラーで返す (入口はそのまま Claude Code に渡す)。
# この約束を変えると全リポジトリの入口を配り直すことになるので、変えないこと。
#
# 公開リポジトリでは push した時点で公開される。push の後の CI (Secret scan) では間に合わないので、
# pre-push が確実に走る形の push だけを通す。
#
#   Bash / PowerShell の git push : 単独の 1 行で、決まった形
#       (git push [-u] [--force-with-lease] [--delete] [--tags] [origin] [<ref>...]) のものだけを通す。
#       --no-verify (省略形を含む)、git と push の間のオプション (-c / -C など)、環境変数の代入、
#       ほかのコマンドとの組み合わせ (&&・;・| など) は止める。そのうえで、このリポジトリの実効の
#       core.hooksPath が共通のフックを指していること、nox.hooks が false でないことを確かめる
#       (フックを入れていない新しい端末や、SessionStart が失敗したクラウドのセッションで止まる)。
#   git send-pack / git lfs push / gh api での contents・git の書き込み : 常に止める (git のフックを通らない)。
#       そのうえで、既定ブランチ (push 先の refs/remotes/<remote>/HEAD と main / master) の書き換え
#       (--force-with-lease) か削除 (--delete、:main) になるものは、Claude Code にユーザーへの確認を求める
#       (permissionDecision: ask)。ユーザーがその都度許可したときだけ実行させるため (AGENTS.snippet.md)。
#   gh repo create --push・git subtree push : 内部で git push するので、単独の 1 行であることと、
#       フックが入った環境かを確かめる。
#   push 先の所有者 : pre-push は所有者が OWNER でない push 先を検査しない (enabled.sh)。このリポジトリ (origin) が
#       OWNER のものなのに、ほかの所有者の URL やリモートへ push するものは止める (nox.hooks = true なら検査されるので通す)。
#       origin があり、origin も push 先も OWNER のものでなければ (このリポジトリを clone した人の push)、何も確かめずに通す。
#   MCP の GitHub ツールのうちファイルやコミットを書くもの (push_files など) : 常に止める。
#
# push かどうかは、引用符・コメント・ヒアドキュメントの中 (コミットメッセージや PR の本文) を除いて、git の後の最初の語
# (サブコマンド) で見る。git stash push や git commit -m "... push ..." は push ではない。
#
# 事故を防ぐためのもので、わざと抜けようとするエージェントへの境界ではない
# (スクリプトに書いて実行する push、GraphQL でのコミットなどは見ていない)。
#
# 入力は標準入力の JSON (tool_name / tool_input.command / cwd)。止めるときは終了コード 2 と標準エラーの理由。
# Bash・PowerShell・MCP のすべての呼び出しで走るので、関係しない入力は Python を起動する前に抜ける。
set -uo pipefail

deny() {
  echo "push-guard: $1" >&2
  echo "  push は、単独の 1 行の git push origin <ブランチ> で行う (共通の pre-push を通る形)。" >&2
  echo "  フックが入っていないと言われたら、自分で設定を変えずにユーザーに導入を頼む (github-templates の README)。" >&2
  exit 2
}

input=$(cat)

py=''
find_py() {
  [ -z "$py" ] || return 0
  # pre-push (git-hooks/find-python.sh) と同じものを探す。
  for c in python3 python; do
    if "$c" -c 'import sys; sys.exit(sys.version_info[0] != 3)' >/dev/null 2>&1; then py=$c; return 0; fi
  done
  return 1
}

# GitHub に書く文章 (PR・Issue の本文など) に、非公開リポジトリの名前が入っていないか (name-guard.py)。
# gh と、書き込みの名前を持つ MCP ツールの呼び出しのときだけ Python を起動する。Python が無ければ見ない
# (push の判定は下で止める)。name-guard.py は止めるとき 10 を返す。それ以外の失敗 (例外など) も通さない。
case "$input" in
  *gh[[:space:]\'\\]*|*gh.exe*|*mcp__*__create_*|*mcp__*__update_*|*mcp__*__add_*|*mcp__*__merge_*|*mcp__*__edit_*|\
  *mcp__*__submit_*|*mcp__*__post_*|*mcp__*__reply_*|*mcp__*__comment_*|*mcp__*__request_*|*mcp__*__fork_*|\
  *mcp__*_write\"*)
    if find_py; then
      r=$(printf '%s' "$input" | "$py" "$(dirname "$0")/name-guard.py" 2>&1)
      case $? in
        0) ;;
        10) echo "name-guard: $r" >&2; exit 2 ;;
        *) echo "name-guard: 検査を完了できなかった: $r" >&2; exit 2 ;;
      esac
    fi
    ;;
esac

case "$input" in
  *push*|*send-pack*|*gh*api*|*commit_files*|*create_or_update_file*|*delete_file*|*create_commit*|*update_file*) ;;
  *) exit 0 ;;
esac

# 読めないのに通さない。ここまで来た入力は push に関係しうる。
find_py || deny "Python が無く、入力を読めないので push かどうか判定できない (Python 3 を入れる)。"

# 判定の本体は隣の push-guard.py (引用符の扱いや区切りの分割を sh で書くと誤りやすいため)。入力は標準入力で渡す。
result=$(printf '%s' "$input" | "$py" "$(dirname "$0")/push-guard.py" 2>&1) || deny "入力を読めなかった: $result"
verdict=$(printf '%s\n' "$result" | head -1)
rest=$(printf '%s\n' "$result" | tail -n +2)
case "$verdict" in
  allow) exit 0 ;;
  deny) deny "$rest" ;;
  check) ;;
  *) deny "判定できなかった: $result" ;;
esac
# check の 2 行目が作業ディレクトリ、3 行目が種類 (push / subtree / gh)、4 行目が push 先の指定 (空なら既定)。
# 5 行目は、既定ブランチの書き換えか削除になる push でユーザーに確認を求める JSON。下の検査を通ったら出す。
wd=$(printf '%s\n' "$result" | sed -n 2p)
kind=$(printf '%s\n' "$result" | sed -n 3p)
target=$(printf '%s\n' "$result" | sed -n 4p)
ask=$(printf '%s\n' "$result" | sed -n 5p)

# 以下の判定は git 自身に読ませる。このフックはエージェントのコマンドと同じ環境変数で動くので、
# GIT_CONFIG_COUNT / GIT_CONFIG_GLOBAL などで設定を変えていても、push のときと同じ実効値が見える
# (認証や名義を GIT_CONFIG_* で与える環境もあるので、変数があること自体では止めない)。
cd "${wd:-.}" 2>/dev/null || deny "作業ディレクトリ ${wd:-} に入れない。"

# push 先の所有者を、pre-push (enabled.sh) と同じ形で見る。
# クラウドのセッションの origin (http://.../git/<owner>/<repo>) も同じ形で拾える。
OWNER=noxitro
owned() { printf '%s\n' "$1" | grep -qiE "[:/]${OWNER}/[^/]+/?$"; }

# push 先の URL (pushurl が複数あれば 1 行ずつ)。リモート名でなければ URL として読み、insteadOf を展開する。
push_urls() {
  r=$1
  if [ -z "$r" ]; then
    # git と同じ順: pushRemote、remote.pushDefault、branch.<b>.remote、リモートが 1 つだけならそれ、なければ origin。
    br=$(git symbolic-ref -q --short HEAD 2>/dev/null || true)
    remotes=$(git remote 2>/dev/null || true)
    r=$({ [ -n "$br" ] && git config "branch.$br.pushRemote"; } || git config remote.pushDefault ||
      { [ -n "$br" ] && git config "branch.$br.remote"; } ||
      { case "$remotes" in '' | *$'\n'*) false ;; *) printf '%s\n' "$remotes" ;; esac; } || echo origin)
  fi
  git remote get-url --push --all "$r" 2>/dev/null || git ls-remote --get-url "$r" 2>/dev/null || printf '%s\n' "$r"
}

flag=$(git config --bool nox.hooks 2>/dev/null || true)
if [ "$kind" = gh ] && [ -z "$target" ]; then
  # gh repo create <name> は、gh でログインしているアカウントに作る (所有者はここでは分からないので、検査される側として扱う)。
  urls=''
  target_owned=true
else
  if [ "$kind" = gh ]; then urls="https://github.com/$target"; else urls=$(push_urls "$target"); fi
  target_owned=true
  while IFS= read -r u; do
    owned "$u" || target_owned=false
  done <<EOF
$urls
EOF
fi
if [ "$target_owned" = false ] && [ "$flag" != true ]; then
  o=$(git remote get-url origin 2>/dev/null || true)
  # origin が無いリポジトリ (gh repo create --source=. --push で作るものなど) は、clone した人のものとは言えないので止める。
  if [ -z "$o" ] || owned "$o"; then
    deny "push 先 ($(printf '%s' "$urls" | tr '\n' ' ')) は所有者が $OWNER でないので、共通の pre-push が検査しない。検査してよい push 先なら、ユーザーがこのリポジトリで git config nox.hooks true を設定する。"
  fi
  # このリポジトリも push 先もほかの人のもの (公開リポジトリを clone した人の push)。共通のフックの対象外なので通す。
  # (共通のフックが入っていない環境では、ここへ来る前に入口が止める。)
  [ -z "$ask" ] || printf '%s\n' "$ask"
  exit 0
fi
hp=$(git config --type=path core.hooksPath 2>/dev/null || git config core.hooksPath 2>/dev/null || true) # ~ と ~user は git に展開させる
[ -n "$hp" ] || deny "core.hooksPath が設定されていない (共通のフックが入っていない)。"
case "$hp" in
  /* | [A-Za-z]:[\\/]* | '~'*) ;;
  *) hp="$(git rev-parse --show-toplevel 2>/dev/null)/$hp" ;;
esac
case "$hp" in '~/'*) hp="${HOME:-}${hp#\~}" ;; esac
for f in pre-push enabled.sh scan.sh; do
  [ -f "$hp/$f" ] || deny "core.hooksPath ($hp) が共通のフックを指していない ($f が無い)。"
done
[ "$(git config --bool nox.hooks 2>/dev/null)" != false ] || deny "このリポジトリは nox.hooks = false で、pre-push の検査が外れている。"
[ -z "$ask" ] || printf '%s\n' "$ask"
exit 0
