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
  0) ;;
  *) echo "Usage: ./stage.sh 0" >&2; exit 2 ;;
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
restore=0
rollback() {
  code=$?
  if [ "$restore" -eq 1 ]; then
    echo "Cutover interrupted. Restoring stage $current before accepting traffic." >&2
    DEMO_STAGE=$current
    dc up -d --wait legacy || true
    dc up -d --wait gateway || true
    rm -f .stage.next
  fi
  rm -rf .stage-lock
  exit "$code"
}
trap rollback EXIT
case "$stage" in
  0) dc up -d --wait --build legacy ;;
esac
# Record the checkpoint before restoring public writes. If gateway startup is interrupted,
# rerun the same stage to resume without copying or overwriting already migrated data.
printf '%s\n' "$stage" > .stage.next
mv .stage.next .stage
restore=0
dc up -d --wait gateway
echo "Stage $stage is ready at http://127.0.0.1:${EC_PORT:-18080}"
