#!/usr/bin/env python3
"""各リポジトリへの雛形 (templates/) とルールセットの適用状態を一覧表 (Markdown) にする。

手元で、gh でログインした状態で実行する。読むだけで、どのリポジトリも変えない。
判定は apply-templates.sh と同じ考え方で、ファイルごとに次のどれかにする (改行コードの違いは無視する)。

  最新      今の雛形と同じ中身
  古い      以前の雛形のどれかと同じ中身 (apply-templates.sh を流せば置き換わる)
  独自      どの版の雛形とも違う (リポジトリ固有の変更。apply-templates.sh は上書きしない)
  無し      ファイルが無い
  除外      .gitignore で外している (ルートの .gitignore だけを見る)

出力には非公開リポジトリの名前が入る。公開リポジトリへコミットしたり、公開の場所へ貼ったりしないこと。
既定の出力先はリポジトリの外 (一時フォルダ) にしてある。

使い方:
  python scripts/template-status.py                     全リポジトリ (フォーク・アーカイブ済み・このリポジトリを除く)
  python scripts/template-status.py --repos a,b         指定したリポジトリだけ
  python scripts/template-status.py --out FILE --open   出力先を変え、できた表を開く
"""
from __future__ import annotations

import argparse
import base64
import concurrent.futures
import datetime
import hashlib
import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
SELF = "github-templates"
RULESET_PATH = ROOT / "rulesets" / "protect-default-branch.json"

# 組と、その組で入れるファイル (apply-templates.sh の files_of と同じ)。
SETS: dict[str, list[str]] = {
    "session-start": [".claude/settings.json", ".claude/hooks/session-start.sh", ".claude/hooks/push-guard.sh"],
    "secret-scan": [".github/workflows/secret-scan.yml"],
    "file-format": [".github/workflows/file-format.yml"],
    "workflow-lint": [".github/workflows/workflow-lint.yml"],
    "dependency-review": [".github/workflows/dependency-review.yml"],
    "claude": [".github/workflows/claude.yml"],
}
# 雛形から外したファイル (残っていれば古い雛形のまま)。apply-templates.sh の obsolete_of と同じ。
OBSOLETE = {"session-start": [".claude/hooks/push-guard.py"]}

MARK = {"latest": "✅ 最新", "old": "🔄 古い", "custom": "✏️ 独自", "missing": "❌ 無し",
        "ignored": "⛔ 除外", "na": "— 対象外", "error": "⚠️ 取得失敗"}


def run(args: list[str], **kw) -> subprocess.CompletedProcess[str]:
    return subprocess.run(args, capture_output=True, text=True, encoding="utf-8", errors="replace", check=False, **kw)


def gh_json(args: list[str]):
    p = run(["gh", *args])
    if p.returncode != 0:
        raise RuntimeError(p.stderr.strip() or p.stdout.strip())
    return json.loads(p.stdout) if p.stdout.strip() else None


def norm_hash(data: bytes) -> str:
    return hashlib.sha256(data.replace(b"\r", b"")).hexdigest()


def template_versions(path: str) -> tuple[str, set[str]]:
    """templates/<path> の今の版と、履歴にあるすべての版のハッシュ (CR を除いた中身の sha256)。"""
    current = norm_hash((ROOT / "templates" / path).read_bytes())
    past: set[str] = set()
    log = run(["git", "-C", str(ROOT), "log", "--full-history", "--format=%H", "--", f"templates/{path}"])
    for commit in log.stdout.split():
        show = subprocess.run(["git", "-C", str(ROOT), "show", f"{commit}:templates/{path}"],
                              capture_output=True, check=False)
        if show.returncode == 0:
            past.add(norm_hash(show.stdout))
    if path == ".claude/settings.json":
        # 履歴の無い環境向けに apply-templates.sh が持っている、以前の settings.json の一覧も使う。
        script = (ROOT / "scripts" / "apply-templates.sh").read_text(encoding="utf-8")
        m = re.search(r'old_settings_shas="([^"]*)"', script)
        if m:
            past.update(m.group(1).split())
    past.discard(current)
    return current, past


def fetch(repo: str, ref: str, path: str) -> bytes | None:
    """ファイルの中身。無ければ None。"""
    p = run(["gh", "api", f"repos/{repo}/contents/{path}?ref={ref}", "--jq", ".content"])
    if p.returncode != 0:
        if "404" in p.stderr or "Not Found" in p.stderr:
            return None
        raise RuntimeError(p.stderr.strip())
    return base64.b64decode(p.stdout.strip().replace("\\n", ""))


def ignored(gitignore: bytes | None, path: str, work: pathlib.Path) -> bool:
    if not gitignore:
        return False
    (work / ".gitignore").write_bytes(gitignore)
    return run(["git", "-C", str(work), "check-ignore", "-q", "--no-index", "--", path]).returncode == 0


def file_state(content: bytes | None, versions: tuple[str, set[str]]) -> str:
    if content is None:
        return "missing"
    h = norm_hash(content)
    if h == versions[0]:
        return "latest"
    return "old" if h in versions[1] else "custom"


def set_state(states: list[str], obsolete_present: bool) -> str:
    if "error" in states:
        return "error"
    if "ignored" in states:
        return "ignored"
    if all(s == "latest" for s in states) and not obsolete_present:
        return "latest"
    if all(s == "missing" for s in states):
        return "missing"
    if "custom" in states:
        return "custom"
    return "old"


