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
#     release・gist・label の create・edit、repo create・edit、api の書き込み) を含むコマンド。
#     照合するのはコマンドの全文 (変数への代入やヒアドキュメントを含む) と、--body-file・--notes-file・-F・--input・
#     @<ファイル>・gist のファイル・< で渡した本文のファイル。本文のファイルを読めないときは、検査できないので止める。
#   端末にコマンドを打つ MCP のツール (Claude デスクトップアプリの run_in_terminal)。コマンドは Bash / PowerShell と同じに見る。
#   MCP の GitHub ツールのうち、書くもの (create_* / update_* / add_* / merge_* / *_write など)。入力の文字列すべて。
# 宛先を決めるときだけ、コマンドを引用符・コマンド置換・ヒアドキュメントを解釈して引数に分ける
# (本文に書いた --repo を宛先と取り違えないため)。宛先は --repo / -R、GH_REPO、gh api の repos/<owner>/<name>、
# MCP の owner と repo、どれも無ければ作業ディレクトリ (同じコマンドの中の cd を反映する) の origin。
# 宛先が非公開リポジトリなら見ない。
#
# もう 1 つ、リポジトリを公開に切り替える gh (repo edit --visibility public と、api での同じ変更) を、共通の雛形が
# 既定ブランチに入っていなければ止める (git-hooks/require-templates.sh)。切り替えた時点で履歴がすべて公開され、
# push を通らないので pre-push では止められない。
#
# 事故を防ぐためのもので、わざと抜けようとするエージェントへの境界ではない (前のコマンドで変数に入れた本文、
# パイプで渡した本文、同じコマンドの中でプログラムが書き出す本文のファイル、スクリプトの中の gh は見ていない)。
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
# 値を次の語で取るオプション (位置引数を探すときに値を飛ばす)。gist は意味が違うので別に持つ。
WITH_ARG = {"-R", "--repo", "-b", "--body", "-F", "--body-file", "-t", "--title", "-B", "--base", "-H", "--head",
            "-n", "--notes", "--notes-file", "-d", "--description", "-h", "--homepage", "-c", "--comment",
            "-X", "--method", "-f", "--field", "--raw-field", "--input", "--header", "-q", "--jq",
            "--template", "--hostname", "-p", "--preview", "-l", "--label", "-a", "--assignee", "-m", "--milestone",
            "--subject", "--target", "--source", "--remote", "--team", "--gitignore", "--license", "--visibility"}
GIST_WITH_ARG = {"-d", "--desc", "-f", "--filename", "-a", "--add", "-r", "--remove"}
FILE_OPTS = {"--body-file", "--notes-file", "--input"}
# bash の二重引用符の中で \ が打ち消すもの。
DQ_ESC = "$`\"\\\n"


class Lexed:
    def __init__(self):
        self.segments = []      # (区切りごとの引数のリスト, その区切りに入ったときの括弧の深さ)
        self.heredocs = []      # ヒアドキュメント・here-string の本文
        self.redirects = set()  # > で書き出すファイル
        self.inputs = []        # < で読み込むファイル


def skip_subst(cmd, j):
    """cmd[j] が $( の ( の次。対応する ) の次の位置を返す (引用符・入れ子・ヒアドキュメントを飛ばす)。"""
    n, depth = len(cmd), 1
    while j < n and depth:
        c = cmd[j]
        if c == "\\":
            j += 2
            continue
        if c == "'":
            k = cmd.find("'", j + 1)
            j = n if k < 0 else k + 1
            continue
        if c == '"':
            j += 1
            while j < n and cmd[j] != '"':
                if cmd[j] == "\\":
                    j += 1
                elif cmd.startswith("$(", j):
                    j = skip_subst(cmd, j + 2)
                    continue
                j += 1
            j += 1
            continue
        m = re.match(r"<<-?\s*\\?(['\"]?)([A-Za-z0-9_.-]+)\1", cmd[j:]) if cmd.startswith("<<", j) and not cmd.startswith("<<<", j) else None
        if m:
            k = cmd.find("\n", j)
            delim = m.group(2)
            while k >= 0:
                e = cmd.find("\n", k + 1)
                line = cmd[k + 1:] if e < 0 else cmd[k + 1:e]
                if line.strip("\t\r ") == delim:
                    j = len(cmd) if e < 0 else e
                    break
                k = e
            else:
                j = n
            continue
        if c == "(":
            depth += 1
        elif c == ")":
            depth -= 1
        j += 1
    return j


