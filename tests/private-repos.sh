#!/bin/bash
# 非公開リポジトリの名前の検査 (git-hooks/private_repos.py・claude-hooks/name-guard.py・pre-push) の回帰テスト。
# self-check から呼ぶ。手元でも bash tests/private-repos.sh で動く。gh は使わない (一覧は import で作る)。
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
G="$ROOT/templates/.claude/hooks/push-guard.sh"
PY=$(command -v python3 >/dev/null 2>&1 && python3 -c 'import json' 2>/dev/null && echo python3 || echo python)
T=$(mktemp -d)
trap 'rm -rf -- "$T"' EXIT
native() { (cd "$1" && { pwd -W 2>/dev/null || pwd; }); }
export HOME="$T/home" NOX_PRIVATE_REPOS_NO_SYNC=1
mkdir -p "$HOME"
NOX_PRIVATE_REPOS="$(native "$T")/private-repos.sha256"
export NOX_PRIVATE_REPOS
printf '%s\n' noxitro/secret-repo noxitro/solo Noxitro/My.App | "$PY" "$ROOT/git-hooks/private_repos.py" import
if grep -qi 'secret\|solo' "$T/private-repos.sha256"; then
  echo "FAIL: キャッシュに名前が平文で入っている" >&2
  exit 1
fi

fails=0
ok() { printf 'ok   %s\n' "$1"; }
ng() { printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }

# 照合 (private_repos.py check)
check() {
  exp=$1 target=$2 text=$3
  if printf '%s' "$text" | "$PY" "$ROOT/git-hooks/private_repos.py" check --target "$target" 2>/dev/null; then got=pass; else got=hit; fi
  [ "$got" = "$exp" ] && ok "check $got [$target] $text" || ng "check $got (want $exp) [$target] $text"
}
check hit  noxitro/public "see secret-repo for details"
check hit  noxitro/public "SECRET-REPO の確認"
check hit  noxitro/public "https://github.com/noxitro/secret-repo/pull/3"
check hit  noxitro/public "\`noxitro/secret-repo.git\`"
check hit  noxitro/public "my-secret-repo-v2"
check hit  noxitro/public "noxitro/solo"
check hit  noxitro/public "my.app で試した"
check pass noxitro/public "solo で試した"
check pass noxitro/public "secret repo (空白区切りは別の語)"
check pass noxitro/public "secretrepo"
check pass noxitro/public "someone/solo"
check pass noxitro/secret-repo "noxitro/solo と secret-repo"
check pass https://github.com/noxitro/secret-repo.git "noxitro/solo"
check hit  "" "secret-repo"

