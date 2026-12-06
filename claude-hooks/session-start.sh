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
exit 0