def lex(cmd, ps):
    """シェルのコマンドを、区切り (; & | 改行 括弧) ごとの引数のリストに分ける。引用符は外す。"""
    out = Lexed()
    esc = "`" if ps else "\\"
    seg, tok, has = [], [], False
    depth = 0
    pending = []  # 次の改行の後に始まるヒアドキュメントの (終わりの語, タブを除くか)
    target = None  # 次の語の行き先: "out" (>) / "in" (<) / "here" (<<<)
    i, n = 0, len(cmd)

    def end_token():
        nonlocal tok, has, target
        if has:
            word = "".join(tok)
            if target == "out":
                out.redirects.add(word)
            elif target == "in":
                out.inputs.append(word)
            elif target == "here":
                out.heredocs.append(word)
            else:
                seg.append(word)
            target = None
        tok, has = [], False

    def end_segment():
        nonlocal seg
        end_token()
        if seg:
            out.segments.append((seg, depth))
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
        if not ps and cmd.startswith("<<<", i):
            end_token()
            target = "here"
            i += 3
            continue
        if not ps and cmd.startswith("<<", i):
            end_token()
            m = re.match(r"<<(-?)\s*\\?(['\"]?)([A-Za-z0-9_.-]+)\2", cmd[i:])
            if m:
                pending.append((m.group(3), m.group(1) == "-"))
                i += m.end()
                continue
            i += 2
            continue
        if c in "<>":
            # 2>&1・2>/dev/null の 2 は、引数ではなくファイル記述子。
            if has and "".join(tok).isdigit():
                tok, has = [], False
            end_token()
            kind = "out" if c == ">" else "in"
            i += 1
            while i < n and cmd[i] in ">&|":
                i += 1
            if i < n and (cmd[i].isdigit() or cmd[i] == "-"):
                i += 1  # >&1・>&-
                continue
            target = kind
            continue
        if not ps and cmd.startswith("$(", i):
            # 引用符の外のコマンド置換は、中を別のコマンドとして読む (外の語はそこで切る)。
            end_segment()
            depth += 1
            i += 2
            continue
        if c in ";|&":
            end_segment()
            i += 1
            continue
        if c == "(" and not has:
            end_segment()
            depth += 1
            i += 1
            continue
        if c == ")":
            end_segment()
            depth = max(0, depth - 1)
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
                if cmd[j] == esc and j + 1 < n and (ps or cmd[j + 1] in DQ_ESC):
                    buf.append(cmd[j + 1])
                    j += 2
                    continue
                if not ps and cmd.startswith("$(", j):
                    k = skip_subst(cmd, j + 2)
                    buf.append(cmd[j:k])
                    j = k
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
    if wd is None:
        return ""
    try:
        r = subprocess.run(["git", "-C", wd, "remote", "get-url", "origin"], capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.SubprocessError, ValueError):
        return ""
    return private_repos.slug_of(r.stdout) if r.returncode == 0 else ""


def local_path(p, wd):
    """p の絶対パス。wd (作業ディレクトリ) が分からない (None) ときの相対パスは None。"""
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
    if os.path.isabs(p):
        return p
    return None if wd is None else os.path.join(wd, p)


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


def positionals(args, with_arg=WITH_ARG):
    """(位置, 語) のリスト。オプションとその値は除く。"""
    out, k = [], 0
    while k < len(args):
        a = args[k]
        if a.startswith("-") and a != "-":
            k += 2 if a in with_arg else 1
            continue
        out.append((k, a))
        k += 1
    return out


def deny(msg):
    print(msg)
    sys.exit(DENY)


def body_files(group, action, rest):
    files = opt_values(rest, FILE_OPTS)
    if group in ("pr", "issue", "release"):
        files += opt_values(rest, ["-F"])
    if group == "api":
        files += [v.split("=@", 1)[1] for v in opt_values(rest, ["-F", "--field"]) if "=@" in v]
    if group == "gist":
        pos = [a for _, a in positionals(rest, GIST_WITH_ARG)]
        files += pos if action == "create" else pos[1:]  # gist edit の最初の位置引数は gist の ID
        files += opt_values(rest, ["-a", "--add"])
    return [f for f in files if f and f != "-"]


