#!/bin/bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
REAL_GITLEAKS=$(command -v gitleaks || true)
export REAL_GITLEAKS
T=$(mktemp -d)
trap 'rm -rf -- "$T"' EXIT
export HOME="$T/home" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GITHUB_ACTIONS=true LOCALAPPDATA="$T"
# 非公開リポジトリの名前の検査は tests/private-repos.sh で見る。ここでは手元の一覧も gh も使わない。
export NOX_PRIVATE_REPOS="$T/no-private-repos" NOX_PRIVATE_REPOS_NO_SYNC=1
mkdir -p "$HOME" "$T/bin" "$T/repo"
SH=$(command -v sh)
cat > "$T/bin/gitleaks" <<'EOF'
#!/bin/sh
echo "$*" >> "$TRACE"
if [ "${REAL_SCAN:-}" = 1 ]; then exec "$REAL_GITLEAKS" "$@"; fi
exit "${FAKE_GITLEAKS_STATUS:-0}"
EOF
# 雛形の必須の検査 (require-templates.sh) は tests/require-templates.sh で見る。ここでは push 先を非公開として扱わせる。
printf '#!/bin/sh\nprintf 401\n' > "$T/bin/curl"
chmod +x "$T/bin/gitleaks" "$T/bin/curl"
export PATH="$T/bin:$PATH" TRACE="$T/gitleaks.log"
cd "$T/repo"
git init -q
git config nox.hooks true
git config user.name Tester
git config user.email tester@users.noreply.github.com
git config core.hooksPath /dev/null
printf 'safe\n' > file.txt
git add .
git commit -qm base
base=$(git rev-parse HEAD)
zero=0000000000000000000000000000000000000000

run_hook() {
  printf 'refs/heads/main %s refs/heads/main %s\n' "$1" "$2" |
    "$SH" "$ROOT/git-hooks/pre-push" origin https://github.com/noxitro/example
}

# The secret exists only in an intermediate commit; the final tree is unchanged.
printf 'name=%s@%s\n' private gmail.com > file.txt
git add file.txt
git commit -qm intermediate
printf 'safe\n' > file.txt
git add file.txt
git commit -qm cleanup
tip=$(git rev-parse HEAD)
if run_hook "$tip" "$base" > "$T/out" 2>&1; then
  echo "FAIL: intermediate file was not scanned" >&2
  exit 1
fi
grep -q '\[PERSONAL\]' "$T/out"
grep -q -- "--log-opts=$base..$tip" "$TRACE"

# Exercise the hook through an actual push to a local bare repository.
git init -q --bare "$T/remote.git"
HOOKS=$(cd "$ROOT/git-hooks" && { pwd -W 2>/dev/null || pwd; })
git config core.hooksPath "$HOOKS"
git push -q "$T/remote.git" "$base:refs/heads/main" > "$T/out" 2>&1 || {
  cat "$T/out" >&2
  echo "FAIL: clean git push was rejected" >&2
  exit 1
}
if git push -q "$T/remote.git" "$tip:refs/heads/main" > "$T/out" 2>&1; then
  echo "FAIL: git push published an intermediate sensitive file" >&2
  exit 1
fi
grep -q '\[PERSONAL\]' "$T/out"
[ "$(git --git-dir="$T/remote.git" rev-parse refs/heads/main)" = "$base" ]
git config core.hooksPath /dev/null

# A new branch must not omit commits merely because another remote tracks them.
git update-ref refs/remotes/other/existing "$tip"
if run_hook "$tip" "$zero" > "$T/out" 2>&1; then
  echo "FAIL: new branch history was not scanned" >&2
  exit 1
fi
grep -q '\[PERSONAL\]' "$T/out"

