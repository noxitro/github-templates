# push-guard.sh から呼ぶ。エージェントが GitHub に書く文章 (PR・Issue・コメント・リリースの本文など) に、
# 非公開リポジトリの名前が入っていて、宛先が非公開でないときに止める。
# PR の本文やコメントは git の push を通らないので、pre-push の検査 (check-external-names.py) が届かない。
#
# 入力はフックの JSON (標準入力)。止めるときは理由を標準出力に書いて終了コード 10。通すときは何も書かず 0。
# それ以外の終了コード (例外など) は、push-guard.sh が「検査を完了できなかった」として止める。
# 名前の一覧と照合は git-hooks/private_repos.py (pre-push と共通)。一覧を gh で取れない環境では何もしない。
#
# 見るもの:
#   Bash / PowerShell の gh のうち、文章を書くもの (pr / issue の create・edit・comment・review・merge・close・reopen、
#     release・gist・label の create・edit、repo create・edit、api の書き込み)。その呼び出しの引数と、
#     コマンドの中のヒアドキュメント、--body-file・--notes-file・-F・--input・@<ファイル>・gist のファイルで渡した本文。
#     本文のファイルを読めないときは、検査できないので止める。
#   MCP の GitHub ツールのうち、書くもの (create_* / update_* / add_* / merge_* / *_write など)。入力の全体。
# コマンドは引用符とヒアドキュメントを解釈して引数に分けてから読む (本文に書いた --repo を宛先と取り違えないため)。
# 宛先は --repo / -R、GH_REPO、gh api の repos/<owner>/<name>、MCP の owner と repo、どれも無ければ
# 作業ディレクトリ (同じコマンドの中の cd を反映する) の origin。宛先が非公開リポジトリなら見ない。
#
# 事故を防ぐためのもので、わざと抜けようとするエージェントへの境界ではない ($(cat file) で組み立てた本文や、
# パイプで渡した本文、スクリプトの中の gh は見ていない)。
import json
import os
import pathlib
import re
import subprocess
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent / "git-hooks"))
import private_repos  # noqa: E402

DENY = 10

WRITES = {
    "pr": {"create", "edit", "comment", "review", "merge", "close", "reopen"},
    "issue": {"create", "edit", "comment", "close", "reopen"},
    "release": {"create", "edit"},
    "gist": {"create", "edit"},
    "label": {"create", "edit"},
    "repo": {"create", "edit"},
}
# 値を次の語で取るオプション (位置引数を探すときに値を飛ばす)。
WITH_ARG = {"-R", "--repo", "-b", "--body", "-F", "--body-file", "-t", "--title", "-B", "--base", "-H", "--head",
            "-n", "--notes", "--notes-file", "-d", "--description", "-h", "--homepage", "-c", "--comment",
            "-X", "--method", "-f", "--field", "--raw-field", "--input", "--header", "-q", "--jq",
            "--template", "--hostname", "-p", "--preview", "-l", "--label", "-a", "--assignee", "-m", "--milestone",
            "--subject", "--target", "--source", "--remote", "--team", "--gitignore", "--license", "--visibility"}
FILE_OPTS = {"--body-file", "--notes-file", "--input"}


class Lexed:
    def __init__(self):
        self.segments = []   # コマンドの区切りごとの引数のリスト
        self.heredocs = []   # ヒアドキュメント・here-string の本文
        self.redirects = set()  # > で書き出すファイル


