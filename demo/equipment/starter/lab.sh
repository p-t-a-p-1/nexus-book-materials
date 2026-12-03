#!/bin/sh
# 備品貸出ハンズオンの共通入口。必要なのは sh / curl / git / docker だけ。
# 使い方は ./lab.sh help
set -eu
cd "$(dirname "$0")"

LICENSE_FILE=scalardb/license.properties
NODE_CONFIG=scalardb/.node.generated.properties

load_env() {
  if [ -f .env ]; then
    set -a
    # shellcheck disable=SC1091
    . ./.env
    set +a
  fi
  EQUIPMENT_PORT=${EQUIPMENT_PORT:-18090}
  CATALOG_PORT=${CATALOG_PORT:-18091}
  LOAN_PORT=${LOAN_PORT:-18092}
  export EQUIPMENT_PORT CATALOG_PORT LOAN_PORT
}

dc() { docker compose "$@"; }
has_service() { dc config --services 2>/dev/null | grep -qx "$1"; }
say() { printf '%s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'USAGE'
使い方: ./lab.sh <コマンド>

  setup                   .env を作り、docker と ScalarDBライセンスファイルを確認する
  license                 scalardb/license.properties の有効期限を表示する
  start                   ビルドして起動する（今の段階にあるサービスだけ）
  status                  サービスの状態とURLを表示する
  check [catalog|loan|web|all]  動作確認。PASS/FAIL を表示し、失敗があれば終了コード1
  loan <備品ID> <借りる人> [貸出ID]   貸出を1件作る
  race <備品ID>           同じ備品へ同時に2件貸出して、1件だけ成功することを見る
  fault <備品ID>          貸出の途中で失敗させ、変更が取り消されることを見る
  db                      DBの中身を読み取り専用で表示する（ScalarDBの管理列つき）
  logs [サービス名]        ログを表示する
  stop                    止める（データは残る）
  resume                  ビルドせずに再開する
  reset --yes             コンテナとデータを削除する
USAGE
}

# ---- ライセンス ----------------------------------------------------------

# "2026-11-30T10:32:32.556+09:00[Asia/Tokyo]" を UNIX 秒へ。GNU date と BSD(macOS) date の両方に対応する
to_epoch() {
  ts=$(printf '%s' "$1" | sed 's/\[.*//; s/\.[0-9]*//')
  date -d "$ts" +%s 2>/dev/null && return 0
  date -j -f '%Y-%m-%dT%H:%M:%S%z' "$(printf '%s' "$ts" | sed 's/\([+-][0-9][0-9]\):\([0-9][0-9]\)$/\1\2/')" +%s 2>/dev/null
}

license_status() {
  if [ ! -f "$LICENSE_FILE" ]; then
    say "NG   $LICENSE_FILE がありません。"
    say "     scalardb/license.properties.example をコピーし、公式のトライアルキーを貼り付けてください。"
    say "     https://scalardb.scalar-labs.com/ja-jp/docs/latest/scalar-licensing/trial/"
    return 1
  fi
  expires=$(sed -n 's/.*"expiration_date_time" *: *"\([^"]*\)".*/\1/p' "$LICENSE_FILE" | head -n 1)
  if [ -z "$expires" ]; then
    say "NG   $LICENSE_FILE に expiration_date_time が見つかりません。プレースホルダーのままではありませんか。"
    return 1
  fi
  say "license file: $LICENSE_FILE"
  say "expiration_date_time: $expires"
  if ! grep -q 'licensing.license_check_cert_pem=-----BEGIN' "$LICENSE_FILE"; then
    say "NG   license_check_cert_pem の行が見つかりません。公式ページの2行を両方貼り付けてください。"
    return 1
  fi
  exp_epoch=$(to_epoch "$expires") || { say "WARN 期限を日時として読み取れませんでした。上の値を自分で確認してください。"; return 0; }
  now_epoch=$(date +%s)
  if [ "$exp_epoch" -le "$now_epoch" ]; then
    say "NG   期限切れです。公式ページのキーは定期的に更新されます。最新のキーを貼り直してください。"
    return 1
  fi
  say "OK   期限内です（あと約$(( (exp_epoch - now_epoch) / 86400 ))日）。"
}

