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
import html
import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile
from collections.abc import Callable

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
    "codeql-gradle": ["gradle/codeql-build-cache.settings.gradle.kts"],
}
CODEQL_GRADLE = SETS["codeql-gradle"][0]
# 雛形から外したファイル (残っていれば古い雛形のまま)。apply-templates.sh の obsolete_of と同じ。
OBSOLETE = {"session-start": [".claude/hooks/push-guard.py"]}

MARK = {"latest": "✅ 最新", "old": "🔄 古い", "partial": "🔧 一部手作業", "custom": "✏️ 独自", "missing": "❌ 無し",
        "ignored": "⛔ 除外", "na": "— 対象外", "error": "⚠️ 取得失敗"}
# 組の中で、独自の中身でも apply-templates.sh がほかのファイルは入れるもの (手で合わせる側)。
# 入口 (.claude/hooks/*.sh) が独自なら、apply-templates.sh は組ごと入れない。
SOFT_FILES = {".claude/settings.json"}


def run(args: list[str], **kw) -> subprocess.CompletedProcess[str]:
    return subprocess.run(args, capture_output=True, text=True, encoding="utf-8", errors="replace", check=False, **kw)


def gh_json(args: list[str]):
    p = run(["gh", *args])
    if p.returncode != 0:
        raise RuntimeError(p.stderr.strip() or p.stdout.strip())
    return json.loads(p.stdout) if p.stdout.strip() else None


def norm_hash(data: bytes) -> str:
    return hashlib.sha256(data.replace(b"\r", b"")).hexdigest()


def template_versions(path: str) -> tuple[str | None, set[str]]:
    """templates/<path> の今の版と、履歴にあるすべての版のハッシュ (CR を除いた中身の sha256)。

    雛形から外したファイルは今の版が無い (None)。
    """
    src = ROOT / "templates" / path
    current = norm_hash(src.read_bytes()) if src.exists() else None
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
    p = run(["gh", "api", f"repos/{repo}/contents/{path}?ref={ref}", "--jq", ".size, .content"])
    if p.returncode != 0:
        if "HTTP 404" in p.stderr or "Not Found" in p.stderr:
            return None
        raise RuntimeError(first_line(p.stderr))
    size, _, text = p.stdout.partition("\n")
    text = text.strip().replace("\\n", "")
    if size == "0":
        return b""
    if not text:
        # 1MB を超えるファイルは contents API が中身を返さない (雛形の大きさでは起きない)
        raise RuntimeError(f"{path}: 中身を取れない (1MB 超か、ファイルでない)")
    return base64.b64decode(text)


def first_line(text: str) -> str:
    return (text.strip().splitlines() or ["(理由なし)"])[-1][:200]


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


def set_state(files: dict[str, str], obsolete: dict[str, str]) -> str:
    """組の状態。files は入れるファイルごとの状態、obsolete は雛形から外したファイルのうち残っているものの状態。

    apply-templates.sh の動きに合わせる:
      入口 (SOFT_FILES 以外) を .gitignore で外している、または独自の中身 → 組ごと入れない (除外 / 独自)
      SOFT_FILES が独自・除外、または外したファイルが独自 → ほかは揃えるが、そこは手で合わせる (一部手作業)
    """
    states = list(files.values()) + list(obsolete.values())
    if "error" in states:
        return "error"
    hard = {f: s for f, s in files.items() if f not in SOFT_FILES}
    if "ignored" in hard.values():
        return "ignored"
    if "custom" in hard.values():
        return "custom"
    if not obsolete and all(s == "latest" for s in files.values()):
        return "latest"
    if not obsolete and all(s == "missing" for s in files.values()):
        return "missing"
    soft = [s for f, s in files.items() if f in SOFT_FILES]
    if "custom" in soft or "ignored" in soft or "custom" in obsolete.values():
        return "partial"
    return "old"


