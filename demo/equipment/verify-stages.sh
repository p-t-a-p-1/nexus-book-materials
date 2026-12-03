#!/bin/sh
# 段階ごとの検証: starter に patches を順に当て、各段階で lab.sh start / check を実行する。最後に complete と一致するか確認する。
#
#   ./verify-stages.sh              実行まで確認する（scalardb/license.properties が必要）
#   ./verify-stages.sh --build-only パッチの適用とビルドだけ確認する（ライセンス不要）
#
# 環境変数: VERIFY_PROJECT（Composeプロジェクト名）, VERIFY_PORT（先頭ポート。+1, +2 も使う）, VERIFY_LICENSE（ライセンスファイルのパス）
set -eu
here=$(cd "$(dirname "$0")" && pwd)
mode=${1:-run}
proj=${VERIFY_PROJECT:-nexus-verify-equipment}
port=${VERIFY_PORT:-18490}
license=${VERIFY_LICENSE:-$here/license.properties}
work=$(mktemp -d)

cleanup() {
  if [ -d "$work/app" ]; then (cd "$work/app" && docker compose down -v >/dev/null 2>&1) || true; fi
  if [ -d "$work/final" ]; then (cd "$work/final" && docker compose down -v >/dev/null 2>&1) || true; fi
  rm -rf "$work"
}
trap cleanup EXIT

prepare() { # ディレクトリ
  cat > "$1/.env" <<ENV
COMPOSE_PROJECT_NAME=$proj
EQUIPMENT_PORT=$port
CATALOG_PORT=$((port + 1))
LOAN_PORT=$((port + 2))
ENV
  if [ "$mode" != --build-only ] && [ "${SCALARDB_MODE:-cluster}" != core ]; then
    [ -f "$license" ] || { echo "ライセンスファイルがありません: $license (--build-only なら不要)" >&2; exit 1; }
    cp "$license" "$1/scalardb/license.properties"
  fi
}

step() { printf '\n===== %s =====\n' "$1"; }
verify_stage() { # ディレクトリ 段階番号
  step "stage $2"
  (
    cd "$1"
    if [ "$mode" = --build-only ]; then
      docker compose config -q
      docker compose build
    else
      ./lab.sh start
      if [ "$2" -ge 1 ]; then ./lab.sh check; fi
    fi
  )
}

mkdir "$work/app"
cp -R "$here/starter/." "$work/app/"
prepare "$work/app"
verify_stage "$work/app" 0
n=0
for p in "$here"/patches/0*.patch; do
  n=$((n + 1))
  step "apply $(basename "$p")"
  (cd "$work/app" && git apply --check "$p" && git apply "$p")
  verify_stage "$work/app" "$n"
done

step "starter + patches == complete"
diff -r -x .env -x license.properties -x .node.generated.properties -x target "$work/app" "$here/complete" && echo "same"

if [ "$mode" != --build-only ]; then
  (cd "$work/app" && docker compose down -v >/dev/null 2>&1) || true
  step "complete tree (new volume)"
  mkdir "$work/final"
  cp -R "$here/complete/." "$work/final/"
  prepare "$work/final"
  (cd "$work/final" && ./lab.sh start && ./lab.sh check && ./lab.sh stop && ./lab.sh resume && ./lab.sh check)
fi
echo "verify-stages: OK ($mode)"
