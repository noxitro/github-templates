#!/bin/bash
# .claude/hooks/push-guard.sh (入口) と claude-hooks/push-guard.sh (本体) の回帰テスト。self-check から呼ぶ。手元でも bash tests/push-guard.sh で動く。
# 一時的なリポジトリを作り、core.hooksPath をこのリポジトリの git-hooks/ に向けて、その中で入口を呼ぶ
# (入口は core.hooksPath の隣の claude-hooks/ から本体を探す)。
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
G="$ROOT/templates/.claude/hooks/push-guard.sh"
PY=$(command -v python3 >/dev/null 2>&1 && python3 -c 'import json' 2>/dev/null && echo python3 || echo python)
T=$(mktemp -d)
trap 'rm -rf -- "$T"' EXIT
# 非公開リポジトリの名前の検査 (name-guard) は tests/private-repos.sh で見る。ここでは手元の一覧も gh も使わない。
export NOX_PRIVATE_REPOS="$T/no-private-repos" NOX_PRIVATE_REPOS_NO_SYNC=1
git -C "$T" init -q
git -C "$T" remote add origin https://github.com/noxitro/example
HOOKS=$(cd "$ROOT/git-hooks" && { pwd -W 2>/dev/null || pwd; })
git -C "$T" config core.hooksPath "$HOOKS"
CWD=$(cd "$T" && { pwd -W 2>/dev/null || pwd; })

fails=0
run() {
  exp=$1 tool=$2 cmd=$3
  json=$("$PY" -c 'import json,sys;print(json.dumps({"tool_name":sys.argv[1],"tool_input":{"command":sys.argv[2]},"cwd":sys.argv[3]}))' "$tool" "$cmd" "$CWD")
  out=$(printf '%s' "$json" | (cd "${RUN_DIR:-$T}" && PATH="${RUN_PATH:-$PATH}" bash "$G") 2>&1); rc=$?
  got=allow; [ "$rc" -eq 2 ] && got=deny; { [ "$rc" -ne 0 ] && [ "$rc" -ne 2 ]; } && got="error($rc)"
  if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q '"permissionDecision": *"ask"'; then got=ask; fi
  if [ "$got" = "$exp" ]; then
    printf 'ok   %-5s %-10s %s\n' "$got" "$tool" "$(printf '%s' "$cmd" | head -1)"
  else
    printf 'FAIL %-5s %-10s (want %s) %s\n     %s\n' "$got" "$tool" "$exp" "$(printf '%s' "$cmd" | head -1)" "$out"
    fails=$((fails + 1))
  fi
}

# 通す push (決まった形)
for c in "git push origin work/x" "git push -u origin HEAD" "git push" \
         "git push --force-with-lease origin work/x" "git push --delete origin work/old" \
         "git push -u origin work/a work/b"; do
  run allow Bash "$c"
done

# 止める push
for c in "git push --no-verify origin x" "git push --no-verif origin x" "git push -n origin x" \
         "git -c core.hooksPath=/dev/null push origin x" "git -C other push" "cd sub && git push" \
         "GIT_CONFIG_COUNT=1 git push" "git push origin x; echo done" "git push origin x && echo y" \
         "$(printf 'git status\ngit push origin x')" "git push origin x | cat" "(git push origin x)" \
         "git --no-pager push origin x" "git push --repo=https://example.invalid origin" \
         '"git" push --no-verify origin x' "git push '--no-verify' origin x" \
         "git add . && git commit -m wip && git push" "git push origin x 2>&1 | tail -5" \
         "gh api -X PUT repos/o/r/contents/a.txt -f message=m" "gh api repos/o/r/git/refs -f ref=refs/heads/x" \
         "git send-pack origin x" \
         "if git commit -m x; then git push --no-verify; fi" "for b in a b; do git push origin \$b; done" \
         "{ git push --no-verify; }" "! git push --no-verify" "time git push --no-verify" \
         "sudo git push --no-verify" "env X=1 git push --no-verify" "command git push --no-verify" \
         "echo x | xargs git push --no-verify" "/usr/bin/git push --no-verify origin x"; do
  run deny Bash "$c"
done
# 複数行・コメント・ヒアドキュメントの見かけで、後ろの push を見落とさない
for c in "$(printf 'git commit -F - <<< "wip"\ngit push --no-verify origin main')" \
         "$(printf 'echo $((1 << n))\ngit push --no-verify')" \
         "$(printf 'git commit -m "fix <<EOF handling"\ngit push --no-verify')" \
         "$(printf 'cat <<EOF-X\nbody\nEOF-X\ngit push --no-verify')" \
         "$(printf "cat <<'EOF'\nbody\nEOF\ngit push --no-verify")" \
         "$(printf "# Don't push tags\ngit push --no-verify origin main\n# that's it")" \
         "$(printf 'bash <<EOF\ngit push --no-verify\nEOF')" \
         'bash -c "git push --no-verify"' "sh -lc 'git push --no-verify origin x'" \
         'eval "git push --no-verify"' 'echo "$(git push --no-verify)"' \
         'git -c "user.name=A B" push origin x' \
         "git push origin x # done" \
         "git -c core.hooksPath=/dev/null subtree push --prefix=x origin main"; do
  run deny Bash "$c"
