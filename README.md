# nexus-book-materials

『AIと一緒に作るソフトウェア開発　Claude Codeで手を動かしてわかる、AI駆動開発の基本と実践』のハンズオン教材です。本文の実習で使うデモアプリ、パッチ、確認スクリプトを収めています。内容は2026-12-02時点のものです。

## 収録内容

| フォルダ | 対応する章 | 内容 | 入口 |
|---|---|---|---|
| `demo/equipment` | 2-1 備品貸出 | ScalarDB Cluster 3.20.2 とグローバルトランザクションで貸出を確定するアプリ。`starter/`（開始版）、`patches/`（順に当てる3つの差分）、`complete/`（完成形） | `starter/lab.sh`、`complete/lab.sh` |
| `demo/ec-handson` | 2-2 開始版と差分 | 架空ECの旧アプリ（開始版）と、移行の差分パッチ | `starter/lab.sh` |
| `demo/ec-migration` | 2-2 完成見本と障害検証 | 商品カタログ・在庫・注文を分離した完成見本と、障害を起こして確かめる仕組み | `lab.sh` |

各フォルダにそれぞれの `README.md` があります。詳しい手順はそちらを見てください。

## 必要なもの

- Git、curl
- Docker Desktop、または Docker Engine（Compose v2）
- macOS、または Windows の WSL2 上の Ubuntu
- 2-1 のみ: ScalarDB Cluster のトライアルキー。<https://scalardb.scalar-labs.com/ja-jp/docs/latest/scalar-licensing/trial/> から取得し、`scalardb/license.properties` に置きます。書式は `license.properties.example` です。

トライアルキーは非本番の評価用です。再配布はできません。Gitに入れないでください（`.gitignore` で除外しています）。

## クイックスタート

```sh
# 取得して、教材の demo フォルダを作業場所へコピーする
git clone https://github.com/p-t-a-p-1/nexus-book-materials.git "$HOME/nexus-book-materials"
mkdir -p "$HOME/nexus-book/work"
cp -R "$HOME/nexus-book-materials/demo" "$HOME/nexus-book/"
cd "$HOME/nexus-book"

# 2-1 備品貸出（ScalarDB Clusterのトライアルキーが必要）
cp -R demo/equipment/starter work/equipment
cd work/equipment
./lab.sh setup     # .env を作り、環境を確認する
./lab.sh start     # 起動する
./lab.sh check     # 動作を確認する

# 2-2 架空EC（キーは不要）
cd "$HOME/nexus-book"
cp -R demo/ec-handson/starter work/ec
cd work/ec
./lab.sh setup
./lab.sh stage 0   # 移行前の旧アプリを起動する
./lab.sh check
```

作業は、取得したリポジトリの外（`$HOME/nexus-book`）で行います。作業フォルダがGitリポジトリの中にあると、差分を当てる`git apply`がファイルを変更せずに終わるためです。

`./lab.sh help` でコマンド一覧を見られます。作業コピーの中で操作し、元のフォルダは書き換えません。

## バージョン

| 項目 | バージョン |
|---|---|
| Nexus Architect | v0.69.0 |
| ScalarDB Cluster | 3.20.2 |
| ScalarDB Saga | 3.20.1 |
| PostgreSQL | 16 |

## ライセンス

この教材は Apache License 2.0 です。`LICENSE` を見てください。ScalarDB Cluster は商用ソフトウェアで、トライアルの利用条件に従って使います。Dockerイメージは各提供元から取得され、それぞれのライセンスに従います。
