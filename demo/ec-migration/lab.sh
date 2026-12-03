#!/bin/sh
# lab.sh: ECの段階移行実習の共通の入口（POSIX sh。macOS と WSL2 の Ubuntu で動く）
# ホストに必要なのは sh、curl、git、docker だけです。JSON の読み取りと検証は
# 実行中の gateway コンテナの中で行います（labtool.py / faults.py を標準入力で渡します）。
set -eu
cd "$(dirname "$0")"

# .env を読む。すでに設定済みの環境変数を優先する（docker compose も同じ .env を読む）。
load_env() {
  [ -f .env ] || return 0
  cr=$(printf '\r')
  while IFS='=' read -r key value; do
    case "$key" in ''|'#'*|*[!A-Za-z0-9_]*) continue ;; esac
    value=${value%"$cr"}
    eval "[ -n \"\${$key+x}\" ]" || export "$key=$value"
  done < .env
}
load_env
EC_PORT=${EC_PORT:-18080}
export EC_PORT
PROJECT=${COMPOSE_PROJECT_NAME:-nexus-book-ec}
BASE="http://127.0.0.1:$EC_PORT"
FAULT_CASES="normal duplicate insufficient-stock fail-confirm lost-response saga-restart"

say() { printf '%s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
使い方: ./lab.sh <コマンド>

  setup                    .env を作り、Docker などの前提を確認する（最初に1回）
  stage <0-3>              イメージをビルドし、段階を切り替える（stage.sh を呼ぶ）
  status                   現在の段階、稼働中のサービス、在庫、注文の一覧
  check                    現在の段階に合わせた確認（PASS/FAIL、失敗で終了コード1）
  order <注文ID> [数量]    注文を送り、CONFIRMED か CANCELLED になるまで最大30秒待つ
  saga <注文ID>            Sagaの状態と履歴を読みやすく表示する（段階2以降）
  db                       現在の段階で関係するDBを SELECT だけで表示する
  fault <ケース>           障害ケースを1つ実行する（段階3、faults.py が必要）
  faults                   障害ケースを順に全部実行する（新しいプロジェクト用）
  logs [サービス名]        直近40行のログ
  stop                     コンテナを止める（データは残る）
  resume                   .stage の段階で起動し直す
  unlock                   止まった .stage-lock を、切替が動いていないときだけ削除する
  reset --yes              コンテナとデータを削除する（.env は残す）

障害ケース: normal duplicate insufficient-stock fail-confirm lost-response saga-restart
EOF
}

need_cmds() {
  for c in docker curl git; do
    command -v "$c" >/dev/null 2>&1 || die "$c が見つかりません。付録Aの手順で入れてください。"
  done
  docker info >/dev/null 2>&1 || die "Docker に接続できません。Docker Desktop を起動してください（WSL2 では Ubuntu 連携も確認）。"
  docker compose version >/dev/null 2>&1 || die "docker compose が使えません。Docker Desktop を更新してください。"
}

current_stage() { cat .stage 2>/dev/null || true; }

# stage 3 だけ Saga の呼び出し先が final-services になる（stage.sh と同じ規則）。
dc() {
  route=legacy
  [ "$(current_stage)" = 3 ] && route=final
  SAGA_ROUTE=${SAGA_ROUTE:-$route} docker compose "$@"
}

running_services() { dc ps --services --status running 2>/dev/null | sort; }
is_running() { running_services | grep -qx "$1"; }

need_gateway() {
  is_running gateway || die "入口(gateway)が動いていません。./lab.sh resume で起動し直してください。"
}

# gateway コンテナの中で Python スクリプトを標準入力から実行する。
py_run() {
  script=$1; shift
  [ -f "$script" ] || die "$script がありません。"
  dc exec -T gateway python - "$@" < "$script"
}