done
for c in 'n=${#files[@]}; git push --no-verify' 'echo ${#s} && git push --no-verify origin main' \
         'echo ${x}#y; git push --no-verify' "x=\$'it\\'s'; git push --no-verify; echo 'a'" \
         "$(printf 'git commit -m "$(cat <<'"'"'EOF'"'"'\nHandle 5" screens\nEOF\n)" && git push --no-verify -u origin "$(git branch --show-current)"')" \
         "$(printf 'git commit -m "$(cat <<'"'"'EOF'"'"'\nHandle 5" screens\nEOF\n)"; git push --no-verify; echo "done"')" \
         'git -c "$(echo core.hooksPath=/dev/null)" push origin x'; do
  run deny Bash "$c"
done
# コミットメッセージや PR の本文によく使う形 (本文に git push や " があっても止めない)
for c in "$(printf 'gh pr create --title "x" --body "$(cat <<'"'"'EOF'"'"'\n## Summary\n- git push is guarded\n- say "hi"\nEOF\n)"')" \
         "$(printf 'git commit -m "$(cat <<'"'"'EOF'"'"'\ndocs: describe git push flow\n\nRename "foo"\nEOF\n)"')" \
         'git commit -m "wip $(date +%F) before git push"' 'gh pr comment 3 --body "ran \`git push\` again"' \
         'echo "total: $(wc -l < f) lines; next: git push"'; do
  run allow Bash "$c"
done
run allow PowerShell 'git commit -m "wip: before git push ($(Get-Date -Format yyyy-MM-dd))"'
run deny PowerShell 'Set-Location "E:\repo\"; git push --no-verify origin main; Write-Host "done"'
run deny PowerShell "$(printf 'Write-Host "a"\n<# note #> git push --no-verify')"
run deny PowerShell 'pwsh -NoProfile -Command "git push --no-verify"'
run deny PowerShell 'git commit -m "say `"hi`""; git push --no-verify'
run allow PowerShell "$(printf "\$m = @'\nrun git push --no-verify later\n'@\ngit commit -m \$m")"
# 内部で git push するもの: フックが入っていれば通す (入っていないときは下の実効の設定の試験で止まる)
run allow Bash "gh repo create foo --public --source=. --push"
run allow Bash "git subtree push --prefix=x origin main"
run allow Bash "git subtree --prefix=x push origin main"
# 順番が違うだけの決まった形
run allow Bash "git push origin --delete work/old"
run allow Bash "git push origin work/x --force-with-lease"
run allow Bash "git push --follow-tags origin main"
run allow Bash 'git push origin "work/x"'
run allow Bash "git push 'origin' x"
run allow Bash "git push origin work/x 2>&1"
run allow Bash "git  push  origin work/x"
run allow Bash "$(printf 'git commit -F - <<EOF\nnote: git push origin main later\nEOF')"
run allow Bash "$(printf "cat > notes.md <<'EOF'\nrun git push --no-verify\nEOF")"

# PowerShell ツールも同じ判定
run allow PowerShell "git push origin work/x"
run deny PowerShell "git push --no-verify origin x"
run deny PowerShell "git push origin x; Write-Host done"
run allow PowerShell "git stash push -m wip"
run deny PowerShell 'git commit -m x; if ($?) { git push --no-verify }'
run deny PowerShell 'if ($LASTEXITCODE -eq 0) { git -c core.hooksPath=NUL push }'
run deny PowerShell '& git push --no-verify'
run deny PowerShell 'git.exe push --no-verify origin x'
run deny PowerShell '& "C:\Program Files\Git\cmd\git.exe" push --no-verify origin x'
run deny PowerShell '& "C:\Program Files\Git\cmd\git.exe" -c core.hooksPath=NUL push origin x'

# push ではないもの (誤検出しない)
for c in "git log --grep 'push'" "cat git-hooks/pre-push" "git status" "echo push it" \
         "gh api repos/o/r/contents/a.txt" "grep -n push README.md" "git log --oneline origin/main..HEAD" \
         'git commit -m "do not push directly to main"' "git stash push -m wip" \
         'gh pr create --body "after git push run ci"' 'gh issue comment 1 --body "please git push again"' \
         "grep -rn send-pack docs" "git log --grep=push" "git config --get core.hooksPath"; do
  run allow Bash "$c"
done
run allow Read ""
run deny mcp__github__push_files ""
run deny mcp__github__create_or_update_file ""
run allow mcp__github__get_file_contents ""
run deny mcp__github__delete_file ""
run allow mcp__filesystem__delete_file ""
run allow mcp__drive__update_file ""

# 端末にコマンドを打つ MCP のツール: push は、Bash・PowerShell なら通る形も、確認を求める形も止める (Bash か PowerShell で打たせる)
TERM_TOOL=mcp__terminal__run_in_terminal
for c in "git push origin work/x" "git push" "git push --force origin main" "git push --no-verify origin work/x" \
         "git push --delete origin main" "git push --force-with-lease=main:0123abc origin main" \
         "git status; git push origin work/x" "git add . && git push" "& 'C:/Program Files/Git/cmd/git.exe' push origin x" \
         "git -C ../other push origin x" 'pwsh -NoProfile -Command "git push"' \
         "gh repo create foo --public --source=. --push" "git subtree push --prefix=x origin main" \
         "git send-pack origin x" "git lfs push origin main" "gh api -X PUT repos/o/r/contents/a.txt -f message=m"; do
  run deny "$TERM_TOOL" "$c"
done
run deny mcp__other__run_in_terminal "git push origin work/x"
for c in "git status" "git stash push -m wip" "git log --grep=push" 'git commit -m "wip: before git push"' \
         'gh pr create --title x --body "after git push run ci"' "gh api repos/o/r/contents/a.txt" \
         "npm run dev" "./scripts/push-assets.ps1"; do
  run allow "$TERM_TOOL" "$c"
done
# コマンドの無い端末のツールは止めない
run allow mcp__terminal__read_terminal ""
# 端末のシェルは、Windows では PowerShell (\ は普通の文字)、ほかでは bash など (\" は引用符を閉じない)。それに合わせて読む
case "$("$PY" -c 'import sys; print(sys.platform)' | tr -d '\r')" in win32 | cygwin | msys) exp_ps=deny ;; *) exp_ps=allow ;; esac
run "$exp_ps" "$TERM_TOOL" 'Set-Location "E:\repo\"; git push origin main; Write-Host "done"'
# どの OS で試しても両方の読み方を確かめる (判定の本体を、sys.platform を変えて直接動かす)
as_os() { # as_os <期待する判定> <sys.platform> <コマンド>
  got=$("$PY" -c 'import json,sys;print(json.dumps({"tool_name":sys.argv[1],"tool_input":{"command":sys.argv[2]},"cwd":"."}))' "$TERM_TOOL" "$3" |
    "$PY" -c 'import runpy,sys; sys.platform=sys.argv[1]; runpy.run_path(sys.argv[2])' "$2" "$ROOT/claude-hooks/push-guard.py" | head -1)
  if [ "$got" = "$1" ]; then printf 'ok   %-5s %-10s %s\n' "$got" "$2" "$3"
  else printf 'FAIL %-5s %-10s (want %s) %s\n' "$got" "$2" "$1" "$3"; fails=$((fails + 1)); fi
}
as_os deny win32 'Set-Location "E:\repo\"; git push origin main; Write-Host "done"'
as_os allow linux 'Set-Location "E:\repo\"; git push origin main; Write-Host "done"'
# 空白を含むパスで書いた gh とシェルも、git と同じに見分ける
for t in PowerShell "$TERM_TOOL"; do
  for c in "& 'C:/Program Files/Git/bin/bash.exe' -lc 'git push --no-verify origin main'" \
           "& 'C:/Program Files/PowerShell/7/pwsh.exe' -NoProfile -Command 'git push --no-verify'" \
           "& 'C:/Program Files/GitHub CLI/gh.exe' api -X PUT repos/o/r/contents/a.txt -f message=m" \
           "& 'C:/Program Files/GitHub CLI/gh.exe' repo create someone-else/foo --source . --public --push"; do
    run deny "$t" "$c"
  done
