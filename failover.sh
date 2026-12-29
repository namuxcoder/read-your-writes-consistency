#!/bin/bash
# Beyond the video: the primary dies before it copies a deposit. The position check then says yes to a replica
# that never got the money. Uses its own containers, and deletes them at the end. Run "docker compose down" first,
# because it needs the same port.
set -euo pipefail
cd "$(dirname "$0")"
export COMPOSE_PROJECT_NAME=read-your-writes-failover
export PORT=${PORT:-8080}  # to use another port: PORT=18080 ./failover.sh
API=http://localhost:$PORT
JAR=$(mktemp)

sql() { docker compose exec -T "$1" psql -U postgres -tAc "$2"; }
step() { printf '\n=== %s\n' "$*"; }
fail() { echo "   FAILED: $*"; exit 1; }
set -E; trap 'echo "   STOPPED at line $LINENO: $BASH_COMMAND"' ERR

start() { # build and start everything. If that fails, say why
  local log; log=$(mktemp)
  echo "   Starting the containers. The first time can take a few minutes"
  if ! docker compose up -d --build --wait >"$log" 2>&1; then
    tail -5 "$log" | sed 's/^/   /'
    grep -qE 'port is already allocated|address already in use' "$log" &&
      echo "   Another program uses port $PORT. Stop it, or pick another port: PORT=18080 $0"
    rm -f "$log"; fail "the containers did not start"
  fi
  rm -f "$log"
  # After a port clash, Docker can start the app without its port. Then another program would answer us.
  docker compose port app 8080 >/dev/null 2>&1 ||
    fail "another program uses port $PORT. Stop it, or pick another port: PORT=18080 $0"
  for _ in $(seq 60); do curl -sf "$API/status" >/dev/null && return; sleep 0.5; done
  docker compose logs --tail 5 app; fail "the app does not answer on $API"
}
trap 'docker compose down -v >/dev/null 2>&1; rm -f "$JAR"' EXIT

start

step "1. Replica B loses its connection to the primary. Then a user deposits \$100"
REPLICA=$(docker compose ps -q replica-b)
docker network disconnect "${COMPOSE_PROJECT_NAME}_default" "$REPLICA"
echo "   $(curl -sS -c "$JAR" -X POST "$API/deposit")"
POSITION=$(awk '$6 == "position" {print $7}' "$JAR")

step "2. The primary dies, and replica B is promoted to be the new primary"
docker compose kill primary >/dev/null 2>&1
[ "$(sql replica-b "SELECT pg_promote()")" = t ] || fail "replica-b was not promoted"
sql replica-b "CREATE TABLE other_work AS SELECT generate_series(1, 1000)" >/dev/null # new writes move its log forward

step "3. Compare positions, as the app does"
RESULT=$(sql replica-b "SELECT pg_current_wal_lsn() || ' >= $POSITION is ' || (pg_current_wal_lsn() >= '$POSITION') FROM accounts")
BALANCE=$(sql replica-b "SELECT balance FROM accounts")
TIMELINE=$(sql replica-b "SELECT ('x' || left(pg_walfile_name(pg_current_wal_lsn()), 8))::bit(32)::int")
echo "   $RESULT, but the balance is \$$BALANCE"
echo "   The deposit was written on timeline 1. This server is on timeline $TIMELINE"
[[ $RESULT == *"is true" && $BALANCE = 0 && $TIMELINE = 2 ]] || fail "expected a yes, a balance of 0 and timeline 2"

printf '\nThe check passed, and the deposit is gone.\n'
