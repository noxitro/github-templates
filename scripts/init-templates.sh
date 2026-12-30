#!/bin/bash
# 公開リポジトリに必須の雛形 (git-hooks/required-templates.txt) を、手元のリポジトリの作業ツリーに置く。
# GitHub にまだ無いリポジトリや、最初の push の前でも使える。コミットと push はしない。
#
#   bash scripts/init-templates.sh [<リポジトリのフォルダ>]   省略すると今いるリポジトリ
#
# 既にあるファイルは変えない。GitHub にあるリポジトリへまとめて PR で入れるなら apply-templates.sh を使う。
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
if ! top=$(git -C "${1:-.}" rev-parse --show-toplevel 2>/dev/null); then
  echo "❌ ${1:-今いるフォルダ} は git のリポジトリではない (先に git init する)" >&2
  exit 1
fi
mapfile -t required < <(tr -d '\r' <"$root/git-hooks/required-templates.txt" | grep -v -e '^#' -e '^[[:space:]]*$')

# 一部だけを置くと、フックの本体が無いまま設定だけが入り、Claude Code のツールの呼び出しがすべて止まる。
# 置けないものがあれば、何も置かずに終わる。
ignored=()
for f in "${required[@]}"; do
  if ! git -C "$top" ls-files --error-unmatch -- "$f" >/dev/null 2>&1 &&
    git -C "$top" check-ignore -q --no-index -- "$f"; then
    ignored+=("$f")
  fi
done
if [ ${#ignored[@]} -gt 0 ]; then
  echo "❌ .gitignore で外しているので、何も置かなかった。.gitignore を直してから実行し直す:" >&2
  printf '    %s\n' "${ignored[@]}" >&2
  exit 1
fi

added=()
for f in "${required[@]}"; do
  if [ -e "$top/$f" ]; then
    echo "✅ 既にある: $f"
    continue
  fi
  mkdir -p "$(dirname "$top/$f")"
  cp "$root/templates/$f" "$top/$f"
  case "$f" in *.sh) chmod +x "$top/$f" ;; esac
  added+=("$f")
  echo "🆕 置いた: $f"
done

if ! grep -q 'push-guard\.sh' "$top/.claude/settings.json"; then
  echo "⚠️  .claude/settings.json に push-guard.sh の呼び出しが無い。templates/.claude/settings.json の hooks と permissions.deny を手で合わせる"
fi
if [ ${#added[@]} -gt 0 ]; then
  echo
  echo "次にすること (リポジトリの中で):"
  echo "  git add ${added[*]}"
  echo "  git commit -m \"github-templates の雛形を入れる\""
fi
