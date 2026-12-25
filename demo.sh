#!/bin/bash
# Play the consistency video's story: a $100 deposit, then a refresh.
# Each step checks its answer. The script stops with exit 1 on a wrong answer.
set -euo pipefail
cd "$(dirname "$0")"
API=http://localhost:8080
JAR=$(mktemp)  # the cookie jar, as a browser keeps it

sql() { docker compose exec -T "$1" psql -U postgres -tAc "$2"; }
step() { printf '\n=== %s\n' "$*"; }
fail() { echo "   FAILED: $*"; exit 1; }

call() { # call <method> <path>: sets CODE and BODY
  local out
  out=$(curl -s -b "$JAR" -c "$JAR" -X "$1" -w '\n%{http_code}' "$API$2")
  CODE=${out##*$'\n'}
  BODY=$(jq -c . <<<"${out%$'\n'*}")
  echo "   $1 $2 -> HTTP $CODE $BODY"
}

expect() { # expect <http code> <jq test on BODY>
  [ "$CODE" = "$1" ] || fail "expected HTTP $1, got HTTP $CODE"
  jq -e "$2" >/dev/null <<<"$BODY" || fail "expected $2"
  echo "   OK: HTTP $1 and $2"
}

caught_up() { # caught_up <replica>: wait until it has replayed everything on the primary
  local p; p=$(sql primary "SELECT pg_current_wal_lsn()")
  for _ in $(seq 50); do
    [ "$(sql "$1" "SELECT pg_last_wal_replay_lsn() >= '$p'")" = t ] && { sleep 0.3; return; }  # 0.3 s: 6 app polls
    sleep 0.2
  done
  fail "$1 did not catch up to $p"
}

restore() { # on any exit: primary up, both replicas replaying, no cookie jar
  docker compose start primary >/dev/null 2>&1 || true
  for r in replica-a replica-b; do sql "$r" "SELECT pg_wal_replay_resume()" >/dev/null 2>&1 || true; done
  rm -f "$JAR"
}
trap restore EXIT

echo "Start: primary, replica-a, replica-b, app. Set the balance to 0."
docker compose up -d --build --wait >/dev/null 2>&1
until curl -sf "$API/status" >/dev/null; do sleep 0.5; done
sql primary "UPDATE accounts SET balance = 0 WHERE user_id = 'ana'" >/dev/null
caught_up replica-a; caught_up replica-b
call GET /status

step "1. Pause replica A only, so it falls behind"
sql replica-a "SELECT pg_wal_replay_pause()" >/dev/null
[ "$(sql replica-a "SELECT pg_is_wal_replay_paused()")" = t ] || fail "replica-a is not paused"
echo "   OK: replica-a replay is paused"

step "2. Deposit \$100. The app keeps the position in a cookie. Wait for replica B to catch up"
call POST /deposit
expect 200 '.deposited == 100 and .balance == 100 and (.position | test("^[0-9A-F]+/[0-9A-F]+$"))'
grep -q 'position' "$JAR" || fail "no position cookie in the jar"
echo "   OK: cookie position=$(awk '$6 == "position" {print $7}' "$JAR")"
caught_up replica-b

step "3. Refresh without the fix: replica A is behind and shows the old balance"
call GET '/balance?routing=naive'
expect 200 '.balance == 0 and .served_by == "replica-a"'

step "4. Refresh with the fix: replica A is skipped, replica B has caught up and answers"
call GET /balance
expect 200 '.balance == 100 and .served_by == "replica-b"'

step "5. Pause replica B too and deposit again: no replica has caught up, so the primary answers"
sql replica-b "SELECT pg_wal_replay_pause()" >/dev/null
call POST /deposit
expect 200 '.balance == 200'
call GET /balance
expect 200 '.balance == 200 and .served_by == "primary"'

step "6. Stop the primary: the app returns an error, not an old balance"
docker compose stop primary >/dev/null 2>&1
call GET /balance
expect 503 '.error == "Can'"'"'t confirm your latest balance. Try again."'

printf '\nAll six steps gave the expected answer.\n'