def kts_code(text: str) -> str:
    """Kotlin のスクリプトから、コメントの中身を除く。apply-templates.sh の kts_code と同じ動きにする。

    文字列の中の // と /* はコメントとみなさない。コメントの区切り (//・*/) は残す。
    """
    out: list[str] = []
    depth, quote, i = 0, "", 0  # ブロックコメントの深さ (Kotlin では入れ子にできる)、文字列の中ならその引用符
    while i < len(text):
        c, c2, c3, n = text[i], text[i:i + 2], text[i:i + 3], 1
        if depth:
            if c2 == "/*":
                depth, n = depth + 1, 2
            elif c2 == "*/":
                depth, n = depth - 1, 2
            if c == "\n" or not depth:
                out.append(text[i:i + n])
            i += n
            continue
        if quote == '"""':
            if c3 == quote and text[i + 3:i + 4] != '"':  # 閉じる直前の " は中身
                quote, n = "", 3
        elif quote:
            if c == "\\":
                n = 2
            elif c in '"\n':
                quote = ""
        elif c3 == '"""':
            quote, n = c3, 3
        elif c == '"':
            quote = c
        elif c2 == "//":
            out.append(c2)
            i = (text + "\n").index("\n", i)
            continue
        elif c2 == "/*":
            depth, i = 1, i + 2
            continue
        out.append(text[i:i + n])
        i += n
    return "".join(out)


def codeql_gradle_state(full: str, ref: str, private: bool, state_of_file: Callable[[str, bytes | None], str]) -> str:
    """codeql-gradle の組の状態。apply-templates.sh と同じ条件で対象を決め、settings.gradle.kts から読む行まで見る。"""
    if private:
        return "na"  # 非公開リポジトリでは CodeQL が動かない
    settings = fetch(full, ref, "settings.gradle.kts")
    props = (fetch(full, ref, "gradle.properties") or b"").replace(b"\r", b"")
    if settings is None or not re.search(rb"^[ \t]*org\.gradle\.caching[ \t]*=[ \t]*true[ \t]*$", props, re.M):
        return "na"  # Kotlin DSL の Gradle でない、またはビルドキャッシュを使っていない
    code = kts_code(settings.replace(b"\r", b"").decode("utf-8", "replace"))
    reads = CODEQL_GRADLE in code
    if not reads and "CODEQL_" in code:
        return "custom"  # 同じ設定を settings.gradle.kts に直接書いている
    content = fetch(full, ref, CODEQL_GRADLE)
    if content is not None and not reads:
        return "missing"  # ファイルはあるが読んでいない (apply-templates.sh が読む行を足す)
    return state_of_file(CODEQL_GRADLE, content)


