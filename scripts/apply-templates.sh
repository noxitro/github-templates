#!/bin/bash
# templates/ の雛形を対象のリポジトリへ PR で入れる。手元で、gh でログインした状態で実行する。
# clone・push・PR の作成はすべて gh のログイン (repo と workflow のスコープ) で行う。
# Actions からは動かさない (GITHUB_TOKEN はほかのリポジトリに書けず、全リポジトリに書ける
# トークンを保存することになるため)。
#
# 環境変数:
#   OWNER      リポジトリの持ち主
#   REPOS      対象のリポジトリ名。カンマか空白で区切って複数可。
#              all なら持ち主の全リポジトリ (フォーク・アーカイブ済み・このリポジトリ自身を除く)
#   SETS       入れる雛形の組。カンマ区切りで
#              secret-scan / file-format / workflow-lint / dependency-review / claude / session-start / codeql-gradle
#   OVERWRITE  true なら、雛形と中身の違う既存ファイルも上書きする。
#              .claude/settings.json はほかの設定も入るファイルなので、true でも上書きしない
#              (以前の雛形そのままのときだけ、この指定に関わらず新しい雛形に置き換える)
#   DRY_RUN    1 なら push も PR もしない
#
# SECURITY.md・PR テンプレート・dependabot.yml はリポジトリごとに中身を直すものなので、ここでは配らない。
#
# 何度流しても同じ結果になる。PR のブランチ (templates/apply) は毎回既定ブランチから作り直して
# force-push するので、開いている PR があればその中身が置き換わる。
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
src="$root/templates"
branch=templates/apply
self=github-templates
# 以前の雛形の .claude/settings.json (CR を除いた内容の sha256、1 行 1 つ)。これと同じ中身なら新しい雛形に置き換える。
# このリポジトリの履歴からも以前の雛形を探す (past_template) が、履歴の無い浅い clone から流したときのために残す。
# 雛形の settings.json を変えるときは、変える前のものをここに足す。
old_settings_shas="5dfecbd0df59e920584087b635cabb0e9796797900f017fd9fe4c9bd24e15722
b6f7c002ce1cb81c39cdde8fce3709c9d89c684b15c06f58fe21b9e00948781f
1850e39b6073f2d6e4008c0c2d4dd459438c1b93159ef18a015ccf1a93aea438
6da21bf72547ad1d3be6e50359cb917031feff5e8b694f51bd09327ed3614bbc"
# git の資格情報は gh のログインから取る (gh auth setup-git をしていない環境でも push できるように)
git_gh() { git -c credential.helper= -c 'credential.helper=!gh auth git-credential' "$@"; }

# $2 (リポジトリのファイル) が、雛形 templates/$1 のどれかの版と同じ中身か (改行コードの違いは無視する)。
# 同じなら、リポジトリ固有の変更は無いので、新しい雛形に置き換えても消してもよい。
past_template() {
  local want
  want=$(tr -d '\r' <"$2" | git hash-object --stdin) || return 1
  # --full-history: 履歴の簡約で、マージ前のブランチだけにあった版を落とさない
  git -C "$root" log --full-history --format=%H -- "templates/$1" 2>/dev/null | while read -r c; do
    # 消したコミットにはファイルが無い。空の中身のハッシュを候補に入れない
    git -C "$root" cat-file -e "$c:templates/$1" 2>/dev/null || continue
    git -C "$root" show "$c:templates/$1" | tr -d '\r' | git hash-object --stdin
  done | grep -xF "$want" >/dev/null # -q だと途中で読むのをやめ、pipefail で上流の SIGPIPE が失敗になる
}

# 組ごとに、雛形から外したので各リポジトリから消すファイル (以前の雛形そのままのときだけ消す)
obsolete_of() {
  case "$1" in
    session-start) echo ".claude/hooks/push-guard.py" ;; # 本体は github-templates の claude-hooks/ に移した
  esac
}

files_of() {
  case "$1" in
    secret-scan) echo ".github/workflows/secret-scan.yml" ;;
    file-format) echo ".github/workflows/file-format.yml" ;;
    workflow-lint) echo ".github/workflows/workflow-lint.yml" ;;
    dependency-review) echo ".github/workflows/dependency-review.yml" ;;
    claude) echo ".github/workflows/claude.yml" ;;
    codeql-gradle) echo "gradle/codeql-build-cache.settings.gradle.kts" ;;
    session-start) echo ".claude/settings.json .claude/hooks/session-start.sh .claude/hooks/push-guard.sh" ;;
    *) return 1 ;;
  esac
}