# ---- 起動系 --------------------------------------------------------------

cmd_setup() {
  [ -f .env ] || { cp .env.example .env; say "created .env"; }
  command -v docker >/dev/null 2>&1 || die "docker が見つかりません。"
  dc version >/dev/null 2>&1 || die "docker compose が使えません。"
  say "docker: $(docker --version)"
  say "compose: $(dc version --short)"
  license_status || say "WARN ライセンスの準備ができるまで ./lab.sh start は使えません。"
}

stage_label() {
  if has_service web; then say "stage: 3 (catalog + loan + web)"
  elif has_service loan; then say "stage: 2 (catalog + loan)"
  elif has_service catalog; then say "stage: 1 (catalog)"
  else say "stage: 0 (ScalarDB Cluster + PostgreSQL のみ)"; fi
}

cmd_start() {
  [ -f .env ] || cp .env.example .env
  load_env
  if [ "${SCALARDB_MODE:-cluster}" != core ]; then
    if ! license_status; then
      # 開発者専用: サーバー側の検証だけを見たいとき LAB_ALLOW_EXPIRED_LICENSE=1 で続行できる。読者向けの手順には載せない
      [ "${LAB_ALLOW_EXPIRED_LICENSE:-}" = 1 ] && [ -f "$LICENSE_FILE" ] || die "ライセンスを確認してください。"
      say "WARN ライセンスの確認に失敗しましたが、LAB_ALLOW_EXPIRED_LICENSE=1 のため続行します。"
    fi
    # ノードの設定は「基本設定 + ライセンス2行」を結合して作る
    cat scalardb/node.properties "$LICENSE_FILE" > "$NODE_CONFIG"
    chmod 644 "$NODE_CONFIG"  # コンテナ内のユーザー(uid 201)が読めるようにする
  fi
  stage_label
  dc up -d --build --wait || { say "起動に失敗しました。./lab.sh logs scalardb で原因を確認してください。"; exit 1; }
  cmd_status
}

cmd_status() {
  load_env
  stage_label
  dc ps --format 'table {{.Service}}\t{{.State}}\t{{.Status}}\t{{.Ports}}'
  has_service catalog && say "catalog: http://127.0.0.1:$CATALOG_PORT/api/equipment"
  has_service loan && say "loan:    http://127.0.0.1:$LOAN_PORT/api/loans"
  has_service web && say "web:     http://127.0.0.1:$EQUIPMENT_PORT/"
  return 0
}