def target_of(group, action, rest, env_repo, wd):
    """書き込みの宛先 (<owner>/<name>)。書き込みでなければ None、分からなければ ""。"""
    if group == "api":
        method = opt_values(rest, ["-X", "--method"])
        fields = any(re.match(r"^(-f|-F|--field|--raw-field|--input)(=|$)", a) or
                     (len(a) > 2 and a[:2] in ("-f", "-F") and not a.startswith("--")) for a in rest)
        if (method[-1].upper() == "GET") if method else not fields:
            return None
        pos = positionals(rest)
        ep = pos[0][1] if pos else ""
        m = re.match(r"^/?repos/([^/{}]+)/([^/{}?]+)", ep)
        if m:
            return f"{m.group(1)}/{m.group(2)}".lower()
        if re.match(r"^/?repos/\{owner\}/\{repo\}", ep):
            return private_repos.slug_of(env_repo) if env_repo else origin_slug(wd)
        return ""  # graphql など。宛先が分からないので公開として扱う
    if group not in WRITES or action not in WRITES[group]:
        return None
    if group == "gist":
        return ""  # 秘密の gist も URL を知っていれば誰でも読める
    if group == "repo":
        vis = opt_values(rest, ["--visibility"])
        if action == "create" and ("--private" in rest or (vis and vis[-1].lower() == "private")):
            return None
        pos = positionals(rest)
        if pos and "/" in pos[0][1]:
            return private_repos.slug_of(pos[0][1])
        if action == "create":
            return ""
    repo = opt_values(rest, ["-R", "--repo"])
    if repo:
        return private_repos.slug_of(repo[-1])
    return private_repos.slug_of(env_repo) if env_repo else origin_slug(wd)


def goes_public(group, action, rest):
    """リポジトリを公開に切り替える gh か。"""
    if group == "repo" and action == "edit":
        return any(v.lower() == "public" for v in opt_values(rest, ["--visibility"]))
    if group == "api":
        pos = positionals(rest)
        fields = {v.replace(" ", "").lower() for v in opt_values(rest, ["-f", "-F", "--field", "--raw-field"])}
        return bool(pos and re.match(r"^/?repos/[^/]+/[^/?]+/?$", pos[0][1]) and
                    fields & {"visibility=public", "private=false"})
    return False


def require_templates(slug):
    """公開に切り替えるリポジトリに、共通の雛形が入っていなければ止める。"""
    if not slug:
        deny("公開に切り替えるリポジトリが分からず、共通の雛形が入っているかを確かめられない。<owner>/<repo> を書いて実行する。")
    script = pathlib.Path(__file__).resolve().parent.parent / "git-hooks" / "require-templates.sh"
    try:
        r = subprocess.run(["sh", script.as_posix(), "--before-public", slug], capture_output=True, text=True,
                           encoding="utf-8", errors="replace", timeout=12)
    except (OSError, subprocess.SubprocessError) as e:
        deny(f"公開に切り替える前の雛形の確認を実行できない: {e}")
    if r.returncode != 0:
        deny(r.stderr.strip() or "公開に切り替える前の雛形の確認に失敗した。")


