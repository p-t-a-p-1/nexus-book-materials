#!/bin/sh
set -eu
cd "$(dirname "$0")"
# .env を読む。すでに設定済みの環境変数を優先する（docker compose も同じ .env を読む）。
if [ -f .env ]; then
  cr=$(printf '\r')
  while IFS='=' read -r key value; do
    case "$key" in ''|'#'*|*[!A-Za-z0-9_]*) continue ;; esac
    value=${value%"$cr"}
    eval "[ -n \"\${$key+x}\" ]" || export "$key=$value"
  done < .env
fi
stage=${1:-}
case "$stage" in
  0|1|2|3) ;;
  *) echo "Usage: ./stage.sh 0|1|2|3" >&2; exit 2 ;;
esac
if ! mkdir .stage-lock 2>/dev/null; then
  echo "Another transition is in progress, or a previous run was interrupted." >&2
  echo "If no ./lab.sh or ./stage.sh command is running, run: ./lab.sh unlock" >&2
  exit 1
fi
echo "$$" > .stage-lock/pid
trap 'rm -rf .stage-lock' EXIT
current=$(cat .stage 2>/dev/null || echo -1)
if [ "$stage" -ne "$current" ] && [ "$stage" -ne "$((current+1))" ]; then
  echo "Current stage is $current. Choose it or the next stage." >&2; exit 2
fi
dc() {
  route=legacy
  if [ "$DEMO_STAGE" -eq 3 ]; then route=final; fi
  SAGA_ROUTE=$route docker compose "$@"
}
export DEMO_STAGE=$stage
wait_saga() {
  dc exec -T "$1" python -c "$(cat <<'PY'
import time
from urllib.request import urlopen
for _ in range(45):
    try:
        urlopen("http://saga:12080/health", timeout=1).close()
        break
    except OSError:
        time.sleep(1)
else:
    raise SystemExit("Saga server did not become ready")
PY
)"
}
drain_sagas() {
  dc exec -T legacy python -c "$(cat <<'PY'
from common import connect, http
with connect("legacy") as db:
    intents = db.execute("SELECT order_id FROM intents").fetchall()
for row in intents:
    code, body = http("http://saga:12080", "/sagas/" + row["order_id"])
    if code != 200 or body.get("status") not in {"COMPLETED", "COMPENSATED"}:
        raise SystemExit(f"Finish order {row['order_id']} before cutover")
PY
)"
}
restore=0
rollback() {
  code=$?
  if [ "$restore" -eq 1 ]; then
    echo "Cutover interrupted. Restoring stage $current before accepting traffic." >&2
    DEMO_STAGE=$current
    if [ "$current" -lt 2 ]; then dc stop saga || true; fi
    dc up -d --wait legacy || true
    if [ "$current" -eq 2 ]; then
      dc up -d saga && wait_saga legacy || exit "$code"
    fi
    dc up -d --wait gateway || true
    rm -f .stage.next
  fi
  rm -rf .stage-lock
  exit "$code"
}
trap rollback EXIT
if [ "$stage" -gt "$current" ] && [ "$stage" -gt 0 ]; then
  dc stop gateway
  restore=1
  case "$stage" in
    1) target=catalog ;;
    2) target=inventory ;;
    3) target=orders; drain_sagas; dc stop saga ;;
  esac
  dc stop legacy
  dc up -d --wait "$target"
  dc exec -T "$target" python migrate.py "$stage"
fi
case "$stage" in
  0) dc up -d --wait --build legacy ;;
  1) dc up -d --wait legacy catalog ;;
  2) dc up -d --wait legacy catalog inventory; dc up -d saga; wait_saga legacy ;;
  3) dc up -d --wait catalog inventory orders; dc up -d saga; wait_saga orders; dc stop legacy ;;
esac
# Record the checkpoint before restoring public writes. If gateway startup is interrupted,
# rerun the same stage to resume without copying or overwriting already migrated data.
printf '%s\n' "$stage" > .stage.next
mv .stage.next .stage
restore=0
dc up -d --wait gateway
echo "Stage $stage is ready at http://127.0.0.1:${EC_PORT:-18080}"
