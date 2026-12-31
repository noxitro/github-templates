# push-guard.sh から呼ぶ判定の本体。入力 (フックの JSON) は標準入力で受け取る。
# 結果は標準出力に、1 行目が allow / deny / check、2 行目以降が理由 (deny)。check のときは 2 行目が作業ディレクトリ、
# 3 行目が種類 (push / subtree / gh)、4 行目が push 先の指定 (リモート名・URL・gh の <owner>/<name>。
# gh で所有者を書いていないときだけ空)。5 行目があれば、それは Claude Code にユーザーへの確認を求める JSON
# (既定ブランチの書き換えか削除)。
import json
import re
import subprocess
import sys

# 作業ディレクトリに日本語などが入っていても、呼び出し側 (bash) が読める形で返す。改行は LF に揃える。
sys.stdout.reconfigure(encoding="utf-8", newline="\n")

d = json.loads(sys.stdin.buffer.read().decode("utf-8"))
tool = d.get("tool_name") or ""
cmd = (d.get("tool_input") or {}).get("command") or ""
cwd = d.get("cwd") or ""


def out(*lines):
    sys.stdout.write("\n".join(lines))
    sys.exit(0)


# 端末にコマンドを打つ MCP のツール (Claude デスクトップアプリの mcp__terminal__run_in_terminal)。コマンドは Bash・PowerShell と
# 同じに読み、push は形によらず止める (理由は下の if term)。サーバー名は変わりうるので、ツールの名前だけで見る。
term = tool.startswith("mcp__") and tool.split("__")[-1] == "run_in_terminal"

# MCP: GitHub の API でファイルやコミットを直接書くツール。名前だけで GitHub のものと分かるものはどのサーバーでも止め、
# ほかのサーバーにもありうる名前 (delete_file / update_file) は、サーバー名に github を含むときだけ止める。
if tool.startswith("mcp__") and not term:
    parts = tool.split("__")
    server, name = (parts[1] if len(parts) > 2 else ""), parts[-1]
    if (re.search(r"push_files|create_or_update_file|create_commit|commit_files", name, re.I)
            or ("github" in server.lower() and re.search(r"delete_file|update_file", name, re.I))):
        out("deny", f"{tool} は GitHub の API でファイルやコミットを直接書くので、pre-push の検査を通らない。")
    out("allow")
if tool not in ("Bash", "PowerShell") and not term:
    out("allow")
# 端末のシェルは、Windows では PowerShell、ほかではログインシェル (bash や zsh)。
ps = tool == "PowerShell" or (term and sys.platform in ("win32", "cygwin", "msys"))


def base(word):
    return re.split(r"[\\/]", word)[-1].lower()


def is_git(word):
    # パスで書いた git (/usr/bin/git、C:\Program Files\Git\cmd\git.exe) も git とみなす。
    return base(word) in ("git", "git.exe")


def is_gh(word):
    return base(word) in ("gh", "gh.exe")


def is_shell(word):
    b = base(word)
    return (b[:-4] if b.endswith(".exe") else b) in ("bash", "sh", "zsh", "dash", "ksh", "fish", "pwsh", "powershell", "cmd")


def runs_string(word):
    # -c の後ろの文字列をシェルで実行するもの (シェルそのものと、su -c・script -c)。
    return is_shell(word) or base(word) in ("su", "script")


def is_command_path(text):
    # 空白を含むパスで書いた git・gh・シェル ("C:\Program Files\Git\bin\bash.exe")。gh とシェルは、題名などの文が
    # /bash で終わるだけのものを取り違えないよう、絶対パスか変数 ($env:ProgramFiles、$HOME) で始まるものに限る
    # (/repos/ で始まるのは gh api の宛先)。
    root = r"(?!/repos/)([A-Za-z]:|~|\$\{[^}]*\}|\$([Ee][Nn][Vv]:)?\w+)?[\\/]"
    return is_git(text) or bool((is_gh(text) or runs_string(text)) and re.match(root, text))


SEP = r"[;&|(){}\n`!]|\$\("
ESC = "`" if ps else "\\"
COMMENT_AFTER = ("", " ", "\t", "\n", ";", "&", "|", "(", ")")