def inspect(repo: dict, owner: str, versions: dict[str, tuple[str, set[str]]], ruleset_name: str) -> dict:
    full = f"{owner}/{repo['name']}"
    ref = (repo.get("defaultBranchRef") or {}).get("name") or "main"
    private = repo["visibility"] != "PUBLIC"
    row: dict = {"name": repo["name"], "private": private, "sets": {}, "ruleset": "error", "pr": "", "errors": []}
    errors: list[str] = row["errors"]
    with tempfile.TemporaryDirectory() as tmp:
        work = pathlib.Path(tmp)
        run(["git", "init", "-q", str(work)])
        gitignore_ok = True
        try:
            gitignore = fetch(full, ref, ".gitignore")
        except RuntimeError as e:
            gitignore, gitignore_ok = None, False
            errors.append(f".gitignore: {e}")

        def state_of_file(f: str, content: bytes | None) -> str:
            if content is None and not gitignore_ok:
                return "error"  # 除外か無しかを決められない
            if content is None and ignored(gitignore, f, work):
                return "ignored"
            return file_state(content, versions[f])

        for name, files in SETS.items():
            if name == "codeql-gradle":
                try:
                    row["sets"][name] = codeql_gradle_state(full, ref, private, state_of_file)
                except RuntimeError as e:
                    row["sets"][name] = "error"
                    errors.append(f"{name}: {e}")
                continue
            if name == "dependency-review" and private:
                row["sets"][name] = "na"  # 依存関係グラフが要るので、非公開リポジトリでは動かない
                continue
            states: dict[str, str] = {}
            for f in files:
                try:
                    content = fetch(full, ref, f)
                except RuntimeError as e:
                    states[f] = "error"
                    errors.append(f"{f}: {e}")
                    continue
                states[f] = state_of_file(f, content)
            obsolete: dict[str, str] = {}
            for f in OBSOLETE.get(name, []):
                try:
                    content = fetch(full, ref, f)
                except RuntimeError as e:
                    obsolete[f] = "error"
                    errors.append(f"{f}: {e}")
                    continue
                if content is not None:
                    obsolete[f] = file_state(content, versions[f])
            row["sets"][name] = set_state(states, obsolete)
    try:
        rulesets = gh_json(["api", f"repos/{full}/rulesets?per_page=100"]) or []
        active = [r for r in rulesets if r.get("name") == ruleset_name and r.get("enforcement") == "active"]
        row["ruleset"] = "latest" if active else "missing"
    except RuntimeError as e:
        # 個人アカウントの無料プランでは、非公開リポジトリにルールセットを使えない (403 で "Upgrade to GitHub Pro" と返る)。
        # 403 はレート制限でも返るので、文言で見分ける。
        if private and "Upgrade" in str(e):
            row["ruleset"] = "na"
        else:
            errors.append(f"rulesets: {first_line(str(e))}")
    try:
        prs = gh_json(["pr", "list", "-R", full, "--head", "templates/apply", "--state", "open", "--json", "number"]) or []
        row["pr"] = " ".join(f"#{p['number']}" for p in prs)
    except RuntimeError as e:
        row["pr"] = "?"
        errors.append(f"pull requests: {first_line(str(e))}")
    return row


# 各列が何か。表だけ見て「session-start って?」とならないように、表の前に出し、HTML では見出しの title にも入れる。
# (列, 何をするものか, 無いとどうなるか)
COLUMN_HELP = [
    ("session-start",
     ("Claude Code のフックの入口 (.claude/settings.json と .claude/hooks/*.sh)。"
      "Claude が push や gh・GitHub の MCP で書き込む前に、github-templates の検査を通す。"
      "クラウドの Claude Code では、セッションの開始時に検査を入れる"),
     "クラウドの Claude Code の push と、Claude が書く PR・Issue の本文が検査されない (手元の git の操作は共通のフックが見る)"),
    ("secret-scan",
     "push と PR ごとに、GitHub Actions で秘密情報 (gitleaks) と禁止リストの名前を探す",
     "手元のフックを通らずに入ったもの (別の端末・--no-verify など) に気付けない"),
    ("file-format",
     "push と PR ごとに、BOM と改行コード (LF / CRLF) が決まりどおりかを見る",
     "改行の混在や BOM の付け外しが、気付かれずに入る"),
    ("workflow-lint",
     (".github/ かシェルスクリプトを変えたときに、ワークフローを actionlint で、Python のスクリプトを ruff で、"
      "シェルスクリプトを shellcheck (既定は警告だけ) で検査する"),
     "ワークフローやシェルスクリプトの書き間違いが、実際に走って失敗するまで分からない"),
    ("dependency-review",
     "PR で増える依存の、既知の脆弱性とライセンスを見る。公開リポジトリだけで動く (非公開は — 対象外)",
     "脆弱性のある依存や、ライセンスの合わない依存が PR で入る"),
    ("claude",
     "PR のコメントを /claude で始めたときだけ、Claude がレビューや質問への回答をする (任意)",
     "PR の上で Claude を呼べないだけで、困ることは無い"),
    ("codeql-gradle",
     ("CodeQL のビルドでは、Gradle のビルドキャッシュを使わない (settings.gradle.kts から読む)。"
      "ビルドキャッシュを使う Kotlin DSL の Gradle の、公開リポジトリだけ (ほかは — 対象外)"),
     "Kotlin のコンパイルの結果がキャッシュから復元され、CodeQL が失敗するか、Kotlin を解析しないまま成功する"),
    ("ruleset",
     ("既定ブランチを守るルールセット (削除と force-push の禁止、PR を通した変更だけ)。"
      "非公開リポジトリは GitHub Free では使えない (— 対象外)"),
     "既定ブランチへの直接の push や force-push が止まらない"),
]
COLUMN_TITLE = {c: what for c, what, _ in COLUMN_HELP}

