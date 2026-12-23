#!/bin/bash
# Walk through read-your-writes routing. Pausing WAL replay on a replica
# freezes its lag, so each step gives the same result on every run.
set -euo pipefail
cd "$(dirname "$0")"
API=http://localhost:8080
sql() { docker compose exec -T "$1" psql -U postgres -tAc "$2" >/dev/null; }
step() { printf '\n=== %s\n' "$*"; }
get() { # get <id> [token] [naive]
  local hdr=() q=""
  [ -n "${2:-}" ] && hdr=(-H "X-Consistency-Token: $2")
  [ -n "${3:-}" ] && q="?routing=naive"
  curl -s ${hdr[@]+"${hdr[@]}"} "$API/orders/$1$q" | jq -c '{served_by, found: (.order != null), replay_lsn}'
}

step "1. Start primary, replica-a, replica-b, router"
docker compose up -d --build --wait >/dev/null 2>&1
until curl -sf "$API/status" >/dev/null; do sleep 0.5; done
curl -s "$API/status" | jq -c .

step "2. Pause WAL replay on both replicas (simulates replica lag)"
sql replica-a "SELECT pg_wal_replay_pause()"
sql replica-b "SELECT pg_wal_replay_pause()"
sleep 0.2

step "3. POST an order. The primary returns its WAL position as the token"
RESP=$(curl -s -H 'Content-Type: application/json' -d '{"customer_id":123,"item":"order 42"}' "$API/orders")
ID=$(jq -r .id <<<"$RESP")
TOKEN=$(jq -r .token <<<"$RESP")
echo "order id=$ID token=$TOKEN"

step "4. Naive read (round robin, no token): stale, the replica does not have the order"
get "$ID" "" naive

step "5. Read with the token: no replica is at the token, so the router uses the primary"
get "$ID" "$TOKEN"

step "6. Resume replica-b only. Read with the token: replica-b qualifies, replica-a does not"
sql replica-b "SELECT pg_wal_replay_resume()"
sleep 0.3
for _ in 1 2 3; do get "$ID" "$TOKEN"; done

step "7. Resume replica-a. Reads with the token now round robin over both replicas"
sql replica-a "SELECT pg_wal_replay_resume()"
sleep 0.3
for _ in 1 2 3 4; do get "$ID" "$TOKEN"; done

step "8. Read without a token (a session that never wrote): any replica"
get "$ID"

printf '\nDone. Clean up with: docker compose down -v\n'