# A new branch skips only what the push target's own default branch already published.
git update-ref refs/remotes/origin/main "$tip"
git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
git checkout -q --detach "$tip"
git commit --allow-empty -qm "new work"
branch_tip=$(git rev-parse HEAD)
run_hook "$branch_tip" "$zero" > "$T/out" 2>&1 || {
  cat "$T/out" >&2
  echo "FAIL: new branch was blocked by history already on the remote default branch" >&2
  exit 1
}
grep -q -- "--log-opts=$tip..$branch_tip" "$TRACE"
# A branch with no commits of its own leaves an empty range, which must still pass.
for scan in 0 ${REAL_GITLEAKS:+1}; do
  REAL_SCAN=$scan run_hook "$tip" "$zero" > "$T/out" 2>&1 || {
    cat "$T/out" >&2
    echo "FAIL: new branch at the remote default branch was rejected (REAL_SCAN=$scan)" >&2
    exit 1
  }
done
# Commits of its own are still scanned.
git commit --allow-empty -qm "contact $(printf '%s@%s' private gmail.com)"
if run_hook "$(git rev-parse HEAD)" "$zero" > "$T/out" 2>&1; then
  echo "FAIL: new branch commits were not scanned" >&2
  exit 1
fi
grep -q '\[PERSONAL\]' "$T/out"
# Another remote's default branch is not trusted.
if printf 'refs/heads/x %s refs/heads/x %s\n' "$branch_tip" "$zero" |
  "$SH" "$ROOT/git-hooks/pre-push" other https://github.com/noxitro/example > "$T/out" 2>&1; then
  echo "FAIL: another remote's default branch was trusted" >&2
  exit 1
fi
git symbolic-ref --delete refs/remotes/origin/HEAD
git update-ref -d refs/remotes/origin/main

# Even when the tree does not change, gitleaks must run and block failures.
git checkout -q --detach "$base"
git commit --allow-empty -qm empty
empty=$(git rev-parse HEAD)
run_hook "$empty" "$base" > "$T/out" 2>&1 || {
  cat "$T/out" >&2
  echo "FAIL: clean push was rejected" >&2
  exit 1
}
if FAKE_GITLEAKS_STATUS=1 run_hook "$empty" "$base" > "$T/out" 2>&1; then
  echo "FAIL: gitleaks failure was ignored" >&2
  exit 1
fi
grep -q -- "--log-opts=$base..$empty" "$TRACE"

# Annotated tag messages are scanned even when their commit is already public.
git tag -a sample -m "contact $(printf '%s@%s' private gmail.com)" "$base"
tag=$(git rev-parse sample)
if run_hook "$tag" "$zero" > "$T/out" 2>&1; then
  echo "FAIL: annotated tag message was not scanned" >&2
  exit 1
fi
grep -q '\[PERSONAL\]' "$T/out"

# Commit metadata is checked even when it contains no file changes.
git commit --allow-empty -qm "contact $(printf '%s@%s' private gmail.com)"
if run_hook "$(git rev-parse HEAD)" "$empty" > "$T/out" 2>&1; then
  echo "FAIL: sensitive commit message was not scanned" >&2
  exit 1
fi
grep -q '\[PERSONAL\]' "$T/out"

# Tagger identities use the same noreply policy as commit authors.
git -c user.email=tester@example.invalid tag -a bad-author -m release "$base"
if run_hook "$(git rev-parse bad-author)" "$zero" > "$T/out" 2>&1; then
  echo "FAIL: non-noreply tagger was accepted" >&2
  exit 1
fi
grep -q 'noreply' "$T/out"

# Paths containing tabs cannot be represented by scan.sh's input protocol.
name=$(printf 'bad\tname')
blob=$(printf 'safe\n' | git hash-object -w --stdin)
tree=$(printf '100644 blob %s\t%s\0' "$blob" "$name" | git mktree -z)
unusual=$(printf 'unusual\n' | git commit-tree "$tree" -p "$base")
if run_hook "$unusual" "$base" > "$T/out" 2>&1; then
  echo "FAIL: an unscannable path was accepted" >&2
  exit 1
fi
grep -q 'pre-push:' "$T/out"

