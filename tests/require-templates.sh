#!/bin/bash
# 公開リポジトリに雛形を必須にする検査 (git-hooks/require-templates.sh)、公開への切り替えの検査 (claude-hooks/name-guard.py)、
# 手元に雛形を置くコマンド (scripts/init-templates.sh) の回帰テスト。self-check から呼ぶ。
# curl と gh は偽物に差し替え、GitHub には問い合わせない。
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
PY=$(command -v python3 >/dev/null 2>&1 && python3 -c 'import json' 2>/dev/null && echo python3 || echo python)
T=$(mktemp -d)
trap 'rm -rf -- "$T"' EXIT
native() { (cd "$1" && { pwd -W 2>/dev/null || pwd; }); }
export HOME="$T/home" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GITHUB_ACTIONS=true LOCALAPPDATA="$T"
export NOX_PRIVATE_REPOS="$T/no-private-repos" NOX_PRIVATE_REPOS_NO_SYNC=1
mkdir -p "$HOME" "$T/bin"
# 認証なしの応答は FAKE_CODE、フォークかどうかは FAKE_FORK で決める。呼ばれたことを CALLS に残す。
export CALLS="$T/calls"
cat > "$T/bin/curl" <<'SH'
#!/bin/sh
echo "curl $*" >> "$CALLS"
case "$*" in
  *api.github.com*) printf '{"fork": %s}\n' "${FAKE_FORK:-false}" ;;
  *) printf '%s' "${FAKE_CODE:-200}"; [ "${FAKE_CODE:-200}" != 000 ] ;;
esac
SH
# gh api graphql: 無いファイルの別名 (f1 など) を FAKE_ABSENT で返す。
# gh api repos/<owner>/<repo>: 非公開かどうかを FAKE_PRIVATE で返す。
cat > "$T/bin/gh" <<'SH'
#!/bin/sh
echo "gh $*" >> "$CALLS"
case "$*" in
  "api repos/"*)
    [ "${FAKE_GH_FAIL:-}" != 1 ] || { echo '{"message":"Not Found"}'; exit 1; }
    printf '%s\n' "${FAKE_PRIVATE:-false}"
    exit 0
    ;;
esac
cat > "$CALLS.query"
[ "${FAKE_GH_FAIL:-}" != 1 ] || exit 1
[ -z "${FAKE_ABSENT:-}" ] || printf '%s\n' $FAKE_ABSENT
SH
printf '#!/bin/sh\nexit 0\n' > "$T/bin/gitleaks"
chmod +x "$T/bin/curl" "$T/bin/gh" "$T/bin/gitleaks"
export PATH="$T/bin:$PATH"

fails=0
ok() { printf 'ok   %s\n' "$1"; }
ng() { printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); sed 's/^/     /' "$T/out"; }

mapfile -t required < <(grep -v '^#' "$ROOT/git-hooks/required-templates.txt")
: > "$T/out"
for f in "${required[@]}"; do
  [ -f "$ROOT/templates/$f" ] && ok "templates にある: $f" || ng "templates に無い: $f"
done

R="$T/repo"
git init -q -b main "$R"
cd "$R" || exit 1
git config user.name Tester
git config user.email tester@users.noreply.github.com
git config core.hooksPath /dev/null
git config core.autocrlf false
commit() { git add -A && git commit -q --allow-empty -m "$1" && git rev-parse HEAD; }
echo a > a.txt
before=$(commit before)
git checkout -q -b old
old=$(commit "work on an old branch")
git checkout -q main
bash "$ROOT/scripts/init-templates.sh" > "$T/out" 2>&1 || ng "init-templates が失敗した"
after=$(commit templates)
git checkout -q -b removed
git rm -q .github/workflows/secret-scan.yml
removed=$(commit "remove secret scan")
git checkout -q main
git checkout -q --orphan pages
git rm -rqf . && echo page > index.html
pages=$(commit pages)
git tag -a v1 -m v1 "$after"
git tag -a v0 -m v0 "$before"
git checkout -q main

