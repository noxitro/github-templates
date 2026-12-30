#!/bin/bash
# 共通の Workflow lint (.github/workflows/workflow-lint.yml) の、shellcheck の手順の回帰テスト。
# 手順をワークフローから取り出し、模擬リポジトリの中で、偽物の shellcheck を使って動かす。
# 出力は runner と同じ読み方で、注釈と、ログにそのまま出る行に分けて調べる。
# 本物の shellcheck があれば、それでも動かす。手順は ubuntu-latest でしか動かないので、Linux でだけ調べる。
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
if [ "$(uname -s)" != Linux ]; then
  echo "Linux でしか動かないので飛ばす (Windows では WSL で動かす)"
  exit 0
fi
T=$(mktemp -d)
trap 'rm -rf -- "$T"' EXIT
python3 - "$ROOT/.github/workflows/workflow-lint.yml" "$T" <<'PY'
import os, pathlib, re, shlex, shutil, subprocess, sys, types

T = pathlib.Path(sys.argv[2])
lines = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8").splitlines()
step = []
for line in lines[lines.index("      - name: shellcheck") + 1:]:
    if line and not line.startswith(" " * 8):   # 次の手順
        break
    step.append(line[8:])
SHELL = next(s for s in step if s.startswith("shell: ")).removeprefix("shell: ")
RUN = "\n".join(s[2:] for s in step[step.index("run: |") + 1:]) + "\n"

# 偽物の shellcheck。検査するファイルにある「#@ <重さ> <番号> <文>」の行を指摘にする。ほかに
#   #@ crash    異常終了 (本物と同じく終了コード 1 で、標準出力には何も出さない)
#   #@ together まとめて渡されたときだけ異常終了
#   #@ denied   読めないファイル (終了コード 2。ほかのファイルの指摘は出る)
#   #@ hang     終わらない
BIN = T / "bin"
BIN.mkdir()
(BIN / "shellcheck").write_text(r'''#!/usr/bin/env python3
import json, re, sys, time
assert sys.argv[1:6] == ["-S", "warning", "-f", "json1", "--"], sys.argv
files, comments, rc = sys.argv[6:], [], 0
assert "-" not in files, "標準入力を読んでしまう"
for f in files:
    for n, line in enumerate(open(f, errors="replace").read().split("\n"), 1):
        m = re.search(r"#@ (\w+)(?: (\d+) (.*))?", line)
        if not m:
            continue
        if m[1] == "hang":
            time.sleep(60)
        if m[1] == "crash" or m[1] == "together" and len(files) > 1:
            sys.exit("shellcheck: Non-exhaustive patterns in function checkCmd")
        if m[1] == "denied":
            print(f"{f}: openBinaryFile: permission denied", file=sys.stderr)
            rc = 2
        elif m[2]:
            comments.append({"file": f, "line": n, "endLine": n, "column": 1, "endColumn": 2,
                             "level": m[1], "code": int(m[2]), "message": m[3], "fix": None})
            rc = rc or 1
print(json.dumps({"comments": comments}))
sys.exit(rc)
''', encoding="utf-8")
(BIN / "shellcheck").chmod(0o755)

COMMANDS = {"error", "warning", "notice", "debug", "group", "endgroup", "echo", "add-mask", "add-matcher",
            "remove-matcher", "set-env", "set-output", "save-state", "add-path"}

def unescape(s, *more):
    for a, b in [("%0D", "\r"), ("%0A", "\n"), *more, ("%25", "%")]:
        s = s.replace(a, b)
    return s

def read(out):
    """runner と同じ読み方 (actions/runner の ActionCommand.cs) で、コマンドと、ログにそのまま出る行に分ける"""
    notes, log, stop = [], [], None
    for line in out.split("\n"):
        s = line.lstrip()
        end = s.find("::", 2) if s.startswith("::") else -1
        name, _, props = s[2:end].partition(" ") if end >= 0 else ("", "", "")
        if stop:
            if name == stop:
                stop = None
            else:
                log.append(line)
        elif name == "stop-commands":
            stop = s[end + 2:]
        elif name in COMMANDS:
            props = dict(p.split("=", 1) for p in props.strip().split(",") if "=" in p)
            where = [unescape(props[k], ("%3A", ":"), ("%2C", ",")) for k in ("file", "line") if k in props]
            notes.append((name, *where, unescape(s[end + 2:])))
        else:
            log.append(line)
    return notes, log

