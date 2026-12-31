#!/usr/bin/env python3
"""非公開リポジトリの名前が、公開されるところ (公開リポジトリへの push、公開リポジトリの PR・Issue の本文) へ出るのを止める。

名前の一覧は gh から取り (gh repo list <owner> --visibility private)、手元のキャッシュに
ハッシュだけで置く (既定 ~/.config/nox/private-repos.sha256、環境変数 NOX_PRIVATE_REPOS で変えられる)。
このリポジトリは公開しているので、名前は平文でもハッシュでもここには置かない。
キャッシュは 1 日たつと取り直す。gh が無い・ログインしていない環境 (CI など) では検査しない。
gh が前回の半分未満しか返さないとき (別のアカウントや権限の狭いトークン) は、前の一覧を使い続ける。

照合:
  <owner>/<name> の形 (URL の一部を含む) は、どの名前でも照合する。
  名前だけ (foo-bar など) は、区切り (- _ .) を含む名前に限って照合する。区切りの無い 1 語の名前は
  普通の単語と区別できず誤検出が多いので、<owner>/<name> の形のときだけ見る。
  区切りで分けた部分の並び (my-foo-bar の foo-bar など) も見る。ただし GitHub の名前の上限 (100 文字) を
  超える並びは見ない (区切りの多い長い語で、組み合わせの数が爆発しないように)。大文字と小文字は区別しない。

宛先そのものが非公開リポジトリなら検査しない (非公開リポジトリの中で、自分や別の非公開リポジトリの名前を
書くのは問題ない)。宛先がキャッシュに無いときは公開として扱い、名前が見つかったら一度だけキャッシュを
取り直してから判断する (作ったばかりの非公開リポジトリを公開と誤らないため)。

使い方 (ほかのフックからは import して使う。コマンドとしては手動の確認とテスト用):
  private_repos.py sync [--force]            キャッシュを取り直す (1 日以内なら --force が無い限り何もしない)
  private_repos.py import                    標準入力の <owner>/<name> (1 行 1 つ) からキャッシュを作る (gh を使わない)
  private_repos.py check [--target O/N]      標準入力の文章を検査する。見つかれば終了コード 1
"""
from __future__ import annotations

import hashlib
import os
import pathlib
import re
import subprocess
import sys
import time
import unicodedata
from collections.abc import Iterator

SALT = "nox-private-repo:"
MAX_AGE = 24 * 60 * 60
# 1 回の起動で gh を待つ合計の秒数の上限。PreToolUse のフックは 30 秒で打ち切られるので、
# 通常の取り直しと、名前が見つかったときの取り直しの両方を合わせてもそれより短くする。
SYNC_BUDGET = 12
_deadline = time.monotonic() + SYNC_BUDGET
# GitHub のリポジトリ名の上限。これより長い並びは名前になりえないので照合しない。
MAX_NAME = 100
# enabled.sh の NOX_HOOKS_OWNER と同じ。ほかの持ち主も見るなら NOX_PRIVATE_REPO_OWNERS に空白かカンマ区切りで足す。
DEFAULT_OWNER = "noxitro"

# 先頭が区切りの名前 (.github など) も拾う。末尾の区切りは clean() で落とす。
WORD_RE = re.compile(r"[0-9a-z._-]*[0-9a-z]")
SEP_RE = re.compile(r"[._-]+")


def cache_path() -> pathlib.Path:
    return pathlib.Path(os.environ.get("NOX_PRIVATE_REPOS") or pathlib.Path.home() / ".config" / "nox" / "private-repos.sha256")


def digest(text: str) -> str:
    return hashlib.sha256((SALT + text).encode("utf-8")).hexdigest()


def owners() -> list[str]:
    extra = re.split(r"[\s,]+", os.environ.get("NOX_PRIVATE_REPO_OWNERS", "").strip())
    return [DEFAULT_OWNER] + [o for o in extra if o and o.lower() != DEFAULT_OWNER]


def entries_of(full_names: list[str]) -> list[str]:
    """キャッシュの行。<hash> full (<owner>/<name>) と <hash> name (区切りを含む名前だけ)。"""
    lines = set()
    for full in full_names:
        full = full.strip().lower()
        if "/" not in full:
            continue
        name = full.split("/", 1)[1]
        lines.add(f"{digest(full)} full")
        if SEP_RE.search(name.strip("._-")):
            lines.add(f"{digest(name)} name")
    return sorted(lines)


