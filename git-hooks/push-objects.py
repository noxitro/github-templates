#!/usr/bin/env python3
"""List the files each commit in a push range adds or changes, and the commit/tag objects, for scan.sh."""

import re
import subprocess
import sys


def git(*args: str) -> bytes:
    return subprocess.run(["git", *args], check=True, stdout=subprocess.PIPE).stdout


def main() -> int:
    new, old = sys.argv[1:]
    if git("rev-parse", "--is-shallow-repository").strip() != b"false":
        raise ValueError("shallow clone では履歴をすべて検査できません")
    tip = git("rev-parse", "--verify", f"{new}^{{commit}}").strip().decode("ascii")
    zero = "0" * len(old)
    if old == zero:
        revisions = [tip]
    else:
        base = git("rev-parse", "--verify", f"{old}^{{commit}}").strip().decode("ascii")
        revisions = [f"{base}..{tip}"]

    commits = git("rev-list", *revisions).splitlines()
    pairs: set[tuple[bytes, bytes]] = set()
    for commit in commits:
        pairs.add((b"@commit/" + commit, commit))

    # 各コミットが親から追加・変更したファイルだけを見る (最初のコミットは全部、マージは親ごと)。
    # 途中のコミットで入れて次で消したファイルも、入れたコミットの変更として拾える。
    # 全ツリーを見ると、push と無関係な既存ファイルで止まり、大きいリポジトリでは時間もかかる。
    if commits:
        out = subprocess.run(
            ["git", "diff-tree", "--stdin", "-r", "-z", "--root", "-m", "--no-renames", "--diff-filter=AMT"],
            input=b"\n".join(commits) + b"\n", check=True, stdout=subprocess.PIPE).stdout
        fields = out.split(b"\0")
        i = 0
        while i < len(fields):
            field = fields[i]
            i += 1
            if not field.startswith(b":"):
                continue  # コミットの見出し (または末尾の空要素)
            if i >= len(fields):
                raise ValueError("変更の一覧を読み取れません")
            path = fields[i]
            i += 1
            meta = field[1:].split(b" ")
            if len(meta) != 5:
                raise ValueError("変更の一覧を読み取れません")
            new_mode, oid = meta[1], meta[3]
            if new_mode == b"160000":
                continue  # サブモジュール (別リポジトリのコミット)
            if b"\t" in path or b"\n" in path or b"\r" in path:
                raise ValueError("タブまたは改行を含むパスは検査できません")
            pairs.add((path, oid))

    tag = new
    while git("cat-file", "-t", tag).strip() == b"tag":
        raw = git("cat-file", "-p", tag)
        pairs.add((b"@tag/" + tag.encode("ascii"), tag.encode("ascii")))
        headers = raw.split(b"\n\n", 1)[0].splitlines()
        taggers = [line for line in headers if line.startswith(b"tagger ")]
        if len(taggers) != 1:
            raise ValueError("タグの作成者を確認できません")
        match = re.fullmatch(rb"tagger .+ <([^<>]+)> [0-9]+ [+-][0-9]{4}", taggers[0])
        if not match or not re.search(
            rb"(?:@users\.noreply\.github\.com|^noreply@(github|anthropic)\.com)$",
            match.group(1),
            re.IGNORECASE,
        ):
            raise ValueError("タグの作成者には公開用の noreply メールアドレスが必要です")
        first = raw.split(b"\n", 1)[0].split(b" ", 1)
        if len(first) != 2 or first[0] != b"object":
            raise ValueError("タグの参照先を読み取れません")
        tag = first[1].decode("ascii")

    for path, oid in sorted(pairs):
        sys.stdout.buffer.write(path + b"\t" + oid + b"\n")
    return 0


if __name__ == "__main__":
    # 出力を UTF-8 に揃える理由は check-external-names.py と同じ。標準出力にはバイト列をそのまま書く。
    sys.stderr.reconfigure(encoding="utf-8", errors="backslashreplace")
    try:
        raise SystemExit(main())
    except (ValueError, UnicodeError, subprocess.CalledProcessError) as error:
        print(f"pre-push: push 対象を列挙できません: {error}", file=sys.stderr)
        raise SystemExit(1)