# 組ごとに、取り込んだあと人がやること (PR の本文に載せる)
todo_of() {
  case "$1" in
    secret-scan)
      echo "- 必須チェックにするなら、ルールセットの必須チェックに \`scan / Scan\` を足す (github-templates の「ルールセットを適用」で \`required_check\` に指定する)。一度 CI が走ってから足すこと" ;;
    file-format)
      echo "- File format: BOM 付きや UTF-8 以外のファイルが既にあるなら、決まりを \`.github/scripts/bom_policy.py\` に書く (雛形は github-templates の \`templates/.github/scripts/\`)" ;;
    workflow-lint)
      echo "- Workflow lint: \`.github/\` の下に Python スクリプトがあるなら、\`python-paths\` のコメントを外して ruff で見るパスを指定する" ;;
    dependency-review)
      echo "- Dependency review: 依存関係グラフ (Settings → Code security) が有効か確かめる" ;;
    claude)
      echo "- Claude: Settings → Secrets and variables → Actions に \`CLAUDE_CODE_OAUTH_TOKEN\` を登録する (\`claude setup-token\` で得る)。Claude は push しない (Contents は Read)。issue_comment で起動するので、既定ブランチに入ってから効く" ;;
    codeql-gradle)
      echo "- CodeQL (Gradle): CodeQL が動いているか (Settings → Code security → Code scanning) を確かめる。マージした後の CodeQL の実行で、コンパイルのタスクが FROM-CACHE でなく実行されていれば効いている" ;;
    session-start)
      echo "- session-start: 入れるのは入口だけで、本体は github-templates の \`claude-hooks/\` (共通のフックの隣) にある。SessionStart は、Claude Code on the web では github-templates を取ってきてフックを入れ、手元では入れてある github-templates を更新する。PreToolUse の push-guard は手元でも web でも動き、共通のフックが入っていない端末からの push を止める。手元のフックは github-templates の README の手順で入れる (Claude Code v2.1.295 以降が要る)" ;;
  esac
}

# Kotlin のスクリプト ($1) を、コメントの中身と CR を除いて出す (行の数は変えない)。
# 文字列の中の // と /* はコメントとみなさない。コメントの区切り (//・*/) は残す
# (*/ の後ろから始まるコードを、行の先頭から始まるコードと間違えないように)。
# template-status.py の kts_code と同じ動きにする (tests/codeql-gradle.sh で両方を見る)。
kts_code() {
  tr -d '\r' <"$1" | LC_ALL=C awk '
    BEGIN { q3 = "\"\"\"" }
    {
      out = ""; str = 0
      for (i = 1; i <= length($0); i += n) {
        c = substr($0, i, 1); c2 = substr($0, i, 2); c3 = substr($0, i, 3); n = 1
        if (depth) { # ブロックコメントの中 (Kotlin では入れ子にできる)
          if (c2 == "/*") { depth++; n = 2 }
          else if (c2 == "*/") { depth--; n = 2; if (!depth) out = out c2 }
          continue
        }
        if (raw) { # """ の中。閉じる直前の " は中身
          if (c3 == q3 && substr($0, i + 3, 1) != "\"") { raw = 0; n = 3 }
        } else if (str) {
          if (c == "\\") n = 2
          else if (c == "\"") str = 0
        } else if (c3 == q3) { raw = 1; n = 3 }
        else if (c == "\"") str = 1
        else if (c2 == "//") { out = out c2; break }
        else if (c2 == "/*") { depth = 1; n = 2; continue }
        out = out substr($0, i, n)
      }
      print out
    }'
}

# settings.gradle.kts ($1) に apply(from = "$2") を足す。最初の rootProject.name の行の前 (無ければ末尾) に置く。
# 元の行は 1 バイトも変えない。足す行の改行は、ファイルの中で多い方に合わせる (File format の検査と同じく、同数なら CRLF)。
add_apply_line() {
  local tmp at cr nl eol='\n'
  tmp=$(mktemp)
  at=$(kts_code "$1" | awk '!at && /^[ \t]*rootProject\.name/ { at = NR } END { print at + 0 }')
  cr=$(tr -cd '\r' <"$1" | wc -c)
  nl=$(tr -cd '\n' <"$1" | wc -c)
  if [ "$cr" -gt 0 ] && [ $((cr * 2)) -ge "$nl" ]; then eol='\r\n'; fi
  {
    if [ "$at" -gt 0 ]; then
      head -n $((at - 1)) "$1"
      printf 'apply(from = "%s")%b%b' "$2" "$eol" "$eol"
      tail -n +"$at" "$1"
    else
      cat "$1"
      [ -z "$(tail -c 1 "$1")" ] || printf '%b' "$eol"              # 最後の行に改行が無ければ足す
      [ -z "$(tail -n 1 "$1" | tr -d '\r')" ] || printf '%b' "$eol" # 1 行空ける
      printf 'apply(from = "%s")%b' "$2" "$eol"
    fi
  } >"$tmp"
  cat "$tmp" >"$1"
  rm -f "$tmp"
}