done
run deny Bash "'/c/Program Files/Git/bin/bash.exe' -lc 'git push --no-verify origin main'"
run allow Bash "'/c/Program Files/Git/bin/bash.exe' -lc 'git status'"
# Bash の二重引用符の中の \ も、パスの区切りとして残す
for c in '"C:\Program Files\Git\bin\bash.exe" -c "git push --no-verify origin main"' \
         '"C:\Program Files\Git\cmd\git.exe" push --no-verify' '"C:\Git\bin\git.exe" push --no-verify' \
         '"C:\Program Files\GitHub CLI\gh.exe" api -X PUT repos/o/r/contents/a.txt -f message=m'; do
  run deny Bash "$c"
done
# 変数で始まるパス
for c in '& "$env:ProgramFiles\GitHub CLI\gh.exe" api -X PUT repos/o/r/contents/a.txt -f message=m' \
         '& "${env:ProgramFiles(x86)}\My Git\bin\bash.exe" -c "git push --no-verify"' \
         '& "$env:ProgramFiles\GitHub CLI\gh.exe" repo create someone-else/foo --source . --public --push'; do
  run deny PowerShell "$c"; run deny "$TERM_TOOL" "$c"
done
run deny Bash '"$PROGRAMFILES/GitHub CLI/gh.exe" api -X PUT repos/o/r/contents/a.txt -f message=m'
run deny Bash '"$HOME/my tools/bash" -c "git push --no-verify"'
# シェルに渡す文字列の中の \" と #
run deny Bash 'bash -c "git commit -m \"fix #12\" && git push --no-verify"'
run deny Bash 'bash -c "\"/c/Program Files/Git/bin/git.exe\" push --no-verify"'
run deny PowerShell 'pwsh -c "git commit -m `"fix #12`"; git push --no-verify"'
run allow Bash 'bash -c "git commit -m \"fix #12: git push\" && git status"'
# 置換を含むもの、別の種類のシェルに渡すもの、引用符の中に引用符を入れたもの
run deny Bash 'bash -c "cd \"$(git rev-parse --show-toplevel)\" && git commit -m \"fix #12\" && git push --no-verify"'
run deny Bash 'bash -c "git -C \"$(pwd)\" push --no-verify"'
run deny Bash 'bash -c "git -C $(pwd) push --no-verify"'
run allow Bash 'bash -c "git -C $(git rev-parse --show-toplevel) stash push -m wip"'
run deny Bash 'powershell -Command "Set-Location \"E:\repo\\\"; git push --no-verify; Write-Host \"done\""'
run deny Bash 'cmd //c "git push --no-verify"'
run deny Bash "bash -c 'git commit -m '\\''wip'\\''; git push --no-verify'"
run deny PowerShell "pwsh -c 'git commit -m ''wip''; git push --no-verify'"
run allow Bash "git commit -m 'don'\\''t run git push here'"
run allow PowerShell "git commit -m 'don''t run git push here'"
# gh api の宛先や、作るリポジトリの名前がコマンドの名前で終わっていても、宛先を見失わない
for c in 'gh api -X PUT "repos/o/r/contents/bin/script" -f message=m' 'gh api -X PUT "repos/o/r/contents/git" -f message=m' \
         'gh api -X PUT "/repos/o/r/contents/my dir/bash" -f message=m' \
         'gh api -X PATCH "repos/o/r/git/refs/heads/work/gh" -f sha=abc' \
         'gh repo create "someone-else/gh" --source=. --public --push'; do
  run deny Bash "$c"; run deny PowerShell "$c"