# Check the actual gitleaks binary when available, not only its exit-code handling.
if [ -n "$REAL_GITLEAKS" ]; then
  REAL_SCAN=1 run_hook "$empty" "$base" > "$T/out" 2>&1 || {
    cat "$T/out" >&2
    echo "FAIL: real gitleaks rejected a clean empty commit" >&2
    exit 1
  }
  git checkout -q --detach "$base"
  printf 'api_key = "%s%s"\n' 'sk_' 'live_9eFd4hY6Q0sV8nT2wX1kP5cR7mJ3aB6z' > file.txt
  git add file.txt
  git commit -qm credential
  printf 'safe\n' > file.txt
  git add file.txt
  git commit -qm cleanup
  secret_tip=$(git rev-parse HEAD)
  if REAL_SCAN=1 run_hook "$secret_tip" "$base" > "$T/out" 2>&1; then
    echo "FAIL: real gitleaks missed an intermediate credential" >&2
    exit 1
  fi
  grep -q 'leaks found: [1-9]' "$T/out" || {
    cat "$T/out" >&2
    echo "FAIL: gitleaks did not report a finding" >&2
    exit 1
  }
fi

# Files the pushed commits do not touch are not rescanned: an already-published file must not block
# unrelated pushes, and large repositories must not rescan their whole tree on every push.
git checkout -q --detach "$base"
printf 'name=%s@%s\n' legacy gmail.com > legacy.txt
git add legacy.txt
git commit -qm legacy
legacy=$(git rev-parse HEAD)
printf 'more\n' > other.txt
git add other.txt
git commit -qm unrelated
run_hook "$(git rev-parse HEAD)" "$legacy" > "$T/out" 2>&1 || {
  cat "$T/out" >&2
  echo "FAIL: an untouched, already-published file blocked the push" >&2
  exit 1
}
# Changing that file again is scanned.
printf 'name=%s@%s\nmore\n' legacy gmail.com > legacy.txt
git add legacy.txt
git commit -qm "touch legacy"
if run_hook "$(git rev-parse HEAD)" "$legacy" > "$T/out" 2>&1; then
  echo "FAIL: a changed file was not scanned" >&2
  exit 1
fi
grep -q '\[PERSONAL\]' "$T/out"
# A file that only the merge commit itself adds (not any merged commit) is scanned too.
git checkout -q --detach "$legacy"
git checkout -q -b side
git commit -q --allow-empty -m side
side=$(git rev-parse HEAD)
git checkout -q --detach "$legacy"
git commit -q --allow-empty -m mainline
git merge -q --no-ff --no-commit "$side" > /dev/null 2>&1
printf 'name=%s@%s\n' merged gmail.com > merged.txt
git add merged.txt
git commit -qm merge
merge=$(git rev-parse HEAD)
if printf 'refs/heads/main %s refs/heads/main %s\n' "$merge" "$legacy" |
  "$SH" "$ROOT/git-hooks/pre-push" origin https://github.com/noxitro/example > "$T/out" 2>&1; then
  echo "FAIL: a file brought in by a merge was not scanned" >&2
  exit 1
fi
grep -q 'merged.txt' "$T/out"

# Shallow histories cannot be safely enumerated.
git rev-parse HEAD > .git/shallow
if run_hook "$empty" "$base" > "$T/out" 2>&1; then
  echo "FAIL: shallow history was accepted" >&2
  exit 1
fi
grep -q 'shallow clone' "$T/out"
rm .git/shallow

if run_hook "$empty" 1111111111111111111111111111111111111111 > "$T/out" 2>&1; then
  echo "FAIL: invalid base was accepted" >&2
  exit 1
fi

if [ ! -x /usr/local/bin/gitleaks ] && [ ! -x /opt/homebrew/bin/gitleaks ]; then
  if env PATH="$T/no-bin" HOME="$HOME" LOCALAPPDATA="$T" NOX_REQUIRE_GITLEAKS=1 \
    "$SH" "$ROOT/git-hooks/gitleaks.sh" > "$T/out" 2>&1; then
    echo "FAIL: missing gitleaks was accepted" >&2
    exit 1
  fi
  grep -q 'gitleaks' "$T/out"
fi
echo "pre-push regression tests passed"