runs = failures = 0

def lint(files, mode="warn", path=None, run=RUN, **env):
    """模擬リポジトリに files を入れて手順を動かす。中身が None なら、追跡したまま消す"""
    global runs
    runs += 1
    repo, script, summary = T / f"repo{runs}", T / f"step{runs}", T / f"summary{runs}"
    script.write_text(run, encoding="utf-8")
    subprocess.run(["git", "init", "-q", str(repo)], check=True)
    for name, body in files.items():
        (repo / name).parent.mkdir(parents=True, exist_ok=True)
        (repo / name).write_text(body or "#!/bin/sh\n", encoding="utf-8")
    subprocess.run(["git", "add", "-A"], cwd=repo, check=True)
    for name in [n for n, body in files.items() if body is None]:
        (repo / name).unlink()
    p = subprocess.run(shlex.split(SHELL.replace("{0}", str(script))), cwd=repo, encoding="utf-8",
                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                       env={**os.environ, "PATH": path or f"{BIN}:{os.environ['PATH']}", "MODE": mode,
                            "GITHUB_STEP_SUMMARY": str(summary), **env})
    notes, log = read(p.stdout)
    return types.SimpleNamespace(rc=p.returncode, notes=notes, log=log, out=p.stdout,
                                 summary=summary.read_text(encoding="utf-8") if summary.exists() else "")

def check(title, got, want):
    global failures
    if got != want:
        failures += 1
        print(f"FAIL: {title}\n  got:  {got!r}\n  want: {want!r}", file=sys.stderr)

def script(*body, shebang="#!/bin/sh"):
    return "\n".join([shebang, *body]) + "\n"

BAD = "x=1  #@ warning 2034 x appears unused."
def found(r):
    """ログに出た指摘の、ファイルと行"""
    return [m[1] for m in (re.fullmatch(r"(.*:\d+):\d+: \w+: .* \[SC\d+\]", s) for s in r.log) if m]

# 対象の選び方
r = lint({
    "-": script(BAD), "a.sh": script(BAD), "b.bash": script(BAD), "dir/env": script(BAD, shebang="#!/usr/bin/env bash"),
    "dir/arg": script(BAD, shebang="#! /bin/sh -e"), "dash": script(BAD, shebang="#!/bin/dash"),
    "ksh": script(BAD, shebang="#!/bin/ksh"), ".profile": script(BAD), "with space.sh": script(BAD),
    "zsh": script(BAD, shebang="#!/bin/zsh"), "fish": script(BAD, shebang="#!/usr/bin/env fish"),
    "x.py": script(BAD), "x.sh.txt": script(BAD), "second": "\n" + script(BAD), "text": BAD + "\n", "gone.sh": None,
})
check("検査するファイル", sorted(found(r)), sorted(
    f"{f}:2" for f in ["-", "a.sh", "b.bash", "dir/env", "dir/arg", "dash", "ksh", ".profile", "with space.sh"]))
r = lint({"x.py": script(BAD)}, "error")
check("対象が無い", (r.rc, r.notes, "検査するシェルスクリプトが無い" in r.log, r.summary), (0, [], True, ""))

# warn / error と、指摘の有無
NOTE = ("a.sh", "2", "x appears unused. [SC2034]")
r = lint({"a.sh": script(BAD)})
check("warn", (r.rc, r.notes), (0, [
    ("notice", "shellcheck の指摘が 1 件ある (shellcheck: warn なので失敗させない)"), ("warning", *NOTE)]))
r = lint({"a.sh": script(BAD)}, "error")
check("error", (r.rc, r.notes), (1, [("error", "shellcheck の指摘が 1 件ある"), ("error", *NOTE)]))
for mode in ("warn", "error"):
    r = lint({"a.sh": script("echo")}, mode)
    check(f"{mode} で指摘なし", (r.rc, r.notes, "指摘なし" in r.log, r.summary), (0, [], True, ""))
r = lint({"a.sh": script(BAD)}, "bad\n::add-mask::word")
check("値の誤り", (r.rc, r.notes), (1, [
    ("error", "shellcheck の値は warn / error / off のどれか (いま: bad\n::add-mask::word)")]))

