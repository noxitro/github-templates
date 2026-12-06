#!/usr/bin/env python3
"""非公開リポジトリの名前が、公開されるところ (公開リポジトリへの push、公開リポジトリの PR・Issue の本文) へ出るのを止める。

名前の一覧は gh から取り (gh repo list <owner> --visibility private)、手元のキャッシュに
ハッシュだけで置く (既定 ~/.config/nox/private-repos.sha256、環境変数 NOX_PRIVATE_REPOS で変えられる)。
このリポジトリは公開しているので、名前は平文でもハッシュでもここには置かない。
キャッシュは 1 日たつと取り直す。gh が無い・ログインしていない環境 (CI など) では検査しない。

照合:
  <owner>/<name> の形 (URL の一部を含む) は、どの名前でも照合する。
  名前だけ (foo-bar など) は、区切り (- _ .) を含む名前に限って照合する。区切りの無い 1 語の名前は
  普通の単語と区別できず誤検出が多いので、<owner>/<name> の形のときだけ見る。
  区切りで分けた部分の並び (my-foo-bar の foo-bar など) も見る。大文字と小文字は区別しない。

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

SALT = "nox-private-repo:"
MAX_AGE = 24 * 60 * 60
SYNC_TIMEOUT = 20
# enabled.sh の NOX_HOOKS_OWNER と同じ。ほかの持ち主も見るなら NOX_PRIVATE_REPO_OWNERS に空白かカンマ区切りで足す。
DEFAULT_OWNER = "noxitro"

WORD_RE = re.compile(r"[0-9a-z][0-9a-z._-]*")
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
    with tmp.open("w", encoding="utf-8", newline="\n") as f:
        f.write("# 非公開リポジトリの名前のハッシュ (github-templates の git-hooks/private_repos.py が作る。手で直さない)\n")
        for line in entries_of(full_names):
            f.write(line + "\n")
    os.replace(tmp, path)


def fetch() -> list[str] | None:
    """gh から非公開リポジトリの一覧を取る。取れなければ None。"""
    names: list[str] = []
    for owner in owners():
        try:
            r = subprocess.run(
                ["gh", "repo", "list", owner, "--visibility", "private", "--limit", "4000",
                 "--json", "nameWithOwner", "--jq", ".[].nameWithOwner"],
                capture_output=True, text=True, timeout=SYNC_TIMEOUT)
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
    if not force and path.exists() and time.time() - path.stat().st_mtime < MAX_AGE:
        return False
    names = fetch()
    if names is None:
        if path.exists():
            try:
                path.touch()
            except OSError:
                pass
        return False
    write_cache(names)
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
        path = cache_path()
        self.loaded = path.exists()
        if not self.loaded:
            return
        for line in path.read_text(encoding="utf-8").splitlines():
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
        words = [(m.start(), m.end(), clean(m.group())) for m in WORD_RE.finditer(norm)]
        for i, (_, end, word) in enumerate(words):
            if i + 1 < len(words) and words[i + 1][0] == end + 1 and norm[end] == "/":
                full = word + "/" + words[i + 1][2]
                if digest(full) in self.full:
                    return mask(full)
            for part in pieces(word):
                if digest(part) in self.names:
                    return mask(part)
        return None


def clean(word: str) -> str:
    word = word.rstrip("._-")
    return word[:-4] if word.endswith(".git") else word


def pieces(word: str) -> list[str]:
    """区切りで分けた部分の、区切りを含む連続した並び (a-b-c なら a-b、b-c、a-b-c)。"""
    starts = [0] + [m.end() for m in SEP_RE.finditer(word)]
    ends = [m.start() for m in SEP_RE.finditer(word)] + [len(word)]
    out = []
    for s in starts:
        for e in ends:
            if e > s and SEP_RE.search(word[s:e]):
                out.append(word[s:e])
    return out


def mask(word: str) -> str:
    return word[:1] + "*" * (len(word) - 1)


def slug_of(url: str) -> str:
    """リモートの URL (省略形の <owner>/<name> を含む) から <owner>/<name> を取り出す。enabled.sh の nox_repo_slug と同じ。"""
    url = url.strip().rstrip("/")
    if url.endswith(".git"):
        url = url[:-4]
    m = re.search(r"([^/:]+)/([^/:]+)$", url)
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
        hit = check(sys.stdin.read(), target)
        if hit:
            print(f"非公開リポジトリの名前 {hit} が含まれる", file=sys.stderr)
            return 1
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
