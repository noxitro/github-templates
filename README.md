# github-templates

個人開発のリポジトリで使い回す GitHub 設定のテンプレート置き場。

ここに置いたファイルは保管用で、GitHub が自動で読んで適用することはない。
使うときは各リポジトリの画面から取り込む。

## 中身

| パス | 内容 |
|---|---|
| `rulesets/protect-default-branch.json` | 既定ブランチ (`main` など) を守るルールセット |
| `.github/workflows/apply-ruleset.yml` | 上のテンプレートを指定リポジトリへ取り込む Actions |
| `git-hooks/` | 公開してはいけないものを commit / push の前に止める git フック (全リポジトリ共通) |
| `.github/workflows/secret-scan.yml` | push の後に同じ種類の検査を CI で行う共通ワークフロー (各リポジトリから呼ぶ)。公開を防ぐものではなく、フックをすり抜けたものに気付くための予備で、範囲も手元より狭い (下の「push の前に止める」) |
| `.github/workflows/file-format.yml` | BOM と改行コードの事故 (一括変換・混在・BOM の付け外し) を拾う共通ワークフロー |
| `.github/workflows/workflow-lint.yml` | ワークフローの静的検査 (actionlint) と、Python スクリプトの ruff・シェルスクリプトの shellcheck の共通ワークフロー |
| `.github/workflows/dependency-review.yml` | PR で増える依存の脆弱性とライセンスを検査する共通ワークフロー |
| `.github/workflows/claude-agent.yml` | PR のコメント (`/claude ...`) で Claude にレビューや質問をさせる共通ワークフロー |
| `.github/workflows/self-check.yml` | このリポジトリ自身の検査 (共通ワークフローを変更した版のまま動かす) |
| `scripts/file-format/` | `file-format.yml` の検査本体と、BOM を外す `strip-bom.py` |
| `scripts/discord_webhook.py` | 共通ワークフローから失敗を Discord に流す |
| `scripts/apply-templates.sh` | `templates/` の雛形を各リポジトリへ PR で配る (手元で実行) |
| `scripts/init-templates.sh` | 公開リポジトリに必須の雛形を、手元のリポジトリに置く (最初の push の前に使う。下の「公開リポジトリには雛形を必須にする」) |
| `scripts/template-status.py` | 各リポジトリへの雛形とルールセットの適用状態を一覧表にする (手元で実行、`template-status.bat` でダブルクリック起動) |
| `docs/pr-review.md` | AI が作った PR を、別の AI に審査させる手順。選んだリポジトリの AGENTS.md から指す (下の「PR の独立した審査」) |
| `templates/` | 各リポジトリに置く薄い設定 (共通ワークフローの呼び出し・Dependabot・SECURITY.md・PR テンプレートなど) |

## ブラウザだけで取り込む (Actions)

### 最初に 1 回だけ: トークンを登録

GitHub Actions の標準トークンではほかのリポジトリの設定を変えられないので、専用のトークンを作る。

1. **Settings (自分のアカウント) → Developer settings → Personal access tokens → Fine-grained tokens → Generate new token**
   - Repository access: **All repositories**
   - Permissions → Repository permissions → **Administration: Read and write**
   - 有効期限は好みで。切れたら作り直して Secret を差し替える
2. このリポジトリの **Settings → Environments → New environment**
   - Name: `rulesets`
   - **Deployment branches and tags** を **Selected branches and tags** にし、ブランチ `main` だけを許可する
3. 2 で作った Environment の **Environment secrets → Add environment secret**
   - Name: `RULESET_TOKEN`
   - Secret: 1 で作ったトークン
4. このリポジトリ自身にも `protect-default-branch` を取り込む (下の「取り込むたびに」で `repo` を `github-templates` にする)

トークンはリポジトリの Secret (Secrets and variables → Actions) には置かない。
リポジトリに書き込める者は、そのリポジトリの Secret を workflow から使える。
作業ブランチに workflow を置くだけで、全リポジトリのルールセットを書き換えられるこのトークンに届いてしまう。
`main` からしか使えない Environment に置き、`main` を 4 で PR 必須にしておけば、PR を通さずには届かない。
以前リポジトリの Secret として登録していた場合は、Environment に登録し直してから消す。

### 取り込むたびに

1. このリポジトリの **Actions → ルールセットを適用 → Run workflow** (ブランチは `main` のまま)
2. 入力して実行
   - `repo`: 対象のリポジトリ名 (例: `nox-apk-manager`)。`all` なら全公開リポジトリ (フォーク・アーカイブ済み・非公開は除く。非公開は GitHub Free だとルールセットを使えない)
   - `required_check`: CI の必須チェック名。カンマ区切りで複数可 (例: `単体テストとビルド, Lint`)。空なら付けない。`all` のときは空にする

同じ名前のルールセットが既にあれば上書きするので、テンプレートを直したあとに流し直せば全リポジトリへ反映できる。

## rulesets/protect-default-branch.json

個人開発 (自分と AI だけが触る) 向けの最小限の保護。

| ルール | 設定 | 理由 |
|---|---|---|
| 対象 | `~DEFAULT_BRANCH` | `main` でも `master` でもそのまま効く |
| ブランチ削除 | 禁止 | 誤削除を防ぐ。開いている PR の宛先や CI の起点が無くなる |
| force-push | 禁止 | 履歴の書き換えを防ぐ。マージ済みのコミットが消えたり、CI と Secret scan を通っていない履歴に置き換わったりする |
| PR 必須 | ON、承認数 0 | 直接 push を防ぐ。変更は必ず PR と CI を通す |
| 必須チェック | リポジトリごとに足す | 作者が人でも AI でも、CI と Secret scan が通らないと入らない (下の「CI の必須チェックを足す」) |
| 回避できる人 | リポジトリ管理者 (`actor_id: 5`) | 緊急時に自分だけは回避できる |

承認数を 0 にしているのは、個人開発では承認できる別の人がいないため。
PR を作った本人は自分の PR を承認できず、クラウドのセッションのように自分のアカウントで動く AI の PR も
作成者が自分になるので、承認必須にしても誰も承認できず、毎回管理者の回避でマージすることになる。
その AI は管理者として回避もできるので、承認必須にしても AI のマージは止まらない。

自分とは別の身元 (GitHub App など) で動く AI が作った PR は、承認数を 1 にすれば、自分が承認するまでその身元ではマージできなくなる。
いまは「マージして」と頼んで AI にマージさせる使い方なので、0 のままにしている。その代わり、必須チェックが通った PR は、
頼んでいなくても App の身元でマージできてしまう。

AI に勝手にマージさせないことは、ルールではなく運用で守る (AI は PR を作って止め、自分がその PR のマージを頼んだときだけマージする。
各リポジトリの AGENTS.md / CLAUDE.md に書いておく)。既定ブランチの force-push と削除も、管理者の身元で動く AI には
ルールセットが効かないので、「ユーザーがその都度許可したときだけ」と AGENTS.md に書き、Claude Code では
`push-guard.sh` が確認の画面を出す (下の「push の前に止める」)。共同作業者が加わったときは、承認数を 1 にする。

### 画面から手で取り込む場合

1. 対象リポジトリの **Settings → Rules → Rulesets**
2. **New ruleset ▾ → Import a ruleset** でこの JSON を選ぶ
3. 内容を確認して **Create**