done
# 題名やメッセージが /bash などで終わるだけのものは、シェルとみなさない
for c in "$(printf 'gh pr create --body-file - --title "push-guard: support pwsh/bash" <<EOF\ngit push --no-verify\nEOF')" \
         "$(printf 'git commit -F - -m "Use pwsh/bash" <<EOF\ngit push --no-verify\nEOF')" \
         'grep -e "#! /bin/sh" -c "git push" x' 'git commit -m "run it with bash -c before git push"'; do
  run allow Bash "$c"
done
# リダイレクトを空白なしで続けたものと、gh repo create の別名
run deny Bash "git push>log.txt"
run deny Bash "git >log.txt push"
run deny Bash "git -C a>log.txt push"
run deny Bash 'git -c "user.name=A<b>" push --no-verify'
run deny Bash "gh repo create someone-else/foo --source=. --public --push>log.txt"
run allow Bash "gh repo create foo --source=. --public --push>log.txt"
run allow Bash "git status 2>&1"
run deny Bash "gh repo new someone-else/foo --source=. --public --push"

# + で始まる refspec は --force と同じ。git lfs push と、シェルへパイプしたヒアドキュメントの中の push も止める
run deny Bash "git push origin +main"
run deny Bash "git push origin +HEAD:main"
run allow Bash "git push origin HEAD:refs/heads/work/x"
run deny Bash "git lfs push origin main"
run allow Bash "git lfs pull"
run deny Bash "$(printf 'cat <<EOF | bash\ngit push --no-verify\nEOF')"
run deny Bash "$(printf 'cat <<EOF | sudo cat | sh -s\ngit push --no-verify\nEOF')"
run allow Bash "$(printf 'cat <<EOF | tee notes.md\nrun git push --no-verify\nEOF')"
mk() { # mk <件名> [親] : 空のツリーでコミットを作る (フックを通さない)
  GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid \
    git -C "$T" commit-tree "$(git -C "$T" mktree </dev/null)" -m "$1" ${2:+-p "$2"}
}
# 既定ブランチの書き換えは、期待値を SHA で書いた --force-with-lease=<ブランチ>:<SHA> だけ、ユーザーに確認を求める (ask)。
# 期待値の無いもの・名前で書いたものは、直前の fetch で取り込んだ見ていないコミットまで消すので止める。削除も確認を求める
git -C "$T" symbolic-ref HEAD refs/heads/main
L=0123abc
for c in "git push --force-with-lease=main:$L origin main" "git push origin main --force-with-lease=main:$L" \
         "git push --force-with-lease=main:$L origin HEAD:main" "git push --force-with-lease=main:$L origin HEAD" \
         "git push --force-with-lease=refs/heads/main:$L origin HEAD:refs/heads/main" \
         "git push --force-with-lease=heads/main:$L origin HEAD:heads/main" \
         "git push --force-with-lease=main:$L origin @" "git push --force-with-lease=main:$L" \
         "git push -u --force-with-lease=master:$L origin master" \
         "git push --force-with-lease=main:$L origin work/x main" \
         "git push --delete origin main" "git push -d origin master" "git push origin :main"; do
  run ask Bash "$c"
done
run ask PowerShell "git push --force-with-lease=main:$L origin main"
for c in "git push --force-with-lease origin main" "git push origin main --force-with-lease" \
         "git push --force-with-lease=main origin main" "git push --force-with-lease=main: origin main" \
         "git push --force-with-lease=main:origin/main origin main" "git push --force-with-lease=main:cafe origin main" \
         "git push --force-with-lease origin HEAD:main" "git push --force-with-lease origin HEAD:heads/main" \
         "git push --force-with-lease origin HEAD" "git push --force-with-lease origin @" \
         "git push --force-with-lease" "git push --force-with-lease origin" \
         "git push --force-with-lease --force-with-lease=main:$L origin main" \
         "git push --force-with-lease=work/x:$L origin work/x HEAD:main --force-with-lease"; do
  run deny Bash "$c"
done
# 同じブランチに 2 つ書くと、git は先に書いた方の期待値を使う。書き換えが 2 本あれば、どちらも期待値が要る
run deny Bash "git push --force-with-lease=main --force-with-lease=main:$L origin main"
run ask Bash "git push --force-with-lease=main:$L --force-with-lease=main origin main"
run deny Bash "git push --force-with-lease=main:$L --force-with-lease=master origin main master"
# lease の名前に書いた HEAD は、git ではいまのブランチの指定にならない (それだけなら、書き換えにならない普通の push)
run deny Bash "git push --force-with-lease=HEAD:$L --force-with-lease=main origin main"
run allow Bash "git push --force-with-lease=HEAD:$L origin main"
for c in "git push origin main" "git push origin HEAD" "git push" "git push -u origin main" \
         "git push --force-with-lease origin main-next" "git push --force-with-lease origin HEAD:work/x" \
         "git push --delete origin work/main" "git push --force-with-lease=work/x:$L origin work/x main"; do
  run allow Bash "$c"