set_env_value() {
  key=$1; value=$2
  [ -f .env ] || : > .env
  if grep -q "^$key=" .env; then
    tmp=$(mktemp)
    sed "s/^$key=.*/$key=$value/" .env > "$tmp" && cat "$tmp" > .env
    rm -f "$tmp"
  else
    printf '%s=%s\n' "$key" "$value" >> .env
  fi
}

port_busy() {
  rc=0
  curl -s -o /dev/null --max-time 2 "http://127.0.0.1:$1/" || rc=$?
  [ "$rc" -ne 7 ]
}

# ---------------------------------------------------------------- setup
cmd_setup() {
  need_cmds
  if [ -f .env ]; then
    say ".env は作成済みです。"
  else
    [ -f .env.example ] || die ".env.example がありません。"
    cp .env.example .env
    say ".env を作成しました。"
  fi
  load_env
  EC_PORT=${EC_PORT:-18080}; export EC_PORT
  PROJECT=${COMPOSE_PROJECT_NAME:-nexus-book-ec}
  BASE="http://127.0.0.1:$EC_PORT"
  say "Composeプロジェクト名: $PROJECT"
  say "入口のポート: $EC_PORT"
  if [ ! -f .stage ] && port_busy "$EC_PORT"; then
    die "ポート $EC_PORT は別のプログラムが使っています。.env の EC_PORT を変えてから、もう一度 ./lab.sh setup を実行してください。"
  fi
  say "OK: docker, docker compose, curl, git が使えます。次は ./lab.sh stage 0 です。"
}

# ---------------------------------------------------------------- stage / resume
cmd_stage() {
  n=${1:-}
  case "$n" in 0|1|2|3) ;; *) die "使い方: ./lab.sh stage <0-3>" ;; esac
  need_cmds
  [ -f .env ] || cmd_setup
  dc config -q || die "compose.yaml に誤りがあります。差分の適用を確認してください。"
  say "イメージをビルドしています（docker compose build legacy）..."
  if ! out=$(dc build -q legacy 2>&1); then
    printf '%s\n' "$out" >&2
    die "ビルドに失敗しました。直前に変更したPythonファイルを確認してください。"
  fi
  rc=0
  # コンテナの起動経過（Container ... Started の行）は出さず、stage.sh の出力だけを見せる。
  COMPOSE_PROGRESS=quiet ./stage.sh "$n" || rc=$?
  if [ "$rc" -ne 0 ]; then
    say "stage $n に失敗しました（終了コード ${rc}）。" >&2
    [ "$rc" -eq 2 ] && [ "$n" -gt 0 ] && say "Usage と出た場合は、stage.sh が段階 $n に対応していません。patches/0$n.patch を適用したか確認してください。" >&2
    [ -d .stage-lock ] && say "切替が動いていなければ ./lab.sh unlock で .stage-lock を削除し、./lab.sh resume を実行します。" >&2
    say "原因は ./lab.sh logs で確認できます。" >&2
    return "$rc"
  fi
}

cmd_resume() {
  stage=$(current_stage)
  [ -n "$stage" ] || die ".stage がありません。最初は ./lab.sh stage 0 です。"
  cmd_stage "$stage"
}

# ---------------------------------------------------------------- status / check
cmd_status() {
  stage=$(current_stage)
  say "Composeプロジェクト: $PROJECT"
  say "入口: $BASE"
  say "現在の段階 (.stage): ${stage:-未開始}"
  [ -d .stage-lock ] && say "注意: .stage-lock が残っています。切替が動いていなければ ./lab.sh unlock を実行します。"
  say "稼働中のサービス: $(running_services | tr '\n' ' ')"
  [ -n "$stage" ] || return 0
  if is_running gateway; then
    py_run labtool.py status "$stage"
  else
    say "入口が止まっています。./lab.sh resume で起動し直します。"
  fi
}

