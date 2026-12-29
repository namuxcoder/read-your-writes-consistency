#!/bin/bash
# Play the consistency video's story, stage by stage: a $100 deposit, then a refresh.
# Each step checks its answer. The script stops with exit 1 on a wrong answer.
set -euo pipefail
cd "$(dirname "$0")"
export PORT=${PORT:-8080}  # to use another port: PORT=18080 ./demo.sh
API=http://localhost:$PORT
JAR=$(mktemp)    # the cookie jar, as a browser keeps it
OTHER=$(mktemp)  # a second browser

sql() { docker compose exec -T "$1" psql -U postgres -tAc "$2"; }
step() { printf '\n=== %s\n' "$*"; }
fail() { echo "   FAILED: $*"; exit 1; }
set -E; trap 'echo "   STOPPED at line $LINENO: $BASH_COMMAND"' ERR  # never stop without a reason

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

call() { # call <method> <path>: sets CODE and BODY
  local out
  out=$(curl -sS -b "$JAR" -c "$JAR" -X "$1" -w '\n%{http_code}' "$API$2")
  CODE=${out##*$'\n'}
  BODY=$(jq -c . <<<"${out%$'\n'*}")
  echo "   $1 $2 -> HTTP $CODE $BODY"
}

expect() { # expect <http code> <jq test on BODY>
  [ "$CODE" = "$1" ] || fail "expected HTTP $1, got HTTP $CODE"
  jq -e "$2" >/dev/null <<<"$BODY" || fail "expected $2"
  echo "   OK: HTTP $1 and $2"
}

position() { awk '$6 == "position" {print $7}' "$JAR"; }  # what the app remembers for this browser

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
  rm -f "$JAR" "$OTHER"
}
trap restore EXIT

step "Stage 1. The setup: one app, one primary, two replicas. The balance is \$0"
start
sql primary "UPDATE accounts SET balance = 0 WHERE user_id = 'ana'" >/dev/null
caught_up replica-a; caught_up replica-b
call GET /status
expect 200 '.replay_lsn["replica-a"] == .replay_lsn["replica-b"]'

step "Stage 2. The problem: replica A falls behind, a user deposits \$100, and the refresh says \$0"
sql replica-a "SELECT pg_wal_replay_pause()" >/dev/null
[ "$(sql replica-a "SELECT pg_is_wal_replay_paused()")" = t ] || fail "replica-a is not paused"
echo "   replica-a stopped applying changes"
call POST /deposit
expect 200 '.balance == 100'
DEPOSIT=$(position); [ -n "$DEPOSIT" ] || fail "no position cookie in the jar"
caught_up replica-b
call GET '/balance?routing=naive'
expect 200 '.balance == 0 and .served_by == "replica-a"'

step "Stage 3. The question: how do you guarantee users see their own deposits? Nothing to run"

step "Stage 4. The fix: the app remembers position $DEPOSIT, skips replica A, and reads replica B"
call GET /balance
expect 200 '.balance == 100 and .served_by == "replica-b"'

step "Stage 4, continued. Replica B falls behind too, so the primary answers"
sql replica-b "SELECT pg_wal_replay_pause()" >/dev/null
call POST /deposit
expect 200 '.balance == 200'
call GET /balance
expect 200 '.balance == 200 and .served_by == "primary"'

step "Stage 4, remember each read. Another device deposits \$100. Your balance must not go up and then down"
for r in replica-a replica-b; do sql "$r" "SELECT pg_wal_replay_resume()" >/dev/null; done
caught_up replica-a; caught_up replica-b
call GET /balance
sql replica-a "SELECT pg_wal_replay_pause()" >/dev/null
curl -sS -c "$OTHER" -X POST "$API/deposit" >/dev/null; echo "   another device deposits \$100"
caught_up replica-b
LAST=0
for _ in 1 2 3 4 5 6; do
  BODY=$(curl -sS -b "$JAR" -c "$JAR" "$API/balance"); NOW=$(jq .balance <<<"$BODY")
  echo "   GET /balance -> $(jq -c '[.served_by, .balance]' <<<"$BODY")"
  [ "$NOW" -ge "$LAST" ] || fail "the balance went from $LAST back to $NOW"
  LAST=$NOW
done
[ "$LAST" = 300 ] || fail "expected 300 at the end, got $LAST"
echo "   OK: the balance never went down"

step "Stage 5. The harder part: when servers can't reach each other, choose consistency or availability. Nothing to run"

step "Stage 6. Choosing consistency: no replica has caught up and the primary is down, so return an error"
sql replica-b "SELECT pg_wal_replay_pause()" >/dev/null
call POST /deposit
expect 200 '.balance == 400'
docker compose stop primary >/dev/null 2>&1
call GET /balance
expect 503 '.error == "Can'"'"'t confirm your latest balance. Try again."'

step "Stage 6, continued. The primary is still down, but replica B catches up, so it may answer"
sql replica-b "SELECT pg_wal_replay_resume()" >/dev/null; sleep 1
call GET /balance
expect 200 '.balance == 400 and .served_by == "replica-b"'

step "Stage 6, the limit. A user who never deposited can still get an old balance from replica A"
SEEN=""
for _ in 1 2; do # the app takes turns, so two reads reach both replicas
  BODY=$(curl -sS "$API/balance"); echo "   GET /balance, no cookie -> $(jq -c '[.served_by, .balance]' <<<"$BODY")"
  SEEN="$SEEN $(jq .balance <<<"$BODY")"
done
[[ $SEEN == *" 200"* && $SEEN == *" 400"* ]] || fail "expected one read of 200 and one of 400, got$SEEN"
echo "   OK: one old answer, one new answer"

printf '\nEvery stage gave the expected answer.\n'
