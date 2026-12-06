# push-guard.sh から呼ぶ。エージェントが GitHub に書く文章 (PR・Issue・コメント・リリースの本文など) に、
# 非公開リポジトリの名前が入っていて、宛先が非公開でないときに止める。
# PR の本文やコメントは git の push を通らないので、pre-push の検査 (check-external-names.py) が届かない。
#
# 入力はフックの JSON (標準入力)。止めるときは理由を標準出力に書いて終了コード 1。通すときは何も書かず 0。
# 名前の一覧と照合は git-hooks/private_repos.py (pre-push と共通)。一覧を gh で取れない環境では何もしない。
#
# 見るもの:
#   Bash / PowerShell の gh のうち、文章を書くもの (pr / issue の create・edit・comment・review・merge、
#     release・gist・label の create・edit、repo create・edit、api の書き込み)。コマンドの全文と、
#     --body-file・--input・-F (pr / issue)・@<ファイル> で渡した本文のファイル。
#   MCP の GitHub ツールのうち、書くもの (create_* / update_* / add_* / merge_* など)。入力の全体。
# 宛先は --repo / -R、gh api の repos/<owner>/<name>、MCP の owner と repo、どれも無ければ作業ディレクトリの origin。
# 宛先が非公開リポジトリなら見ない。
#
# 事故を防ぐためのもので、わざと抜けようとするエージェントへの境界ではない ($(cat file) で組み立てた本文や、
# スクリプトの中の gh は見ていない)。
import json
import os
import pathlib
import re
import subprocess
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent / "git-hooks"))
import private_repos  # noqa: E402

sys.stdout.reconfigure(encoding="utf-8", newline="\n")

d = json.loads(sys.stdin.buffer.read().decode("utf-8"))
tool = d.get("tool_name") or ""
tin = d.get("tool_input") or {}
cwd = d.get("cwd") or "."

GH = r"(?<![\w./\\-])gh(?:\.exe)?\s+"
WRITES = {
    "pr": r"create|edit|comment|review|merge",
    "issue": r"create|edit|comment",
    "release": r"create|edit",
    "gist": r"create|edit",
    "label": r"create|edit",
    "repo": r"create|edit",
}
GH_RE = re.compile(GH + r"(pr|issue|release|gist|label|repo|api)\b")
QUOTES = "\"'`"


def origin_slug():
    try:
        r = subprocess.run(["git", "-C", cwd, "remote", "get-url", "origin"], capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.SubprocessError):
        return ""
    return private_repos.slug_of(r.stdout) if r.returncode == 0 else ""


def unquote(s):
    return s.strip(QUOTES)


def local_path(p):
    p = unquote(p)
    # Git Bash の /c/... を、Windows の Python が読める C:/... にする。
    m = re.match(r"^/([A-Za-z])/(.*)$", p)
    if m and os.name == "nt":
        p = f"{m.group(1)}:/{m.group(2)}"
    p = os.path.expanduser(p)
    return p if os.path.isabs(p) else os.path.join(cwd, p)


def read_files(cmd, pr_or_issue):
    texts = []
    pats = [r"--body-file[ =]+(\S+)", r"--input[ =]+(\S+)", r"[= ]@(\S+)"]
    if pr_or_issue:
        pats.append(r"(?<!\S)-F[ =]?(\S+)")
    for pat in pats:
        for m in re.finditer(pat, cmd):
            p = unquote(m.group(1))
            if p in ("", "-"):
                continue
            try:
                texts.append(pathlib.Path(local_path(p)).read_text(encoding="utf-8", errors="replace"))
            except OSError:
                pass  # 同じコマンドの中で作るファイルなど。その中身はコマンドの全文として見ている
    return texts


def gh_targets(cmd):
    """文章を書く gh の呼び出しごとの宛先。書くものが無ければ空のリスト。宛先が分からなければ ""。"""
    targets = []
    found = list(GH_RE.finditer(cmd))
    for i, m in enumerate(found):
        group = m.group(1)
        rest = cmd[m.end():found[i + 1].start() if i + 1 < len(found) else len(cmd)]
        am = re.match(r"\s+([a-z][a-z-]*)", rest)
        action = am.group(1) if am else ""
        if group == "api":
            method = re.search(r"(?:-X|--method)[ =]*([A-Za-z]+)", rest)
            fields = re.search(r"(?<!\S)(?:-f|-F|--field|--raw-field|--input)(?![\w-])", rest)
            if (method.group(1).upper() == "GET") if method else not fields:
                continue
            ep = re.search(r"repos/([^/\s\"'`{}]+)/([^/\s\"'`{}?]+)", rest)
            targets.append(f"{ep.group(1)}/{ep.group(2)}".lower() if ep else
                           (origin_slug() if re.search(r"repos/\{owner\}/\{repo\}", rest) else ""))
            continue
        if not re.fullmatch(WRITES[group], action):
            continue
        if group == "repo":
            if re.search(r"(?<!\S)--private(?![\w-])|--visibility[ =]+private", rest):
                continue
            name = re.match(r"\s+([^\s-]\S*)", rest[am.end():])
            # 持ち主を省いた名前 (gh repo create foo) は、ログインしているアカウントのもの。宛先は分からないとして扱う。
            targets.append(private_repos.slug_of(unquote(name.group(1))) if name and "/" in name.group(1)
                           else ("" if action == "create" else origin_slug()))
            continue
        if group == "gist":
            targets.append("")  # 秘密の gist も URL を知っていれば誰でも読める
            continue
        repo = re.search(r"(?<!\S)(?:--repo|-R)[ =]+(\S+)", rest)
        targets.append(private_repos.slug_of(unquote(repo.group(1))) if repo else origin_slug())
    return targets


def deny(target, hit):
    where = target or "宛先が分からない"
    print(f"公開されうる GitHub の宛先 ({where}) に書く文章に、非公開リポジトリの名前 ({hit}) が含まれる。\n"
          "  名前を「非公開リポジトリ」「別のリポジトリ」のような一般的な言葉に書き換えてから実行する。\n"
          "  宛先が実は非公開なら、ユーザーに確かめてもらう (一覧は gh repo list で 1 日 1 回取り直している)。")
    sys.exit(1)


if tool in ("Bash", "PowerShell"):
    cmd = tin.get("command") or ""
    targets = gh_targets(cmd)
    if not targets:
        sys.exit(0)
    pr_or_issue = bool(re.search(GH + r"(pr|issue)\b", cmd))
    text = "\n".join([cmd, *read_files(cmd, pr_or_issue)])
    for target in targets:
        guard = private_repos.Guard(target)
        hit = guard.find(text)
        if hit:
            deny(target, hit)
    sys.exit(0)

if tool.startswith("mcp__"):
    parts = tool.split("__")
    server, name = (parts[1] if len(parts) > 2 else "").lower(), parts[-1].lower()
    writes = re.match(r"(create|update|add|merge|edit|submit|post|reply|comment|request|fork)", name)
    github = "github" in server or re.search(r"pull_request|issue|gist|release|discussion|repositor", name)
    if not (writes and github):
        sys.exit(0)
    if name.startswith("create_repositor") and tin.get("private") is True:
        sys.exit(0)
    owner, repo = str(tin.get("owner") or ""), str(tin.get("repo") or tin.get("repository") or "")
    target = private_repos.slug_of(repo) if "/" in repo else (f"{owner}/{repo}".lower() if owner and repo else "")
    hit = private_repos.Guard(target).find(json.dumps(tin, ensure_ascii=False))
    if hit:
        deny(target, hit)
sys.exit(0)