cmd_check() {
  stage=$(current_stage)
  [ -n "$stage" ] || die ".stage がありません。最初は ./lab.sh stage 0 です。"
  fail=0
  if is_running gateway; then
    py_run labtool.py check "$stage" || fail=1
  else
    say "FAIL: 入口(gateway)が動いていません。./lab.sh resume が必要です"
    fail=1
  fi
  if [ "$stage" -ge 3 ]; then
    if is_running legacy; then say "FAIL: 旧アプリ(legacy)がまだ動いています"; fail=1
    else say "PASS: 旧アプリ(legacy)は停止している"; fi
  else
    if is_running legacy; then say "PASS: 旧アプリ(legacy)は動いている（stage ${stage}）"
    else say "FAIL: 旧アプリ(legacy)が動いていません"; fail=1; fi
  fi
  if [ "$fail" -eq 0 ]; then say "== check: すべて PASS =="; else say "== check: FAIL があります =="; fi
  return "$fail"
}

# ---------------------------------------------------------------- order
cmd_order() {
  id=${1:-}
  qty=${2:-2}
  [ -n "$id" ] || die "使い方: ./lab.sh order <注文ID> [数量]（例: ./lab.sh order order-before）"
  case "$id" in *[!a-z0-9-]*) die "注文IDは小文字の英数字とハイフンだけです（48文字以内）。" ;; esac
  case "$qty" in ''|*[!0-9]*) die "数量は整数です。" ;; esac
  tmp=$(mktemp -d)
  rc=0
  curl -sS -D "$tmp/h" -o "$tmp/b" -H 'Content-Type: application/json' \
    -d "{\"orderId\":\"$id\",\"sku\":\"mug\",\"quantity\":$qty}" "$BASE/orders" || rc=$?
  if [ "$rc" -ne 0 ]; then
    rm -rf "$tmp"
    die "入口($BASE)に接続できません。./lab.sh status で起動を確認してください。"
  fi
  status_line=$(head -n 1 "$tmp/h" | tr -d '\r')
  code=$(printf '%s' "$status_line" | awk '{print $2}')
  say "POST /orders -> $status_line"
  cat "$tmp/b"; printf '\n'
  rm -rf "$tmp"
  case "$code" in 2*) ;; *) say "受付されませんでした。"; return 1 ;; esac
  start=$(date +%s)
  while :; do
    body=$(curl -sS "$BASE/orders/$id" || true)
    case "$body" in
      *'"status": "CONFIRMED"'*|*'"status": "CANCELLED"'*)
        say "GET /orders/$id -> $body  ($(( $(date +%s) - start )) 秒で確定)"
        break ;;
    esac
    if [ $(( $(date +%s) - start )) -ge 30 ]; then
      say "30秒待っても CONFIRMED / CANCELLED になりません。最後の応答: ${body:-なし}" >&2
      say "./lab.sh saga $id と ./lab.sh logs で原因を確認します。" >&2
      return 1
    fi
    sleep 1
  done
  say "GET /stock/mug -> $(curl -sS "$BASE/stock/mug")"
}

# ---------------------------------------------------------------- saga / db
cmd_saga() {
  id=${1:-}
  [ -n "$id" ] || die "使い方: ./lab.sh saga <注文ID>"
  case "$id" in *[!a-z0-9-]*) die "注文IDは小文字の英数字とハイフンだけです。" ;; esac
  stage=$(current_stage)
  [ -n "$stage" ] && [ "$stage" -ge 2 ] || die "Saga は段階2から使います（現在: ${stage:-未開始}）。"
  need_gateway
  py_run labtool.py saga "$stage" "$id"
}

# 読み取り専用のトランザクションで SELECT だけを実行する。
psql_select() {
  database=$1; shift
  say "-- $database: $*"
  dc exec -T -e PGOPTIONS='-c default_transaction_read_only=on' db \
    psql -U "$database" -d "$database" -c "$@"
}