def write_cache(full_names: list[str]) -> None:
    path = cache_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + f".tmp.{os.getpid()}")
    count = len({n.strip().lower() for n in full_names if "/" in n})
    try:
        with tmp.open("w", encoding="utf-8", newline="\n") as f:
            f.write("# 非公開リポジトリの名前のハッシュ (github-templates の git-hooks/private_repos.py が作る。手で直さない)\n")
            f.write(f"# count {count}\n")
            for line in entries_of(full_names):
                f.write(line + "\n")
        os.replace(tmp, path)  # Windows では、ほかのプロセスが読んでいる間は失敗することがある
    finally:
        try:
            tmp.unlink()
        except OSError:
            pass


def cached_count(path: pathlib.Path) -> int:
    try:
        with path.open(encoding="utf-8") as f:
            for line in f:
                if line.startswith("# count "):
                    return int(line.split()[2])
    except (OSError, ValueError, UnicodeError, IndexError):
        pass
    return 0


def fetch() -> list[str] | None:
    """gh から非公開リポジトリの一覧を取る。取れなければ None。"""
    names: list[str] = []
    for owner in owners():
        left = _deadline - time.monotonic()
        if left < 1:
            return None
        try:
            r = subprocess.run(
                ["gh", "repo", "list", owner, "--visibility", "private", "--limit", "4000",
                 "--json", "nameWithOwner", "--jq", ".[].nameWithOwner"],
                capture_output=True, text=True, timeout=left)
        except (OSError, subprocess.SubprocessError):
            return None
        if r.returncode != 0:
            return None
        names += [n for n in r.stdout.split() if n]
    return names


def sync(force: bool = False) -> bool:
    """古ければ取り直す。取り直せたら True。

    取れなかったときは、キャッシュがあれば更新日時だけ進める (gh が止まっている間、毎回待たせないため。
    古い一覧で検査を続ける)。NOX_PRIVATE_REPOS_NO_SYNC=1 なら取りに行かない (テスト用)。
    """
    if os.environ.get("NOX_PRIVATE_REPOS_NO_SYNC") == "1":
        return False
    path = cache_path()
    try:
        if not force and path.exists() and time.time() - path.stat().st_mtime < MAX_AGE:
            return False
    except OSError:
        return False
    names = fetch()
    old = cached_count(path)
    if names is not None and old and len({n.lower() for n in names}) < old / 2:
        # 別のアカウントや権限の狭いトークンで gh が動いていると、成功しても一部しか返らない。
        # 黙って一覧を縮めると検査が外れるので、前の一覧を使い続ける。
        print(f"private_repos: gh が返した非公開リポジトリが前回 ({old} 件) の半分未満なので、前の一覧を使う。"
              "gh のログインを確かめてから private_repos.py sync --force で取り直す", file=sys.stderr)
        names = None
    if names is None:
        if path.exists():
            try:
                path.touch()
            except OSError:
                pass
        return False
    try:
        write_cache(names)
    except OSError:
        return False
    return True


class Registry:
    def __init__(self) -> None:
        self.full: set[str] = set()
        self.names: set[str] = set()
        self.loaded = False
        self.load()

    def load(self) -> None:
        self.full.clear()
        self.names.clear()
        try:
            text = cache_path().read_text(encoding="utf-8")
        except (OSError, UnicodeError):
            self.loaded = False  # 無い・読めない・壊れている。検査できない扱いにする
            return
        self.loaded = True
        for line in text.splitlines():
            fields = line.split("#", 1)[0].split()
            if len(fields) != 2:
                continue
            (self.full if fields[1] == "full" else self.names).add(fields[0].lower())

    def refresh(self) -> None:
        if sync(force=True):
            self.load()

    def is_private(self, slug: str) -> bool:
        return bool(slug) and digest(slug.strip().lower()) in self.full

    def find(self, text: str) -> str | None:
        """文章の中で最初に見つかった非公開リポジトリの名前を、伏せ字で返す。"""
        if not self.full and not self.names:
            return None
        norm = unicodedata.normalize("NFKC", text).lower()
        # 文字列の中に書いた改行・タブ (\n の 2 文字) の後ろの名前を、n と続けて 1 語にしない。
        norm = re.sub(r"\\[nrt]", "  ", norm)
        words = [(m.start(), m.end(), clean(m.group())) for m in WORD_RE.finditer(norm)]
        for i, (_, end, word) in enumerate(words):
            if i + 1 < len(words) and words[i + 1][0] == end + 1 and norm[end] == "/":
                # 持ち主の側の先頭の区切り (_owner/name_ の _) は落とす。名前の側は .github のように区切りで始まりうる。
                full = word.lstrip("._-") + "/" + words[i + 1][2]
                if digest(full) in self.full:
                    return mask(full)
            if self.names:
                for part in pieces(word):
                    if digest(part) in self.names:
                        return mask(part)
        return None