LEGEND = ("latest", "old", "partial", "custom", "missing", "ignored", "na", "error")
# 各状態が何か (凡例の説明)。
STATE_HELP = {
    "latest": "今の雛形と同じ",
    "old": "以前の雛形のまま。apply-templates.sh で今の版に置き換わる",
    "partial": "apply-templates.sh で大半は揃うが、一部 (設定や、雛形から外したファイル) を手で合わせる",
    "custom": "雛形と違う、そのリポジトリ独自の中身。上書きされないので手で見る",
    "missing": "入っていない。apply-templates.sh で入る",
    "ignored": ".gitignore で外していて入れられない",
    "na": "そのリポジトリでは使えない・要らない",
    "error": "GitHub から取得できなかった (末尾に理由)",
}
NOTES = [
    "🔄 古い・❌ 無し は `scripts/apply-templates.sh` で揃えられる。",
    ("🔧 一部手作業 は、apply-templates.sh がほかのファイルを揃えたうえで、"
     "設定 (`.claude/settings.json`) か雛形から外したファイルを手で合わせるもの。"),
    "✏️ 独自 は上書きされないので手で見る。",
    "ruleset の ✅ は `rulesets/protect-default-branch.json` と同じ名前の有効なルールセットがあること (中身までは比べない)。",
]


def cell(row: dict, col: str) -> str:
    if col == "ruleset":
        return "✅ あり" if row["ruleset"] == "latest" else MARK[row["ruleset"]]
    return MARK[row["sets"][col]]


def state_of(row: dict, col: str) -> str:
    return row["ruleset"] if col == "ruleset" else row["sets"][col]


def ordered(rows: list[dict]) -> list[dict]:
    return sorted(rows, key=lambda r: (r["private"], r["name"].lower()))


def todo(rows: list[dict]) -> list[str]:
    """表を読まなくても次にやることが分かる要約。数が 0 のものは出さない。"""
    cells = [(r, c, s) for r in rows for c, s in r["sets"].items()]
    items = [
        (sum(1 for _, c, s in cells if c == "session-start" and s == "missing"),
         "個のリポジトリに Claude Code のフックの入口が無い (apply-templates.sh の session-start で入る)"),
        (sum(1 for _, _, s in cells if s == "old"), "か所が古い雛形のまま (apply-templates.sh で揃う)"),
        (sum(1 for _, _, s in cells if s == "partial"), "か所は apply-templates.sh の後に一部を手で合わせる"),
        (sum(1 for _, _, s in cells if s == "custom"), "か所が独自の中身 (上書きされないので手で見る)"),
        (sum(1 for r in rows if r["pr"] and r["pr"] != "?"), "個の雛形 PR が開いたまま"),
        (sum(1 for r in rows if r["errors"]), "個のリポジトリで取得に失敗した (末尾に理由)"),
    ]
    return [f"{n} {text}" for n, text in items if n]