cmd_stop() { load_env; dc stop; }
cmd_resume() { load_env; dc up -d --wait && cmd_status; }
cmd_logs() { load_env; if [ $# -gt 0 ]; then dc logs --tail 80 "$1"; else dc logs --tail 40; fi; }

cmd_reset() {
  [ "${1:-}" = "--yes" ] || die "データがすべて消えます。実行するなら ./lab.sh reset --yes"
  load_env
  dc down -v
  rm -f "$NODE_CONFIG"
  say "reset done"
}

# ---- HTTP 部品 -----------------------------------------------------------

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# http METHOD URL [JSON] [追加ヘッダー]  結果は STATUS と BODY に入る
http() {
  : > "$TMP/body"
  if [ -n "${3:-}" ] && [ -n "${4:-}" ]; then
    STATUS=$(curl -s --max-time 60 -o "$TMP/body" -w '%{http_code}' -X "$1" -H 'Content-Type: application/json' -H "$4" -d "$3" "$2") || STATUS=000
  elif [ -n "${3:-}" ]; then
    STATUS=$(curl -s --max-time 60 -o "$TMP/body" -w '%{http_code}' -X "$1" -H 'Content-Type: application/json' -d "$3" "$2") || STATUS=000
  else
    STATUS=$(curl -s --max-time 60 -o "$TMP/body" -w '%{http_code}' -X "$1" "$2") || STATUS=000
  fi
  BODY=$(cat "$TMP/body")
}

short() { printf '%s' "$1" | tr '\n' ' ' | cut -c1-100; }
FAILS=0
pass() { say "PASS $1: $2"; }
fail() { say "FAIL $1: $2"; FAILS=$((FAILS + 1)); }
# expect 名前 期待ステータス 本文に含まれるべき文字列（省略可）
expect() {
  if [ "$STATUS" = "$2" ] && { [ -z "${3:-}" ] || printf '%s' "$BODY" | grep -qF -- "$3"; }; then
    pass "$1" "HTTP $STATUS $(short "$BODY")"
  else
    fail "$1" "HTTP $STATUS (期待 $2${3:+ / $3}) $(short "$BODY")"
  fi
}

CAT="http://127.0.0.1:${CATALOG_PORT:-18091}"
LOA="http://127.0.0.1:${LOAN_PORT:-18092}"

reset_data() {
  http POST "$CAT/internal/demo/reset"; [ "$STATUS" = 200 ] || die "カタログの初期化に失敗しました (HTTP $STATUS)"
  if has_service loan; then
    http POST "$LOA/internal/demo/reset"; [ "$STATUS" = 200 ] || die "貸出記録の初期化に失敗しました (HTTP $STATUS)"
  fi
}

new_loan_body() { printf '{"loanId":"%s","equipmentId":"%s","borrower":"%s"}' "$3" "$1" "$2"; }

# ---- check ---------------------------------------------------------------

check_catalog() {
  say "== catalog =="
  reset_data
  http GET "$CAT/health"; expect "catalog health" 200 '"ok"'
  http GET "$CAT/api/equipment"
  n=$(printf '%s' "$BODY" | grep -o '"id":' | wc -l | tr -d ' ')
  if [ "$STATUS" = 200 ] && [ "$n" = 3 ] && printf '%s' "$BODY" | grep -q '"id":"eq-01","name":"会議用マイク","category":"音響","status":"available"'; then
    pass "catalog normal" "HTTP 200, 3 items"
  else
    fail "catalog normal" "HTTP $STATUS items=$n $(short "$BODY")"
  fi
  http GET "$CAT/api/equipment?scenario=empty"; expect "catalog empty" 200
  [ "$BODY" = "[]" ] || fail "catalog empty body" "$(short "$BODY")"
  http GET "$CAT/api/equipment?scenario=error"; expect "catalog error" 503 '"equipment unavailable"'
  http GET "$CAT/api/equipment/eq-01"; expect "catalog detail eq-01" 200 '"status":"available"'
  http GET "$CAT/api/equipment/eq-99"; expect "catalog detail missing" 404
}

equipment_is() { # 備品ID 状態 貸出ID(null可)
  http GET "$CAT/api/equipment/$1"
  if [ "$STATUS" = 200 ] && printf '%s' "$BODY" | grep -qF "\"status\":\"$2\",\"currentLoanId\":$3"; then return 0; fi
  return 1
}

check_loan() {
  say "== loan =="
  reset_data
  http GET "$LOA/health"; expect "loan health" 200 '"ok"'

  http POST "$LOA/api/loans" "$(new_loan_body eq-01 山田 chk-normal)"; expect "loan normal" 201 '"loanId":"chk-normal"'
  if equipment_is eq-01 checked_out '"chk-normal"'; then pass "loan normal / equipment" "eq-01 は checked_out, currentLoanId=chk-normal"; else fail "loan normal / equipment" "$(short "$BODY")"; fi
  http GET "$LOA/api/loans/chk-normal"; expect "loan normal / record" 200 '"status":"ACTIVE"'

  http POST "$LOA/api/loans" "$(new_loan_body eq-01 佐藤 chk-dup)"; expect "loan duplicate" 409 '"already checked out"'
  if equipment_is eq-01 checked_out '"chk-normal"'; then pass "loan duplicate / equipment" "変更なし (currentLoanId=chk-normal)"; else fail "loan duplicate / equipment" "$(short "$BODY")"; fi
  http GET "$LOA/api/loans/chk-dup"; expect "loan duplicate / no record" 404

  http POST "$LOA/api/loans" "$(new_loan_body eq-03 山田 chk-fault)" 'X-Demo-Fault: after-catalog'; expect "loan fault after-catalog" 500 '"loan failed; rolled back"'
  if equipment_is eq-03 available null; then pass "loan fault / equipment" "eq-03 は available のまま"; else fail "loan fault / equipment" "$(short "$BODY")"; fi
  http GET "$LOA/api/loans/chk-fault"; expect "loan fault / no record" 404
  http POST "$LOA/api/loans" "$(new_loan_body eq-03 山田 chk-fault2)" 'X-Demo-Fault: after-insert'; expect "loan fault after-insert" 500 '"loan failed; rolled back"'
  if equipment_is eq-03 available null; then pass "loan fault2 / equipment" "eq-03 は available のまま"; else fail "loan fault2 / equipment" "$(short "$BODY")"; fi
  http GET "$LOA/api/loans/chk-fault2"; expect "loan fault2 / no record" 404

  race_run eq-03 chk
  if [ "$RACE_201" = 1 ] && [ "$RACE_409" = 1 ]; then pass "loan race" "同時2件 -> 201が1件、409が1件"; else fail "loan race" "201=$RACE_201 409=$RACE_409 その他=$RACE_OTHER"; fi
  http GET "$LOA/api/loans"
  n=$(printf '%s' "$BODY" | grep -o '"loanId":' | wc -l | tr -d ' ')
  if [ "$n" = 2 ]; then pass "loan records" "貸出記録は2件（chk-normal と競争の勝者）"; else fail "loan records" "$n 件 $(short "$BODY")"; fi
}

check_web() {
  say "== web =="
  W="http://127.0.0.1:$EQUIPMENT_PORT"
  http GET "$W/"; expect "web page" 200 '備品の貸出'
  http GET "$W/api/equipment"; expect "web proxy catalog" 200 '"eq-01"'
  http GET "$W/api/loans"; expect "web proxy loan" 200 '['
  http GET "$W/api/equipment?scenario=error"; expect "web proxy error" 503
  http GET "$W/internal/demo/reset"; expect "web hides internal" 404
}

cmd_check() {
  load_env
  CAT="http://127.0.0.1:$CATALOG_PORT"; LOA="http://127.0.0.1:$LOAN_PORT"
  target=${1:-all}
  if ! has_service catalog; then say "INFO: catalog がまだありません（stage 0）。先に catalog を作ってください。確認する対象がないため、ここで終了します。"; return 0; fi
  case "$target" in
    catalog) check_catalog ;;
    loan) has_service loan || die "loan がまだありません。"; check_loan ;;
    web) has_service web || die "web がまだありません。"; check_web ;;
    all)
      check_catalog
      if has_service loan; then check_loan; fi
      if has_service web; then check_web; fi
      reset_data
      ;;
    *) die "check の対象は catalog / loan / web / all です。" ;;
  esac
  if [ "$FAILS" -gt 0 ]; then say "RESULT: FAIL ($FAILS 件)"; exit 1; fi
  say "RESULT: PASS"
}