def clean(word: str) -> str:
    word = word.rstrip("._-")
    return word[:-4] if word.endswith(".git") else word


def pieces(word: str) -> Iterator[str]:
    """区切りで分けた部分の、区切りを含む連続した並び (a-b-c なら a-b、a-b-c、b-c)。

    長さが MAX_NAME を超える並びは出さない。ends は昇順なので、超えたところで次の始点へ移る。
    1 つの始点から出るのは MAX_NAME 文字の中の区切りの数までなので、語の長さに対して線形で済む。
    先頭が区切りの並び (.foo-bar) は、語の先頭のものだけ出す。
    """
    seps = list(SEP_RE.finditer(word))
    if not seps:
        return
    starts = [0] + [m.end() for m in seps]
    ends = [m.start() for m in seps] + [len(word)]
    # starts[k] より後ろの終わりは ends[k] から (ends[k-1] は starts[k] の直前の区切りの手前で終わる)。
    for k, s in enumerate(starts):
        for e in ends[k:]:
            if e <= s:
                continue
            if e - s > MAX_NAME:
                break
            part = word[s:e]
            if SEP_RE.search(part):
                yield part


def mask(word: str) -> str:
    return word[:1] + "*" * (len(word) - 1)


def slug_of(url: str) -> str:
    """リモートの URL (省略形の <owner>/<name> を含む) から <owner>/<name> を取り出す。enabled.sh の nox_repo_slug と同じ。"""
    url = url.strip().rstrip("/")
    if url.endswith(".git"):
        url = url[:-4]
    m = re.search(r"([^/:\s]+)/([^/:\s]+)$", url)
    return f"{m.group(1)}/{m.group(2)}".lower() if m else ""


class Guard:
    """宛先 1 つ分の検査。宛先 (<owner>/<name>、空なら不明) が非公開なら何も見ない。

    available が False なのは、キャッシュが無く (gh で取れず) 検査できないとき。
    """

    def __init__(self, target: str) -> None:
        self.reg = Registry()
        if sync():
            self.reg.load()
        self.target = target
        self.available = self.reg.loaded
        self.active = self.available and not self.reg.is_private(target)
        self.refreshed = False

    def find(self, text: str) -> str | None:
        if not self.active:
            return None
        hit = self.reg.find(text)
        if hit and not self.refreshed:
            # 作ったばかりの非公開リポジトリや、名前の変わったリポジトリをキャッシュが知らないことがある。
            self.refreshed = True
            self.reg.refresh()
            if self.reg.is_private(self.target):
                self.active = False
                return None
            hit = self.reg.find(text)
        return hit


def check(text: str, target: str) -> str | None:
    """宛先に text を出してよいか。だめなら見つかった名前 (伏せ字)。"""
    return Guard(target).find(text)


def main() -> int:
    args = sys.argv[1:]
    if not args:
        print(__doc__, file=sys.stderr)
        return 2
    if args[0] == "sync":
        done = sync(force="--force" in args[1:])
        print("取り直した" if done else "取り直さなかった (新しいか、gh で取れない)")
        return 0
    if args[0] == "import":
        write_cache(sys.stdin.read().split())
        return 0
    if args[0] == "check":
        target = ""
        if "--target" in args:
            i = args.index("--target")
            target = slug_of(args[i + 1]) if i + 1 < len(args) else ""
        hit = check(sys.stdin.buffer.read().decode("utf-8", errors="replace"), target)
        if hit:
            print(f"非公開リポジトリの名前 {hit} が含まれる", file=sys.stderr)
            return 1
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    # 出力を UTF-8 に揃える理由は check-external-names.py と同じ。
    for stream in (sys.stdout, sys.stderr):
        stream.reconfigure(encoding="utf-8", errors="backslashreplace")
    sys.exit(main())