def skip_bodies(text, i, pending):
    # ヒアドキュメントの本文を飛ばした先の位置を返す。終わりの行が見つからなければ飛ばさない (落とさずに読む)。
    start = i
    for delim, tabs in pending:
        while True:
            e = text.find("\n", i)
            line = (text[i:] if e < 0 else text[i:e]).rstrip("\r")
            if (line.lstrip("\t") if tabs else line) == delim:
                i = len(text) if e < 0 else e + 1
                break
            if e < 0:
                return start
            i = e + 1
    return i


def lex(text, i=0, stop=False):
    """実行されない部分 (引用符の中の文、コメント、ヒアドキュメントの本文) を落とし、コマンドの語だけを残す。

    引用符の中は、空白を含むもの (メッセージや本文) を 1 語の印 Q に、含まないものは外す ("git" -> git)。
    引用符の中のコマンド置換 ("$(...)"、"`...`") と、シェルに渡して実行するもの (bash -c "..."、eval "...") は、
    中身をコマンドとして読み、末尾に別の行として足す (元の位置には Q を置くので、git と push の間は崩れない)。
    stop が真なら、対応する ) まで読んで (結果, ) の次の位置) を返す。
    """
    buf, side, pending = [], [], []
    n, arith, depth, brace = len(text), 0, 0, 0

    def words_here():
        # 組み立て中の出力の、いまの区切りの語 (直前の部分だけを見る)。
        return re.split(SEP, "".join(buf[-200:]))[-1].split()

    def emit(raw, literal, code):
        words = words_here()
        # bash -c -- "..." の -- は、実行する文字列の前に置けるので読み飛ばす。
        if words and words[-1] == "--":
            words = words[:-1]
        prev = words[-1].lower() if words else ""
        runs = (prev in ("eval", "invoke-expression", "iex")
                or (re.fullmatch(r"-[a-z]*c|//?[ck]|-command", prev) and any(runs_string(w) for w in words[:-1])))
        if runs:
            # 中のシェルが受け取るのは、\" などの打ち消しを外した文字列 (literal)。ただし、別の種類のシェルに渡すものは打ち消しの
            # 書き方が違い、置換を含むものは literal に置換の中身が無い。どちらかの読み方で見つかれば止めるよう、両方で読む。
            side.extend(code)
            side.append(lex(raw)[0])
            if literal != raw:
                side.append(lex(literal)[0])
            buf.append("Q")
            return
        side.extend(code)
        if literal == "" or code or re.search(r"\s", literal):
            # gh api の宛先 ("repos/$(...)/contents/a b.txt") と、空白を含むパスで書いたコマンドは、/contents/・/git/ や
            # コマンドの名前が見えるよう 1 語の形で残す (区切りやコメントになる文字は _ に変える)。
            # それ以外のメッセージや本文は印 Q にする。
            if re.search(r"/(contents|git)/", literal) or (not code and is_command_path(literal)):
                buf.append(re.sub(r"[^\w./{}:@~^+=-]", "_", literal.replace("\\", "/")))
            else:
                buf.append("Q")
        else:
            buf.append(re.sub(r"[<>]", "_", literal))  # 引用符の中の < と > はリダイレクトではない

    def dquote(j):
        # j は開きの " の次。閉じの " の次の位置と、(中身そのまま, 地の文, 置換の中身) を返す。閉じが無ければ None。
        lit, code, start = [], [], j
        while j < n:
            ch = text[j]
            if ch == ESC:
                nxt = text[j + 1:j + 2]
                # bash の二重引用符の中の \ は、$ ` " \ と改行の前でだけ打ち消しになる。ほか ("C:\Program Files") では文字のまま。
                if not ps and nxt not in ("$", "`", '"', "\\", "\n"):
                    lit.append(ch)
                    j += 1
                    continue
                lit.append("" if nxt == "\n" and not ps else nxt)
                j += 2
                continue
            if ch == '"':
                if ps and text[j + 1:j + 2] == '"':
                    lit.append('"')
                    j += 2
                    continue
                return j + 1, text[start:j], "".join(lit), code
            if text.startswith("$(", j) and not text.startswith("$((", j):
                inner, j = lex(text, j + 2, True)
                code.append(inner)
                lit.append("Q")  # 置換の結果の代わりの印。空にすると、git -C $(pwd) push の -C が push を値として取る
                continue
            if not ps and ch == "`":
                e = j + 1
                while e < n and text[e] != "`":
                    e += 2 if text[e] == "\\" else 1
                code.append(lex(text[j + 1:e])[0])
                lit.append("Q")
                j = e + 1
                continue
            lit.append(ch)
            j += 1
        return None

    def done(at):
        return "".join(buf) + "".join("\n" + s + "\n" for s in side), at

    while i < n:
        c = text[i]
        if c == "\n":
            buf.append("\n")
            i += 1
            brace = 0
            if pending:
                i = skip_bodies(text, i, pending)
                pending = []
            continue
        if c == ESC and i + 1 < n:
            buf.append(" " if text[i + 1] == "\n" else text[i + 1])
            i += 2
            continue
        if ps and text.startswith("<#", i):
            j = text.find("#>", i + 2)
            i = n if j < 0 else j + 2
            buf.append(" ")
            continue
        # ${x:-a #b} や ${x/ # /} の # はコメントではない (パラメーター展開の中)。
        if not ps and text.startswith("${", i):
            brace += 1
            buf.append("${")
            i += 2
            continue
        if brace and c == "}":
            brace -= 1
            buf.append("}")
            i += 1
            continue
        if c == "#" and not brace and (not buf or buf[-1][-1:] in COMMENT_AFTER):
            j = text.find("\n", i)
            i = n if j < 0 else j
            continue
        if not ps and text.startswith("$((", i):
            arith += 1
            buf.append("$((")
            i += 3
            continue
        if arith and text.startswith("))", i):
            arith -= 1
            buf.append("))")
            i += 2
            continue
        if stop and c == "(":
            depth += 1
        if stop and c == ")":
            if depth == 0:
                return done(i + 1)
            depth -= 1
        if (not ps and not arith and text.startswith("<<", i) and not text.startswith("<<<", i)
                and not (buf and buf[-1].endswith("<"))):
            j = i + 2
            tabs = j < n and text[j] == "-"
            j += 1 if tabs else 0
            while j < n and text[j] in " \t":
                j += 1
            m = re.match(r"""(?:[^\s;&|()<>'"\\]|'[^'\n]*'|"[^"\n]*"|\\.)+""", text[j:])
            if m:
                delim = re.sub(r"""['"\\]""", "", m.group(0))
                words = words_here()
                to_shell = bool(words) and (is_shell(words[-1]) or (len(words) > 1 and is_shell(words[-2]) and words[-1] == "-s"))
                # cat <<EOF | bash のように、同じ行でシェルへパイプしているものも本文をコマンドとして読む。
                eol = text.find("\n", j + m.end())
                tail = text[j + m.end():n if eol < 0 else eol]
                piped = any(p.split() and is_shell(p.split()[0]) for p in tail.split("|")[1:])
                if delim and not to_shell and not piped:
                    pending.append((delim, tabs))
                buf.append(" <<H ")
                i = j + m.end()
                continue
        if ps and c == "@" and text[i + 1:i + 2] in ("'", '"'):
            q = text[i + 1]
            j = text.find("\n" + q + "@", i + 2)
            if j >= 0:
                body = text[i + 2:j]
                emit(body, body, [lex(body)[0]] if q == '"' and "$(" in body else [])
                i = j + 3
                continue
        if not ps and c == "$" and text[i + 1:i + 2] == "'":
            j = i + 2
            while j < n and text[j] != "'":
                j += 2 if text[j] == "\\" else 1
            if j < n:
                body = text[i + 2:j]
                emit(body, body, [])
                i = j + 1
                continue
        if c == "'":
            # bash の '\'' と PowerShell の '' は、引用符の中に ' を入れる書き方なので、続きも同じ文字列として読む。
            quote = "''" if ps else "'\\''"
            j = text.find("'", i + 1)
            end, parts = j, [text[i + 1:j]]
            while j >= 0 and text.startswith(quote, j):
                k = j + len(quote)
                j = text.find("'", k)
                if j >= 0:
                    end = j
                    parts.append(text[k:j])
            if end >= 0:
                emit(parts[0], "'".join(parts), [])
                i = end + 1
                continue
        if c == '"':
            r = dquote(i + 1)
            if r:
                i, raw, literal, code = r
                emit(raw, literal, code)
                continue
        buf.append(c)
        i += 1
    return done(n)