done
git -C "$T" symbolic-ref HEAD refs/heads/work/x
run allow Bash "git push --force-with-lease"
run allow Bash "git push --force-with-lease origin HEAD"
# 送り先のブランチが分からない書き換えと削除 (detached HEAD、同じ名前のブランチをすべて送る : だけの refspec) は止める
git -C "$T" update-ref --no-deref HEAD "$(mk detached)"
for c in "git push --force-with-lease origin HEAD" "git push --force-with-lease" "git push --force-with-lease=main:$L" \
         "git push --delete origin HEAD" "git push --force-with-lease origin :"; do
  run deny Bash "$c"
done
for c in "git push origin HEAD" "git push origin :" "git push --force-with-lease origin HEAD:work/x"; do
  run allow Bash "$c"
done
git -C "$T" symbolic-ref HEAD refs/heads/work/x
# 既定ブランチの名前は refs/remotes/<remote>/HEAD から取る
git -C "$T" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/trunk
run ask Bash "git push --force-with-lease=trunk:$L origin trunk"
run deny Bash "git push --force-with-lease origin trunk"
run allow Bash "git push --force-with-lease origin trunk-x"
# 同じ名前のブランチが手元にあっても、既定ブランチの名前を取り違えない
E=$(mk base)
git -C "$T" update-ref refs/remotes/origin/trunk "$E"; git -C "$T" update-ref refs/heads/origin/trunk "$E"
run ask Bash "git push origin :trunk"
git -C "$T" update-ref -d refs/heads/origin/trunk; git -C "$T" update-ref -d refs/remotes/origin/trunk
# push.default が upstream なら、送り先を書かないブランチは上流 (branch.<b>.merge) へ行く。HEAD と書いたものと削除は同じ名前へ行く
git -C "$T" config branch.work/x.merge refs/heads/main
run allow Bash "git push --force-with-lease origin work/x"
for d in upstream tracking; do
  git -C "$T" config push.default "$d"
  run deny Bash "git push --force-with-lease"; run deny Bash "git push --force-with-lease origin work/x"
done
run ask Bash "git push --force-with-lease=main:$L origin work/x"
run allow Bash "git push origin work/x"
run allow Bash "git push --force-with-lease origin HEAD"; run allow Bash "git push --delete origin work/x"
git -C "$T" config --unset push.default; git -C "$T" config --unset branch.work/x.merge
# 判定の本体 (Python) が git を動かせないときは、既定ブランチを見落としたまま通さない (git の無い PATH で Python を動かして試す)
mkdir -p "$T/nogit"
real=$("$PY" -c 'import sys; sys.stdout.write(sys.executable.replace("\\", "/"))')
for t in python3 python; do printf '#!/bin/sh\nPATH=/nonexistent exec "%s" "$@"\n' "$real" > "$T/nogit/$t"; chmod +x "$T/nogit/$t"; done
RUN_PATH="$T/nogit:$PATH" run deny Bash "git push --force-with-lease=trunk:$L origin trunk"
git -C "$T" symbolic-ref --delete refs/remotes/origin/HEAD
run allow Bash "git push --force-with-lease origin trunk"
# 判定の結果を取り出すコマンドが起動に失敗しても、確認を出さずに通さない (失敗するだけのものを PATH の先頭に置いて試す)
mkdir -p "$T/nocmd"
for t in sed awk head tail cut; do printf '#!/bin/sh\nexit 127\n' > "$T/nocmd/$t"; chmod +x "$T/nocmd/$t"; done
RUN_PATH="$T/nocmd:$PATH" run ask Bash "git push --force-with-lease=main:$L origin main"
# 入力を読む cat が起動に失敗しても、関係しない入力とみなして通さない
mkdir -p "$T/nocat"
printf '#!/bin/sh\nexit 127\n' > "$T/nocat/cat"; chmod +x "$T/nocat/cat"
RUN_PATH="$T/nocat:$PATH" run deny Bash "git push origin :main"
# 入口で git も続けて起動に失敗したときや、git だけが失敗したときも、共通のフックが無いとみなして通さない
mkdir -p "$T/deadgit"
cp "$T/nocat/cat" "$T/deadgit/git"
RUN_PATH="$T/nocat:$T/deadgit:$PATH" run deny Bash "git push origin :main"
RUN_PATH="$T/deadgit:$PATH" run deny Bash "gh pr create --title x --body y"
# 確認を求める push でも、フックが入っていなければ止める
git -C "$T" config core.hooksPath "$T/nowhere"; run deny Bash "git push --force-with-lease=main:$L origin main"
git -C "$T" config core.hooksPath "$HOOKS"