# name-guard (push-guard の入口から)
git -C "$T" init -q repo
git -C "$T/repo" remote add origin https://github.com/noxitro/example
git -C "$T/repo" config core.hooksPath "$(native "$ROOT/git-hooks")"
CWD=$(native "$T/repo")
run() {
  exp=$1 tool=$2 input=$3
  json=$("$PY" -c '
import json,sys
tool,inp,cwd=sys.argv[1:4]
ti=json.loads(inp) if tool.startswith("mcp__") else {"command":inp}
print(json.dumps({"tool_name":tool,"tool_input":ti,"cwd":cwd}))' "$tool" "$input" "$CWD")
  out=$(printf '%s' "$json" | (cd "$T/repo" && bash "$G") 2>&1); rc=$?
  got=allow; [ "$rc" -eq 2 ] && got=deny; { [ "$rc" -ne 0 ] && [ "$rc" -ne 2 ]; } && got="error($rc)"
  if [ "$got" = "$exp" ]; then ok "guard $got $tool $(printf '%s' "$input" | head -1)"; else ng "guard $got (want $exp) $tool $input
     $out"; fi
}
printf '確認には secret-repo を使った\n' > "$T/body.md"
printf '確認には非公開リポジトリ 1 つを使った\n' > "$T/clean.md"
B=$(native "$T")/body.md
C=$(native "$T")/clean.md
run deny Bash "gh pr create --title t --body 'secret-repo で確認した'"
run deny Bash "gh pr edit 3 --repo noxitro/public --body-file $B"
run deny Bash "gh pr create -F $B"
run allow Bash "gh pr edit 3 --repo noxitro/public --body-file $C"
run allow Bash "gh pr create --repo noxitro/secret-repo --body 'noxitro/solo と同じ'"
run allow Bash "gh pr view 3 --repo noxitro/secret-repo"
run allow Bash "gh pr list --search secret-repo"
run deny Bash "gh issue comment 5 --body \"see noxitro/solo\""
run deny Bash "$(printf 'gh pr create --body-file - <<EOF\nsecret-repo\nEOF')"
run deny Bash "gh api repos/noxitro/public/issues/1/comments -f body='secret-repo'"
run allow Bash "gh api repos/noxitro/secret-repo/issues/1/comments -f body='secret-repo'"
run allow Bash "gh api repos/noxitro/public/issues -q '.[].title'"
run deny Bash "gh api graphql -f query='mutation { x(body: \"secret-repo\") }'"
run deny Bash "gh repo create noxitro/new-thing --public --description 'fork of secret-repo'"
run allow Bash "gh repo create noxitro/new-thing --private --description 'fork of secret-repo'"
run deny Bash "gh release create v1 --notes 'from secret-repo'"
run allow Bash "echo secret-repo"
run allow Bash "git commit -m 'secret-repo'"
run deny mcp__github__create_pull_request '{"owner":"noxitro","repo":"public","title":"t","body":"secret-repo"}'
run allow mcp__github__create_pull_request '{"owner":"noxitro","repo":"secret-repo","title":"t","body":"noxitro/solo"}'
run allow mcp__github__get_pull_request '{"owner":"noxitro","repo":"public","body":"secret-repo"}'
run deny mcp__github__add_issue_comment '{"owner":"noxitro","repo":"public","issue_number":1,"body":"noxitro/solo"}'
# 本文に書いた --repo / -R / repos/<owner>/<name> を宛先と取り違えない
run deny Bash "gh pr create --body 'pass --repo noxitro/secret-repo to the script'"
run deny Bash "$(printf 'gh pr create --body-file - <<EOF\nuse -R noxitro/solo\nEOF')"
run deny Bash "gh api graphql -f query='{ x(path: \"repos/noxitro/solo/issues\") }'"
# 本文のファイル: 読めなければ止める。Git Bash のパス・空白入り・release の -F と --notes-file・gist
mkdir -p "$T/sp ace"
printf 'secret-repo\n' > "$T/sp ace/b.md"
run deny Bash "gh pr create --body-file '$(native "$T")/sp ace/b.md'"
run deny Bash "gh pr create --body-file $T/body.md"
run deny Bash "gh pr create --body-file \$TMPDIR/missing.md"
run deny Bash "gh release create v1 -F $B"
run deny Bash "gh release create v1 --notes-file=$B"
run deny Bash "gh gist create $B"
run allow Bash "$(printf 'cat > n.md <<EOF\nok\nEOF\ngh pr create --body-file n.md')"
# コメントを書くほかのコマンド・パスで書いた gh
run deny Bash "gh pr close 3 --comment 'moved to secret-repo'"
run deny Bash "gh issue close 3 -c 'see noxitro/solo'"
run deny Bash "/usr/bin/gh pr comment 3 --body secret-repo"
run deny PowerShell "& 'C:\\Program Files\\GitHub CLI\\gh.exe' pr comment 3 --body 'secret-repo'"
run deny PowerShell "gh pr create --body \"secret-repo\" --title t"
# MCP の *_write
run deny mcp__github__issue_write '{"owner":"noxitro","repo":"public","body":"secret-repo"}'
run deny mcp__abc123__add_issue_comment '{"owner":"noxitro","repo":"public","body":"secret-repo"}'
run allow mcp__linear__create_issue '{"title":"secret-repo"}'
run allow mcp__abc123__browser_click '{"text":"secret-repo"}'
# 誤って止めない: 宛先の違う読み取りと、非公開の宛先
# 同じコマンドに非公開の名前があれば、別の呼び出しのものでも止める (全文で照合する。安全側の誤検出)
run deny Bash "gh pr view 1 --repo noxitro/secret-repo; gh pr create --body ok"
run allow Bash "GH_REPO=noxitro/secret-repo gh pr create --body 'noxitro/solo'"
run allow Bash "echo high five"
run deny Bash "gh pr new --title t --body 'secret-repo で確認した'"
# 端末にコマンドを打つ MCP のツールも、Bash・PowerShell と同じに見る
term() { # term <deny|allow> <コマンド> [cwd] [tab_id]
  run "$1" mcp__terminal__run_in_terminal "$("$PY" -c 'import json,sys
a=sys.argv[1:]+["",""]; print(json.dumps({k:v for k,v in (("command",a[0]),("cwd",a[1]),("tab_id",a[2])) if v}))' "${@:2}")"
}
git -C "$T" init -q private
git -C "$T/private" remote add origin https://github.com/noxitro/secret-repo
term deny "gh pr create --title t --body 'see secret-repo'"
term deny "gh pr edit 3 --repo noxitro/public --body-file $B"
term allow "gh pr create --title t --body 'see another repo'"
term allow "gh pr view 3 --repo noxitro/secret-repo"
# 宛先は、新しいタブなら cwd、使い回すタブなら分からない (公開として扱い、相対パスの本文は止める)
term allow "gh pr create --title t --body 'see noxitro/solo'" "$(native "$T/private")"
term deny "gh pr create --title t --body 'see noxitro/solo'" "" c1
for f in clean.md ../../../README.md; do
  term deny "gh pr create --title t --body-file $f" "" c1
done
term deny "cd docs; gh pr create --title t --body-file clean.md" "" c1
GH_REPO=noxitro/secret-repo term deny "gh pr create --title t --body 'see noxitro/solo'" "" c1
term allow "gh pr create --title t --body-file $C" "" c1
# 2 回目のレビューの指摘: 全文で照合する (引用符の数・変数・here-string・< ・{ } に左右されない)
run deny Bash "gh api repos/{owner}/{repo}/issues/1/comments -f body='secret-repo'"
run deny PowerShell "gh api repos/noxitro/public/issues -f title={x} -f body='secret-repo'"
run deny Bash "$(printf 'gh pr create --body "$(cat <<%sEOF%s\nThe "a; b" option. Depends on secret-repo.\nEOF\n)"' "'" "'")"
run deny Bash "$(printf 'gh pr create --body "$(cat <<%sEOF%s\nA 27" monitor\nsecret-repo\nEOF\n)"' "'" "'")"
run deny Bash "$(printf 'gh pr create --body "$(cat <<%sEOF%s\nrun "tool --repo noxitro/secret-repo now" to see noxitro/solo\nEOF\n)"' "'" "'")"
run deny Bash "BODY='uses secret-repo'; gh pr create --body \"\$BODY\""
run deny PowerShell "\$b = 'secret-repo'; gh pr create --body \$b"
run deny Bash "gh pr create --body-file - <<< 'secret-repo'"
run deny Bash "gh pr create --body-file - < $B"
run deny Bash "$(printf 'gh pr create --body-file - <<\\EOF\nsecret-repo\nEOF')"
run deny Bash "gh gist create -p $B"
run deny mcp__github__create_pull_request '{"owner":"noxitro","repo":"public","body":"Related:\nsecret-repo is used"}'
run deny Bash "gh api repos/noxitro/public/issues -f body=\"Related:\\nsecret-repo\""
run deny Bash "env GH_REPO=noxitro/public gh pr create --body secret-repo"
run deny Bash "gh pr -R noxitro/public comment 1 --body secret-repo"
run deny Bash "gh pr view 1 --repo noxitro/secret-repo; gh pr create --body 'secret-repo'"
run deny mcp__abc123__create_issue '{"owner":"noxitro","repo":"public","body":"secret-repo"}'
run deny Bash "gh	pr create --body secret-repo"
check hit noxitro/public "_noxitro/solo_"
# 誤って止めない
run allow Bash "gh gist create $C --desc 'my notes'"
run allow Bash "gh gist create $C 2>&1"
# \ 区切りのパスは Windows でだけ成り立つ (Linux では \ もファイル名の一部)
case ${OSTYPE:-} in msys*|cygwin*|win32*)
  run allow Bash "gh pr create --body-file \"$(native "$T")\\clean.md\"" ;;
esac
# 先頭が区切りの名前
printf '%s\n' noxitro/secret-repo noxitro/solo Noxitro/My.App noxitro/.github | "$PY" "$ROOT/git-hooks/private_repos.py" import
check hit noxitro/public "noxitro/.github を見る"

# このリポジトリの外のフックが、モジュールとして読み込んで使う形 (引数は 3 つ)
got=$(GH_REPO=noxitro/public "$PY" -c 'import importlib.util,sys
s=importlib.util.spec_from_file_location("ng",sys.argv[1]); m=importlib.util.module_from_spec(s); s.loader.exec_module(m)
print(m.check_bash("gh pr create --body x",False,".")[0][0], m.check_mcp("mcp__github__get_me",{}), m.lex("gh a",False).segments[0][0][0], m.base("/x/gh"))' \
  "$(native "$ROOT/claude-hooks")/name-guard.py" 2>&1)
[ "$got" = "noxitro/public [] gh gh" ] && ok "外から check_bash を 3 つの引数で呼べる" || ng "外からの呼び出し: $got"

# pre-push (公開の push 先だけ止める)
P="$T/pp"
git init -q "$P"
git -C "$P" config nox.hooks true
git -C "$P" config user.name Tester
git -C "$P" config user.email tester@users.noreply.github.com
git -C "$P" config core.hooksPath /dev/null
printf 'safe\n' > "$P/a.txt"
git -C "$P" add a.txt
git -C "$P" commit -qm 'see secret-repo'
tip=$(git -C "$P" rev-parse HEAD)
zero=0000000000000000000000000000000000000000
mkdir -p "$T/bin"
printf '#!/bin/sh
exit 0
' > "$T/bin/gitleaks"
# 雛形の必須の検査 (require-templates.sh) は tests/require-templates.sh で見る。ここでは push 先を非公開として扱わせる。
printf '#!/bin/sh\nprintf 401\n' > "$T/bin/curl"
chmod +x "$T/bin/gitleaks" "$T/bin/curl"
push() {
  exp=$1 url=$2
  if printf 'refs/heads/main %s refs/heads/main %s\n' "$tip" "$zero" |
    (cd "$P" && PATH="$T/bin:$PATH" GITHUB_ACTIONS=true LOCALAPPDATA="$T" sh "$ROOT/git-hooks/pre-push" origin "$url") > "$T/out" 2>&1; then
    got=pass
  else
    got=block
  fi
  if [ "$got" = block ] && ! grep -q 'の名前 (公開リポジトリへの push)' "$T/out"; then got="block(他の理由)"; fi
  [ "$got" = "$exp" ] && ok "pre-push $got $url" || { ng "pre-push $got (want $exp) $url"; sed 's/^/     /' "$T/out"; }
}
push block https://github.com/noxitro/public
push pass https://github.com/noxitro/secret-repo.git

echo
[ "$fails" -eq 0 ] && echo "all ok" || { echo "$fails failed"; exit 1; }
