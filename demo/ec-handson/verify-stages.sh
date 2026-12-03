#!/bin/sh
# 配布した差分（patches/01〜03）を、1つのDBを使い続けて順に適用し、段階0〜3を確認する。
# 読者の手順と同じく lab.sh だけで操作する。ホストに必要なのは sh、curl、git、docker。
# 専用のComposeプロジェクト名とポートを使い、終了時に down -v で後片付けする。
#   使い方: ./verify-stages.sh            （ポートを変えるとき: EC_PORT=18203 ./verify-stages.sh）
set -eu
base=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
work=$(mktemp -d)
cp -R "$base/starter/." "$work"
cd "$work"
project="nexus-ec-patch-check-$$"
printf 'COMPOSE_PROJECT_NAME=%s\nEC_PORT=%s\nDEMO_FAULTS=0\n' "$project" "${EC_PORT:-18202}" > .env
# 呼び出し元の環境変数が .env より優先されないよう消す。
unset COMPOSE_PROJECT_NAME EC_PORT DEMO_FAULTS || true
cleanup() {
  ./lab.sh reset --yes >/dev/null 2>&1 || true
  cd / && rm -rf "$work"
}
trap cleanup EXIT

./lab.sh setup
./lab.sh stage 0
./lab.sh order order-before
./lab.sh order order-before
./lab.sh check
git init -q
git add .
git -c user.name=Reader -c user.email=reader@example.invalid commit -q -m "Save the starting point of the exercise"
for next in 1 2 3; do
  patch="$base/patches/0$next.patch"
  git apply --stat "$patch"
  git apply --check "$patch"
  git apply "$patch"
  ./lab.sh stage "$next"
  ./lab.sh check
  if [ "$next" -eq 2 ]; then
    ./lab.sh order order-stage2
    ./lab.sh check
    ./lab.sh saga order-stage2
  fi
done
./lab.sh order order-final
./lab.sh saga order-final
./lab.sh db >/dev/null
./lab.sh check
./lab.sh stop
./lab.sh resume
./lab.sh check
printf '\nPASS: 段階 0-3, 既存注文と在庫を引き継ぎ、旧アプリを停止, stop/resume 後も維持\n'