非公開リポジトリの場合、GitHub Free プランではルールセットが効かない (公開にするか Pro が必要)。
代わりに、雛形の `session-start` の組を入れておけば、Claude Code が既定ブランチを書き換えるか消す push をするときに、
`push-guard.sh` が確認の画面を出す (下の「push の前に止める」)。既定ブランチへの直接の push は止めない。

### CI の必須チェックを足す

CI のジョブ名はリポジトリごとに違うので、テンプレートには入れていない。
取り込んだあと、ルールセットの編集画面で追加する。

1. **Require status checks to pass** を ON
2. **Add checks** で CI のジョブ名を選ぶ (例: `単体テストとビルド`)

一度も CI が走っていないとジョブ名が候補に出ない。先に PR か push で CI を 1 回走らせておく。
存在しないジョブ名を指定すると、チェックが永遠に来ずマージできなくなるので注意。

## git-hooks (秘密情報・個人情報の検査)

`git-hooks/` のフックを global の `core.hooksPath` で全リポジトリに当てる。
フックの本体はここにしか無いので、直せば全リポジトリに効く。

| 段階 | 検査 |
|---|---|
| pre-commit | user.email が noreply か / ステージした内容 (`scan.sh` と gitleaks) / 改行の混在と BOM を直す (`fix-format.py`、止めない) |
| commit-msg | コミットメッセージに禁止リストの名前・手元の追加の禁止語が無いか |
| pre-push | push する各コミットが追加・変更したファイル・コミットとタグのメタデータ・作成者とコミッターのメールアドレス・gitleaks。push 先が公開なら、非公開リポジトリの名前と、必須の雛形が入っているか (下の「公開リポジトリには雛形を必須にする」) も |

`scan.sh` が見るもの: 秘密情報 (鍵・トークン・接続文字列・Discord の Webhook URL)、
個人情報 (ローカル絶対パス・個人メール・このマシンのユーザー名とホスト名。ユーザー名とホスト名は手元でだけ見る。CI で取れるのはランナーのもので、依存のパスに誤って当たるため)、
ビルド生成物の混入、MIT と両立しないライセンス・他者の著作権表示、非公開 SDK の識別子、
禁止リストの名前 (`external-names.sha256` にハッシュで置く) と、手元にだけ置く一覧
(非公開の名前 `private-names.sha256` と追加の禁止語 `private-terms.txt`。下の「手元にだけ置く一覧」)。

照合は語の一覧なので、一覧に無い言い回しはすり抜ける。公開前に人 (またはエージェント) が読んで
確かめる前提で、この検査はその取りこぼしを拾う。
誤検出はリポジトリの `.githooks-allow` でパスごとに外す。

### push の前に止める (原則)

公開リポジトリでは、push した時点で中身が公開される。push の後に走る CI (Secret scan) では間に合わない。
GitHub の個人アカウント (Free) には、中身を見て push を拒否するサーバー側の仕組みが無い
(pre-receive フックは GitHub Enterprise Server だけ。個人単位の Push protection が止めるのは、提携している発行元の
トークン形式。汎用のパターン (秘密鍵・接続文字列など) と独自のパターンは、リポジトリの Push protection と
GitHub Secret Protection が要る。いずれにしても、個人メールやローカルの絶対パスのような個人情報は見ない)。
そのため、**公開を防げるのは、共通のフックを入れた環境から git で push する経路だけ**で、それ以外の経路は塞ぐか使わない。

| 経路 | push の前の検査 | 扱い |
|---|---|---|
| 手元の git (`git push`、内部で git push する `gh pr create` など) | pre-push が走る | 共通のフックを入れておく (下の「手元で有効にする」) |
| Claude Code (手元・web) | pre-push が走る | 雛形の `.claude/` を置く。`push-guard.sh` が、Bash と PowerShell のツールからの push のうち、フックの入っていない環境からのもの・`--no-verify`・決まった形でないもの・所有者の違う push 先へのものと、API での書き込みを止める。内部で git push する `gh repo create --push` と `git subtree push` も、単独の 1 行であることとフックの入った環境かを確かめる。デスクトップアプリの端末のツールで打つ push は、形によらず止める |
| Claude (Actions、`claude-agent.yml`) | ランナーにフックが無く、action 自身の commit ではフックを切る | push させない (トークンの Contents を Read にし、git push も禁止) |
| Copilot coding agent (クラウド) | フックが走るか確かめていない | 公開リポジトリには割り当てない |
| ブラウザでの編集、Contents / Git Data API、`gh api`、MCP の GitHub ツール | 走らない | 使わない。エージェントからは `push-guard.sh` が止める |
| マージボタン (squash のメッセージ)、Dependabot、GITHUB_TOKEN で push するワークフロー | 走らない | 中身は PR の段階で手元から push したもの。メッセージは手で確かめる |
| PR・Issue の本文とコメント、Release、Gist | push ではない | git のフックの対象外。エージェントが `gh` と MCP の GitHub ツールで書くものは、`push-guard.sh` が非公開リポジトリの名前だけを見る (下の「非公開リポジトリの名前」)。それ以外は書く前に人が確かめる |

`push-guard.sh` と `permissions.deny` は事故を防ぐためのもので、わざと抜けようとするエージェントへの境界ではない
(たとえばスクリプトに書いてから実行する push、git の alias、変数に入れてから `eval` するコマンド、GraphQL でのコミット、
別のコマンドに渡して実行させる push (`git submodule foreach 'git push'`、`Start-Process git`、`ssh <host> "git push"`)、
囲まない置換や波かっこの変数を途中に含む push と `gh` の書き込み
(`git -C $(pwd) push`、`git -C ${DIR} push`、`gh repo create me/$(basename $PWD) --source . --push`) は見ていない)。
`bash -c "..."` のようにシェルに渡す文字列の中も見るが、引用符のつなぎ方や、別の種類のシェルに渡すときの書き方によっては見落とす。
逆に、その中のメッセージに書いた `git push` で止まることもある (文字列に入れずに、そのまま実行すればよい)。

- **push の形**: 単独の 1 行の `git push` で、オプションは `-u` / `--set-upstream` / `--force-with-lease[=<ref>[:<SHA>]]` / `--delete` / `-d` /
  `--tags` / `--follow-tags` だけ (ブランチとの順番は問わない。`git push origin --delete work/old` も通る)。
  `git add ... && git commit ... && git push` のようにつなげたもの、コメントを付けたもの、`2>/dev/null` などは止めるので、push だけを別に実行する。
  `--force` / `-f` と、同じ意味になる `+` で始まる refspec (`git push origin +main`) も止める。
  `gh repo create --push` と `git subtree push` も、前に代入や `cd` を置かず単独の 1 行で実行する。
