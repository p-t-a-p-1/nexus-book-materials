# ECの段階的な移行

このフォルダの `starter/` はステージ0の開始版です。ステージ1〜3の変更は `patches/` にあります。同じ作業フォルダとComposeプロジェクトを使い続けることで、移行前に登録した注文を最後まで持ち越せます。

操作は `lab.sh` に集めています。ホストに必要なのは `sh`、`curl`、`git`、`docker` だけです。JSONの読み取りと検証は、起動したアプリのコンテナの中で行います。

## 開始する

教材が `$HOME/nexus-book` にあり、`work/ec` が存在しない状態で実行します。

```sh
cd "$HOME/nexus-book"
mkdir -p work
cp -R demo/ec-handson/starter work/ec
cd work/ec
./lab.sh setup
./lab.sh stage 0
./lab.sh order order-before
./lab.sh order order-before
./lab.sh check
```

`setup` は `.env` を作ります。Composeのプロジェクト名（`nexus-book-ec`）とポート（`18080`）が入っているので、新しいターミナルでは `cd "$HOME/nexus-book/work/ec"` だけで続けられます。`export` は要りません。ポートが使用中なら `.env` の `EC_PORT` を変えます。変えた値は `docker compose` と `lab.sh`、確認用のURLが共通で使います。

在庫は30個から始まり、`order-before`を2回送っても28個のままです。

## lab.sh のコマンド

| コマンド | 内容 |
|---|---|
| `./lab.sh help` | コマンド一覧 |
| `./lab.sh setup` | `.env` を作り、Docker、curl、gitとポートを確認する |
| `./lab.sh stage <0-3>` | イメージをビルドし、`stage.sh` で段階を切り替える |
| `./lab.sh status` | 現在の段階、稼働中のサービス、在庫、注文の一覧 |
| `./lab.sh check` | 段階に合わせた確認。PASS/FAIL を表示し、FAILがあれば終了コード1 |
| `./lab.sh order <注文ID> [数量]` | 注文を送り、`CONFIRMED` か `CANCELLED` になるまで最大30秒待つ |
| `./lab.sh saga <注文ID>` | Sagaの状態と履歴（段階2以降） |
| `./lab.sh db` | 現在の段階で関係するDBを `SELECT` だけで表示する |
| `./lab.sh fault <ケース>` / `faults` | 障害ケース（段階3。[完成見本](../ec-migration/README.md)を参照） |
| `./lab.sh logs [サービス名]` | 直近40行のログ |
| `./lab.sh stop` / `resume` | 停止（データは残る）/ `.stage` の段階で再開 |
| `./lab.sh unlock` | 止まった `.stage-lock` を、切替が動いていないときだけ削除する |
| `./lab.sh reset --yes` | コンテナとデータを削除する（`.env` は残す） |

HTTPの応答を読む練習では、これまでどおり `curl -i` を使います。`order` コマンドは、受付の応答（ステータス行と本文）を表示したあと、注文が確定するまで自動で待ちます。

`check` の期待値は次の規則で決めます。商品名は `マグカップ`、`order-before` は `CONFIRMED`、在庫は `30 − CONFIRMED のmug注文の数量合計` です。未完了（`PENDING`）の注文があるときは判定できないためFAILにします。ステージ3では旧アプリ(`legacy`)が停止していることも確認します。注文は、その段階で注文を持つDB（ステージ0〜2は `legacy`、ステージ3は `orders`）から読みます。

## 各段階のコードを書く

本文のプロンプトで修正するか、手動で差分を適用します。以下はステージ1の例です。ステージ2には `02.patch`、ステージ3には `03.patch` を使い、`./lab.sh stage` の引数も合わせます。

```sh
git apply --stat ../../demo/ec-handson/patches/01.patch
git apply --check ../../demo/ec-handson/patches/01.patch
git apply ../../demo/ec-handson/patches/01.patch
./lab.sh stage 1
./lab.sh check
```

`lab.sh stage` は `docker compose config -q` と `docker compose build legacy` を先に実行してから、`stage.sh` を呼びます。別にビルドする必要はありません。`stage.sh` の出力（`products: 1 rows match`、`Stage 1 is ready at ...` など）はそのまま表示されます。

AIで同じ段階を実装し終えたフォルダに、同じ差分を重ねないでください。差分のチェックに失敗したときは、作業コピーを別名で保管し、新しいコピーで前段階までの差分を適用して比較します。データの状態を記した `.stage` とComposeのデータは対応します。

`lab.sh` と `labtool.py` は開始版に入っており、差分では変わりません。段階が進むと、同じコマンドが読む場所を切り替えます。

## Another transition is in progress と出たとき

切替の途中で端末を閉じたり強制終了したりすると、`.stage-lock` が残ります。切替が動いていないことを確かめたうえで、次を実行します。

```sh
./lab.sh unlock
./lab.sh resume
```

`unlock` は、`stage.sh` や `lab.sh stage` が動いている間は削除を拒否します。

## 完成見本と再開

ステージ1の完成見本は、開始版の別コピーに `01.patch` を適用して作れます。ステージ2の完成見本は、さらに `02.patch` を適用します。ステージ3の全コードは [完成見本](../ec-migration/README.md) にあります。障害テストは、ステージ3の完成見本を新しいコピー（新しいComposeプロジェクト）で `./lab.sh faults` として実行します。

`verify-stages.sh` は、この `patches/` を一時フォルダの開始版に順に適用し、`lab.sh` だけで段階0〜3、`stop`、`resume` を確認します。専用のプロジェクト名とポート（既定は18202。`EC_PORT` で変更）を使い、終了時に `down -v` で片付けます。