# 確認の画面には、消えるコミットと、代わりに入るコミットの一覧を出す
# reason <コマンド> <画面に出るはずの文字列>... : ! で始めたものは、出ないはずの文字列。
# Python の既定の文字コードが UTF-8 でない環境 (日本語の Windows は cp932) でも件名を読めるように、その状態で動かす。
reason() {
  cmd=$1; shift
  json=$("$PY" -c 'import json,sys;print(json.dumps({"tool_name":"Bash","tool_input":{"command":sys.argv[1]},"cwd":sys.argv[2]}))' "$cmd" "$CWD")
  out=$(printf '%s' "$json" | (cd "$T" && PYTHONUTF8=0 PYTHONCOERCECLOCALE=0 LC_ALL=C bash "$G") 2>&1)
  text=$(printf '%s' "$out" | "$PY" -c 'import json,sys
sys.stdout.reconfigure(encoding="utf-8", newline="\n")
print(json.loads(sys.stdin.buffer.read().decode("utf-8"))["hookSpecificOutput"]["permissionDecisionReason"])' 2>&1) || text="$out"
  for want in "$@"; do
    has=yes; printf '%s' "$text" | grep -qF -- "${want#!}" || has=no
    exp=yes; [ "$want" = "${want#!}" ] || exp=no
    if [ "$has" = "$exp" ]; then
      printf 'ok   reason %s : %s\n' "$cmd" "$want"
    else
      printf 'FAIL reason %s : %s\n     %s\n' "$cmd" "$want" "$text"
      fails=$((fails + 1))
    fi
  done
}
A=$(mk base); B=$(mk "PR で入った変更" "$A"); C=$(mk "だれかが後から入れた変更" "$B"); D=$(mk "手元で書き直した変更" "$A")
git -C "$T" update-ref refs/heads/main "$D"
git -C "$T" update-ref refs/remotes/origin/main "$C"
git -C "$T" symbolic-ref HEAD refs/heads/main
reason "git push --force-with-lease=main:$C origin main" "消えるコミット: 2 件" "${B:0:7} PR で入った変更" "だれかが後から入れた変更" \
       "PR を通らずに入るコミット: 1 件" "${D:0:7} 手元で書き直した変更" "!が期待値と違う" "!base"
# 期待値が手元の origin/main と違えば、fetch 後に入ったコミットがあると注意する
reason "git push --force-with-lease=main:$B origin main" "消えるコミット: 1 件" "!だれかが後から入れた変更" "手元の origin/main (${C:0:7}) が期待値と違う"
reason "git push --force-with-lease=main:fedcba9 origin main" "期待値 fedcba9 が手元に無く"
reason "git push --force-with-lease=main:$C origin nowhere:main" "送る側 nowhere が手元に無く"
# 一覧は 10 件まで
P=$A; for n in 1 2 3 4 5 6 7 8 9 10 11 12; do P=$(mk "old-$n." "$P"); done
reason "git push --force-with-lease=main:$P origin main" "消えるコミット: 12 件" "old-12." "old-3." "!old-2." "... ほか 2 件"
# 削除では、ほかのリモート追跡ブランチから辿れなくなるコミットを出す
git -C "$T" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
git -C "$T" update-ref refs/remotes/origin/work/x "$B"
reason "git push origin :main" "main を origin から削除" "削除される先頭: ${C:0:7}" "辿れなくなるコミット: 1 件" "  ${C:0:7} だれかが後から入れた変更" "!PR で入った変更"
# 既定ブランチが 2 本あれば、どちらの説明も出す
reason "git push --force-with-lease=main:$C origin main :master" "main の履歴を書き換える" "master を origin から削除" "origin/master が無く"
# リモートを書かない push では、git が選ぶ既定のリモートの追跡ブランチと比べる
git -C "$T" remote add upstream https://github.com/noxitro/example-upstream
git -C "$T" config remote.pushDefault upstream
git -C "$T" update-ref refs/remotes/upstream/main "$B"
reason "git push --force-with-lease=main:$C" "手元の upstream/main (${B:0:7}) が期待値と違う"
git -C "$T" config --unset remote.pushDefault
git -C "$T" remote remove upstream
git -C "$T" symbolic-ref --delete refs/remotes/origin/HEAD
for r in refs/heads/main refs/remotes/origin/main refs/remotes/origin/work/x; do git -C "$T" update-ref -d "$r"; done
git -C "$T" symbolic-ref HEAD refs/heads/work/x

# gh api: 宛先とメソッドで見る。読み取りと、本文やほかのコマンドに出てくるだけのものは止めない
for c in 'gh api repos/{owner}/{repo}/contents/a.txt -X PUT --input f.json' \
         "gh api --method=put repos/o/r/contents/a.txt -f message=m" "gh api -XDELETE repos/o/r/contents/a.txt" \
         "gh api -H 'Accept: application/vnd.github+json' repos/o/r/git/blobs --input -" \
         'bash -c "gh api -X PUT repos/o/r/contents/a.txt -f message=m"' \
         'x=$(gh api repos/o/r/git/refs -f ref=refs/heads/x -f sha=abc)'; do
  run deny Bash "$c"
done
for c in "gh api repos/o/r/contents/README.md -f ref=main -X GET" \
         'gh api repos/o/r/commits/main/check-runs --jq .total_count && grep -F "/git/" x -f pats' \
         'gh pr comment 1 --body "gh api -X PUT repos/o/r/contents/a.txt is blocked"' \
         "gh api repos/o/r/issues/1/comments -f body=see/git/docs" \
         'gh api "repos/o/r/contents/a.txt?ref=x" --jq .content'; do
  run allow Bash "$c"
done

# 引用符の中にコマンド置換や空白がある宛先でも、/contents/・/git/ への書き込みは止める
for c in 'gh api "repos/$(gh repo view --json nameWithOwner -q .nameWithOwner)/contents/a.txt" -X PUT -f message=m' \
         'gh api "repos/o/r/contents/docs/my file.md" -X PUT -f message=m' \
         "gh api 'repos/o/r/contents/my file.md' --method PUT --input f.json" \
         'gh api "/repos/o/r/git/refs/heads/$(git branch --show-current)" -X PATCH -f sha=abc'; do
  run deny Bash "$c"
done
for c in 'gh api "repos/o/r/contents/docs/my file.md" --jq .sha' \
         'git commit -m "docs: move a/contents/b; then git push later"' \
         'gh pr create --title x --body "see repos/o/r/contents/a b.md # then git push"'; do
  run allow Bash "$c"
done
# 値を取る git のオプション、${...} の中の #、-c の後の --、su -c などで push を見落とさない
for c in "git --attr-source HEAD push --no-verify origin x" "git --super-prefix x/ push --no-verify" \
         'echo ${x:-a #b}; git push --no-verify origin main' 'echo ${x/ # /}; git push --no-verify' \
         'bash -c -- "git push --no-verify"' 'su -c "git push --no-verify"' \
         "fish -c 'git push --no-verify'" "script -qc 'git push --no-verify' /dev/null"; do
  run deny Bash "$c"
done
# 内部で git push するものも単独の 1 行で (確かめる環境・場所と、実際に push する環境・場所をそろえる)
for c in "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/dev/null git subtree push --prefix=x origin main" \
         "cd ../other && git subtree push --prefix=x origin main" "cd ../other && gh repo create foo --source=. --push" \
         "git config core.hooksPath /dev/null; gh repo create foo --source=. --push" \
         "sudo git subtree push --prefix=x origin main"; do
  run deny Bash "$c"
done
run allow Bash "git subtree push -P x origin main"
run allow Bash "gh repo create foo --source=. --public --push 2>&1"

# 実効の設定で止まること
git -C "$T" config core.hooksPath "$T/nowhere"; run deny Bash "git push origin x"
run deny Bash "gh repo create foo --public --source=. --push"; run deny Bash "git subtree push --prefix=x origin main"
git -C "$T" config --unset core.hooksPath; GIT_CONFIG_GLOBAL=/dev/null run deny Bash "git push origin x"
git -C "$T" config core.hooksPath "$HOOKS"
git -C "$T" config nox.hooks false; run deny Bash "git push origin x"
# 設定を読む git が起動に失敗しても、設定が無いとみなして通さない (FAIL_GIT と同じ引数のときだけ失敗する git を置いて試す)
mkdir -p "$T/failgit"
printf '#!/bin/sh\n[ "$*" != "$FAIL_GIT" ] || exit 127\nexec "%s" "$@"\n' "$(type -P git)" > "$T/failgit/git"; chmod +x "$T/failgit/git"
FAIL_GIT="config --bool nox.hooks" RUN_PATH="$T/failgit:$PATH" run deny Bash "git push origin x"
git -C "$T" config --unset nox.hooks
(
  n=${GIT_CONFIG_COUNT:-0}
  export "GIT_CONFIG_KEY_$n=core.hooksPath" "GIT_CONFIG_VALUE_$n=/dev/null" GIT_CONFIG_COUNT=$((n + 1))
  before=$fails
  run deny Bash "git push origin x"
  [ "$fails" -eq "$before" ]
) || fails=$((fails + 1))

# push 先の所有者: pre-push は所有者の違う push 先を検査しないので、自分のリポジトリからほかの所有者へは止める
git -C "$T" remote add fork https://github.com/someone-else/example
for c in "git push https://github.com/someone-else/example.git HEAD:main" "git push git@github.com:someone-else/example.git main" \
         "git push fork work/x" "git subtree push --prefix=x fork main" "gh repo create someone-else/foo --source=. --push"; do
  run deny Bash "$c"
done
run allow Bash "git push https://github.com/noxitro/other.git work/x"
run allow Bash "git push https://github.com/Noxitro/other.git/ work/x"
# grep が起動に失敗しても、ほかの人のリポジトリとみなして通さない
mkdir -p "$T/nogrep"
printf '#!/bin/sh\nexit 127\n' > "$T/nogrep/grep"; chmod +x "$T/nogrep/grep"
RUN_PATH="$T/nogrep:$PATH" run deny Bash "git push fork work/x"
git -C "$T" config branch.work.pushRemote fork
git -C "$T" checkout -q -b work 2>/dev/null || git -C "$T" switch -q -c work 2>/dev/null
run deny Bash "git push"
# ブランチと同じ名前のタグがあっても、送り先のリモートを取り違えない
git -C "$T" update-ref refs/tags/work "$(mk tagged)"; git -C "$T" update-ref refs/heads/work "$(mk tagged)"
run deny Bash "git push"
git -C "$T" update-ref -d refs/tags/work; git -C "$T" update-ref -d refs/heads/work
git -C "$T" config --unset branch.work.pushRemote
run allow Bash "git push"
for k in remote.pushDefault branch.work.remote; do
  git -C "$T" config "$k" fork; run deny Bash "git push"; git -C "$T" config --unset "$k"
done
# nox.hooks = true なら pre-push が検査するので通す
git -C "$T" config nox.hooks true; run allow Bash "git push fork work/x"; git -C "$T" config --unset nox.hooks
# このリポジトリも push 先もほかの人のもの (clone した人の push) は、本体の検査をせずに通す
git -C "$T" remote set-url origin https://github.com/someone-else/example
git -C "$T" config nox.hooks false
run allow Bash "git push origin work/x"
run deny Bash "git push https://github.com/noxitro/example.git work/x"
git -C "$T" config --unset nox.hooks
# 共通のフックが入っていなければ、本体へ行く前に入口が止める
git -C "$T" config --unset core.hooksPath
GIT_CONFIG_GLOBAL=/dev/null run deny Bash "git push origin work/x"
git -C "$T" config core.hooksPath "$HOOKS"
git -C "$T" remote set-url origin https://github.com/noxitro/example
git -C "$T" remote remove fork
# pushurl が複数あれば、どれか 1 つでもほかの所有者なら止める
git -C "$T" remote set-url --add --push origin https://github.com/noxitro/example
git -C "$T" remote set-url --add --push origin https://github.com/someone-else/mirror
run deny Bash "git push origin work/x"; run deny Bash "git push"
# pushurl を読む git が起動に失敗しても、fetch 用の URL を push 先とみなして通さない
FAIL_GIT="remote get-url --push --all origin" RUN_PATH="$T/failgit:$PATH" run deny Bash "git push origin work/x"
git -C "$T" config --unset-all remote.origin.pushurl
# origin が無いリポジトリ: リモートが 1 つだけなら git push はそこへ行く。ほかの所有者への push は clone した人のものとして通さない
git -C "$T" remote rename origin upstream
run allow Bash "git push"
git -C "$T" remote set-url upstream https://github.com/someone-else/example
run deny Bash "git push"
git -C "$T" remote remove upstream
for c in "git push https://github.com/someone-else/x.git main" "gh repo create someone-else/foo --private --source=. --push"; do
  run deny Bash "$c"
done
run allow Bash "gh repo create foo --private --source=. --push"
git -C "$T" remote add origin https://github.com/noxitro/example

# Python が使えない環境では、push に関係しうる入力を止める (読めないのに通さない)。
# 失敗するだけの python3 / python を PATH の先頭に置いて試す。
NOPY="$T/nopy"
mkdir -p "$NOPY"
for t in python3 python; do printf '#!/bin/sh\nexit 1\n' > "$NOPY/$t"; chmod +x "$NOPY/$t"; done
nopy() {
  exp=$1 json=$2
  printf '%s' "$json" | (cd "$T" && PATH="$NOPY:$PATH" bash "$G") >/dev/null 2>&1; rc=$?
  got=allow; [ "$rc" -eq 2 ] && got=deny
  if [ "$got" = "$exp" ]; then
    printf 'ok   %-5s (no python) %s\n' "$got" "$json"
  else
    printf 'FAIL %-5s (no python, want %s) %s\n' "$got" "$exp" "$json"
    fails=$((fails + 1))
  fi
}
nopy deny '{"tool_name":"Bash","tool_input":{"command":"git push --no-verify origin x"},"cwd":"."}'
nopy deny '{"tool_name":"mcp__github__push_files","tool_input":{},"cwd":"."}'
nopy allow '{"tool_name":"Bash","tool_input":{"command":"git status"},"cwd":"."}'

# 入口: 本体 (<core.hooksPath>/../claude-hooks/push-guard.sh) が見つからないときは、push に関係しうる入力だけを止める。
# global の設定を読まないようにして、core.hooksPath の無いリポジトリで試す。
U="$T/no-hooks"
git init -q "$U"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
RUN_DIR=$U
run deny Bash "git push origin x"
run deny mcp__github__push_files ""
run allow Bash "git status"
run allow Bash "git clone https://github.com/noxitro/github-templates"
# 入力を読む cat が起動に失敗したときは、push に関係しない入力とみなして通さない
RUN_PATH="$T/nocat:$PATH" run deny Bash "git push origin x"
# git の入っていない環境でも、push に関係しうる入力だけを止める (PATH に bash と cat だけを置いて試す)
mkdir -p "$T/nogitbin"
for t in bash cat; do printf '#!/bin/sh\nexec "%s" "$@"\n' "$(type -P "$t")" > "$T/nogitbin/$t"; chmod +x "$T/nogitbin/$t"; done
RUN_PATH="$T/nogitbin" run deny Bash "git push origin x"
RUN_PATH="$T/nogitbin" run allow Bash "apt-get install -y git"
# core.hooksPath はあるが、隣に claude-hooks/ が無い (github-templates が古い)
V="$T/old-templates"
git init -q "$V"
mkdir -p "$T/old/git-hooks"
cp "$ROOT/git-hooks/pre-push" "$ROOT/git-hooks/enabled.sh" "$ROOT/git-hooks/scan.sh" "$T/old/git-hooks/"
git -C "$V" config core.hooksPath "$(cd "$T/old/git-hooks" && { pwd -W 2>/dev/null || pwd; })"
RUN_DIR=$V
run deny Bash "git push origin x"
run allow Bash "git status"
# 相対パスの core.hooksPath は、リポジトリの最上位から解決する
W="$T/relative"
git init -q "$W"
mkdir -p "$W/vendor"
cp -R "$ROOT/git-hooks" "$ROOT/claude-hooks" "$W/vendor/"
git -C "$W" config core.hooksPath vendor/git-hooks
RUN_DIR=$W
run allow Bash "git push origin x"
run deny Bash "git push --no-verify origin x"
# 最上位を調べる git が起動に失敗しても、本体が無いとみなして通さない
FAIL_GIT="rev-parse --show-toplevel" RUN_PATH="$T/failgit:$PATH" run deny Bash "gh pr create --title x --body y"
# フックの作業ディレクトリが git の外のときは、global の core.hooksPath (~ 始まり) から本体を探す
mkdir -p "$T/home/gt" "$T/outside"
cp -R "$ROOT/git-hooks" "$ROOT/claude-hooks" "$T/home/gt/"
printf '[core]\n\thooksPath = ~/gt/git-hooks\n' > "$T/global-config"
(
  export GIT_CONFIG_GLOBAL="$T/global-config" HOME="$T/home"
  RUN_DIR="$T/outside"
  before=$fails
  run allow Bash "git push origin x"
  run deny Bash "git push --no-verify origin x"
  run allow Bash "git status"
  [ "$fails" -eq "$before" ]
) || fails=$((fails + 1))
unset GIT_CONFIG_GLOBAL GIT_CONFIG_NOSYSTEM RUN_DIR

echo "failures: $fails"
[ "$fails" -eq 0 ]