# push>log.txt のように空白なしで続けたリダイレクトは、前の語と分ける (2> の 2 は番号なので分けない)。
plain = re.sub(r"(?<=[^\s<>])(?<!\s\d)(?=[<>])", " ", lex(cmd)[0])


def words_of(seg):
    """区切りの中の語。リダイレクト (> log、2>/dev/null、<<H) は、git >log push のように途中にも書けるので除く。"""
    words, skip = [], False
    for w in seg.split():
        if skip:
            skip = False
        elif re.match(r"\d?[<>]", w):
            skip = bool(re.fullmatch(r"\d?[<>]+", w))  # 後ろに空白があれば、次の語がファイル
        else:
            words.append(w)
    return words

# gh api でのファイル・コミットの書き込み (git のフックを通らない)。引用符の中 (本文) は lex が落としている。
# 見るのは宛先 (最初の、オプションでもその値でもない語) で、-X GET と明示した読み取りは通す。
# 宛先には {owner}/{repo} と書けるので、{ } では区切らない。
GH_API_WITH_ARG = {"-X", "--method", "-f", "-F", "--field", "--raw-field", "--input", "-H", "--header",
                   "-q", "--jq", "-t", "--template", "--hostname", "--cache", "-p", "--preview"}


def gh_api_writes(args):
    endpoint, method, fields, n = "", "", False, 0
    while n < len(args):
        a = args[n]
        if a in ("-X", "--method"):
            method = args[n + 1] if n + 1 < len(args) else ""
        elif a.startswith("--method="):
            method = a[len("--method="):]
        elif a.startswith("-X") and len(a) > 2:
            method = a[2:].lstrip("=")
        if a.startswith(("-f", "-F", "--field", "--raw-field", "--input")):
            fields = True
        if a in GH_API_WITH_ARG:
            n += 2
            continue
        if not a.startswith("-") and not endpoint:
            endpoint = a
        n += 1
    if not re.search(r"/(contents|git)/", endpoint):
        return False
    return method.upper() != "GET" if method else fields