# t <pass|block> <説明> <sha> <remote_ref> [<URL>] [<止めた理由に含まれる語>]
t() {
  exp=$1 name=$2 sha=$3 ref=$4 url=${5:-https://github.com/noxitro/example.git} word=${6:-必須の雛形が無い}
  if sh "$ROOT/git-hooks/require-templates.sh" "$url" origin "$sha" "$ref" > "$T/out" 2>&1; then got=pass; else got=block; fi
  if [ "$got" = block ] && ! grep -q "$word" "$T/out"; then got="block(他の理由)"; fi
  [ "$got" = "$exp" ] && ok "$got $name" || ng "$got (want $exp) $name"
}

# 最初の push (既定ブランチがまだ分からない)
t block "雛形の無い最初の push" "$before" refs/heads/main
t pass "雛形のある最初の push" "$after" refs/heads/main
t block "SSH の URL" "$before" refs/heads/main git@github.com:noxitro/example.git
t block "クラウドのプロキシの URL" "$before" refs/heads/main http://127.0.0.1:1234/git/noxitro/example
t block "大文字の混ざった URL" "$before" refs/heads/main https://github.com/Noxitro/Example
FAKE_CODE=401 t pass "非公開リポジトリ" "$before" refs/heads/main
FAKE_CODE=404 t pass "見つからないリポジトリ" "$before" refs/heads/main
FAKE_FORK=true t pass "フォーク" "$before" refs/heads/main
# クラウドのセッションではプロキシが認証を付けるので、非公開でも 200 が返る。gh に聞き直して見分ける
FAKE_PRIVATE=true t pass "200 が返っても gh が非公開と答える" "$before" refs/heads/main
FAKE_PRIVATE=true t pass "200 が返っても gh が非公開と答える (プロキシの URL)" "$before" refs/heads/main http://127.0.0.1:1234/git/noxitro/example
grep -q '^gh api repos/noxitro/example ' "$CALLS" && ok "push 先のリポジトリを gh に聞いている" || ng "gh に聞いたリポジトリが違う"
FAKE_PRIVATE=false t block "200 で gh も公開と答える" "$before" refs/heads/main
FAKE_GH_FAIL=1 t block "200 で gh に聞けない" "$before" refs/heads/main
FAKE_PRIVATE=null t block "200 で gh の答えが読めない" "$before" refs/heads/main
FAKE_CODE=503 FAKE_PRIVATE=true t block "GitHub の障害なら gh には聞かない" "$before" refs/heads/main "" 確かめられない
FAKE_CODE=000 t block "GitHub に届かない" "$before" refs/heads/main "" 確かめられない
FAKE_CODE=503 t block "GitHub の障害" "$before" refs/heads/main "" 確かめられない
t pass "ほかの持ち主" "$before" refs/heads/main https://github.com/someone/example
t pass "持ち主の名前で終わるほかの持ち主" "$before" refs/heads/main https://github.com/not-noxitro/example
t pass "このリポジトリ自身" "$before" refs/heads/main https://github.com/noxitro/github-templates.git

# 足りているときは GitHub に問い合わせない
: > "$CALLS"
t pass "雛形があれば問い合わせない" "$after" refs/heads/main
[ ! -s "$CALLS" ] && ok "curl を呼んでいない" || ng "雛形があるのに curl を呼んだ"

# 既定ブランチに雛形が無い公開リポジトリ
git update-ref refs/remotes/origin/main "$before"
git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
t block "未導入のリポジトリの作業ブランチ" "$old" refs/heads/old
t pass "雛形を入れるブランチ" "$after" refs/heads/templates/apply

# 既定ブランチに雛形があるリポジトリ
for head in yes no; do
  git update-ref refs/remotes/origin/main "$after"
  if [ "$head" = no ]; then git symbolic-ref --delete refs/remotes/origin/HEAD; fi
  t pass "導入前に分かれたブランチ (origin/HEAD: $head)" "$old" refs/heads/old
  t pass "履歴のつながらないブランチ (origin/HEAD: $head)" "$pages" refs/heads/gh-pages
  t pass "導入前のコミットのタグ (origin/HEAD: $head)" "$(git rev-parse v0)" refs/tags/v0
  t pass "導入後のコミットのタグ (origin/HEAD: $head)" "$(git rev-parse v1)" refs/tags/v1
  t block "雛形を消したブランチ (origin/HEAD: $head)" "$removed" refs/heads/removed
  t block "既定ブランチから雛形を消す push (origin/HEAD: $head)" "$removed" refs/heads/main
  t block "既定ブランチを導入前に戻す push (origin/HEAD: $head)" "$old" refs/heads/main
done
t block "既定ブランチを導入前に戻す push" "$old" refs/heads/main
grep -q 'secret-scan.yml' "$T/out" && ok "足りないファイルの名前を出す" || ng "足りないファイルの名前が無い"

# pre-push を通して止まるか
pre_push() {
  exp=$1 name=$2 sha=$3
  if printf 'refs/heads/x %s refs/heads/main %s\n' "$sha" 0000000000000000000000000000000000000000 |
    sh "$ROOT/git-hooks/pre-push" origin https://github.com/noxitro/example > "$T/out" 2>&1; then got=pass; else got=block; fi
  if [ "$got" = block ] && ! grep -q '必須の雛形が無い' "$T/out"; then got="block(他の理由)"; fi
  [ "$got" = "$exp" ] && ok "pre-push $got $name" || ng "pre-push $got (want $exp) $name"
}
pre_push block "雛形なし" "$before"
pre_push pass "雛形あり" "$after"
FAKE_CODE=401 pre_push pass "非公開で雛形なし" "$before"
FAKE_PRIVATE=true pre_push pass "非公開で雛形なし (200 が返る環境)" "$before"
# メモリ不足などで grep や sed を起動できないとき、検査を飛ばして通さない
for c in grep sed; do
  mkdir -p "$T/broken-$c"
  printf '#!/bin/sh\nexit 254\n' > "$T/broken-$c/$c"
  chmod +x "$T/broken-$c/$c"
  if printf 'refs/heads/x %s refs/heads/main %s\n' "$before" 0000000000000000000000000000000000000000 |
    PATH="$T/broken-$c:$PATH" sh "$ROOT/git-hooks/pre-push" origin https://github.com/noxitro/example > "$T/out" 2>&1; then
    ng "pre-push: $c が動かないのに通した"
  elif grep -q '^require-templates: ' "$T/out"; then
    ok "pre-push: $c が動かなければ止める"
  else
    ng "pre-push: $c が動かないとき、require-templates が止めていない"
  fi
done

# 公開への切り替え (name-guard.py)
git remote add origin https://github.com/noxitro/example
CWD=$(native "$R")
guard() {
  exp=$1 cmd=$2 tool=${3:-Bash}
  "$PY" -c 'import json,sys; print(json.dumps({"tool_name":sys.argv[1],"tool_input":{"command":sys.argv[2]},"cwd":sys.argv[3]}))' \
    "$tool" "$cmd" "$CWD" | bash "$ROOT/claude-hooks/push-guard.sh" > "$T/out" 2>&1
  case $? in 0) got=allow ;; 2) got=deny ;; *) got=error ;; esac
  [ "$got" = "$exp" ] && ok "guard $got $cmd" || ng "guard $got (want $exp) $cmd"
}
edit='gh repo edit noxitro/example --visibility public --accept-visibility-change-consequences'
FAKE_ABSENT='f4 f6' guard deny "$edit"
grep -q "${required[3]}" "$T/out" && grep -q "${required[5]}" "$T/out" && ! grep -q "${required[4]}" "$T/out" &&
  ok "足りないものだけを出す" || ng "足りないものの一覧が違う"
