#!/bin/bash
# Beyond the video: the primary dies before it copies a deposit. The position check then says yes to a replica
# that never got the money. Uses its own containers, and deletes them at the end. Run "docker compose down" first,
# because it needs the same port.
set -euo pipefail
cd "$(dirname "$0")"
export COMPOSE_PROJECT_NAME=read-your-writes-failover
JAR=$(mktemp)

sql() { docker compose exec -T "$1" psql -U postgres -tAc "$2"; }
step() { printf '\n=== %s\n' "$*"; }
fail() { echo "   FAILED: $*"; exit 1; }
trap 'docker compose down -v >/dev/null 2>&1; rm -f "$JAR"' EXIT

docker compose up -d --build --wait >/dev/null 2>&1 || fail "could not start. Is port 8080 in use?"
until curl -sf localhost:8080/status >/dev/null; do sleep 0.3; done

step "1. Replica B loses its connection to the primary. Then a user deposits \$100"
REPLICA=$(docker compose ps -q replica-b)
docker network disconnect "${COMPOSE_PROJECT_NAME}_default" "$REPLICA"
echo "   $(curl -s -c "$JAR" -X POST localhost:8080/deposit)"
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