def inspect(repo: dict, owner: str, versions: dict[str, tuple[str, set[str]]], ruleset_name: str) -> dict:
    full = f"{owner}/{repo['name']}"
    ref = (repo.get("defaultBranchRef") or {}).get("name") or "main"
    private = repo["visibility"] != "PUBLIC"
    row: dict = {"name": repo["name"], "private": private, "sets": {}, "ruleset": "error", "pr": ""}
    with tempfile.TemporaryDirectory() as tmp:
        work = pathlib.Path(tmp)
        run(["git", "init", "-q", str(work)])
        try:
            gitignore = fetch(full, ref, ".gitignore")
        except RuntimeError:
            gitignore = None
        for name, files in SETS.items():
            if name == "dependency-review" and private:
                row["sets"][name] = "na"  # 依存関係グラフが要るので、非公開リポジトリでは動かない
                continue
            states = []
            for f in files:
                try:
                    content = fetch(full, ref, f)
                except RuntimeError:
                    states.append("error")
                    continue
                if content is None and ignored(gitignore, f, work):
                    states.append("ignored")
                else:
                    states.append(file_state(content, versions[f]))
            obsolete = False
            for f in OBSOLETE.get(name, []):
                try:
                    obsolete = obsolete or fetch(full, ref, f) is not None
                except RuntimeError:
                    states.append("error")
            row["sets"][name] = set_state(states, obsolete)
    try:
        names = gh_json(["api", f"repos/{full}/rulesets"]) or []
        row["ruleset"] = "latest" if any(r.get("name") == ruleset_name for r in names) else "missing"
    except RuntimeError as e:
        # 個人アカウントの無料プランでは、非公開リポジトリにルールセットを使えない。
        row["ruleset"] = "na" if private and ("403" in str(e) or "Upgrade" in str(e)) else "error"
    try:
        prs = gh_json(["pr", "list", "-R", full, "--head", "templates/apply", "--state", "open", "--json", "number"]) or []
        row["pr"] = " ".join(f"#{p['number']}" for p in prs)
    except RuntimeError:
        row["pr"] = "?"
    return row


def render(rows: list[dict], owner: str) -> str:
    cols = list(SETS) + ["ruleset"]
    now = datetime.datetime.now().astimezone().strftime("%Y-%m-%d %H:%M (UTC%z)")
    out = [
        f"# 雛形の適用状態 ({owner})",
        "",
        f"{now} に `scripts/template-status.py` で生成。**非公開リポジトリの名前を含むので、公開の場所へ貼らない。**",
        "",
        "凡例: " + " / ".join(MARK[k] for k in ("latest", "old", "custom", "missing", "ignored", "na")),
        "",
        "- 🔄 古い・❌ 無し は `scripts/apply-templates.sh` で揃えられる。✏️ 独自 は上書きされないので手で見る。",
        "- ruleset の ✅ は `rulesets/protect-default-branch.json` と同じ名前のルールセットがあること (中身までは比べない)。",
        "",
        "## 集計",
        "",
        "| 列 | " + " | ".join(MARK[k] for k in MARK) + " |",
        "|---|" + "---|" * len(MARK),
    ]
    for c in cols:
        vals = [r["ruleset"] if c == "ruleset" else r["sets"][c] for r in rows]
        out.append(f"| {c} | " + " | ".join(str(vals.count(k)) for k in MARK) + " |")
    out += ["", "## リポジトリごと", "", "| リポジトリ | 公開 | " + " | ".join(cols) + " | 開いている雛形 PR |",
            "|---|---|" + "---|" * len(cols) + "---|"]
    for r in sorted(rows, key=lambda r: (r["private"], r["name"].lower())):
        cells = [MARK[r["sets"][c]] for c in SETS] + ["✅ あり" if r["ruleset"] == "latest" else MARK[r["ruleset"]]]
        out.append(f"| {r['name']} | {'非公開' if r['private'] else '公開'} | " + " | ".join(cells) + f" | {r['pr']} |")
    return "\n".join(out) + "\n"


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--owner", default=os.environ.get("OWNER", "noxitro"))
    ap.add_argument("--repos", default="all", help="カンマ区切りのリポジトリ名、または all")
    ap.add_argument("--out", default=str(pathlib.Path(tempfile.gettempdir()) / "nox-template-status.md"))
    ap.add_argument("--jobs", type=int, default=8)
    ap.add_argument("--open", action="store_true", help="できた表を既定のアプリで開く")
    args = ap.parse_args()

    try:
        repos = gh_json(["repo", "list", args.owner, "--limit", "1000",
                         "--json", "name,visibility,isFork,isArchived,isEmpty,defaultBranchRef"])
    except (RuntimeError, FileNotFoundError) as e:
        print(f"template-status: リポジトリの一覧を取れない (gh でログインしているか): {e}", file=sys.stderr)
        return 2
    repos = [r for r in repos if not r["isFork"] and not r["isArchived"] and not r["isEmpty"] and r["name"] != SELF]
    if args.repos != "all":
        want = {n.strip().lower() for n in re.split(r"[,\s]+", args.repos) if n.strip()}
        repos = [r for r in repos if r["name"].lower() in want]
    if not repos:
        print("template-status: 対象のリポジトリが無い", file=sys.stderr)
        return 2

    versions = {f: template_versions(f) for files in SETS.values() for f in files}
    ruleset_name = json.loads(RULESET_PATH.read_text(encoding="utf-8"))["name"]
    print(f"template-status: {len(repos)} 個のリポジトリを調べる…", file=sys.stderr)
    with concurrent.futures.ThreadPoolExecutor(max_workers=args.jobs) as pool:
        rows = list(pool.map(lambda r: inspect(r, args.owner, versions, ruleset_name), repos))

    out = pathlib.Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(render(rows, args.owner), encoding="utf-8")
    print(f"template-status: {out} に書いた", file=sys.stderr)
    if args.open and hasattr(os, "startfile"):
        os.startfile(out)  # Windows で既定のアプリで開く
    return 0


if __name__ == "__main__":
    sys.exit(main())