git_failed = False


def git_out(*args):
    """git の出力。値が無いか読めなければ空文字。git を動かせなかったときは、git_failed に残す (checked が止める)。"""
    global git_failed
    # 件名やブランチ名は UTF-8。指定しないと、Windows の Python はシステムの文字コード (cp932 など) で読もうとして失敗する。
    try:
        r = subprocess.run(["git", "-C", cwd or ".", *args], capture_output=True, encoding="utf-8", errors="replace", timeout=10)
    except (OSError, subprocess.SubprocessError):
        git_failed = True
        return ""
    # 1・2・128 は、値が無い・読めないという git の答え。ほかは途中で落ちたとき (メモリ不足など)。
    if r.returncode not in (0, 1, 2, 128):
        git_failed = True
    return r.stdout.strip() if r.returncode == 0 else ""


def checked(*lines):
    """check を返す。git を動かせなかったなら、既定ブランチや送り先を見落としているかもしれないので止める。"""
    if git_failed:
        out("deny", "git を動かせず、push の送り先を確かめられない (メモリ不足など)。少し待ってから、同じ操作をもう一度行う。")
    out("check", cwd, *lines)


def symref(name, prefix):
    """name が指す ref から prefix を外した名前。指していなければ空文字。

    --short は使わない (同じ名前のタグやブランチがあると heads/main や remotes/origin/main の形になり、照合が外れる)。
    """
    ref = git_out("symbolic-ref", "--quiet", name)
    return ref[len(prefix):] if ref.startswith(prefix) else ""


def default_remote():
    """リモートを書かない git push の送り先。git と同じ順に見る。

    pushRemote、remote.pushDefault、branch.<b>.remote、リモートが 1 つだけならそれ、なければ origin。
    """
    b = symref("HEAD", "refs/heads/")
    remotes = git_out("remote").splitlines()
    return ((b and git_out("config", f"branch.{b}.pushRemote")) or git_out("config", "remote.pushDefault")
            or (b and git_out("config", f"branch.{b}.remote")) or (remotes[0] if len(remotes) == 1 else "origin"))