# ---- 手動操作 ------------------------------------------------------------

cmd_loan() {
  [ $# -ge 2 ] || die "使い方: ./lab.sh loan <備品ID> <借りる人> [貸出ID]"
  load_env; LOA="http://127.0.0.1:$LOAN_PORT"
  http POST "$LOA/api/loans" "$(new_loan_body "$1" "$2" "${3:-loan-$(date +%s)}")"
  say "HTTP $STATUS"; say "$BODY"
  case "$STATUS" in 201) return 0 ;; *) return 1 ;; esac
}

cmd_fault() {
  [ $# -ge 1 ] || die "使い方: ./lab.sh fault <備品ID>"
  load_env; CAT="http://127.0.0.1:$CATALOG_PORT"; LOA="http://127.0.0.1:$LOAN_PORT"
  id="fault-$(date +%s)"
  say "貸出の途中（カタログ更新のあと）で失敗させます。"
  http POST "$LOA/api/loans" "$(new_loan_body "$1" 山田 "$id")" 'X-Demo-Fault: after-catalog'
  say "loan:      HTTP $STATUS $BODY"
  http GET "$CAT/api/equipment/$1"; say "equipment: HTTP $STATUS $BODY"
  http GET "$LOA/api/loans/$id"; say "loan record: HTTP $STATUS $BODY"
}

# race_run 備品ID 接頭辞: 2件を同時に投げて RACE_201 / RACE_409 / RACE_OTHER を数える
race_run() {
  rid="$2-$(date +%s)"
  for who in a b; do
    (
      s=$(curl -s --max-time 60 -o "$TMP/race-$who.body" -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
        -d "$(new_loan_body "$1" "利用者$who" "$rid-$who")" "$LOA/api/loans") || s=000
      printf '%s' "$s" > "$TMP/race-$who.status"
    ) &
  done
  wait
  RACE_201=0; RACE_409=0; RACE_OTHER=0
  for who in a b; do
    case "$(cat "$TMP/race-$who.status")" in
      201) RACE_201=$((RACE_201 + 1)) ;;
      409) RACE_409=$((RACE_409 + 1)) ;;
      *) RACE_OTHER=$((RACE_OTHER + 1)) ;;
    esac
  done
}