grep -q 'HEAD:.github/workflows/secret-scan.yml' "$CALLS.query" && ok "問い合わせのパスが変わっていない" || ng "問い合わせのパスが違う"
guard allow "$edit"
FAKE_GH_FAIL=1 guard deny "$edit"
FAKE_ABSENT=f1 guard deny "gh repo edit --visibility=public"
FAKE_ABSENT=f1 guard deny "gh api -X PATCH repos/noxitro/example -f visibility=public"
FAKE_ABSENT=f1 guard deny "gh api -X PATCH repos/noxitro/example -F private=false"
FAKE_ABSENT=f1 guard deny "gh repo edit noxitro/example --visibility public" PowerShell
FAKE_ABSENT=f1 guard deny "gh repo edit noxitro/example --visibility public" mcp__terminal__run_in_terminal
guard allow "$edit" mcp__terminal__run_in_terminal
FAKE_ABSENT=f1 guard allow "gh repo edit noxitro/example --visibility private"
FAKE_ABSENT=f1 guard allow "gh repo edit noxitro/example --description public"
FAKE_ABSENT=f1 guard allow "gh repo edit someone/example --visibility public"
FAKE_ABSENT=f1 guard allow "gh repo view noxitro/example --json visibility"

# init-templates.sh
N="$T/new"
git init -q "$N"
bash "$ROOT/scripts/init-templates.sh" "$N" > "$T/out" 2>&1 && ok "init: 新しいリポジトリ" || ng "init: 新しいリポジトリ"
same=yes
for f in "${required[@]}"; do cmp -s "$ROOT/templates/$f" "$N/$f" || same="$f が違う"; done
[ "$same" = yes ] && ok "init: 雛形と同じ中身" || ng "init: $same"
echo '{}' > "$N/.claude/settings.json"
bash "$ROOT/scripts/init-templates.sh" "$N" > "$T/out" 2>&1
[ "$(cat "$N/.claude/settings.json")" = '{}' ] && grep -q '手で合わせる' "$T/out" && ok "init: 既にあるファイルは変えない" || ng "init: 既にあるファイル"
I="$T/ignored"
git init -q "$I"
echo '.claude/' > "$I/.gitignore"
if bash "$ROOT/scripts/init-templates.sh" "$I" > "$T/out" 2>&1; then ng "init: .gitignore で外しているのに成功した"; else ok "init: .gitignore で外していれば止まる"; fi
[ ! -e "$I/.claude" ] && [ ! -e "$I/.github" ] && ok "init: 一部だけを置かない" || ng "init: 一部だけを置いた"
if bash "$ROOT/scripts/init-templates.sh" "$T/bin" > "$T/out" 2>&1; then ng "init: git でないフォルダで成功した"; else ok "init: git でないフォルダでは止まる"; fi

echo
[ "$fails" -eq 0 ] && echo "all ok" || { echo "$fails failed"; exit 1; }