def protected_targets(args, remote):
    """決まった形の git push の引数から、既定ブランチの書き換え (--force-with-lease) か削除になるものを集める。

    (ブランチ名, "rewrite" か "delete", 送る側, 期待値) の並びを返す (無ければ空)。
    既定ブランチは、push 先の refs/remotes/<remote>/HEAD と、分からない場合に備えて main / master の両方とする。
    書き換えの期待値を SHA で書いていないものと、送り先のブランチが分からない書き換え・削除は、ここで止める。
    """
    args = [a for a in args if a != "2>&1"]
    delete = any(a in ("--delete", "-d") for a in args)
    refspecs = [a for a in args if not a.startswith("-")][1:]
    current = symref("HEAD", "refs/heads/")
    protected = {"main", "master"} | {symref(f"refs/remotes/{remote}/HEAD", f"refs/remotes/{remote}/")}
    # push.default が upstream (古い名前は tracking) なら、送り先を書かないブランチは、同じ名前でなく上流のブランチへ行く。
    upstream = git_out("config", "push.default") in ("upstream", "tracking")

    def short(name):
        # git と同じに、main と heads/main と refs/heads/main を同じブランチとして読む。
        return re.sub(r"^(refs/)?heads/", "", name)

    # --force-with-lease は、単独なら送るブランチすべて、=<ref>[:<期待値>] ならそのブランチだけを書き換える。
    # 同じブランチに 2 つ書くと、git は先に書いた方の期待値を使う。<ref> の HEAD は、いまのブランチの指定にならない。
    bare = "--force-with-lease" in args
    leases = {}
    for a in args:
        if a.startswith("--force-with-lease="):
            name, _, expect = a[len("--force-with-lease="):].partition(":")
            leases.setdefault(short(name), expect)

    found = []
    # 引数なし・リモートだけの push は、いまのブランチを送る。
    for spec in refspecs or ["HEAD"]:
        src, colon, dst = spec.partition(":")
        dst = dst if colon else src
        remove = delete or (dst and not src)
        dst = short(current if dst in ("HEAD", "@") else dst)
        # HEAD と書いた push は、upstream でも同じ名前のブランチへ行く。
        if upstream and dst and not colon and not delete and (not refspecs or src not in ("HEAD", "@")):
            dst = short(git_out("config", f"branch.{dst}.merge")) or dst
        # いまのブランチが分からない (detached HEAD か、git の失敗) か、: だけ (同じ名前のブランチをすべて送る)。
        if not dst and (remove or bare or leases):
            out("deny", "送り先のブランチが分からず、既定ブランチの書き換えか削除かを確かめられない。push するブランチの名前を書く。")
        if not dst or dst not in protected:
            continue
        if remove:
            found.append((dst, "delete", "", ""))
        elif bare or dst in leases:
            # 期待値は SHA だけ。origin/main のような名前は push の時点の追跡ブランチになり、期待値が無いのと同じ。
            if bare or not re.fullmatch(r"[0-9a-fA-F]{7,64}", leases[dst]):
                out("deny", (
                    f"既定ブランチ {dst} の書き換えは、期待値を SHA で書いた --force-with-lease={dst}:<SHA> だけを通す。"
                    "期待値が無いと、直前の fetch で取り込んだ、見ていないコミットまで消す。"
                    f"git log --oneline {src}..{remote}/{dst} で消えるコミットを確かめ、ユーザーに見せて許可を得てから、"
                    f"その時の {remote}/{dst} の SHA を期待値に書く (AGENTS.md の「ブランチと取り込み」)。"))
            found.append((dst, "rewrite", src, leases[dst]))
    return found


def commit_list(title, *revs, limit=10):
    """revs で選んだコミットの件数と、新しい順に limit 件までの「短い SHA 件名」を、画面に出す行の並びで返す。"""
    count = git_out("rev-list", "--count", *revs)
    if not count.isdigit():
        return [f"{title}: 数えられなかった"]
    subjects = git_out("log", f"--max-count={limit}", "--encoding=UTF-8", "--format=%h %s", *revs).splitlines()
    more = [f"... ほか {int(count) - limit} 件"] if int(count) > limit else []
    return [f"{title}: {count} 件"] + ["  " + x for x in subjects + more]


