<!-- 各リポジトリの AGENTS.md (CLAUDE.md) に写す共通の決まり。リポジトリに合わせて直す。 -->

## ブランチと取り込み

長命なブランチは既定ブランチ (`main`) 1 本だけにする。

- エージェントは `work/<タスク名>` を切り (セッション側で作業ブランチが指定されている場合はそれに従う)、
  検証が通ったら PR を作って止める。**`main` への取り込み (PR のマージ) はユーザーが行う。**
  「進めて」「再開して」「全部やって」などは取り込みの許可ではない。
- **`main` の履歴の書き換え (force-push) と削除は、ユーザーがその都度、明示的に許可したときだけ行う。**
  マージ済みのコミットが失われたり、CI と秘密情報の検査を通っていない履歴に置き換わったりするため。
  許可は 1 回の push に限る (「進めて」などの一般的な指示や、前に受けた許可は使わない)。
  Claude Code では、この push のときに、消えるコミットの一覧を添えた確認の画面が出る
  (`.claude/hooks/push-guard.sh`。期待値を SHA で書いていない書き換えは止める)。
  書き換えるときは次の順に進める (`--force` / `-f` / `+main` は使わない)。
  1. `git fetch origin` のあと、`git log --oneline main..origin/main` で消えるコミットを確かめ、
     その一覧と `origin/main` の SHA をユーザーに見せて許可を得る。
  2. `git push --force-with-lease=main:<見せた SHA> origin main` のように、期待値を SHA で書く。
     期待値の無い `--force-with-lease` は、直前の fetch (IDE のバックグラウンド fetch を含む) で
     追跡ブランチが新しくなると、見ていないコミットまで消すので使わない。

`main` はルールセット (noxitro/github-templates の `rulesets/protect-default-branch.json`) で守っている。
ユーザーの身元で動くエージェントはルールセットでは止まらないので、上の規則を守る。

## コミットと PR の文

- コミットメッセージと、PR・Issue の題と本文・コメントには、変えた内容とその目的を書く。
  PR の本文には、確認したことも書く。

## 公開リポジトリ

- 秘密情報・ホームパス・メール・プライベート IP・非公開の名前をコミットしない。
  push の前に git-hooks (noxitro/github-templates の `git-hooks/`) が検査する。止められたら回避せず直す。
- 誤検知は、gitleaks なら `.gitleaksignore` に 1 件ずつ (fingerprint で)、独自の検査なら
  `.githooks-allow` に足す。ルールそのものは緩めない。
- テキストファイルは BOM なしの UTF-8。改行コードはファイルごとに元の形式を保ち、一括変換しない。
