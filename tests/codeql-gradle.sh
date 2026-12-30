#!/bin/bash
# codeql-gradle の組の回帰テスト。scripts/apply-templates.sh を模擬リポジトリに流し、入れた結果と、
# scripts/template-status.py の判定がそれと合っていることを見る。GitHub には問い合わせない (gh は偽物、push 先は手元)。
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
PY=$(command -v python3 >/dev/null 2>&1 && python3 -c 'import json' 2>/dev/null && echo python3 || echo python)
T=$(mktemp -d)
trap 'rm -rf -- "$T"' EXIT
mkdir "$T/bin"
cat >"$T/bin/gh" <<'GH'
#!/bin/bash
case "$1 $2" in
  "api repos/"*) case "$2" in */private) p=true ;; *) p=false ;; esac; printf 'main\t%s\tfalse\n' "$p" ;;
  "pr list") ;;
  "pr create") echo "fake://pr" ;;
  *) echo "unexpected gh $*" >&2; exit 1 ;;
esac
GH
chmod +x "$T/bin/gh"
cd "$ROOT/scripts"
# bash の場所を渡す (Windows では、Python から "bash" を探すと WSL のものが先に見つかる)
PYTHONDONTWRITEBYTECODE=1 "$PY" - "$T" "$BASH" <<'PY'
import concurrent.futures, importlib.util, os, pathlib, subprocess, sys
spec = importlib.util.spec_from_file_location("ts", "template-status.py")
ts = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ts)
tmp, bash = pathlib.Path(sys.argv[1]).resolve(), sys.argv[2]
F, SETTINGS = ts.CODEQL_GRADLE, "settings.gradle.kts"
TEMPLATE = (ts.ROOT / "templates" / F).read_bytes()
LINE = f'apply(from = "{F}")'
ON = {"gradle.properties": "org.gradle.caching=true\n"}
NAME = 'rootProject.name = "x"\n'
DIRECT = 'if (System.getenv("CODEQL_DIST") != null) { buildCache { local { isEnabled = false } } }\n'

# 名前: (ファイル, 流す前の判定, 流した後の settings.gradle.kts。None なら何も変えない)
cases = {
    "plain": ({**ON, SETTINGS: "// 前\n" + NAME + "// 後\n"}, "missing", f"// 前\n{LINE}\n\n{NAME}// 後\n"),
    "crlf": ({**ON, SETTINGS: '// 前\r\nrootProject.name = "x"\r\n'}, "missing",
             f'// 前\r\n{LINE}\r\n\r\nrootProject.name = "x"\r\n'),
    # 改行が混ざったファイルは、元の行を変えず、多い方の改行で足す
    "mixed-lf": ({**ON, SETTINGS: "// a\n// b\r\n" + NAME + "// c\n"}, "missing",
                 f"// a\n// b\r\n{LINE}\n\n{NAME}// c\n"),
    "mixed-crlf": ({**ON, SETTINGS: "// a\r\n// b\r\n" + NAME}, "missing", f"// a\r\n// b\r\n{LINE}\r\n\r\n{NAME}"),
    "no-name": ({**ON, SETTINGS: 'include(":app")'}, "missing", f'include(":app")\n\n{LINE}\n'),
    "empty": ({**ON, SETTINGS: ""}, "missing", f"{LINE}\n"),
    # コメントの中の言及は、読んでいる・直接書いているとはみなさない
    "commented-line": ({**ON, F: TEMPLATE, SETTINGS: f"// {LINE}\n{NAME}"}, "missing", f"// {LINE}\n{LINE}\n\n{NAME}"),
    "commented-block": ({**ON, SETTINGS: f"/* CODEQL_ /* {LINE} */\n{NAME}*/ {NAME}{NAME}"}, "missing",
                        f"/* CODEQL_ /* {LINE} */\n{NAME}*/ {NAME}{LINE}\n\n{NAME}"),
    "nested-comment": ({**ON, SETTINGS: f"/* /* x */\n{DIRECT}*/\n{NAME}"}, "missing",
                       f"/* /* x */\n{DIRECT}*/\n{LINE}\n\n{NAME}"),
    "char-quote": ({**ON, SETTINGS: f"val q = '\"'\n// {DIRECT}{NAME}"}, "missing",
                   f"val q = '\"'\n// {DIRECT}{LINE}\n\n{NAME}"),
    # 文字列の中の // と /* はコメントではない
    "strings": ({**ON, SETTINGS: 'val a = "https://x/*"\nval b = """\n/* " // """"\nval c = "\\"/*"\n' + DIRECT + NAME},
                "custom", None),
    "direct": ({**ON, SETTINGS: NAME + DIRECT}, "custom", None),
    "direct-file": ({**ON, F: TEMPLATE, SETTINGS: NAME + DIRECT}, "custom", None),
    "unread": ({**ON, F: TEMPLATE, SETTINGS: NAME}, "missing", f"{LINE}\n\n{NAME}"),
    "file-lost": ({**ON, SETTINGS: f"{LINE}\n{DIRECT}{NAME}"}, "missing", f"{LINE}\n{DIRECT}{NAME}"),
    "latest": ({**ON, F: TEMPLATE, SETTINGS: f"{LINE}\n{NAME}"}, "latest", None),
    "edited": ({**ON, F: "// 独自\n", SETTINGS: f"{LINE}\n{NAME}"}, "custom", None),
    "ignored": ({**ON, ".gitignore": "/gradle/*.kts\n", SETTINGS: NAME}, "ignored", None),
    # 対象外
    "no-properties": ({SETTINGS: NAME}, "na", None),
    "cache-off": ({"gradle.properties": "#org.gradle.caching=true\n", SETTINGS: NAME}, "na", None),
    "groovy": ({**ON, "settings.gradle": "rootProject.name = 'x'\n"}, "na", None),
    "private": ({**ON, SETTINGS: NAME}, "na", None),
}