def ask_lines(dst, kind, src, expect, remote):
    """確認の画面に出す説明の行。消えるコミットの一覧を添え、画面だけで判断できるようにする。"""
    tracking = git_out("rev-parse", "--verify", "--quiet", f"refs/remotes/{remote}/{dst}^{{commit}}")
    if kind == "delete":
        lines = [f"既定ブランチ {dst} を {remote} から削除する push。"]
        if not tracking:
            return lines + [f"手元に {remote}/{dst} が無く、削除される中身を確かめられない。git fetch {remote} してから確かめる。"]
        lines.append("削除される先頭: " + git_out("log", "-1", "--encoding=UTF-8", "--format=%h %s", tracking))
        # 比べる相手から、消すブランチと、その別名の <remote>/HEAD を除く。
        return lines + commit_list("ほかのリモート追跡ブランチに無く、削除で辿れなくなるコミット", tracking, "--not",
                                   f"--exclude={remote}/{dst}", f"--exclude={remote}/HEAD", "--remotes")
    lines = [f"既定ブランチ {dst} の履歴を書き換える push (期待値 {expect})。"]
    old = git_out("rev-parse", "--verify", "--quiet", f"{expect}^{{commit}}")
    new = git_out("rev-parse", "--verify", "--quiet", f"{src}^{{commit}}")
    if not old:
        lines.append(f"期待値 {expect} が手元に無く、消えるコミットを数えられない。git fetch {remote} してから確かめる。")
    elif not new:
        lines.append(f"送る側 {src} が手元に無く、消えるコミットを数えられない。")
    else:
        lines += commit_list("消えるコミット", old, "--not", new)
        lines += commit_list("代わりに、PR を通らずに入るコミット", new, "--not", old)
    if old and tracking and tracking != old:
        lines.append(f"注意: 手元の {remote}/{dst} ({tracking[:7]}) が期待値と違う。fetch 後に新しいコミットが入っていないか確かめる。")
    return lines


for seg in re.split(r"[;&|()\n`]|\$\(", plain):
    words = words_of(seg)
    for k, w in enumerate(words):
        if is_gh(w) and words[k + 1:k + 2] == ["api"] and gh_api_writes(words[k + 2:]):
            out("deny", "gh api でのファイル・コミットの書き込みは pre-push を通らない。")

# コマンドの区切りで分け、区切りの中のどこかに git があれば、その後ろのサブコマンドを見る
# (if ... then git push、time git push、PowerShell の if ($?) { git push } なども拾う)。
GLOBAL_WITH_ARG = {"-c", "-C", "--git-dir", "--work-tree", "--namespace", "--config-env", "--exec-path",
                   "--attr-source", "--super-prefix"}
# 値を別の語で取るオプション (gh repo create と git subtree)。
GH_CREATE_WITH_ARG = {"-d", "--description", "-h", "--homepage", "-t", "--team", "-p", "--template",
                      "-s", "--source", "-r", "--remote", "-g", "--gitignore", "-l", "--license"}
SUBTREE_WITH_ARG = {"-P", "--prefix", "-m", "--message", "-b", "--branch", "--onto", "--annotate"}


def first_arg(args, with_arg):
    # オプションとその値を除いた最初の語と、その位置。無ければ ("", 語の数)。
    n = 0
    while n < len(args):
        if args[n].startswith("-"):
            n += 2 if args[n] in with_arg else 1
            continue
        return args[n], n
    return "", len(args)