def check_bash(cmd, ps, wd, env_repo=None):
    """(宛先, 文章) のリスト。文章はコマンドの全文と、渡した本文のファイル。wd は、分からなければ None。

    env_repo は環境変数の GH_REPO の代わり (省くと、このフックの環境のもの)。このリポジトリの外のフックも、
    check_bash(cmd, ps, wd) の形で呼ぶので、引数を増やすときは省けるようにする。
    """
    if env_repo is None:
        env_repo = os.environ.get("GH_REPO", "")
    lx = lex(cmd, ps)
    stack = []  # 括弧 (サブシェル) と pushd で戻す作業ディレクトリ
    last_depth = 0
    targets, files = [], []
    for seg, depth in lx.segments:
        while depth < last_depth and stack:
            wd = stack.pop()
            last_depth -= 1
        while depth > last_depth:
            stack.append(wd)
            last_depth += 1
        words = list(seg)
        if words and base(words[0]) == "env":
            words.pop(0)
        # 先頭の代入 (GH_REPO=x gh ...、PowerShell の $env:GH_REPO='x')。
        while words and re.match(r"^(\$env:)?[A-Za-z_][A-Za-z0-9_]*=", words[0], re.I):
            k, v = words.pop(0).split("=", 1)
            if k.lower() in ("gh_repo", "$env:gh_repo"):
                env_repo = v
        if not words:
            continue
        head = base(words[0])
        if head in ("cd", "set-location", "sl", "chdir") and len(words) > 1:
            wd = local_path(words[-1], wd)
            continue
        if head == "pushd" and len(words) > 1:
            stack.append(wd)
            wd = local_path(words[-1], wd)
            continue
        if head == "popd":
            wd = stack.pop() if stack else wd
            continue
        if head == "export" and len(words) > 1 and words[1].startswith("GH_REPO="):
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
            action, rest = "", args[1:]
        else:
            # gh pr -R x comment 1 のように、サブコマンドの前にオプションを置く書き方もある。
            pos = positionals(args[1:])
            if not pos:
                continue
            at, action = pos[0]
            rest = args[1:1 + at] + args[2 + at:]
            action = "create" if action == "new" else action  # gh pr new などは create の別名
        target = target_of(group, action, rest, env_repo, wd)
        if target is None:
            continue
        if goes_public(group, action, rest):
            require_templates(target)
        targets.append(target)
        files += [(f, wd) for f in body_files(group, action, rest)]
    if not targets:
        return []
    texts = [cmd, *lx.heredocs]
    for f, fwd in files + [(f, wd) for f in lx.inputs]:
        if f in lx.redirects:
            continue  # 同じコマンドの中で書き出すファイル。書き出す中身はコマンドの全文として見ている
        path = local_path(f, fwd)
        if path is None:
            deny(f"gh に渡した本文のファイル ({f}) は、使い回す端末のタブの作業ディレクトリが分からず、読めない。絶対パスで渡す。")
        try:
            texts.append(pathlib.Path(path).read_text(encoding="utf-8", errors="replace"))
        except (OSError, ValueError):
            deny(f"gh に渡した本文のファイル ({f}) を読めず、非公開リポジトリの名前を検査できない。\n"
                 "  変数を使わない絶対パスか、作業ディレクトリからの相対パスで渡す。")
    text = "\n".join(texts)
    return [(t, text) for t in targets]


def strings_of(value):
    """JSON の値の中の文字列をすべて集める (改行を \\n の 2 文字にしないため、dumps は使わない)。"""
    if isinstance(value, str):
        yield value
    elif isinstance(value, dict):
        for k, v in value.items():
            yield str(k)
            yield from strings_of(v)
    elif isinstance(value, list):
        for v in value:
            yield from strings_of(v)


def check_mcp(tool, tin):
    parts = tool.split("__")
    server, name = (parts[1] if len(parts) > 2 else "").lower(), parts[-1].lower()
    writes = re.match(r"(create|update|add|merge|edit|submit|post|reply|comment|request|fork)_", name) or name.endswith("_write")
    # サーバー名が ID の接続もあるので、owner と repo を取るツールも GitHub のものとみなす。
    github = ("github" in server or ("owner" in tin and ("repo" in tin or "repository" in tin))
              or re.search(r"pull_request|gist|release|repositor|sub_issue|issue_write|issue_comment", name))
    if not (writes and github):
        return []
    if name.startswith("create_repositor") and tin.get("private") is True:
        return []
    owner, repo = str(tin.get("owner") or ""), str(tin.get("repo") or tin.get("repository") or "")
    target = private_repos.slug_of(repo) if "/" in repo else (f"{owner}/{repo}".lower() if owner and repo else "")
    return [(target, "\n".join(strings_of(tin)))]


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
    elif tool.startswith("mcp__") and tool.split("__")[-1] == "run_in_terminal":
        # 端末のシェルは、Windows では PowerShell、ほかではログインシェル。使い回すタブ (tab_id) は作業ディレクトリが分からないので、
        # 宛先は公開として扱い、相対パスで渡した本文は止める。タブにはこのフックの環境変数が渡らないので、GH_REPO も見ない。
        cmd = tin.get("command")
        wd = None if tin.get("tab_id") else local_path(str(tin.get("cwd") or ""), wd)
        jobs = check_bash(cmd, sys.platform in ("win32", "cygwin", "msys"), wd, "") if isinstance(cmd, str) else []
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
