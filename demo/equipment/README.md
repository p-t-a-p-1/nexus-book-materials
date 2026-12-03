# 備品貸出アプリ（ScalarDB Cluster 版）

備品カタログと貸出を別のサービスに分け、ScalarDB Cluster 3.20.2 のグローバルトランザクションで貸出を確定します。

| ディレクトリ | 内容 |
|---|---|
| `starter/` | 読者が始める状態。PostgreSQL、ScalarDB Cluster、テーブル作成だけが動く。`brief.md` に課題を書いてある |
| `patches/` | `01-catalog.patch`、`02-loan.patch`、`03-web.patch`。starter に順に当てる（`git apply`） |
| `complete/` | starter に3つのパッチを当てた完成形 |
| `verify-stages.sh` | 段階ごとの動作確認（教材の作者向け） |

## 試す手順

作業コピーとして `starter/` を別の場所へコピーし、その中で実行します。

1. 公式のトライアルキー（<https://scalardb.scalar-labs.com/ja-jp/docs/latest/scalar-licensing/trial/>）を `scalardb/license.properties` に貼る。書式は `scalardb/license.properties.example`。キーは再配布できないため、この教材には含めない。
2. `./lab.sh setup` で `.env` を作り、環境を確認する。
3. `./lab.sh license` でキーの有効期限を確認する。期限切れなら公式ページの最新のキーに貼り直す。
4. `./lab.sh start` で起動する。続けて `git apply ../patches/01-catalog.patch` を当て、もう一度 `./lab.sh start` と `./lab.sh check` を実行する。`02`、`03` も同じ流れで進める。
5. 画面は <http://127.0.0.1:18090>（`03` のあと）。`./lab.sh db` でDBの中身、`./lab.sh stop` と `./lab.sh resume` で停止と再開、`./lab.sh reset --yes` で全削除。

`./lab.sh help` にコマンドの一覧があります。必要なのは `sh`、`curl`、`git`、`docker`（Compose v2）だけです。Apple Silicon のMacでは、テーブル作成ツールのイメージが amd64 のみのため、エミュレーションで動きます。

## 確認状況

ScalarDB Cluster（トライアル）での通し確認は、有効なキーを入れた環境で行います。確認の記録は書籍の原稿側で管理しています。