# ---- 1 リポジトリ分 (別プロセスで動かし、set -e を確実に効かせる) ----
if [ "${1:-}" = "--one" ]; then
  repo=$2
  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT

  info=$(gh api "repos/$OWNER/$repo" --jq '[.default_branch, .private, .archived] | @tsv')
  IFS=$'\t' read -r default private archived <<<"$info"
  if [ "$archived" = "true" ]; then
    echo "⏭️  $repo: アーカイブ済み"
    exit 0
  fi
  # 空のリポジトリは既定ブランチにコミットが無く clone できない。失敗ではなく対象外とする
  if ! git_gh ls-remote -q --exit-code "https://github.com/$OWNER/$repo.git" "refs/heads/$default" >/dev/null 2>&1; then
    echo "⏭️  $repo: 既定ブランチ $default が無い (空のリポジトリ)"
    exit 0
  fi
  # 浅い clone にしない: 共通の pre-push フックは履歴をすべて検査できない浅い clone からの push を止める
  if ! git_gh clone -q --branch "$default" "https://github.com/$OWNER/$repo.git" "$work/repo" 2>"$work/clone.err"; then
    echo "⚠️  $repo: clone できない ($(tr '\n' ' ' <"$work/clone.err"))"
    exit 1
  fi
  dir="$work/repo"

  added=() updated=() removed=() edited=() skipped=() sets_done=()
  IFS=',' read -r -a sets <<<"$SETS"
  for set in "${sets[@]}"; do
    set=$(echo "$set" | tr -d '[:space:]')
    [ -n "$set" ] || continue
    files=$(files_of "$set") || { echo "❌ 知らない組: $set"; exit 1; }
    # 依存関係グラフを使うので、非公開リポジトリ (GitHub Advanced Security なし) では動かない
    if [ "$set" = dependency-review ] && [ "$private" = "true" ]; then
      skipped+=("\`$files\`: 非公開リポジトリでは動かないので入れない")
      continue
    fi
    # CodeQL のビルドでビルドキャッシュを使わない設定。settings.gradle.kts から読むので、
    # それが無いリポジトリ (Gradle を使わない・Groovy の settings.gradle) には入れない。
    if [ "$set" = codeql-gradle ]; then
      if [ ! -f "$dir/settings.gradle.kts" ]; then
        [ ! -f "$dir/settings.gradle" ] ||
          skipped+=("\`$files\`: Groovy の settings.gradle には入れない。同じ設定を settings.gradle に手で書く")
        continue
      fi
      if [ "$private" = "true" ]; then
        skipped+=("\`$files\`: 非公開リポジトリでは CodeQL が動かないので入れない")
        continue
      fi
      # 2>/dev/null を先に書く (gradle.properties が無いときの bash のエラーも消すため)
      if ! tr -d '\r' 2>/dev/null <"$dir/gradle.properties" |
        grep -Eq '^[[:space:]]*org\.gradle\.caching[[:space:]]*=[[:space:]]*true[[:space:]]*$'; then
        skipped+=("\`$files\`: ビルドキャッシュを使っていない (gradle.properties の org.gradle.caching) ので要らない")
        continue
      fi
      # コメントの中に書いてあるだけなら、読んでいる・直接書いているとはみなさない
      code=$(kts_code "$dir/settings.gradle.kts")
      if [[ $code != *"$files"* && $code == *CODEQL_* ]]; then
        skipped+=("\`$files\`: settings.gradle.kts に同じ設定が直接書いてあるので入れない")
        continue
      fi
    fi
    # 1 周目: ファイルごとに、入れる (add / update)・そのまま (same)・入れない (理由) を決める
    plan=() set_skips=() entry_skipped=false
    for f in $files; do
      dst="$dir/$f"
      # .gitignore で外しているパス (.claude/ を丸ごと外しているリポジトリなど) は、意図して外しているとみなす
      # (ignore していても git add -f で追跡しているファイルは対象にする)
      if ! git -C "$dir" ls-files --error-unmatch -- "$f" >/dev/null 2>&1 &&
        git -C "$dir" check-ignore -q --no-index -- "$f"; then
        set_skips+=("\`$f\`: .gitignore で外している。入れるなら .gitignore を直してから流し直す")
        [ "$f" = .claude/settings.json ] || entry_skipped=true
        continue
      fi
      if [ ! -e "$dst" ]; then
        plan+=("add $f")
      elif cmp -s <(tr -d '\r' <"$dst") <(tr -d '\r' <"$src/$f"); then
        # 改行コードの違いだけなら同じとみなす
        plan+=("same $f")
      elif [ "$f" = ".claude/settings.json" ]; then
        # 以前の雛形そのままなら、リポジトリ固有の設定は無いので新しい雛形に置き換える
        # (置き換えないと、入口のファイルだけが入って設定が付かない)。
        sum=$(tr -d '\r' <"$dst" | sha256sum 2>/dev/null | cut -d' ' -f1) || sum=''
        if grep -qxF "$sum" <<<"$old_settings_shas" || past_template "$f" "$dst"; then
          plan+=("update $f")
        else
          set_skips+=("\`$f\`: 既にほかの設定がある。雛形の SessionStart / PreToolUse フック (timeout・onFailure を含む) と permissions.deny を手で合わせる")
        fi
      elif past_template "$f" "$dst" || [ "${OVERWRITE:-false}" = "true" ]; then
        plan+=("update $f")
      else
        set_skips+=("\`$f\`: 雛形と中身が違う (リポジトリ固有の変更かもしれないので上書きしない)")
        entry_skipped=true
      fi
    done
    skipped+=("${set_skips[@]+"${set_skips[@]}"}")
    # session-start の入口 2 つのどちらかを入れられないときは、この組を何も入れない。settings.json の onFailure: block は、
    # 入口が無いと Bash・PowerShell・MCP の呼び出しをすべて止めるため。settings.json だけを入れられないときは、
    # 入口は以前の settings.json のままでも動くので入れる (本体の修正が届くようにする)。
    if [ "$set" = session-start ] && [ "$entry_skipped" = true ]; then
      skipped+=("session-start: 入口 (.claude/hooks/) を入れられないので、この組は何も入れない (入口が無いと全ツールの呼び出しが止まるため)")
      continue
    fi
    # 2 周目: 入れる
    touched=false
    for p in "${plan[@]+"${plan[@]}"}"; do
      act=${p%% *} f=${p#* }
      case "$act" in
        add) added+=("$f") ;;
        update) updated+=("$f") ;;
        *) continue ;;
      esac
      mkdir -p "$(dirname "$dir/$f")"
      cp "$src/$f" "$dir/$f"
      touched=true
    done
    # 写したファイルは、settings.gradle.kts から読まないと効かない。読む行が無ければ足す。
    if [ "$set" = codeql-gradle ] && [ -f "$dir/$files" ] && [[ $code != *"$files"* ]]; then
      add_apply_line "$dir/settings.gradle.kts" "$files"
      edited+=("settings.gradle.kts")
      touched=true
    fi
    for f in $(obsolete_of "$set"); do
      git -C "$dir" ls-files --error-unmatch -- "$f" >/dev/null 2>&1 || continue
      # 消すのは、それを呼んでいた古いファイルが新しい雛形に置き換わったとき (上で揃えたので、ここでは常に成り立つはず)
      if [ ! -f "$dir/.claude/hooks/push-guard.sh" ] ||
        ! cmp -s <(tr -d '\r' <"$dir/.claude/hooks/push-guard.sh") <(tr -d '\r' <"$src/.claude/hooks/push-guard.sh"); then
        skipped+=("\`$f\`: 雛形から外したファイルだが、push-guard.sh が雛形の入口になっていないので消さない")
      elif past_template "$f" "$dir/$f" || [ "${OVERWRITE:-false}" = "true" ]; then
        git -C "$dir" rm -q -- "$f"
        removed+=("$f")
        touched=true
      else
        skipped+=("\`$f\`: 雛形から外したファイルだが、以前の雛形と中身が違うので消さない (要らなければ手で消す)")
      fi
    done
    if [ "$touched" = true ]; then sets_done+=("$set"); fi
  done

  for s in "${skipped[@]+"${skipped[@]}"}"; do echo "⚠️  $repo: $s"; done
  if [ ${#added[@]} -eq 0 ] && [ ${#updated[@]} -eq 0 ] && [ ${#removed[@]} -eq 0 ] && [ ${#edited[@]} -eq 0 ]; then
    echo "✅ $repo: 変更なし"
    exit 0
  fi

  cd "$dir"
  git add -- "${added[@]+"${added[@]}"}" "${updated[@]+"${updated[@]}"}" "${edited[@]+"${edited[@]}"}"
  for f in "${added[@]+"${added[@]}"}" "${updated[@]+"${updated[@]}"}"; do
    case "$f" in *.sh) git update-index --chmod=+x "$f" ;; esac
  done

  body="$work/body.md"
  {
    echo "[github-templates](https://github.com/$OWNER/$self) の雛形 (\`templates/\`) を入れる。"
    if [ ${#skipped[@]} -gt 0 ]; then
      echo
      echo "### 入れなかったもの"
      echo
      for s in "${skipped[@]}"; do echo "- $s"; done
    fi
    echo
    echo "### マージしたあとにやること"
    echo
    for s in "${sets_done[@]}"; do todo_of "$s"; done
    # ワークフローを足したときだけ書く (session-start の組だけのときは足していないので書かない)。
    if [ "$private" = "true" ] &&
      printf '%s\n' "${added[@]+"${added[@]}"}" | grep -q '^\.github/workflows/'; then
      echo "- 非公開リポジトリなので、追加したワークフローの実行時間は Actions の無料枠から引かれる"
    fi
    echo
    echo "この PR は github-templates の \`scripts/apply-templates.sh\` で作った。"
    echo "流し直すとブランチ \`$branch\` が既定ブランチから作り直され、この PR の中身が置き換わる。"
  } >"$body"

  if [ "${DRY_RUN:-0}" = "1" ]; then
    # 差分を見られないので、ファイルごとに何をするかをここで出す (PR の本文には書かない)
    echo "🔍 $repo: (DRY_RUN) PR を作る予定"
    for f in "${added[@]+"${added[@]}"}"; do echo "    追加: $f"; done
    for f in "${updated[@]+"${updated[@]}"}"; do echo "    雛形の版に置き換え: $f"; done
    for f in "${removed[@]+"${removed[@]}"}"; do echo "    削除 (雛形から外した): $f"; done
    for f in "${edited[@]+"${edited[@]}"}"; do echo "    1 行足す: $f (gradle/ のファイルを apply(from = ...) で読む)"; done
    echo "  PR の本文:"
    sed 's/^/    /' "$body"
    exit 0
  fi

  git -c user.name="$GIT_NAME" -c user.email="$GIT_EMAIL" commit -q -m "github-templates の雛形を入れる"
  git_gh push -q -f origin "HEAD:refs/heads/$branch"

  pr=$(gh pr list -R "$OWNER/$repo" --head "$branch" --state open --json url --jq '.[0].url // ""')
  if [ -n "$pr" ]; then
    gh pr edit "$pr" --body-file "$body" >/dev/null
    echo "🔁 $repo: PR を更新 $pr"
  else
    pr=$(gh pr create -R "$OWNER/$repo" --base "$default" --head "$branch" \
      --title "github-templates の雛形を入れる" --body-file "$body")
    echo "🆕 $repo: PR を作成 $pr"
  fi
  exit 0
fi

# ---- 全体 ----
: "${OWNER:?OWNER が未設定}" "${REPOS:?REPOS が未設定}" "${SETS:?SETS が未設定}"

if [ "${DRY_RUN:-0}" != "1" ]; then
  # コミットの名義は gh でログインしているユーザーにする (noreply のアドレス)
  if [ -z "${GIT_NAME:-}" ] || [ -z "${GIT_EMAIL:-}" ]; then
    # ヒアストリングの中のコマンド置換には set -e が効かないので、先に変数へ受けて失敗を拾う
    me=$(gh api user --jq '[.login, .id] | @tsv')
    IFS=$'\t' read -r login uid <<<"$me"
    if [ -z "$login" ] || [ -z "$uid" ]; then
      echo "❌ ログインしているユーザーを取得できない (gh api user)"
      exit 1
    fi
    export GIT_NAME="$login" GIT_EMAIL="$uid+$login@users.noreply.github.com"
  fi
fi

if [ "$REPOS" = "all" ]; then
  targets=$(gh repo list "$OWNER" --source --no-archived --limit 1000 --json name --jq '.[].name' | grep -vx "$self" || true)
else
  targets=$(echo "$REPOS" | tr ',' ' ')
fi

failed=()
set -f   # 入力の * や ? をファイル名に展開させない
for repo in $targets; do
  if [ "$repo" = "$self" ]; then
    echo "⏭️  $repo: このリポジトリ自身には入れない (自前の Self check で検査している)"
    continue
  fi
  if ! OWNER="$OWNER" SETS="$SETS" bash "$0" --one "$repo"; then
    failed+=("$repo")
  fi
done
set +f

if [ ${#failed[@]} -gt 0 ]; then
  echo "❌ 失敗したリポジトリ: ${failed[*]}"
  exit 1
fi