# 最後まで終わらなかったときは、「指摘なし」とせず、ほかのファイルの指摘も出す
for how in ("crash", "denied"):
    for mode, level, rc in (("warn", "warning", 0), ("error", "error", 1)):
        r = lint({"a.sh": script(f"#@ {how}"), "b.sh": script(BAD)}, mode)
        check(f"{how} ({mode})", (r.rc, r.notes[:1], found(r), "検査できなかった: a.sh" in r.log), (rc, [(
            level, "shellcheck が最後まで終わらず、1 件のファイルを検査できなかった (理由はジョブのログにある): a.sh")],
            ["b.sh:2"], True))
    r = lint({"a.sh": script(f"#@ {how}")}, "error")
    check(f"{how} だけ", (r.rc, len(r.notes), "指摘なし" in r.log, "検査できなかったファイル 1 件" in r.summary), (1, 1, False, True))
r = lint({"a.sh": script("#@ together"), "b.sh": script("echo")}, "error")
check("1 つずつなら終わる", (r.rc, r.notes, "指摘なし" in r.log), (0, [], True))
LIMIT = "time.monotonic() + 300"
check("時間の制限を書いてある所", RUN.count(LIMIT), 1)
r = lint({"a.sh": script("#@ hang"), "b.sh": script(BAD)}, "error", run=RUN.replace(LIMIT, "time.monotonic() + 1"))
check("時間切れ", (r.rc, len(r.notes), "2 件のファイルを検査できなかった" in r.notes[0][-1]), (1, 1, True))

# 検査の道具が動かない
(T / "few").mkdir()
for tool in ("git", "python3"):
    (T / "few" / tool).symlink_to(shutil.which(tool))
for mode, level, rc in (("warn", "warning", 0), ("error", "error", 1)):
    r = lint({"a.sh": script(BAD)}, mode, path=str(T / "few"))
    check(f"shellcheck が無い ({mode})", (r.rc, r.notes), (rc, [
        (level, "shellcheck が無いので、シェルスクリプトを検査できない")]))
    r = lint({"a.sh": script(BAD)}, mode, GIT_DIR=str(T / "none"))
    check(f"git ls-files が失敗 ({mode})", (r.rc, r.notes), (rc, [
        (level, "git ls-files が失敗したので、シェルスクリプトを検査できない")]))

# 名前や中身が、注釈の区切りやコマンドとして読まれない
NAMES = ["100%25.sh", "lib/foo::bar.sh", "scripts/build,release.sh", "x\n::stop-commands::tok\n.sh", "y\n::add-mask::word\n.sh"]
r = lint({f: script(BAD) for f in NAMES})
check("名前の記号", (r.rc, [n[0] for n in r.notes], sorted(n[1] for n in r.notes[1:])), (0, ["notice"] + ["warning"] * 5, NAMES))
check("概要の行数", len(r.summary.splitlines()), 2 + len(NAMES))
r = lint({f: script("#@ denied") for f in NAMES})
check("名前の記号 (読めないとき)", (r.rc, [n[0] for n in r.notes]), (0, ["warning"]))
r = lint({"a.sh": script("x=1  #@ warning 2034 100% ::error::x"), "b.sh": script("x=1  #@ warning 1000 ::add-mask::word")})
check("文の記号", [n[-1] for n in r.notes[1:]], ["100% ::error::x [SC2034]", "::add-mask::word [SC1000]"])

# 注釈は 10 件まで (重い指摘が先)。全件の場所はログに、100 件までは概要にも出す
r = lint({"a.sh": script(*[BAD] * 120), "z.sh": script("#@ error 1009 parse error")})
check("件数が多いとき", (len(found(r)), len(r.notes), r.notes[1][1:3], r.summary.count("appears unused")), (121, 11, ("z.sh", "2"), 99))
check("概要の残り", "ほかの 21 件は、ジョブのログにある。" in r.summary, True)

# 本物の shellcheck の出力でも動く (warning の SC2034 だけが出て、info の SC2086 は出ない)
real = shutil.which("shellcheck")
if real:
    name = "a,b::c%.sh"
    r = lint({name: script("unused=1", "echo $1"), "ok.sh": script('echo "$1"')}, "error", path=os.environ["PATH"])
    check("本物", (r.rc, [n[1:3] for n in r.notes[1:]], [n[-1][-8:] for n in r.notes[1:]]), (1, [(name, "2")], ["[SC2034]"]))

print(f"{runs} 回動かし、失敗 {failures} 件" + ("" if real else " (本物の shellcheck は無いので飛ばした)"))
sys.exit(1 if failures else 0)
PY