def render_md(rows: list[dict], owner: str, now: str) -> str:
    cols = list(SETS) + ["ruleset"]
    out = [
        f"# 雛形の適用状態 ({owner})",
        "",
        f"{now} に `scripts/template-status.py` で生成。**非公開リポジトリの名前を含むので、公開の場所へ貼らない。**",
        "",
        "凡例: " + " / ".join(MARK[k] for k in LEGEND),
        "",
        *[f"- {n}" for n in NOTES],
        "",
        "## 要対応",
        "",
        *([f"- {t}" for t in todo(rows)] or ["- なし"]),
        "",
        "## 各列の意味",
        "",
        "| 列 | 何をするものか | 無いと |",
        "|---|---|---|",
        *[f"| {c} | {what} | {without} |" for c, what, without in COLUMN_HELP],
        "",
        "| 状態 | 意味 |",
        "|---|---|",
        *[f"| {MARK[k]} | {STATE_HELP[k]} |" for k in LEGEND],
        "",
        "## 集計",
        "",
        "| 列 | " + " | ".join(MARK[k] for k in LEGEND) + " |",
        "|---|" + "---|" * len(LEGEND),
    ]
    for c in cols:
        vals = [state_of(r, c) for r in rows]
        out.append(f"| {c} | " + " | ".join(str(vals.count(k)) for k in LEGEND) + " |")
    out += ["", "## リポジトリごと", "", "| リポジトリ | 公開 | " + " | ".join(cols) + " | 開いている雛形 PR |",
            "|---|---|" + "---|" * len(cols) + "---|"]
    for r in ordered(rows):
        cells = [cell(r, c) for c in cols]
        out.append(f"| {r['name']} | {'非公開' if r['private'] else '公開'} | " + " | ".join(cells) + f" | {r['pr']} |")
    errs = [(r["name"], e) for r in ordered(rows) for e in r["errors"]]
    if errs:
        out += ["", "## 取得に失敗したもの", ""] + [f"- {n}: {e}" for n, e in errs]
    return "\n".join(out) + "\n"


HTML_STYLE = """
:root { color-scheme: light dark; --bg:#fff; --fg:#1f2328; --muted:#59636e; --line:#d1d9e0; --head:#f6f8fa;
  --latest:#dafbe1; --old:#fff8c5; --partial:#ffe8cc; --custom:#ddf4ff; --missing:#ffebe9; --ignored:#eaeef2;
  --na:transparent; --error:#ffcecb; }
@media (prefers-color-scheme: dark) { :root { --bg:#0d1117; --fg:#e6edf3; --muted:#9198a1; --line:#3d444d;
  --head:#151b23; --latest:#12361f; --old:#3b2e00; --partial:#4a2a00; --custom:#0c2d4b; --missing:#4c1a1d;
  --ignored:#262c36; --error:#67060c; } }
body { margin:0; padding:16px; background:var(--bg); color:var(--fg);
  font:14px/1.5 system-ui, "Segoe UI", "Yu Gothic UI", sans-serif; }
h1 { font-size:20px; margin:0 0 4px; } p, li { color:var(--muted); } ul { padding-left:20px; }
.warn, .todo li { color:var(--fg); font-weight:600; }
input { font:inherit; padding:6px 8px; width:min(320px, 100%); margin:8px 0; border:1px solid var(--line);
  border-radius:6px; background:var(--bg); color:var(--fg); }
.wrap { overflow-x:auto; border:1px solid var(--line); border-radius:6px; }
table { border-collapse:collapse; width:100%; white-space:nowrap; }
th, td { padding:4px 10px; border-bottom:1px solid var(--line); text-align:left; }
th { position:sticky; top:0; background:var(--head); cursor:pointer; user-select:none; }
td.latest{background:var(--latest)} td.old{background:var(--old)} td.partial{background:var(--partial)}
td.custom{background:var(--custom)} td.missing{background:var(--missing)} td.ignored{background:var(--ignored)}
td.error{background:var(--error)} td.na{color:var(--muted)}
.wrap + .wrap { margin-top:8px; }
table.plain { white-space:normal; } table.plain th { cursor:auto; position:static; }
td.help { color:var(--fg); min-width:16em; }
.q { color:var(--muted); font-size:12px; font-weight:400; }
summary { cursor:pointer; } summary h2 { display:inline; }
"""