cmd_db() {
  stage=$(current_stage)
  [ -n "$stage" ] || die ".stage がありません。最初は ./lab.sh stage 0 です。"
  is_running db || die "db が動いていません。./lab.sh resume で起動し直してください。"
  if [ "$stage" -ge 1 ]; then
    psql_select catalog 'SELECT sku, name FROM products ORDER BY sku'
  fi
  if [ "$stage" -ge 2 ]; then
    psql_select inventory 'SELECT sku, available FROM stock ORDER BY sku'
    psql_select inventory 'SELECT order_id, sku, quantity, released, attempts FROM reservations ORDER BY order_id'
  fi
  owner=legacy
  [ "$stage" -ge 3 ] && owner=orders
  if [ "$stage" -lt 2 ]; then
    psql_select legacy 'SELECT sku, available FROM stock ORDER BY sku'
    psql_select legacy 'SELECT order_id, sku, quantity, released, attempts FROM reservations ORDER BY order_id'
  fi
  psql_select "$owner" 'SELECT order_id, sku, quantity, status FROM orders ORDER BY order_id'
  if [ "$stage" -ge 2 ]; then
    psql_select "$owner" 'SELECT order_id, sku, quantity FROM intents ORDER BY order_id'
  fi
}

# ---------------------------------------------------------------- stop / logs / reset / unlock
cmd_stop() {
  dc stop
  say "停止しました。データは残っています。再開は ./lab.sh resume です。"
}

cmd_logs() {
  dc logs --tail=40 "$@"
}

cmd_reset() {
  if [ "${1:-}" != "--yes" ]; then
    say "コンテナ、ボリューム（DBのデータ）、.stage を削除します。.env と作業ファイルは残します。"
    say "実行する場合は ./lab.sh reset --yes を入力してください。"
    return 2
  fi
  dc down -v --remove-orphans
  rm -rf .stage .stage.next .stage-lock
  docker image rm "$PROJECT-app:local" >/dev/null 2>&1 || true
  say "削除しました。最初からやり直す場合は ./lab.sh stage 0 です。"
}

cmd_unlock() {
  if [ ! -d .stage-lock ]; then
    say ".stage-lock はありません。"
    return 0
  fi
  # stage.sh は .stage-lock/pid に自分のPIDを書く。そのプロセスが stage.sh として生きていれば削除しない。
  pid=$(cat .stage-lock/pid 2>/dev/null || true)
  if [ -n "$pid" ]; then
    if ps -p "$pid" -o command= 2>/dev/null | grep -q 'stage\.sh'; then
      die "切替が実行中です（PID ${pid}）。終わるまで待ってください。"
    fi
  elif ps -A -o command= 2>/dev/null | grep -E '(^|[ /])stage\.sh [0-3]$' >/dev/null; then
    # 古い版の stage.sh はPIDを書かない。実行中の stage.sh があれば待つ。
    die "stage.sh の切替が動いています。終わるまで待ってください。"
  fi
  rm -rf .stage-lock
  say ".stage-lock を削除しました。現在の段階: $(current_stage)"
  say "続けて ./lab.sh resume で、.stage の段階の状態に起動し直します。"
}

# ---------------------------------------------------------------- fault
fault_names_ok() {
  for c in $FAULT_CASES; do [ "$c" = "$1" ] && return 0; done
  return 1
}

# 障害検証の初期状態を作る。新しいプロジェクトで ステージ0〜3 を順に進め、
# 移行前の注文3件（在庫は 30 から 26）を登録する。
prepare_fresh() {
  say "== 新しいプロジェクトで ステージ0〜3 を準備します =="
  [ -f .env ] || cmd_setup
  if [ -n "$(dc ps -a -q 2>/dev/null)" ]; then
    die "このプロジェクトにはコンテナが残っています。新しいコピーを使うか ./lab.sh reset --yes を実行してください。"
  fi
  cmd_stage 0
  cmd_order order-before 2
  cmd_order order-before 2
  cmd_stage 1
  cmd_order catalog-stage 1
  cmd_stage 2
  cmd_order inventory-stage 1
  cmd_stage 3
  cmd_check
}

need_faults_py() {
  [ -f faults.py ] || die "faults.py がありません。03.patch を適用したステージ3、または demo/ec-migration で実行します。"
}

