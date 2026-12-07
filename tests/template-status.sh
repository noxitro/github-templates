#!/bin/bash
# scripts/template-status.py の判定 (set_state) と出力 (Markdown / HTML) の回帰テスト。GitHub には問い合わせない。
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
PY=$(command -v python3 || command -v python)
cd "$ROOT/scripts"
"$PY" - <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("ts", "template-status.py")
ts = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ts)
S, E, H = ".claude/settings.json", ".claude/hooks/session-start.sh", ".claude/hooks/push-guard.sh"
O = ".claude/hooks/push-guard.py"
cases = [
    ({S: "latest", E: "latest", H: "latest"}, {}, "latest"),
    ({S: "missing", E: "missing", H: "missing"}, {}, "missing"),
    ({S: "old", E: "latest", H: "missing"}, {}, "old"),
    ({S: "latest", E: "latest", H: "latest"}, {O: "old"}, "old"),
    ({S: "latest", E: "latest", H: "latest"}, {O: "custom"}, "partial"),
    ({S: "custom", E: "old", H: "missing"}, {}, "partial"),
    ({S: "ignored", E: "missing", H: "missing"}, {}, "partial"),
    ({S: "latest", E: "custom", H: "latest"}, {}, "custom"),
    ({S: "custom", E: "ignored", H: "ignored"}, {}, "ignored"),
    ({S: "latest", E: "error", H: "latest"}, {}, "error"),
    ({".github/workflows/x.yml": "custom"}, {}, "custom"),
]
failures = 0
for files, obsolete, want in cases:
    got = ts.set_state(files, obsolete)
    if got != want:
        print(f"FAIL: set_state({files}, {obsolete}) = {got}, want {want}", file=sys.stderr)
        failures += 1
row = {"name": "<x>&y", "private": True, "sets": {k: "missing" for k in ts.SETS}, "ruleset": "na", "pr": "", "errors": ["a: <b>"]}
html = ts.render_html([row], "o", "now")
if "<x>&y" in html or "&lt;x&gt;&amp;y" not in html or "a: &lt;b&gt;" not in html:
    print("FAIL: HTML does not escape names and errors", file=sys.stderr)
    failures += 1
md = ts.render_md([row], "o", "now")
if "## 要対応" not in md or "1 個のリポジトリで取得に失敗した" not in md:
    print("FAIL: Markdown does not summarize what to do", file=sys.stderr)
    failures += 1
if "## 取得に失敗したもの" not in md:
    print("FAIL: Markdown does not list errors", file=sys.stderr)
    failures += 1
print(f"failures: {failures}")
sys.exit(1 if failures else 0)
PY