def lex(cmd, ps):
    """シェルのコマンドを、区切り (; & | 改行 など) ごとの引数のリストに分ける。引用符は外す。"""
    out = Lexed()
    esc = "`" if ps else "\\"
    seg, tok, has = [], [], False
    pending = []  # 次の改行の後に始まるヒアドキュメントの (終わりの語, タブを除くか)
    redirect_next = False
    i, n = 0, len(cmd)

    def end_token():
        nonlocal tok, has, redirect_next
        if has:
            word = "".join(tok)
            if redirect_next:
                out.redirects.add(word)
                redirect_next = False
            else:
                seg.append(word)
        tok, has = [], False

    def end_segment():
        nonlocal seg
        end_token()
        if seg:
            out.segments.append(seg)
        seg = []

    while i < n:
        c = cmd[i]
        if c == "\n":
            end_segment()
            i += 1
            for delim, strip in pending:
                lines = []
                while i < n:
                    j = cmd.find("\n", i)
                    line = cmd[i:] if j < 0 else cmd[i:j]
                    i = n if j < 0 else j + 1
                    if (line.lstrip("\t") if strip else line).rstrip("\r") == delim:
                        break
                    lines.append(line)
                out.heredocs.append("\n".join(lines))
            pending = []
            continue
        if c in " \t\r":
            end_token()
            i += 1
            continue
        if c == "#" and not has:
            j = cmd.find("\n", i)
            i = n if j < 0 else j
            continue
        if ps and c == "@" and not has and cmd[i + 1:i + 2] in ("'", '"') and cmd[i + 2:i + 3] in ("\n", "\r"):
            q = cmd[i + 1]
            j = cmd.find("\n" + q + "@", i)
            j = n if j < 0 else j
            out.heredocs.append(cmd[i + 3:j])
            tok.append(cmd[i + 3:j])
            has = True
            i = j + 3
            continue
        if c == "<" and not ps and cmd.startswith("<<", i) and not cmd.startswith("<<<", i):
            end_token()
            m = re.match(r"<<(-?)\s*(['\"]?)([A-Za-z0-9_.-]+)\2", cmd[i:])
            if m:
                pending.append((m.group(3), m.group(1) == "-"))
                i += m.end()
                continue
            i += 2
            continue
        if c == ">":
            end_token()
            while i < n and cmd[i] in ">&|":
                i += 1
            if i < n and cmd[i].isdigit():
                continue  # 2>&1
            redirect_next = True
            continue
        if c in ";|&(){}<":
            end_segment()
            i += 1
            continue
        if c == "'":
            j = i + 1
            buf = []
            while j < n:
                if cmd[j] == "'":
                    if ps and cmd[j + 1:j + 2] == "'":
                        buf.append("'")
                        j += 2
                        continue
                    break
                buf.append(cmd[j])
                j += 1
            tok.append("".join(buf))
            has = True
            i = j + 1
            continue
        if c == '"':
            j = i + 1
            buf = []
            while j < n and cmd[j] != '"':
                if cmd[j] == esc and j + 1 < n:
                    buf.append(cmd[j + 1])
                    j += 2
                    continue
                buf.append(cmd[j])
                j += 1
            tok.append("".join(buf))
            has = True
            i = j + 1
            continue
        if c == esc and i + 1 < n:
            if cmd[i + 1] == "\n":
                i += 2
                continue
            tok.append(cmd[i + 1])
            has = True
            i += 2
            continue
        tok.append(c)
        has = True
        i += 1
    end_segment()
    return out


def base(word):
    return re.split(r"[\\/]", word)[-1].lower()


def origin_slug(wd):
    try:
        r = subprocess.run(["git", "-C", wd, "remote", "get-url", "origin"], capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.SubprocessError, ValueError):
        return ""
    return private_repos.slug_of(r.stdout) if r.returncode == 0 else ""


def local_path(p, wd):
    p = os.path.expanduser(p)
    if os.name == "nt" and p.startswith("/"):
        # Git Bash のパス (/tmp/x、/c/x) は、Windows の Python が読める形に cygpath で直す。
        try:
            r = subprocess.run(["cygpath", "-w", p], capture_output=True, text=True, timeout=5)
            if r.returncode == 0 and r.stdout.strip():
                return r.stdout.strip()
        except (OSError, subprocess.SubprocessError):
            pass
        m = re.match(r"^/([A-Za-z])/(.*)$", p)
        if m:
            return f"{m.group(1)}:/{m.group(2)}"
    return p if os.path.isabs(p) else os.path.join(wd, p)


def opt_values(args, names):
    """オプション (--x v / --x=v、短いものは -Xv も) の値。"""
    vals = []
    for k, a in enumerate(args):
        for name in names:
            if a == name and k + 1 < len(args):
                vals.append(args[k + 1])
            elif a.startswith(name + "="):
                vals.append(a[len(name) + 1:])
            elif len(name) == 2 and a.startswith(name) and len(a) > 2 and not a.startswith("--"):
                vals.append(a[2:])
    return vals


def positionals(args):
    out, k = [], 0
    while k < len(args):
        a = args[k]
        if a.startswith("-"):
            k += 2 if a in WITH_ARG else 1
            continue
        out.append(a)
        k += 1
    return out


def deny(msg):
    print(msg)
    sys.exit(DENY)


def body_files(group, action, args):
    files = opt_values(args, FILE_OPTS)
    if group in ("pr", "issue", "release"):
        files += opt_values(args, ["-F"])
    if group == "api":
        files += [v.split("=@", 1)[1] for v in opt_values(args, ["-F", "--field"]) if "=@" in v]
    if group == "gist":
        files += positionals(args[1:])
    return [f for f in files if f and f != "-"]