ensure_fault_mode() {
  set_env_value DEMO_FAULTS 1
  DEMO_FAULTS=1; export DEMO_FAULTS
  ok=1
  for svc in inventory orders; do
    value=$(dc exec -T "$svc" printenv DEMO_FAULTS 2>/dev/null | tr -d '\r' || true)
    [ "$value" = 1 ] || ok=0
  done
  if [ "$ok" -eq 0 ]; then
    say "障害注入(DEMO_FAULTS=1)を有効にするため inventory と orders を作り直します。"
    dc up -d --wait inventory orders
  fi
}

ensure_stage3() {
  stage=$(current_stage)
  if [ -z "$stage" ]; then
    DEMO_FAULTS=1; export DEMO_FAULTS
    [ -f .env ] || cmd_setup
    set_env_value DEMO_FAULTS 1
    prepare_fresh
  elif [ "$stage" != 3 ]; then
    die "障害ケースは段階3で実行します（現在: ${stage}）。./lab.sh stage 3 まで進めてください。"
  fi
}

run_fault_case() {
  name=$1; shift
  if [ "$name" = saga-restart ]; then
    before=$(curl -sS "$BASE/stock/mug" | sed -E 's/.*"available": *([0-9]+).*/\1/')
    py_run faults.py saga-restart-start "$@" || return 1
    say "-- Saga サーバーを SIGKILL で止め、起動し直します"
    dc kill -s SIGKILL saga
    dc start saga
    py_run faults.py saga-restart-finish --before "$before" "$@"
  else
    py_run faults.py "$name" "$@"
  fi
}

cmd_fault() {
  name=${1:-}
  fault_names_ok "$name" || die "使い方: ./lab.sh fault <ケース>（${FAULT_CASES}）"
  need_cmds
  need_faults_py
  ensure_stage3
  ensure_fault_mode
  run_fault_case "$name"
}

cmd_faults() {
  need_cmds
  need_faults_py
  stage=$(current_stage)
  if [ -z "$stage" ]; then
    ensure_stage3
  elif [ "$stage" != 3 ]; then
    die "faults は新しいプロジェクト、または段階3の初期状態で実行します（現在: ${stage}）。"
  fi
  ensure_fault_mode
  # すでに段階3なら、教材の初期状態（注文3件・在庫26）と一致しているときだけ進む。
  if ! py_run faults.py precondition; then
    die "このプロジェクトには別のデータがあります。期待値が変わるため faults は実行しません。新しいコピーを使うか ./lab.sh reset --yes のあと ./lab.sh faults を実行してください。個別なら ./lab.sh fault <ケース> で実行できます。"
  fi
  start=$(date +%s)
  pass=0; total=0
  for entry in normal:26 duplicate:24 insufficient-stock:24 fail-confirm:24 lost-response:24 saga-restart:22; do
    name=${entry%%:*}; expect=${entry##*:}
    total=$((total+1))
    if run_fault_case "$name" --expect-before "$expect"; then pass=$((pass+1)); fi
  done
  say "== faults: $pass/$total PASS（$(( $(date +%s) - start )) 秒） =="
  [ "$pass" -eq "$total" ] || return 1
  cmd_check
}

# ---------------------------------------------------------------- main
cmd=${1:-help}
[ $# -gt 0 ] && shift
case "$cmd" in
  help|-h|--help) usage ;;
  setup) cmd_setup ;;
  stage) cmd_stage "$@" ;;
  resume) need_cmds; cmd_resume ;;
  status) cmd_status ;;
  check) cmd_check ;;
  order) cmd_order "$@" ;;
  saga) cmd_saga "$@" ;;
  db) cmd_db ;;
  fault) cmd_fault "$@" ;;
  faults) cmd_faults ;;
  logs) cmd_logs "$@" ;;
  stop) cmd_stop ;;
  unlock) cmd_unlock ;;
  reset) cmd_reset "$@" ;;
  *) usage >&2; exit 2 ;;
esac
