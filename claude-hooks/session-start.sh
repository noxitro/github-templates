#!/bin/bash
# Claude Code on the web の SessionStart の本体。各リポジトリの .claude/hooks/session-start.sh (入口) が、
# このリポジトリを ~/.config/nox/github-templates に clone か更新してから呼ぶ。
#
# 目的: クラウドのセッションからの commit / push にも共通の git フックを効かせる。
#   clone 直後のコンテナにはフックも gitleaks も無いので、エージェントの push は
#   push 後の CI (Secret scan) にしか掛からない。GitHub の push protection は
#   提携している発行元のトークン形式しか見ないため、個人メールやローカル絶対パスの
#   流入は pre-push で止めるしかない。
#
# やること:
#   1. install.sh で global の core.hooksPath を git-hooks/ へ向ける。
#   2. install-gitleaks.sh で gitleaks を固定バージョンで入れる。
#   3. push の前の検査に要る、全部の履歴と既定ブランチ (refs/remotes/origin/HEAD) を揃える。
#      クラウドの clone は浅く、既定ブランチも設定されていない。そのままだと pre-push が、履歴を検査できずに止まるか、
#      公開済みの古い履歴まで検査して止まる。
#   どれが失敗してもセッションは止めない (gitleaks が無ければ組み込みパターンだけで検査する)。
#
# 引数や入口の呼び方を変えると、全リポジトリの入口を配り直すことになる。変えないこと。
set -uo pipefail

if [ "${CLAUDE_CODE_REMOTE:-}" != "true" ]; then
  exit 0
fi

dir=$(cd "$(dirname "$0")/.." && pwd)

# install.sh は実行した場所のリポジトリに残った旧方式の core.hooksPath も外すので、リポジトリの中で呼ぶ。
cd "${CLAUDE_PROJECT_DIR:-.}" 2>/dev/null || true
sh "$dir/git-hooks/install.sh" || echo "session-start: install.sh が失敗した。フックは無効のまま" >&2
sh "$dir/git-hooks/install-gitleaks.sh" >/dev/null ||
  echo "session-start: gitleaks の取得か検証に失敗した。組み込みパターンのみで検査する" >&2

if git remote get-url origin >/dev/null 2>&1; then
  if [ "$(git rev-parse --is-shallow-repository)" = true ]; then
    timeout 60 git fetch -q --unshallow origin ||
      echo "session-start: 履歴を全部は取れなかったので、push は止まる。push の前に git fetch --unshallow origin を実行する" >&2
  fi
  if ! git rev-parse -q --verify refs/remotes/origin/HEAD >/dev/null; then
    timeout 15 git remote set-head origin --auto >/dev/null ||
      echo "session-start: 既定ブランチを設定できなかった。push の前に git remote set-head origin --auto を実行する" >&2
  fi
fi
exit 0