def check_bash(cmd, ps, wd):
    lx = lex(cmd, ps)
    env_repo = os.environ.get("GH_REPO", "")
    jobs = []  # (宛先, 文章)
    for seg in lx.segments:
        words = list(seg)
        # 先頭の代入 (GH_REPO=x gh ...) と、作業ディレクトリを変えるもの。
        while words and re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", words[0]):
            k, v = words.pop(0).split("=", 1)
            if k == "GH_REPO":
                env_repo = v
        if not words:
            continue
        if base(words[0]) in ("cd", "pushd", "set-location", "sl") and len(words) > 1:
            wd = local_path(words[-1], wd)
            continue
        if words[0] == "export" and len(words) > 1 and words[1].startswith("GH_REPO="):
            env_repo = words[1].split("=", 1)[1]
            continue
        if ps and words[0].lower() == "$env:gh_repo" and len(words) > 2 and words[1] == "=":
            env_repo = words[2]
            continue
        for k, w in enumerate(words):
            if base(w) in ("gh", "gh.exe"):
                args = words[k + 1:]
                break
        else:
            continue
        if not args:
            continue
        group = args[0]
        if group == "api":
            rest = args[1:]
            method = opt_values(rest, ["-X", "--method"])
            fields = any(a in ("-f", "-F", "--field", "--raw-field", "--input") or
                         re.match(r"^(-f|-F|--field|--raw-field|--input)=?", a) for a in rest)
            if (method[-1].upper() == "GET") if method else not fields:
                continue
            ep = positionals(rest)
            ep = ep[0] if ep else ""
            m = re.match(r"^/?repos/([^/{}]+)/([^/{}?]+)", ep)
            if m:
                target = f"{m.group(1)}/{m.group(2)}".lower()
            elif ep.startswith(("repos/{owner}/{repo}", "/repos/{owner}/{repo}")):
                target = private_repos.slug_of(env_repo) if env_repo else origin_slug(wd)
            else:
                target = ""  # graphql など。宛先が分からないので公開として扱う
            files = body_files("api", "", rest)
        else:
            action = args[1] if len(args) > 1 else ""
            if group not in WRITES or action not in WRITES[group]:
                continue
            rest = args[2:]
            if group == "repo":
                vis = opt_values(rest, ["--visibility"])
                if action == "create" and ("--private" in rest or (vis and vis[-1].lower() == "private")):
                    continue
                pos = positionals(rest)
                if pos and "/" in pos[0]:
                    target = private_repos.slug_of(pos[0])
                else:
                    target = "" if action == "create" else (
                        private_repos.slug_of(env_repo) if env_repo else origin_slug(wd))
            elif group == "gist":
                target = ""  # 秘密の gist も URL を知っていれば誰でも読める
            else:
                repo = opt_values(rest, ["-R", "--repo"])
                if repo:
                    target = private_repos.slug_of(repo[-1])
                else:
                    target = private_repos.slug_of(env_repo) if env_repo else origin_slug(wd)
            files = body_files(group, action, [action, *rest] if group == "gist" else rest)
        texts = [" ".join(args), *lx.heredocs]
        for f in files:
            path = local_path(f, wd)
            try:
                texts.append(pathlib.Path(path).read_text(encoding="utf-8", errors="replace"))
            except (OSError, ValueError):
                if f in lx.redirects and lx.heredocs:
                    continue  # 同じコマンドの中でヒアドキュメントから作るファイル。中身は上で見ている
                deny(f"gh に渡した本文のファイル ({f}) を読めず、非公開リポジトリの名前を検査できない。\n"
                     "  変数を使わない絶対パスか、作業ディレクトリからの相対パスで渡す。")
        jobs.append((target, "\n".join(texts)))
    return jobs


def check_mcp(tool, tin):
    parts = tool.split("__")
    server, name = (parts[1] if len(parts) > 2 else "").lower(), parts[-1].lower()
    writes = re.match(r"(create|update|add|merge|edit|submit|post|reply|comment|request|fork)_", name) or name.endswith("_write")
    github = ("github" in server or re.search(r"pull_request|gist|release|repositor|sub_issue|issue_write|issue_comment", name))
    if not (writes and github):
        return []
    if name.startswith("create_repositor") and tin.get("private") is True:
        return []
    owner, repo = str(tin.get("owner") or ""), str(tin.get("repo") or tin.get("repository") or "")
    target = private_repos.slug_of(repo) if "/" in repo else (f"{owner}/{repo}".lower() if owner and repo else "")
    return [(target, json.dumps(tin, ensure_ascii=False))]


def main():
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")
    d = json.loads(sys.stdin.buffer.read().decode("utf-8"))
    tool = str(d.get("tool_name") or "")
    tin = d.get("tool_input")
    tin = tin if isinstance(tin, dict) else {}
    wd = str(d.get("cwd") or ".")
    if tool in ("Bash", "PowerShell"):
        cmd = tin.get("command")
        jobs = check_bash(cmd, tool == "PowerShell", wd) if isinstance(cmd, str) else []
    elif tool.startswith("mcp__"):
        jobs = check_mcp(tool, tin)
    else:
        jobs = []
    for target, text in jobs:
        hit = private_repos.Guard(target).find(text)
        if hit:
            deny(f"公開されうる GitHub の宛先 ({target or '宛先が分からない'}) に書く文章に、非公開リポジトリの名前 ({hit}) が含まれる。\n"
                 "  名前を「非公開リポジトリ」「別のリポジトリ」のような一般的な言葉に書き換えてから実行する。\n"
                 "  宛先が実は非公開なら、ユーザーに確かめてもらう (一覧は gh repo list で 1 日 1 回取り直している)。")
    sys.exit(0)


if __name__ == "__main__":
    main()