- **既定ブランチの書き換えと削除は確認を求める**: 上の形のうち、既定ブランチ (push 先の `refs/remotes/<remote>/HEAD` と、
  `main` / `master`) の書き換えと、`--delete` / `-d` / `:main` での削除は、Claude Code にユーザーへの確認を求める
  (PreToolUse の `permissionDecision: "ask"`)。ルールセットは管理者 (= ユーザーの身元で動く AI) には効かないので、
  「ユーザーがその都度許可したときだけ」という AGENTS.snippet の決まりを、ここで確認の画面にしている。
  画面には、書き換えなら、消えるコミットと代わりに入るコミットの一覧 (各 10 件まで) と、期待値が手元の `origin/main` と
  違うときの注意を出す。削除なら、ほかのリモート追跡ブランチから辿れなくなるコミットの一覧 (10 件まで) を出す。
  この確認は、auto モードでも出る ([公式の文書](https://code.claude.com/docs/en/hooks#pretooluse-ask-decisions-in-auto-mode)に、
  分類器は判断せずに確認へ回すとある)。bypassPermissions モードでも出る (公式の文書に明記は無く、v2.1.310 と v2.1.358 で
  確かめた)。答える人がいない `claude -p` では、確認の代わりに拒否される (公式の文書)。
- **既定ブランチの書き換えには期待値が要る**: 通すのは `--force-with-lease=main:<SHA>` のように、期待値を SHA (7 桁以上) で書いたものだけ。
  期待値の無い `--force-with-lease` と `--force-with-lease=main`、名前で書いた `--force-with-lease=main:origin/main` などは止める。
  期待値が無いと push の時点の `origin/main` と比べるので、直前の fetch (IDE のバックグラウンド fetch を含む) で
  取り込んだ、誰も見ていないコミットまで消してしまう (git-push の文書の `--force-with-lease` の注意)。
  作業ブランチへの `--force-with-lease` は、期待値が無くても通す。ただし `push.default` が `upstream` で、上流が既定ブランチなら、
  `git push --force-with-lease` と `git push --force-with-lease origin work/x` は既定ブランチの書き換えになるので止める。
  送り先のブランチが分からない書き換えと削除 (detached HEAD での `git push --force-with-lease origin HEAD`、`:` だけの refspec) も止める。
- **push 先の所有者**: pre-push は所有者が noxitro でない push 先を検査しない (`enabled.sh`)。そのため、origin が
  noxitro のリポジトリから、ほかの所有者の URL やリモート (`git push https://github.com/someone/x.git`、`git push fork`) へ
  push するものは止める。検査してよい push 先なら、人がそのリポジトリで `git config nox.hooks true` にする。
  origin があり、origin も push 先も noxitro のものでなければ (公開リポジトリを clone した人の push)、共通のフックの対象外なので何も確かめずに通す。
  ただし共通のフック (本体) が入っていない環境では、ここへ来る前に入口が push を止める (下の「入口と本体」)。
- **常に止めるもの**: `git send-pack`、`git lfs push`、`gh api` での contents / git への書き込み。
  `gh api` は宛先 (`/contents/` か `/git/` を含むか) とメソッドで見る。`-X GET` と明示した読み取りや、
  本文・ほかのコマンドに同じ文字列が出てくるだけのものは止めない。
- **push かどうかの見分け方**: 引用符・コメント・ヒアドキュメントの中 (コミットメッセージや PR の本文) を除き、コマンドのどこかにある
  git のサブコマンドで見る (`if ... then git push`、`time git push`、PowerShell の `if ($?) { git push }` も拾う)。
  そのため、`git stash push` や本文に push と書いた `gh pr create` は止めない。
  シェルに渡して実行するもの (`bash -c "..."`、`bash <<EOF`、`cat <<EOF | bash`、`eval "..."`) は中身もコマンドとして読む。
  二重引用符の中は、コマンド置換 (`$(...)` と `` `...` ``) の中だけをコマンドとして読み、地の文はメッセージとして扱う
  (`git commit -m "$(cat <<'EOF' ... EOF)"` の本文に push や `"` があっても止めない)。
  終わりの行が見つからないヒアドキュメントは、本文とみなさずに読む。PowerShell では `` ` `` を打ち消しの文字として扱う (`\` は普通の文字)。
- **端末のツール**: Claude デスクトップアプリの端末パネルにコマンドを打つツール (`mcp__terminal__run_in_terminal`) では、`git push` と、
  内部で git push する `gh repo create --push`・`git subtree push` を、形によらず止める。Bash か PowerShell のツールで打ち直させ、そちらで上の検査をする。
  端末のタブには `settings.json` の `env` が渡らず (v20.3155.2 のアプリで確かめた)、使い回すタブは作業フォルダも分からないので、
  フックで確かめた設定・場所と、実際に push するときのものがずれうるため。人が端末に自分で打つ push は止めない。
  上の「常に止めるもの」と、`gh` で書く文章・公開への切り替えの検査 (`name-guard.py`) は、Bash・PowerShell と同じに働く。
  ツールの名前が `run_in_terminal` なら、どのサーバーのものでも同じに扱う。シェルは、Windows では PowerShell、ほかでは bash として読む。
- **MCP**: `push_files` / `create_or_update_file` / `create_commit` / `commit_files` はどのサーバーのものでも止める。
  ほかのサーバーにもある名前の `delete_file` / `update_file` は、サーバー名に `github` を含むときだけ止める
  (サーバー名が ID になっている GitHub の接続では、この 2 つは止まらない)。
- Bash・PowerShell・MCP のすべての呼び出しで走るが、push などの語も `gh ` も含まない Bash・PowerShell の入力は Python を起動せずに抜ける。
- Python (`python3` か `python`。pre-push と同じ) が無い環境では、push に関係しうる入力をすべて止める (判定できないまま通さない)。
- フックの中のコマンドを動かせなかったとき (メモリ不足など) も、「関係しない入力」や「設定が無い」とは読まずに止める。
  入力や `core.hooksPath` を読めなかったときは push かどうかを確かめられないので、ほかのコマンドも止まる。少し待ってから、同じ操作をもう一度行う。
  ただし、Python を動かせなかったときは、`gh` などで GitHub に書く文章の検査 (`name-guard.py`) をせずに通す (push は止める)。
  前の雛形の入口のままのリポジトリでは、入口が入力と `core.hooksPath` を続けて読めないと、push でも通す
  (`apply-templates.sh` で入口を入れ替えると止まるようになる)。
- `permissions.deny` は core.hooksPath と nox.hooks を書き換える `git config` (`--unset` を含む) を止める (読むのは止めない)。
  共有の clone (`~/.config/nox/`) をファイル編集のツールで書き換えるのも止める (`Edit(...)` の規則。Write も含む。Bash 経由の書き換えは止まらない)。
- **入口と本体**: 各リポジトリの `.claude/hooks/push-guard.sh` は入口だけで、判定の本体はこのリポジトリの `claude-hooks/` にある。
  入口は `core.hooksPath` (共通の `git-hooks/`) の隣の `claude-hooks/push-guard.sh` に、すべての入力をそのまま渡す (何を見るかは本体が決める)。
  本体を直すときはこのリポジトリだけを直せばよく、各リポジトリには配り直さない (web は次のセッションから、手元は共有の clone を更新したときから効く)。
  本体が見つからない (共通のフックが入っていない、共有の clone が古い) ときは、入口が push に関係しうる入力だけを止める。
- **フックが動かないとき**: `settings.json` の PreToolUse には `"onFailure": "block"` と `"timeout": 30` を付けている。
  入口のスクリプトが無い・起動できない・時間切れのときに、ツールの呼び出しを通さずに止めるため
  (付けないと、フックの失敗は止めない扱いになる)。`onFailure` には Claude Code v2.1.295 以降が要る
  (それより古い版でこのキーがどう扱われるかは、公式の文書に書かれておらず確かめていない)。
  Git Bash の無い Windows では `bash` を起動できず、すべてのツールの呼び出しが止まる (推測。Git for Windows を入れる)。
  そのため `apply-templates.sh` は、入口 2 つを入れられないリポジトリには `settings.json` も入れない
  (`settings.json` だけを入れられないときは、入口は以前の `settings.json` のままでも動くので入れる)。
- **かかる時間**: 入口は、本体が見つかればすべての呼び出しを本体に渡すので、push に関係しない呼び出しでも
  1 回あたり 0.2 秒ほどかかる (Windows の Git Bash で実測)。本体で検査を足したときに、入口を配り直さずに済ませるため。
- **効かない場面**: Claude Code on the web の複数リポジトリのセッションと、プロジェクトのスレッドでは、
  リポジトリの `.claude/settings.json` のフックと permissions が読まれないので、push-guard も session-start も動かない。

### 非公開リポジトリの名前

非公開リポジトリの名前が、公開されるところに出るのを止める (`git-hooks/private_repos.py`)。

- **一覧**: gh で取る (`gh repo list noxitro --visibility private`。ほかの持ち主も見るなら `NOX_PRIVATE_REPO_OWNERS` に足す)。
  手元の `~/.config/nox/private-repos.sha256` にハッシュだけで置き (場所は `NOX_PRIVATE_REPOS`)、1 日たつと取り直す。
  名前はこのリポジトリには、平文でもハッシュでも置かない。gh が無い・ログインしていない環境 (CI、gh の無いクラウドのセッション) では検査しない。
  gh が前回の半分未満しか返さないとき (別のアカウントや権限の狭いトークンで動いているとき) は、警告して前の一覧を使い続ける。
  gh を待つのは 1 回の起動で合計 12 秒まで (フックの 30 秒の打ち切りより短くする)。
  手で取り直すときは `python git-hooks/private_repos.py sync --force`。
- **見るところ**: pre-push (push 先が公開のとき、ファイルとコミットメッセージ) と、Claude Code の `push-guard.sh`
  (`gh` の `pr` の create・edit・comment・review・merge・close・reopen、`issue` の create・edit・comment・close・reopen、
  `release` / `gist` / `label` の create・edit、`repo` の create・edit、`gh api` の書き込み。パスで書いた gh も含む。
  照合するのは、そのようなコマンドの全文 (変数への代入・ヒアドキュメント・here-string を含む) と、
  `--body-file` / `--notes-file` / `-F` / `--input` / `@<ファイル>` / gist のファイル / `<` で渡した本文。
  Bash・PowerShell のほか、デスクトップアプリの端末のツールで打つ gh も見る。
  MCP の GitHub ツールのうち書くもの (`create_*` / `update_*` / `add_*` / `*_write` など))。
  本文のファイルを読めない (変数入りのパスなど) ときは、検査できないので止める。前のコマンドで変数に入れた本文、パイプで渡した本文、
  同じコマンドの中でプログラムが書き出す本文のファイルは見ない。全文で照合するので、同じコマンドの別の呼び出し
  (`gh pr view --repo <非公開>; gh pr create ...`) に名前があっても止まる (安全側。分けて実行する)。
  宛先が非公開リポジトリなら見ない。宛先は `--repo` / `-R`、`GH_REPO`、`gh api` の `repos/<owner>/<name>`、MCP の owner と repo、
  どれも無ければ作業ディレクトリ (同じコマンドの中の `cd` を反映する) の origin。端末のツールでは、
  環境変数の `GH_REPO` はコマンドの中に書いたものだけを見る。使い回すタブは作業ディレクトリが分からないので、
  宛先は公開として扱い、相対パスで渡した本文のファイルは読めないものとして止める。
  宛先は、引用符・コマンド置換・ヒアドキュメントを解釈して引数に分けてから決めるので、本文に書いた `--repo` を宛先と取り違えない。
  分からない宛先 (`gh api graphql`、gist など) は公開として扱う。
- **照合**: `<owner>/<name>` の形 (URL の一部を含む) はどの名前でも見る。名前だけ (`foo-bar` など) は、区切り (`-` `_` `.`) を含む名前に限る。
  区切りの無い 1 語の名前は普通の単語と見分けられないので、`<owner>/<name>` の形でしか止まらない。大文字と小文字は区別しない。
  区切りで分けた部分の並び (`my-foo-bar` の `foo-bar`) も見るが、100 文字 (GitHub の名前の上限) を超える並びは見ない
  (区切りの多い長い語で時間がかからないように。語の長さに対して線形で、区切り 3 万個の語で 0.5 秒)。
- 名前が見つかったら一覧を一度取り直してから判断する (作ったばかりの非公開リポジトリを、公開と誤って止めないため)。
  公開に変えたばかりのリポジトリは、取り直すまで (最長 1 日) 非公開として扱われ、その宛先への検査が外れる。
- 誤検出で止まったら、名前を「非公開リポジトリ」のような一般的な言葉に書き換える。

CI の Secret scan が手元より狭いところ: このマシンのユーザー名とホスト名 (CI ではランナーのものになる)、
手元にだけ置く非公開リスト (`private-names.sha256`・`private-terms.txt`) は見ない。
それでも、フックを入れ忘れた環境からの push や、上の表で走らない経路に気付けるので、必須チェックにしておく。

pre-push は、Python または gitleaks が無いと push を止める。ファイルは、push する各コミットが親から追加・変更したものを見る
(途中のコミットで入れて次で消したものも拾う。触れていない既存のファイルは見ない)。新規ブランチやタグは、
その先端から到達できる履歴のうち、push 先と同じリモートの既定ブランチ (`refs/remotes/<remote>/HEAD`) に無いものを全部検査する。
ほかのリモートやほかのブランチは信用しない。既定ブランチが分からない (URL へ直接 push した、
`refs/remotes/<remote>/HEAD` が無い) ときは全履歴を見るので、既に公開済みの古い履歴でも検出されることがある。
その場合は `git remote set-head <remote> --auto` で既定ブランチを設定する。
履歴を十分に確認できない shallow clone や、検査できないパス・コミット範囲がある場合も止める。
Claude Code on the web では、セッションの初めに `claude-hooks/session-start.sh` が全部の履歴を取り、既定ブランチを設定する。
ローカルフックは `--no-verify` や API で迂回できる。

フックの Python は、環境の既定の文字コードによらず、パスを UTF-8 で読み、メッセージを UTF-8 で出す。日本語の Windows の既定 (cp932) のままだと、
出力を UTF-8 として読む git のクライアント (Visual Studio など) が、メッセージの代わりに文字コードのエラーを出す。
フックに Python を足すときも同じようにする (`tests/hook-encoding.sh` で確かめる)。

### 手元にだけ置く一覧 (`~/.config/nox/`)

非公開リポジトリの名前や、公開したくない語を含む一覧は、公開しているこのリポジトリには置かない。

| ファイル | 中身 | 使うところ |
|---|---|---|
| `private-names.sha256` | 公開したくない名前 (ハッシュ。書式は `external-names.sha256` と同じ) | `check-external-names.py` (`--add-private` で追記) |
| `private-terms.txt` | 追加の禁止語 (平文、1 行 1 語) | `check-external-names.py` (場所は `NOX_PRIVATE_TERMS`) |
| `private-terms-allowed.txt` | 追加の禁止語の検査を外す非公開リポジトリ (`<owner>/<repo>`、1 行 1 つ)。ほかの検査は外れない | `enabled.sh` (場所は `NOX_PRIVATE_TERMS_ALLOWED` で変えられる) |
| `private-repos.sha256` | 非公開リポジトリの名前 (ハッシュ。gh から自動で作る) | `private_repos.py` (pre-push・`push-guard.sh`) |
| `publish-gate.txt` | 非公開リポジトリを経由させる公開リポジトリと経由先 (`<公開> <非公開> <置き場> [<レビュー記録の置き場>]`) | `publish-gate.sh` (場所は `NOX_PUBLISH_GATE`) |

`private-terms-allowed.txt` に載せる前に、GitHub でそのリポジトリが private であることを確かめる。
これらはクラウドのセッションや CI には無いので、そこでは `private-names.sha256` と `private-terms.txt` の検査は行われない
(止めるのは手元のフックだけ)。
`publish-gate.sh` は、リポジトリの `git-hooks/publish-gated.txt` (公開リポジトリの名前だけ) に載った公開リポジトリへの push を、
手元の `publish-gate.txt` に経由先が無い環境では止める。

### 公開リポジトリには雛形を必須にする

公開リポジトリに次の雛形が無いと、push を止める (`git-hooks/require-templates.sh`。pre-push から呼ぶ)。
一覧は `git-hooks/required-templates.txt` にあり、ここを直せば必須にするものを変えられる。

- `.claude/settings.json`、`.claude/hooks/session-start.sh`、`.claude/hooks/push-guard.sh`
- `.github/workflows/` の `secret-scan.yml`、`file-format.yml`、`workflow-lint.yml`

止まったら、そのリポジトリの中で次を実行し、増えたファイルをコミットしてから push し直す。
既にあるファイルは変えないので、何度実行してもよい。GitHub にまだ無いリポジトリや、最初の push の前でも使える。

```sh
bash ~/.config/nox/github-templates/scripts/init-templates.sh
```

- **対象**: 持ち主が noxitro の公開リポジトリ。非公開リポジトリ、フォーク、このリポジトリ自身は見ない。
  公開かどうかは、雛形が足りないときだけ GitHub に認証なしで聞く (読めれば公開)。確かめられないときは止める。
  クラウドのセッションではプロキシが認証を付けて非公開でも読めるので、読めたときは `gh` でも聞き、非公開と答えたら外す。
- **通すもの**: push するコミットに雛形があるもの。既定ブランチ以外への push は、既定ブランチに入っていれば、
  雛形を入れる前に分かれたブランチや、履歴のつながらないブランチ (`gh-pages` など) も通す。
  雛形を消したブランチと、既定ブランチから雛形を消す push は止める。
- **見るのは有無だけ**: 古い版や、リポジトリ独自の中身でも通す (雛形を直すたびに全リポジトリの push が止まらないように)。
  中身は下の「適用状態を一覧で見る」で見る。
- **公開への切り替え**: 切り替えた時点で履歴がすべて公開され、push を通らない。Claude Code が
  `gh repo edit --visibility public` か、`gh api` での同じ変更を実行しようとしたときは、雛形が既定ブランチに無ければ止める (`name-guard.py`)。
- **止められないもの**: 共通のフックを入れていない環境からの push、ブラウザでの編集、GitHub の画面や自分のターミナルでの公開への切り替え。
  公開リポジトリの既定ブランチは、ルールセットの必須チェック `scan / Scan` を付けておくと、検査の無い PR をマージできなくなる。

### 改行コードと BOM の自動修正 (pre-commit)

`fix-format.py` が、ステージした内容の次の事故をコミットの前に直す。コミットは止めない
(直せないものは知らせるだけ)。直したファイルはメッセージで知らせる。

- 改行の混在 (1 本のファイルに CRLF と LF が混ざったもの): HEAD の形式に揃える。
  HEAD に無い新しいファイルは、多い方に揃える。
- BOM: リポジトリに `.github/scripts/bom_policy.py` があればその決まり、無ければ CI と同じ既定
  (`scripts/file-format/bom_policy.py`。`*.ps1` などは BOM 必須、ほかは BOM なし) に合わせる。

ファイル全体の CRLF <-> LF の変換は、意図した変換と区別できないので直さずに知らせるだけ。
`.gitattributes` で git が改行を正規化するファイル (`text` / `text=auto`) とバイナリは触らない。
作業ツリーは、ステージと同じ中身のときだけ直す (`git add -p` で一部だけステージしたファイルは触らない)。
`git commit <パス>` では、コミットと作業ツリーは直るが、ステージに直す前の内容が残る
(git がコミットの間ステージをロックしているため)。`git add <パス>` で揃う。

```sh
git config nox.fixFormat false     # このリポジトリでは直さない
NOX_FIX_FORMAT=0 git commit ...    # このコミットだけ直さない
```

### 対象のリポジトリ

既定では `origin` (pre-push では push 先) が `noxitro/` のリポジトリだけを検査する
(他者のリポジトリを clone してコミットしたときに、GPL や他者の著作権表示で止めないため)。
リポジトリごとに変えられる:

```sh
git config nox.hooks true    # remote が無いリポジトリなどでも検査する
git config nox.hooks false   # このリポジトリでは検査しない
```

リポジトリごとの `core.hooksPath` (husky などのフック管理) は global より優先されるので、
それを使っているリポジトリでは共通のフックは走らない。

global の `core.hooksPath` を設定すると、git は `.git/hooks` を見なくなる。そのため共通のフックは、
検査が通ったあと (対象外のリポジトリでは検査なしで) `.git/hooks/<名前>` があれば続けて呼ぶ
(pre-commit / commit-msg / pre-push と、Git LFS が使う post-checkout / post-commit / post-merge。`chain.sh`)。
Git LFS のフックは `git lfs install` だと共通のフックとぶつかって入らないので、
LFS を使うリポジトリの中で次のように `.git/hooks` へ入れる。

```sh
git -c core.hooksPath=.git/hooks lfs install --local
```

### 手元で有効にする (マシンごとに 1 回)

```sh
git clone https://github.com/noxitro/github-templates ~/.config/nox/github-templates
sh ~/.config/nox/github-templates/git-hooks/install.sh
```

更新は `git -C ~/.config/nox/github-templates pull` だけでよい。
雛形の `.claude/` を入れたリポジトリで Claude Code を起動すると、SessionStart がこの clone を 6 時間に 1 回まで
fast-forward で更新する (`main` をチェックアウトしていて、追跡しているファイルに変更が無いときだけ。それ以外は何もしない)。
gitleaks は Windows なら `winget install Gitleaks.Gitleaks` で入れる。無い場合は pre-commit では警告し、pre-push では止める。

旧方式 (リポジトリの `tools/git-hooks` を `core.hooksPath` に設定) のリポジトリでは、
その中で `install.sh` を実行すると古い設定を外す。外さないと global より優先され、
`tools/git-hooks` を消したあとはフックが黙って走らなくなる。

### 各リポジトリに置くもの (`templates/`)

| パス | 役目 |
|---|---|
| `.github/workflows/secret-scan.yml` | 共通の Secret scan を呼ぶ。必須チェックにするときのジョブ名は `scan / Scan` |
| `.github/workflows/file-format.yml` | 共通の File format を呼ぶ (下の「ファイル形式の検査」)。ジョブ名は `check / BOM / line endings` |
| `.github/workflows/workflow-lint.yml` | 共通の Workflow lint を呼ぶ。ジョブ名は `lint / Workflow lint` |
| `.github/workflows/dependency-review.yml` | 共通の Dependency review を呼ぶ。依存のマニフェストがある公開リポジトリだけ |
| `.github/workflows/claude.yml` | 共通の Claude を呼ぶ (下の「Claude」) |
| `.github/dependabot.yml` | Dependabot の更新対象。GitHub Actions は全リポジトリ、ほかは使うエコシステムだけ残す |
| `.github/scripts/bom_policy.py` | BOM の決まりを変えるときだけ置く (既定は `*.ps1` / `*.psm1` / `*.psd1` だけ BOM 必須) |
| `.github/PULL_REQUEST_TEMPLATE.md` | PR の確認項目。リポジトリのテストのコマンドに直す |
| `.editorconfig` | 文字コードの既定 (`bom_policy.py` と揃える)。改行コードは決めない |
| `SECURITY.md` | 脆弱性の報告先 (Private vulnerability reporting)。使っている対策だけ表に残す |
| `AGENTS.snippet.md` | 各リポジトリの AGENTS.md / CLAUDE.md に写す共通の決まり (AI は頼まれた PR だけをマージする、など) |
| `.claude/settings.json`、`.claude/hooks/session-start.sh` | SessionStart の入口。Claude Code on the web では、このリポジトリを clone (あれば更新) して本体 `claude-hooks/session-start.sh` を呼び、フックと gitleaks を入れ、push の前の検査に要る履歴と既定ブランチを揃える。手元では共有の clone を更新する (上の「手元で有効にする」) |
| `.claude/hooks/push-guard.sh` (`settings.json` の PreToolUse と `permissions.deny`) | PreToolUse の入口。本体 `claude-hooks/push-guard.sh` を呼び、手元でも web でも、Claude Code の push が pre-push を通らずに外へ出るのを止める (上の「push の前に止める」)。テストは `tests/push-guard.sh` |

入口 (`.claude/hooks/` の 2 つ) と `settings.json` は、本体を呼ぶだけでほぼ変えない。本体 (`claude-hooks/`) を直しても配り直しは要らない。
入口と本体の約束 (本体の置き場所、入力は標準入力、結果は終了コードと標準出力・標準エラー) を変えると、全リポジトリへの配り直しになる。

リポジトリ固有の除外は、各リポジトリのルートに置く。

- `.githooks-allow`: `scan.sh` の検査から外すパス (1 行 1 パス、完全一致)。理由をコメントで残す。
  タブか改行を含む名前のファイルは、pre-commit・pre-push・CI で検査できずに止まる。ここに書いても外せないので、名前を変える
  (pre-push はコミットごとに見るので、push の前なら、そのファイルを入れたコミットを作り直す)。
- `.githooks-allow-commits`: CI の Secret scan のコミットメッセージ検査から外す、公開済みのコミット (1 行に完全な SHA を 1 つ、`#` の後ろに理由)。
  禁止語を後から足したなどで、既定ブランチに入った後に引っかかるようになり、履歴を書き換えないと直せないものだけを載せる。
  CI は、独自のコミットが無い新規ブランチの push、最初の push、既定ブランチへの force push、既定ブランチでの手動実行で
  全履歴のメッセージを見るので、載せないとそのたびに落ちる。一覧を使うのはこの全履歴の検査のときだけで、
  通常の push と PR で新しく入るコミットは載っていても検査する。全履歴の検査でも、既定ブランチに無いコミットは飛ばさない。
  手元の pre-push はこの一覧を読まない。
  Self check は、このリポジトリの既定ブランチの全履歴をこの一覧付きで毎回検査する。禁止語を足して古い履歴が当たり始めたら、そこで分かる。
- `.gitleaks.toml`: gitleaks の設定。無ければ `git-hooks/gitleaks.toml` を使う。置くときは共通側を写して allowlist を足す。
- `.gitleaksignore`: gitleaks の誤検知を 1 件ずつ外す (ルールは緩めない)。行は gitleaks が出す
  Finding の fingerprint (`<コミット>:<パス>:<ルール>:<行>`)。上に理由をコメントで残す。

```text
# ServiceAccountAuthTest は鍵をテストの中で生成し、PEM の見出しを文字列で付けているだけ
<コミット>:app/src/test/.../ServiceAccountAuthTest.kt:private-key:34
```

### 新しいリポジトリの初期設定

公開リポジトリに必須の雛形は、最初の push の前に `scripts/init-templates.sh` で置く (上の「公開リポジトリには雛形を必須にする」)。
`templates/` のほかのものは使うものだけ写し (共通ワークフローの呼び出しは下の「雛形を配る」で PR にもできる)、
リポジトリの設定を揃える。

1. **Settings → Code security**: Dependabot alerts / security updates、Secret scanning と Push protection、
   Private vulnerability reporting を有効にする (公開リポジトリならすべて無料)。
   個人アカウント (Free) の非公開リポジトリでは、Push protection・Code scanning (CodeQL)・ルールセットは効かないか使えない
   (CodeQL のワークフローは失敗する)。非公開のまま始めて後から公開するときは、公開した後にこの手順を行う。
   非公開の間に走った Actions のログも、公開に切り替えると読めるようになる。
2. ルールセットを取り込む (上の「取り込むたびに」)。必須チェックには `scan / Scan` と CI のジョブ名を入れる。
3. MIT などの `LICENSE` を置く (`scan.sh` のライセンス検査は MIT と両立するかを見る)。

CodeQL は言語ごとに設定が違うので共通にしていない。**Settings → Code security → Code scanning →
Set up → Default** で足りる。ビルド手順を変えたい (C++ / C# / Kotlin など) ときだけ
`github/codeql-action` の `init` / `analyze` を使うワークフローを各リポジトリに置く。

Gradle のビルドキャッシュを使う (`gradle.properties` に `org.gradle.caching=true`) Kotlin のリポジトリは、
下の「雛形を配る」の `codeql-gradle` も入れる。CodeQL の既定の設定は Gradle のキャッシュを前の回から復元するので、
コンパイルの結果がビルドキャッシュから戻ると、CodeQL は解析するコードが無くて失敗するか、Kotlin を解析しないまま成功する。
`codeql-gradle` は、環境変数 `CODEQL_*` があるビルドでだけビルドキャッシュを使わないようにする
(普段のビルドと CI のキャッシュはそのまま効く)。
Java だけのリポジトリは、CodeQL がビルドせずに解析する設定 (`build-mode: none`。既定の設定を新しく有効にするとこうなる) なら要らない。

### 雛形を配る (`scripts/apply-templates.sh`)

`templates/` のうち中身を直さずに使えるものを、対象のリポジトリへ PR で入れる。手元で `gh auth login`
(スコープに `repo` と `workflow`) した状態で、Git Bash などの bash から実行する。

```sh
# まず DRY_RUN=1 で何が入るかを見る
OWNER=noxitro REPOS=nox-voice,xtranslator-cli SETS=secret-scan,file-format DRY_RUN=1 bash scripts/apply-templates.sh
# よければ DRY_RUN を外す。REPOS=all なら全リポジトリ (フォーク・アーカイブ済み・このリポジトリを除く)
OWNER=noxitro REPOS=all SETS=secret-scan,file-format bash scripts/apply-templates.sh
```

| 組 (`SETS`) | 入れるファイル |
| --- | --- |
| `secret-scan` | `.github/workflows/secret-scan.yml` |
| `file-format` | `.github/workflows/file-format.yml` |
| `workflow-lint` | `.github/workflows/workflow-lint.yml` |
| `dependency-review` | `.github/workflows/dependency-review.yml` (非公開リポジトリには入れない) |
| `claude` | `.github/workflows/claude.yml` |
| `session-start` | `.claude/settings.json`、`.claude/hooks/session-start.sh`、`.claude/hooks/push-guard.sh` (以前の雛形の `.claude/hooks/push-guard.py` は消す) |
| `codeql-gradle` | `gradle/codeql-build-cache.settings.gradle.kts` と、`settings.gradle.kts` でそれを読む 1 行 (`rootProject.name` の前に足す)。ビルドキャッシュを使う Kotlin DSL の Gradle の、公開リポジトリだけに入れる |

- 既にあって中身が違うファイルは、以前の雛形のどれかと同じ中身 (このリポジトリの履歴で見る。改行コードの違いは無視) なら
  新しい雛形に置き換え、そうでなければ上書きしない (`OVERWRITE=true` で上書き。`.claude/settings.json` は除く)。
  `.claude/settings.json` は、以前の雛形そのままのときだけ新しい雛形に置き換える (ほかの設定が入っていれば、手で合わせるよう PR の本文に残す)。
  雛形から外したファイルは、以前の雛形そのままのときだけ消す。
  `.gitignore` で外しているパスにも入れない。どちらも PR の本文に残す。
- PR のブランチは `templates/apply`。流し直すと、開いている PR の中身が置き換わる。スクリプトはマージまではしない。
- 必須の雛形が足りない公開リポジトリには、足りない組をすべて `SETS` に書く。一部だけだと pre-push が止める
  (上の「公開リポジトリには雛形を必須にする」)。
- `SECURITY.md`・PR テンプレート・`dependabot.yml`・`.editorconfig` はリポジトリごとに中身を直すので配らない。

Actions のワークフローにはしていない。`GITHUB_TOKEN` はほかのリポジトリやワークフローのファイルに書けないので、
全リポジトリに書けるトークンを Secret に置くことになり、それが漏れるとルールセットを素通りできる持ち主の権限で
全リポジトリを書き換えられるため。自動にするなら、PAT ではなく対象と権限を絞った GitHub App を使う。

### 適用状態を一覧で見る (`scripts/template-status.py`)

各リポジトリの既定ブランチを GitHub の API で読み、雛形の組ごとの状態と、ルールセットの有無と、
開いている雛形の PR (`templates/apply`) を表 (HTML か Markdown) にする。読むだけで、どのリポジトリも変えない。
手元で `gh auth login` した状態で実行する。全リポジトリで 30 秒ほど (並列 8)。

- Windows なら `scripts/template-status.bat` をダブルクリックする。HTML の表を作ってブラウザで開く (列の見出しで並べ替え、上の欄で絞り込み)。
- コマンドなら `python scripts/template-status.py [--repos a,b] [--format html|md] [--out FILE] [--open]`。
- 各列 (session-start など) が何をするものか、無いとどうなるか、各状態の意味は、表の上の「各列の意味」に出る。HTML では列の見出しにマウスを載せても出る。列を足したら `COLUMN_HELP` にも足す (テストで確かめる)。
- 取得に失敗したものは「⚠️ 取得失敗」と出し、理由を表の末尾に並べる。
- `.bat` は ASCII だけで書く (cmd.exe は .bat の中の日本語を読み違えて、行を壊すことがある)。

| 表示 | 意味 |
| --- | --- |
| ✅ 最新 | 今の雛形と同じ中身 (改行コードの違いは無視する) |
| 🔄 古い | 以前の雛形のどれかと同じ中身。`apply-templates.sh` を流せば置き換わる |
| 🔧 一部手作業 | `apply-templates.sh` はほかのファイルを揃えるが、`.claude/settings.json` (独自の設定や `.gitignore` での除外) か、雛形から外したファイル (手で変えたもの) は手で合わせる |
| ✏️ 独自 | どの版の雛形とも違う。`apply-templates.sh` は上書きしないので手で見る (session-start の組は、入口 `.claude/hooks/*.sh` が独自だと組ごと入れない) |
| ❌ 無し | 入っていない |
| ⛔ 除外 | ルートの `.gitignore` で外している |
| — 対象外 | 入れない組 (非公開リポジトリの dependency-review) や、使えない機能 (無料プランの非公開リポジトリのルールセット) |

表には非公開リポジトリの名前が入るので、既定の出力先はリポジトリの外 (一時フォルダの `nox-template-status.html` / `.md`) にしてあり、
このリポジトリの中を出力先に指定すると止める。公開リポジトリへコミットしたり、公開の場所へ貼ったりしない。
ルールセットは、同じ名前で有効 (`enforcement: active`) なものがあれば ✅ にする。中身までは比べない。
表に出るのは、`gh` でログインしているアカウントから見えるリポジトリだけ。

## ファイル形式の検査

`.github/workflows/file-format.yml` (本体は `scripts/file-format/check-file-format.py`) が、
書き換えツールが BOM を剥がす・ファイル全体の改行を一括変換する・CRLF のファイルに LF の行を
混ぜる、といった事故を CI で拾う。pre-commit の `fix-format.py` が手元で直すものの取りこぼしを止める層。

- 比べる範囲: 作業ブランチは既定ブランチとの分岐点から、既定ブランチは push の前後。
  作業ブランチで事故を直すコミットを足せば、累積では相殺されて通る。
- 改行: ファイルごとに元の形式 (CRLF / LF) を保っているかを見る。新しいファイルは混在だけを見る。
- BOM: `.github/scripts/bom_policy.py` があればその決まり、無ければ `scripts/file-format/bom_policy.py`。
- 意図して変換するときは、コミットメッセージに `Format-Change: <パス or glob>` の行を書く。
- 失敗を Discord に流すときは、Secret `DISCORD_WEBHOOK_URL` を作って呼び出し側の `secrets:` で渡す。

手元で確かめる・BOM を外す:

```sh
T=~/.config/nox/github-templates
python3 $T/scripts/file-format/check-file-format.py --base origin/main   # main との分岐点から比べる
python3 $T/scripts/file-format/strip-bom.py <パス>...                     # 決まりに反する BOM を外す
```

## ワークフローの静的検査

`.github/workflows/workflow-lint.yml` が actionlint (式の型・未定義の入力・`run:` の shellcheck) と、
`python-paths` で指定したパスの ruff (構文エラーと未定義名だけ) を走らせる。
版を上げるときは、ファイル先頭の `env` の版と SHA256 だけを直す (SHA256 は actionlint のリリースの checksums.txt から写す)。

リポジトリに入っているシェルスクリプト (`*.sh`・`*.bash` と、拡張子が無く先頭行が sh / bash / dash / ksh の shebang のもの) には
shellcheck も走らせる (warning 以上だけ。info と style は出さない)。呼び出し側の `shellcheck` で動きを選ぶ。

| `shellcheck` | 動き |
|---|---|
| `warn` (既定) | 指摘を PR の注釈とジョブの概要に出すが、失敗させない。既存のスクリプトでいきなり CI を落とさないため |
| `error` | 指摘があれば失敗させる。指摘を直し終えたリポジトリで使う |
| `off` | 走らせない |

- 注釈は 1 回に 10 件までしか出ない。全件の場所はジョブのログに、100 件までは概要にも出す。
- 特定の指摘を外すときは、そのコマンドの前の行に `# shellcheck disable=SC2088  # 理由` と書く (同じ行の後ろに書いても効かない。
  最初のコマンドより前に書くと、ファイル全体に効く) か、リポジトリに `.shellcheckrc` を置く。
- 検査できなかったとき (shellcheck が途中で落ちた・時間内に終わらなかったなど) は、`warn` なら警告を出し、`error` なら失敗させる。
  1 ファイルずつ検査し直すので、検査できなかったファイルの名前が分かり、ほかのファイルの指摘も出る。
  時間の上限は、まとめての検査が 2 分、1 ファイルずつが 1 分、全体で 5 分。
- shellcheck は ubuntu-latest に入っているものを使い、版は固定しない (警告だけの既定では、版が上がって指摘が増えても CI は落ちない)。
- 雛形は `.github/**` に加えて `**.sh`・`**.bash` の変更でも走る。拡張子の無いスクリプトだけを変えたときは走らないので、
  そのときは Actions の画面から手動で走らせる (`workflow_dispatch`)。

## 依存の検査 (Dependabot / Dependency review)

`templates/.github/dependabot.yml` は GitHub Actions の更新を全リポジトリで週 1 回、同じ action の更新を
1 本の PR にまとめる。npm / NuGet / Gradle などは使うものだけコメントを外す
(minor と patch はまとめ、major は挙動が変わりうるので個別の PR に残す)。

`.github/workflows/dependency-review.yml` は PR で増える依存に、既定で moderate 以上の脆弱性か
GPL / LGPL / AGPL のライセンスがあれば失敗させる (`git-hooks/scan.sh` のライセンス検査と同じ考え)。
`fail-on-severity` と `deny-licenses` で変えられる。

## AI エージェントの決まり

`templates/AGENTS.snippet.md` を各リポジトリの AGENTS.md / CLAUDE.md に写す。
要点は、AI は作業ブランチで PR を作って止め、既定ブランチへのマージは、ユーザーがその PR のマージを頼んだときだけ行うこと
(「進めて」「全部やって」はマージの許可ではない)。ルールセットは承認数 0 なので、必須チェックが通った PR のマージは、
ユーザーの身元でも App の身元でも仕組みでは止まらず、この決まりで止める。

### PR の独立した審査 (選んだリポジトリだけ)

AI が作った PR を、マージの前に、書いた会話を見ていない別の AI に審査させる。手順は `docs/pr-review.md` に書く。
既定では動かない。使うリポジトリの AGENTS.md に次の 1 行を足すと動き、消すと止まる。

```markdown
- PR を作ったら、`~/.config/nox/github-templates/docs/pr-review.md` の手順で独立した審査をする。無ければ[同じファイル](https://github.com/noxitro/github-templates/blob/main/docs/pr-review.md)を読む。
```

- `templates/AGENTS.snippet.md` には入れない。写した先のリポジトリの全部で動いてしまうため。
- AI は共有の clone のファイルを読むので、手順を直しても、各リポジトリに配り直さなくてよい。
- `@` で取り込む書き方にはしない。PR を作らない会話でも全文が読み込まれ、リポジトリの外のファイルなので最初に承認も要るため。

審査しない PR の条件・強さ・回数の上限は、使用量を抑えるために決めた。もとにしたのは、2026 年 12 月に審査した PR 36 本の記録。

- 変更が 60 行以下の 13 本では、コードを直す必須の指摘が出なかった。60 行を超える 23 本では、18 本で必須の指摘が出た。
- 2 回目で必須の指摘が無くなった後に、また必須の指摘が出たのは 2 本だった。
- 審査役 1 体の使用量は、Opus 5.6 の強さ max で、high の 7〜8 倍だった (審査した差分の大きさはそろえていない)。
  high で見つかる数が減るかは、測っていない。

### 禁止リストに名前を足す

```sh
python3 ~/.config/nox/github-templates/git-hooks/check-external-names.py --hash '<名前>'
```

出力を `git-hooks/external-names.sha256` に追記する (全リポジトリと CI に効く)。
このファイルは公開されるので、コメントに名前や名前の種類を書かない。ハッシュは候補を総当たりすれば戻せるので、
公開したくない名前は `--add-private` で手元の非公開リストへ入れる (CI では効かない)。

### gitleaks の版を上げる

`git-hooks/install-gitleaks.sh` の `GITLEAKS_VERSION` と `GITLEAKS_SHA256_*` だけを直す
(SHA256 はリリースの checksums.txt から写す)。CI とクラウドのセッションは両方ここから入れる。

## Claude (コメントでレビューを頼む)

PR のコメントの先頭に `/claude` と書き、空白か改行を挟んで頼むと、Claude が差分をレビューしたり質問に答えたりする
(例: `/claude レビューして`)。本体は `.github/workflows/claude-agent.yml` で、各リポジトリには呼び出し側だけを置く。
Issue では動かさない。Claude のコメントは push 前の検査を通らないので、書ける場所を PR に絞っている
(トークンに Issues の権限を付けない)。

### リポジトリに入れる

1. `templates/.github/workflows/claude.yml` を同じパスに置く。
   - issue_comment で起動するワークフローは既定ブランチの版が使われるので、既定ブランチに入ってから効く。
2. リポジトリの **Settings → Secrets and variables → Actions** に Secret を登録する。
   - `CLAUDE_CODE_OAUTH_TOKEN` (必須): 手元で `claude setup-token` を実行して得たもの。
     Claude のサブスクリプションの利用枠を使う。
   - `AGENT_APP_ID` / `AGENT_APP_PRIVATE_KEY` (任意): 自前の GitHub App の App ID と秘密鍵。
     両方あるとその App のトークンで動き、コメントがその App の名義になる。
     無ければ GITHUB_TOKEN で動き、github-actions[bot] の名義になる。
     App には Contents と Actions の Read、Pull requests の Read and write を与え、対象のリポジトリにインストールしておく
     (App に無い権限を求めるとトークンの発行が失敗する)
     (共通側でもトークンをその権限に絞って発行する)。

反応するのはオーナー・メンバー・共同編集者のコメントだけ (公開リポジトリで他人に利用枠を使われないため)。

Actions の Claude には push させない。ランナーには共通のフックが無く、claude-code-action はセッションの後に
残った変更を自分で commit / push する (そのときは git のフックを切っている)ため、公開リポジトリでは
push 前の検査を通らずに公開される。トークンの Contents を Read にし、Claude の `git push` も禁止している。
Claude GitHub App のトークンは Contents の Write が必ず付くので使わない。
コードを変えてほしいときは、手元か Claude Code on the web (共通のフックが入る) で頼む。

### 合図を変える

呼び出し側で `trigger-phrase` を渡す。自前の App の名前にすると `@<App の名前> レビューして` で動く
(GitHub のメンション通知が飛ぶわけではなく、コメントの先頭の文字列で判定している)。

```yaml
    uses: noxitro/github-templates/.github/workflows/claude-agent.yml@main
    with:
      trigger-phrase: "@<App の名前>"
    secrets:
      CLAUDE_CODE_OAUTH_TOKEN: ${{ secrets.CLAUDE_CODE_OAUTH_TOKEN }}
      AGENT_APP_ID: ${{ secrets.AGENT_APP_ID }}
      AGENT_APP_PRIVATE_KEY: ${{ secrets.AGENT_APP_PRIVATE_KEY }}
```