cmd_race() {
  [ $# -ge 1 ] || die "使い方: ./lab.sh race <備品ID>"
  load_env; LOA="http://127.0.0.1:$LOAN_PORT"
  race_run "$1" race
  for who in a b; do say "request $who: HTTP $(cat "$TMP/race-$who.status") $(cat "$TMP/race-$who.body")"; done
  say "201: $RACE_201 件 / 409: $RACE_409 件 / その他: $RACE_OTHER 件"
  [ "$RACE_201" = 1 ] || { say "成功が1件ではありません。備品がすでに貸出中だった可能性があります。"; return 1; }
}

cmd_db() {
  load_env
  psql_run() { dc exec -T -e PGOPTIONS='-c default_transaction_read_only=on' db psql -U postgres -X -c "$1"; }
  say "-- catalog.equipment (tx_state: 3=COMMITTED, tx_id は先頭8文字)"
  psql_run "SELECT equipment_id, status, current_loan_id, tx_state, left(tx_id, 8) AS tx_id FROM catalog.equipment ORDER BY 1"
  if has_service loan; then
    say "-- loan.loans"
    psql_run "SELECT loan_id, equipment_id, status, tx_state, left(tx_id, 8) AS tx_id FROM loan.loans ORDER BY 1"
  fi
  say "-- coordinator.state (コミット結果の記録。tx_state 3=COMMITTED, 4=ABORTED)"
  psql_run "SELECT tx_state, count(*) FROM coordinator.state GROUP BY 1 ORDER BY 1"
}

cmd=${1:-help}
[ $# -gt 0 ] && shift
case "$cmd" in
  help|-h|--help) usage ;;
  setup) cmd_setup ;;
  license) license_status ;;
  start) cmd_start ;;
  status) cmd_status ;;
  check) cmd_check "$@" ;;
  loan) cmd_loan "$@" ;;
  race) cmd_race "$@" ;;
  fault) cmd_fault "$@" ;;
  db) cmd_db ;;
  logs) cmd_logs "$@" ;;
  stop) cmd_stop ;;
  resume) cmd_resume ;;
  reset) cmd_reset "$@" ;;
  *) usage; exit 2 ;;
esac