(tmp / "gitconfig").write_text(
    f'[url "{(tmp / "remote").as_uri()}/"]\n\tinsteadOf = https://github.com/o/\n'
    "[core]\n\tautocrlf = false\n[user]\n\tname = t\n\temail = t@example.com\n[init]\n\tdefaultBranch = main\n",
    encoding="utf-8")
env = {**os.environ, "GIT_CONFIG_GLOBAL": str(tmp / "gitconfig"), "GIT_CONFIG_NOSYSTEM": "1", "GIT_NAME": "t",
       "GIT_EMAIL": "t@example.com", "OWNER": "o", "SETS": "codeql-gradle",
       "PATH": f"{tmp / 'bin'}{os.pathsep}{os.environ['PATH']}"}
env.pop("DRY_RUN", None)
env.pop("OVERWRITE", None)
ts.SETS = {"codeql-gradle": [F]}
ts.OBSOLETE = {}
ts.gh_json = lambda args: []
versions = {F: ts.template_versions(F)}


def git(*args, ok=True):
    p = subprocess.run(["git", *args], capture_output=True, env=env, check=False)
    if ok and p.returncode != 0:
        raise RuntimeError(f"git {args}: {p.stderr.decode('utf-8', 'replace')}")
    return p.stdout if p.returncode == 0 else None


def as_bytes(data):
    return data if isinstance(data, bytes) else data.encode("utf-8")


repos = {}  # 名前: {パス: 中身 (bytes) か、取得の失敗 (例外)}。fetch はここから返す


def fetch(full, ref, path):
    data = repos[full.split("/")[1]].get(path)
    if isinstance(data, Exception):
        raise data
    return data


real_fetch, ts.fetch = ts.fetch, fetch


def status(name, files):
    repos[name] = files
    row = ts.inspect({"name": name, "visibility": "PRIVATE" if name == "private" else "PUBLIC"}, "o", versions, "r")
    return row["sets"]["codeql-gradle"], row["errors"]


def check(name):
    files, want, after = cases[name]
    files = {p: as_bytes(d) for p, d in files.items()}
    bad = []
    seed, remote = tmp / "seed" / name, tmp / "remote" / f"{name}.git"
    for p, data in files.items():
        (seed / p).parent.mkdir(parents=True, exist_ok=True)
        (seed / p).write_bytes(data)
    git("init", "-q", str(seed))
    git("-C", str(seed), "add", "-A", "-f")
    git("-C", str(seed), "commit", "-q", "-m", "x")
    git("clone", "-q", "--bare", str(seed), str(remote))

    got, _ = status(name, files)
    if got != want:
        bad.append(f"状態が {got} (期待 {want})")
    p = subprocess.run([bash, "apply-templates.sh"], capture_output=True, env={**env, "REPOS": name}, check=False)
    out, err = p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")
    if p.returncode != 0 or "No such file" in err:
        bad.append(f"apply-templates.sh の終了コード {p.returncode}: {err}")
    changed = git("--git-dir", str(remote), "rev-parse", "-q", "--verify", "refs/heads/templates/apply", ok=False)
    if (changed is not None) != (after is not None):
        bad.append(f"変更の有無が違う: {out}")
    if changed is not None and after is not None:
        new = {**files, **{f: git("--git-dir", str(remote), "show", f"templates/apply:{f}", ok=False) for f in (F, SETTINGS)}}
        if new[SETTINGS] != after.encode("utf-8"):
            bad.append(f"{SETTINGS} が {new[SETTINGS]!r}")
        if new[F] != TEMPLATE:
            bad.append(f"{F} が雛形と違う")
        got, _ = status(name, new)
        if got != "latest":
            bad.append(f"流した後の状態が {got} (期待 latest)")
    return name, bad


failures = 0
with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
    for name, bad in pool.map(check, cases):
        for b in bad:
            print(f"FAIL: {name}: {b}", file=sys.stderr)
        failures += bool(bad)

# 空のファイルは「取得失敗」にしない (contents API は中身を空で返す)
real_run, ts.fetch = ts.run, real_fetch
for reply, want in (("0\n\n", b""), ("3\nYWJj\n", b"abc"), ("2000000\n\n", None)):
    ts.run = lambda args, reply=reply: subprocess.CompletedProcess(args, 0, reply, "")
    try:
        got = ts.fetch("o/x", "main", "f")
    except RuntimeError:
        got = None
    if got != want:
        print(f"FAIL: contents API の応答 {reply!r} の読み取りが {got!r} (期待 {want!r})", file=sys.stderr)
        failures += 1
ts.run, ts.fetch = real_run, fetch

# 取得に失敗したときは「無し」にせず、理由を残す
ok = {p: as_bytes(d) for p, d in cases["plain"][0].items()}
for path in (".gitignore", SETTINGS, "gradle.properties", F):
    got, errors = status("fetch-error", {**ok, path: RuntimeError("HTTP 502")})
    if got != "error" or not any("HTTP 502" in e for e in errors):
        print(f"FAIL: {path} を取れないときの状態が {got} (理由 {errors})", file=sys.stderr)
        failures += 1
print(f"cases: {len(cases)}, failures: {failures}")
sys.exit(1 if failures else 0)
PY
