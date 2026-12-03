# 架空ECのモジュラーモノリスを3サービスへ移行する

商品カタログ、在庫、注文に分かれたPythonアプリを、PostgreSQLとともに起動します。最初は1アプリと旧DBだけで注文を処理します。最終段階では3サービスが個別のDBを使い、ScalarDB Saga v3.20.1が注文と在庫の処理を調整します。PostgreSQLのコンテナは共用し、論理DBと接続ユーザーを分けています。

このフォルダは、ステージ3まで完成した見本です。`../ec-handson/starter` に `patches/01.patch`〜`03.patch` を順に適用した結果と、アプリのファイルが一致します（`.env.example`、`lab.sh`、`labtool.py` は開始版と同じ。`faults.py` は `03.patch` が追加）。

## 手動で段階を進める

Docker EngineとDocker Composeを起動し、このディレクトリで実行します。ホストに必要なのは `sh`、`curl`、`git`、`docker` だけです。

```sh
./lab.sh setup
./lab.sh stage 0
```

| コマンド | 利用者向けの経路とデータ |
| --- | --- |
| `./lab.sh stage 0` | 旧アプリが全機能を担当する。商品 `mug` の初期在庫は30個。 |
| `./lab.sh stage 1` | 商品カタログを分離する。注文・在庫は旧アプリで動く。 |
| `./lab.sh stage 2` | 在庫を分離する。ScalarDB Sagaは在庫サービスと旧アプリの注文モジュールを呼ぶ。 |
| `./lab.sh stage 3` | 注文を分離する。Sagaの呼び出し先を切り替え、旧アプリを停止する。 |

`lab.sh stage` は、イメージをビルドしてから `stage.sh` を呼びます。操作の全一覧は `./lab.sh help` と[段階移行の操作例](../ec-handson/README.md)を参照してください。段階2以降の登録がHTTP 202の場合、`./lab.sh order <注文ID>` が `CONFIRMED` または `CANCELLED` になるまで待ちます。注文データが保存される前の `GET /orders/<ID>` はHTTP 404になることがあります。再送するときは同じIDと内容を使います。

進捗は `.stage` に保存されます。環境を停止した場合は `./lab.sh resume` で同じ段階から再開します。切替中の障害では、公開経路を開き直せる状態だったかを出力で確認します。`.stage-lock` が残ったときは `./lab.sh unlock` です。新経路の書き込みを旧DBに戻す場合は、別途データ移行が必要です。

## 障害を含む検証

`.stage` が存在しない新しいデモのコピーで、`.env` のプロジェクト名とポートを他の環境と重ならないようにします。

```sh
cp -R demo/ec-migration work/ec-faults
cd work/ec-faults
cp .env.example .env     # COMPOSE_PROJECT_NAME=nexus-book-ec-faults、EC_PORT=18081 に書き換える
./lab.sh faults
```

`faults` は、ステージ0〜3を順に進めて初期データ（注文 `order-before`、`catalog-stage`、`inventory-stage`。在庫は30から26）を作り、次の6ケースを順に実行します。`.env` の `DEMO_FAULTS` は `1` に書き換わります。

| ケース | 注文ID | Sagaの最終状態 | 注文の最終状態 | 在庫 | 予約の試行回数 |
| --- | --- | --- | --- | --- | --- |
| `normal` | `success` | `COMPLETED` | `CONFIRMED` | 26→24 | 1（解放なし） |
| `duplicate` | `success`を再送 | `COMPLETED`のまま | `CONFIRMED` | 24→24 | 1（同内容は200、数量違いは409） |
| `insufficient-stock` | `shortage`（1000個） | `COMPENSATED` | `CANCELLED` | 24→24 | 1（解放済みの記録のみ） |
| `fail-confirm` | `fail-confirm` | `COMPENSATED` | `CANCELLED` | 24→24 | 1（補償で解放済み） |
| `lost-response` | `retry-lost-response` | `COMPLETED` | `CONFIRMED` | 24→22 | 2以上 |
| `saga-restart` | `recover-after-kill` | `COMPLETED` | `CONFIRMED` | 22→20 | 2以上 |

各ケースは、Sagaの最終状態、注文の状態、在庫の前後、予約の試行回数（`attempts`）を表示し、`PASS` か `FAIL` を出します。FAILがあると終了コードは1です。`faults` は、`.stage` がない新しいプロジェクトか、上の初期データと一致するステージ3でだけ進みます。別のデータがあるときは、期待値が変わるため実行しません。

1つだけ試す場合は `./lab.sh fault saga-restart` のように指定します。新しいコピーなら、ステージ3までの準備も自動で行います。すでにステージ3なら、在庫の前後の差で判定します。同じ注文IDを使うため、ケースは1環境で1回だけ実行できます。やり直すには `./lab.sh reset --yes` か新しいコピーを使います。

注文IDの先頭で障害を切り替えます（`DEMO_FAULTS=1` のとき）。`fail-` は確定を拒否し、`retry-` は予約の保存後に応答を切断し、`recover-` は応答を12秒止めてから切断します。`saga-restart` は、予約の保存と `RUNNING` を確認した時点で `lab.sh` がSagaサーバーを `SIGKILL` で止めて起動し直し、完了を待ちます。

## 停止と再開

`./lab.sh stop` で停止すると、データは名前付きボリュームに残ります。`./lab.sh resume` で `.stage` の段階から再開します。完全に消す場合は `./lab.sh reset --yes` です。新たに検証する場合はデモのコピーと新しいプロジェクト名を使います。

ホスト側のHTTP入口はループバックにバインドしています。Sagaサーバーと内部参加APIはComposeネットワーク内にあります。固定パスワードと認証設定はローカル実習向けです。