pushing = False
inner = []  # 内部で git push するもの: (区切りの中の位置, 種類, push 先の指定)
for seg in re.split(SEP, plain):
    words = words_of(seg)
    for k, w in enumerate(words):
        # gh repo create --push は内部で git push する。push 先は <owner>/<name> と書いたときだけ分かる。
        # new は create の別名。
        if (is_gh(w) and words[k + 1:k + 3] in (["repo", "create"], ["repo", "new"])
                and any(x == "--push" or x.startswith("--push=") for x in words[k + 3:])):
            name, _ = first_arg(words[k + 3:], GH_CREATE_WITH_ARG)
            inner.append((k, "gh", name if "/" in name else ""))
        if not is_git(w):
            continue
        i = k + 1
        while i < len(words) and words[i].startswith("-"):
            i += 2 if words[i] in GLOBAL_WITH_ARG else 1
        sub = words[i] if i < len(words) else ""
        if sub == "send-pack":
            out("deny", "git send-pack は pre-push を通らない。")
        if sub == "lfs" and words[i + 1:i + 2] == ["push"]:
            out("deny", "git lfs push は pre-push を通らない (LFS のオブジェクトは git push のときに一緒に送られる)。")
        if sub == "push":
            pushing = True
        if sub == "subtree" and "push" in words[i + 1:]:
            if i != k + 1:
                out("deny", "git と subtree の間にオプションを挟んだ git subtree push は通さない。")
            # git subtree [--prefix=x] push [オプション] <repository> <refspec>
            rest = words[i + 1:]
            verb, p = first_arg(rest, SUBTREE_WITH_ARG)
            repo = first_arg(rest[p + 1:], SUBTREE_WITH_ARG)[0] if verb == "push" else ""
            inner.append((k, "subtree", repo))

if term and (pushing or inner):
    # 端末のタブには Claude Code の環境変数 (settings.json の env など) が渡らず、使い回すタブは作業フォルダも分からない。
    # このフックで確かめる設定・場所と、実際に push するときのものがずれうるので、確かめられるツールで打たせる。
    out("deny", f"端末のタブで打つ push は、共通の pre-push を通るかを確かめられない。Bash か PowerShell のツールで打つ: {cmd.strip()}")
if pushing:
    # 決まった形かを見る。空白の連続は 1 つに、空白を含まない引用符は外してから比べる
    # (git push origin "work/x" は通す。"--no-verify" のように囲んでも形に合わないので止まる)。
    # オプションは下のものだけで、ブランチとの順番は問わない (ブランチ名は - で始まらない)。
    one = re.sub(r'"([^"\s]*)"|\'([^\'\s]*)\'', lambda m: m.group(1) if m.group(1) is not None else m.group(2), cmd.strip())
    one = re.sub(r"[ \t]+", " ", one)
    # + で始まる refspec (+main) は --force と同じなので、先頭の文字には入れない。
    ref = r"[A-Za-z0-9._/:@^~{}][A-Za-z0-9._/:+@^~{}-]*"
    opt = rf"-u|--set-upstream|--force-with-lease(?:={ref})?|--delete|-d|--tags|--follow-tags"
    form = rf"git push(?: (?:{opt}|{ref}))*(?: 2>&1)?"
    if "\n" in one or not re.fullmatch(form, one):
        out("deny", f"決まった形でない git push は通さない (単独の 1 行で、git と push の間に何も挟まない): {cmd.strip()}")
    # push 先は、オプションを除いた最初の語 (リモート名か URL)。無ければ既定の push 先。
    dest = first_arg([w for w in one.split()[2:] if w != "2>&1"], set())[0] or default_remote()
    targets = protected_targets(one.split()[2:], dest)
    if targets:
        reason = [line for t in targets for line in ask_lines(*t, dest)]
        reason.append("ユーザーがその都度許可したときだけ実行する (AGENTS.md の「ブランチと取り込み」)。")
        checked("push", dest, json.dumps({"hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "ask",
            "permissionDecisionReason": "\n".join(reason),
        }}, ensure_ascii=False))
    checked("push", dest)
if inner:
    # 内部で git push するものも、単独の 1 行で、前に代入や cd などを置かない。push-guard.sh が確かめるのは
    # このフックの環境と cwd の設定なので、実際に push するときの環境や場所とずれないようにする。
    segs = [s for s in re.split(SEP, re.sub(r"\s+2>&1\s*$", "", plain.strip())) if s.strip()]
    if len(inner) != 1 or len(segs) != 1 or inner[0][0] != 0:
        out("deny", f"内部で git push するコマンドは、単独の 1 行で実行する (前に代入や cd などを置かない): {cmd.strip()}")
    kind, dest = inner[0][1:]
    checked(kind, dest if dest or kind == "gh" else default_remote())
out("allow")
