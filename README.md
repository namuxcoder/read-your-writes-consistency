Last Updated: 2026-12-25 14:54 UTC

# Read-your-writes demo: the bank balance

This demo follows the consistency video. A bank app has one primary and two async read replicas.
A user deposits $100 and refreshes. The app makes sure the user sees $100, not $0. If it cannot be
sure, it returns an error. A wrong balance is worse than an error, so the app chooses consistency.

For a step-by-step deep dive, with diagrams, the code for each step, and SQL and WAL evidence, read
[README.demo.md](README.demo.md).

## How it works

1. `POST /deposit` adds $100 on the primary. After the commit, the app reads `pg_current_wal_lsn()` and
   puts that position in a cookie. The browser (in the demo, a curl cookie jar) sends it back.
2. The app polls `pg_last_wal_replay_lsn()` on each replica every 50 ms.
3. `GET /balance` with a position cookie goes only to a replica whose replay position is at or past the
   cookie. The app takes turns between those replicas. If none has caught up, the primary answers.
4. If the primary must answer and the app cannot reach it, the app returns HTTP 503:
   "Can't confirm your latest balance. Try again."
5. A read with no cookie goes to any replica. That user never wrote, so there is nothing to miss.
6. `GET /balance?routing=naive` always reads replica-a and skips the check. It shows the problem.

A polled position can only be older than the real one, because replay only moves forward. So a slow poll
can send a read to the primary when a replica was ready. It cannot send a read to a replica that is behind.

The demo pauses WAL replay (`pg_wal_replay_pause()`) to hold a replica behind. On one machine the real
lag is a few milliseconds, too short to show by hand.

This covers only the user who wrote. When every user must see the latest balance, read from the primary.

| File | What it does |
|------|--------------|
| [compose.yml](compose.yml) | primary, replica-a, replica-b, app |
| [primary/init.sh](primary/init.sh) | Creates the replication role and the `accounts` table (user `ana`, balance 0) |
| [replica/replica.sh](replica/replica.sh) | `pg_basebackup -R` once, then runs as a hot standby |
| [app/app.py](app/app.py) | The app: deposit, balance, the position cookie and the 503 rule |
| [README.demo.md](README.demo.md) | The walk-through, one step per video stage. Raw output: [README.demo.capture.txt](README.demo.capture.txt) |
| [demo.sh](demo.sh) | The six steps. Each step checks its answer and the script exits 1 on a wrong answer |

## Environment

- iMac, Docker 29.8.2, image `postgres:17` (postgres (PostgreSQL) 17.12 (Debian 17.12-1.pgdg13+1))
- Run at 2026-12-25 13:56 UTC

## Run it

```bash
cd read-your-writes-consistency/demo
./demo.sh
docker compose down -v    # deletes the containers and the database
```

`demo.sh` restarts the primary and resumes both replicas when it ends, also when a step fails.
The init script runs only on an empty database. After a change to `primary/init.sh`, run
`docker compose down -v` first.

Try it by hand while the stack runs:

```bash
docker compose exec replica-a psql -U postgres -c "SELECT pg_wal_replay_pause()"
curl -s -c jar -X POST localhost:8080/deposit
curl -s -b jar localhost:8080/balance
curl -s -b jar 'localhost:8080/balance?routing=naive'
curl -s localhost:8080/status
docker compose exec replica-a psql -U postgres -c "SELECT pg_wal_replay_resume()"
```

## Result of the run

This run started from an empty database. Full output: [demo-output.txt](demo-output.txt).

```text
Start: primary, replica-a, replica-b, app. Set the balance to 0.
   GET /status -> HTTP 200 {"replay_lsn":{"replica-a":"0/40000F8","replica-b":"0/40000F8"}}

=== 1. Pause replica A only, so it falls behind
   OK: replica-a replay is paused

=== 2. Deposit $100. The app keeps the position in a cookie. Wait for replica B to catch up
   POST /deposit -> HTTP 200 {"deposited":100,"balance":100,"position":"0/4000168"}
   OK: HTTP 200 and .deposited == 100 and .balance == 100 and (.position | test("^[0-9A-F]+/[0-9A-F]+$"))
   OK: cookie position=0/4000168

=== 3. Refresh without the fix: replica A is behind and shows the old balance
   GET /balance?routing=naive -> HTTP 200 {"balance":0,"served_by":"replica-a","needed":"0/4000168","replay_lsn":{"replica-a":"0/40000F8","replica-b":"0/4000168"}}
   OK: HTTP 200 and .balance == 0 and .served_by == "replica-a"

=== 4. Refresh with the fix: replica A is skipped, replica B has caught up and answers
   GET /balance -> HTTP 200 {"balance":100,"served_by":"replica-b","needed":"0/4000168","replay_lsn":{"replica-a":"0/40000F8","replica-b":"0/4000168"}}
   OK: HTTP 200 and .balance == 100 and .served_by == "replica-b"

=== 5. Pause replica B too and deposit again: no replica has caught up, so the primary answers
   POST /deposit -> HTTP 200 {"deposited":100,"balance":200,"position":"0/40001D8"}
   OK: HTTP 200 and .balance == 200
   GET /balance -> HTTP 200 {"balance":200,"served_by":"primary","needed":"0/40001D8","replay_lsn":{"replica-a":"0/40000F8","replica-b":"0/4000168"}}
   OK: HTTP 200 and .balance == 200 and .served_by == "primary"

=== 6. Stop the primary: the app returns an error, not an old balance
   GET /balance -> HTTP 503 {"error":"Can't confirm your latest balance. Try again."}
   OK: HTTP 503 and .error == "Can't confirm your latest balance. Try again."

All six steps gave the expected answer.
```

| Step | Must see | Seen |
|------|----------|------|
| 1. Pause replica A | replica-a paused | paused |
| 2. Deposit $100 | A position | `0/4000168`, in the cookie |
| 3. Read without the fix | 0 | 0 from replica-a (at `0/40000F8`) |
| 4. Read with the fix | 100 from replica B | 100 from replica-b (at `0/4000168`) |
| 5. Pause B, deposit again, read | 200 from the primary | 200 from primary |
| 6. Stop the primary, read | HTTP 503 | HTTP 503 and the error text |

**Result: PASS.**

## Try to disprove it

1. Run `./demo.sh` two more times on the same stack. Result: both exit 0.
2. Change the expected balance in step 4 from 100 to 999 in a copy of the script, and run the copy.
   Result: exit 1 at step 4, with `FAILED: expected .balance == 999 and .served_by == "replica-b"`.
3. After that failure, check the stack. Result: the primary is up, and neither replica is paused.
   The next `./demo.sh` exits 0.

## Interview notes

- The app compares two positions. This is safe because a replica applies the WAL in order, so it holds
  every change up to its replay position and nothing after it.
- Compare the replay position, not the received position. A received change cannot be read until it is replayed.
- A replica that has reached the position can still answer while the primary is down. That is correct:
  it has the deposit.
- With shards, keep one position per shard. Positions from different primaries do not compare.
- Cosmos DB session tokens use the same idea.