HTML_SCRIPT = """
const q = document.getElementById('q');
q.addEventListener('input', () => {
  const v = q.value.toLowerCase();
  for (const tr of document.querySelectorAll('#t tbody tr')) tr.hidden = !tr.textContent.toLowerCase().includes(v);
});
document.querySelectorAll('#t th').forEach((th, i) => th.addEventListener('click', () => {
  const body = document.querySelector('#t tbody'), asc = th.dataset.asc !== '1';
  th.dataset.asc = asc ? '1' : '0';
  [...body.rows].sort((a, b) => a.cells[i].textContent.localeCompare(b.cells[i].textContent, 'ja') * (asc ? 1 : -1))
    .forEach(r => body.appendChild(r));
}));
"""


def render_html(rows: list[dict], owner: str, now: str) -> str:
    esc = html.escape
    cols = list(SETS) + ["ruleset"]
    def col_th(c: str) -> str:
        return f"<th title='{esc(COLUMN_TITLE[c], quote=True)}'>{esc(c)} <span class='q'>?</span></th>"

    help_rows = "".join(
        f"<tr><th>{esc(c)}</th><td class='help'>{esc(what)}</td><td class='help'>{esc(without)}</td></tr>"
        for c, what, without in COLUMN_HELP)
    state_rows = "".join(
        f"<tr><td class='{k}'>{esc(MARK[k])}</td><td class='help'>{esc(STATE_HELP[k])}</td></tr>" for k in LEGEND)
    summary = "".join(
        f"<tr>{col_th(c)}"
        + "".join(f"<td class='{k}'>{[state_of(r, c) for r in rows].count(k)}</td>" for k in LEGEND) + "</tr>"
        for c in cols)
    body = "".join(
        f"<tr><td>{esc(r['name'])}</td><td>{'非公開' if r['private'] else '公開'}</td>"
        + "".join(f"<td class='{state_of(r, c)}'>{esc(cell(r, c))}</td>" for c in cols)
        + f"<td>{esc(r['pr'])}</td></tr>"
        for r in ordered(rows))
    errs = [(r["name"], e) for r in ordered(rows) for e in r["errors"]]
    err_html = ("<h2>取得に失敗したもの</h2><ul>" + "".join(f"<li>{esc(n)}: {esc(e)}</li>" for n, e in errs)
                + "</ul>") if errs else ""
    return f"""<!doctype html>
<html lang="ja"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>雛形の適用状態</title><style>{HTML_STYLE}</style></head><body>
<h1>雛形の適用状態 ({esc(owner)})</h1>
<p>{esc(now)} に scripts/template-status.py で生成。
<span class="warn">非公開リポジトリの名前を含むので、公開の場所へ貼らない。</span></p>
<ul>{"".join(f"<li>{esc(n)}</li>" for n in NOTES)}</ul>
<h2>要対応</h2>
<ul class="todo">{"".join(f"<li>{esc(t)}</li>" for t in todo(rows)) or "<li>なし</li>"}</ul>
<details open><summary><h2>各列の意味</h2></summary>
<p>表の見出しにマウスを載せても出る。</p>
<div class="wrap"><table class="plain"><thead><tr><th>列</th><th>何をするものか</th><th>無いと</th></tr></thead>
<tbody>{help_rows}</tbody></table></div>
<div class="wrap"><table class="plain"><thead><tr><th>状態</th><th>意味</th></tr></thead>
<tbody>{state_rows}</tbody></table></div>
</details>
<h2>集計</h2>
<div class="wrap"><table><thead><tr><th>列</th>{"".join(f"<th>{esc(MARK[k])}</th>" for k in LEGEND)}</tr></thead>
<tbody>{summary}</tbody></table></div>
<h2>リポジトリごと</h2>
<input id="q" type="search" placeholder="絞り込み (名前・状態)" aria-label="絞り込み">
<div class="wrap"><table id="t"><thead><tr><th>リポジトリ</th><th>公開</th>
{"".join(col_th(c) for c in cols)}<th>開いている雛形 PR</th></tr></thead>
<tbody>{body}</tbody></table></div>
{err_html}
<script>{HTML_SCRIPT}</script></body></html>
"""


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--owner", default=os.environ.get("OWNER", "noxitro"))
    ap.add_argument("--repos", default="all", help="カンマ区切りのリポジトリ名、または all")
    ap.add_argument("--out", help="出力先。拡張子が .html なら HTML、それ以外は Markdown "
                    "(既定: 一時フォルダの nox-template-status.<--format の拡張子>)")
    ap.add_argument("--format", choices=("html", "md"), help="--out の拡張子より優先する。--out も無ければ md")
    ap.add_argument("--jobs", type=int, default=8)
    ap.add_argument("--open", action="store_true", help="できた表を既定のアプリで開く")
    args = ap.parse_args()

    fmt = args.format or ("html" if args.out and args.out.lower().endswith((".html", ".htm")) else "md")
    out = pathlib.Path(args.out or pathlib.Path(tempfile.gettempdir()) / f"nox-template-status.{fmt}").resolve()
    # 非公開リポジトリの名前が入るので、このリポジトリ (公開) の中には書かない。
    if out == ROOT or ROOT in out.parents:
        print(f"template-status: 出力先がリポジトリの中にある ({out})。非公開リポジトリの名前が入るので、外を指定する",
              file=sys.stderr)
        return 2

    try:
        repos = gh_json(["repo", "list", args.owner, "--limit", "1000",
                         "--json", "name,visibility,isFork,isArchived,isEmpty,defaultBranchRef"])
    except (RuntimeError, FileNotFoundError) as e:
        print(f"template-status: リポジトリの一覧を取れない (gh でログインしているか): {e}", file=sys.stderr)
        return 2
    repos = [r for r in repos if not r["isFork"] and not r["isArchived"] and not r["isEmpty"] and r["name"] != SELF]
    if args.repos != "all":
        want = {n.strip().lower() for n in re.split(r"[,\s]+", args.repos) if n.strip()}
        found = {r["name"].lower() for r in repos}
        for name in sorted(want - found):
            print(f"template-status: {name} は対象に無い (名前の誤り・フォーク・アーカイブ済み・空のいずれか)", file=sys.stderr)
        repos = [r for r in repos if r["name"].lower() in want]
    if not repos:
        print("template-status: 対象のリポジトリが無い", file=sys.stderr)
        return 2

    versions = {f: template_versions(f) for files in [*SETS.values(), *OBSOLETE.values()] for f in files}
    ruleset_name = json.loads(RULESET_PATH.read_text(encoding="utf-8"))["name"]
    print(f"template-status: {len(repos)} 個のリポジトリを調べる…", file=sys.stderr)
    with concurrent.futures.ThreadPoolExecutor(max_workers=args.jobs) as pool:
        rows = list(pool.map(lambda r: inspect(r, args.owner, versions, ruleset_name), repos))

    now = datetime.datetime.now().astimezone().strftime("%Y-%m-%d %H:%M (UTC%z)")
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text((render_html if fmt == "html" else render_md)(rows, args.owner, now), encoding="utf-8")
    failed = sum(1 for r in rows if r["errors"])
    print(f"template-status: {out} に書いた" + (f" (取得に失敗したリポジトリ {failed} 個。表の末尾に理由)" if failed else ""),
          file=sys.stderr)
    if args.open:
        try:
            os.startfile(out)  # Windows で既定のアプリで開く
        except (AttributeError, OSError) as e:
            print(f"template-status: 開けなかった ({e})。上のパスを直接開く", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
