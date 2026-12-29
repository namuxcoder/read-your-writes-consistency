Last Updated: 2026-12-29 04:51 UTC

> This is the earlier walk-through. It describes the demo as it was in commit `145f068`, before the README, the
> demo and the video were lined up. Start with [README.md](README.md). Code excerpts and line numbers here are from
> that older version. The folder was called `demo` then, so the captured container and image names start with `demo-`.

# Read-your-writes, step by step

This walk-through follows the consistency video, one stage at a time. Each step has three layers:

1. A diagram of the request path, with the real WAL positions from this run.
2. The code in [`app/app.py`](app/app.py) that runs for that step.
3. The bash and SQL commands that show the same thing from inside PostgreSQL, with their real output.

Every output block below is from one run on the date at the top. You can download this folder and run each
command yourself. Your WAL positions will be different. The balances, the node that answers, and the
HTTP codes will be the same.

The second goal is the interview question "how would you implement it?". Each step names the pattern it
shows and ends with a short answer you can say. All the answers together are in
[How to answer the interview question](#how-to-answer-the-interview-question).

There are no screenshots. The demo has no UI. The evidence is the HTTP responses, the SQL output and the
WAL records.

## Contents

- [The video's stages and the demo's steps](#the-videos-stages-and-the-demos-steps)
- [Architecture](#architecture)
- [Docker images in use](#docker-images-in-use)
- [Files](#files)
- [Before you start](#before-you-start)
- [Setup: one primary, two replicas](#setup-one-primary-two-replicas)
- [Step 1. Pause replica A](#step-1-pause-replica-a)
- [Step 2. Deposit $100](#step-2-deposit-100)
- [Step 3. Refresh without the fix: $0](#step-3-refresh-without-the-fix-0)
- [Step 4. Refresh with the fix: $100 from replica B](#step-4-refresh-with-the-fix-100-from-replica-b)
- [Step 5. No replica has caught up: the primary answers](#step-5-no-replica-has-caught-up-the-primary-answers)
- [Step 6. The primary is down: an error, not an old balance](#step-6-the-primary-is-down-an-error-not-an-old-balance)
- [Step 7. Restore, and run the automated check](#step-7-restore-and-run-the-automated-check)
- [Verdict](#verdict)
- [How to answer the interview question](#how-to-answer-the-interview-question)

## The video's stages and the demo's steps

| Video stage | What the video says | Demo step |
|---|---|---|
| 1. Ask what type of system it is | A bank: a wrong balance is worse than an error, so choose consistency | The rule in step 6 |
| 2. The architecture | One app, one primary, two read replicas. The replicas run a little behind | Setup |
| 3. The problem | Deposit $100, refresh, see $0 | Steps 1, 2, 3 |
| 4. The fix | The app remembers the write's log position. It skips a replica that is behind and uses one that has caught up, else the primary | Steps 4, 5 |
| 5. The consistency choice | If the primary is needed and cannot be reached, return an error | Step 6 |
| 6. The scope | This covers only the user who wrote. Others can see an older value | Step 5, last check |

## Architecture

```text
                     you: curl + a cookie jar (the browser)
                                  │
                                  │ HTTP :8080   POST /deposit   GET /balance
                                  ▼
                 ┌──────────────────────────────────┐
                 │ app            (app/app.py)      │
                 │  - keeps your position in a      │
                 │    cookie                        │
                 │  - polls each replica's replay   │
                 │    position every 50 ms          │
                 └───┬──────────────┬───────────┬───┘
       writes, and   │              │ reads     │ reads
       reads when no │              │           │
       replica is    ▼              ▼           ▼
       ready   ┌───────────┐  ┌───────────┐  ┌───────────┐
               │  primary  │  │ replica-a │  │ replica-b │
               │  (writes) │  │ (reads)   │  │ (reads)   │
               └─────┬─────┘  └─────▲─────┘  └─────▲─────┘
                     │              │              │
                     └──── WAL stream, async ──────┘
                           (pg_basebackup -R, hot standby)
```

| Part | Pattern | How this demo does it |
|---|---|---|
| primary | Leader-follower replication (one leader) | Takes every write. Streams its WAL to both replicas |
| replica-a, replica-b | Async read replicas (hot standby) | Clone the primary with `pg_basebackup -R`, then replay its WAL in order |
| app | Read-your-writes routing | Remembers your write's WAL position. Reads only from a replica at or past it |
| cookie | Consistency token (session token) | `position=<LSN>`, set by the app on each deposit, sent back by the browser |
| 503 | Fail closed (consistency over availability) | No safe node can answer, so the app returns an error |

The WAL position is a log sequence number (LSN), such as `0/4000168`. It is a byte offset in the primary's
write-ahead log, so it only grows. A replica applies the log in order. So a replica whose replay position is
at or past your LSN has your write. A replica behind it does not.

## Docker images in use

Commit under test: `52ca354`.

```bash
docker compose images
```

```text
CONTAINER           REPOSITORY          TAG                 PLATFORM            IMAGE ID            SIZE                CREATED
demo-app-1          demo-app            latest              linux/amd64         a2155723403f        141MB               58 minutes ago
demo-primary-1      postgres            17                  linux/amd64         4b444e65387d        471MB               6 days ago
demo-replica-a-1    postgres            17                  linux/amd64         4b444e65387d        471MB               6 days ago
demo-replica-b-1    postgres            17                  linux/amd64         4b444e65387d        471MB               6 days ago
# exit 0
```

```bash
docker image inspect --format '{{index .RepoTags 0}}  {{index .RepoDigests 0}}' postgres:17
grep FROM app/Dockerfile
docker image inspect --format 'demo-app:latest  {{.Id}}  built {{.Created}}' demo-app
docker compose exec -T app python -c "import psycopg, sys; print('python', sys.version.split()[0], 'psycopg', psycopg.__version__)"
docker compose exec -T primary postgres --version
```

```text
postgres:17  postgres@sha256:00bac32e99d4924150fa2a55aa5ae7ef0cea493b04f9484af55219ca20152a57
FROM python:3.13-slim
demo-app:latest  sha256:a2155723403f63a9fc60ead609ee0ada0725d9565148772e9feecb4bdcc6a3eb  built 2026-12-25T07:55:29.052161228-06:00
python 3.13.18 psycopg 3.2.13
postgres (PostgreSQL) 17.12 (Debian 17.12-1.pgdg13+1)
# exit 0
```

The `demo-app` image is built from [`app/Dockerfile`](app/Dockerfile): `python:3.13-slim` plus `psycopg[binary]` 3.2.

## Files

| Path | What it does | Used in |
|---|---|---|
| [`compose.yml`](compose.yml) | The four services: `primary`, `replica-a`, `replica-b`, `app`. Port 8080 | Setup |
| [`primary/init.sh`](primary/init.sh) | On an empty database only: creates the `replicator` role, the `accounts` table, and user `ana` at balance 0 | Setup |
| [`replica/replica.sh`](replica/replica.sh) | First start: `pg_basebackup -R` clones the primary and writes `standby.signal`. Then runs `postgres` as a hot standby | Setup |
| [`app/app.py`](app/app.py) | The app: `POST /deposit`, `GET /balance`, `GET /status`, the cookie, the routing rule, the 503 | Steps 2 to 6 |
| [`app/Dockerfile`](app/Dockerfile) | Builds the app image | Setup |
| [`demo.sh`](demo.sh) | The automated version of steps 1 to 6. Exits 1 on a wrong answer | Step 7 |
| `README.demo.md` | This walk-through | |
| [`README.demo.capture.txt`](README.demo.capture.txt) | The raw output of every command in this walk-through, unedited | |

## Before you start

You need Docker with Compose v2, `bash`, `curl` and `jq`. Port 8080 must be free.

1. Go to the demo folder.
2. Make a cookie jar. It keeps the position cookie between commands, as a browser does.
3. Paste the helper functions into the same shell. They only read state, except `caught_up`, which waits.

```bash
cd read-your-writes-consistency
JAR=$(mktemp)
sql()   { docker compose exec -T "$1" psql -U postgres -tAc "$2"; }
pos()   { awk '$6 == "position" {print $7}' "$JAR"; }   # the position cookie the app set
state() { # balance and WAL position on each node
  echo "node      | balance | WAL position | replay paused"
  for n in primary replica-a replica-b; do
    docker compose exec -T "$n" psql -U postgres -tA -F ' | ' -c "
      SELECT rpad('$n', 9), balance,
             CASE WHEN pg_is_in_recovery() THEN pg_last_wal_replay_lsn()::text ELSE pg_current_wal_lsn()::text END,
             CASE WHEN pg_is_in_recovery() THEN pg_is_wal_replay_paused()::text ELSE '-' END
      FROM accounts WHERE user_id = 'ana'" 2>/dev/null || echo "$(printf '%-9s' "$n") | stopped"
  done
}
repl() { # the primary's view of each replica: sent vs replayed
  local ips="" r
  for r in replica-a replica-b; do
    ips="$ips $(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$(docker compose ps -q "$r")")=$r"
  done
  echo "replica   | state     | sent_lsn  | replay_lsn | bytes_behind"
  sql primary "SELECT client_addr, state, sent_lsn, replay_lsn, pg_wal_lsn_diff(sent_lsn, replay_lsn)
               FROM pg_stat_replication" |
    awk -F'|' -v ips="$ips" '
      BEGIN { n = split(ips, a, " "); for (i = 1; i <= n; i++) { split(a[i], kv, "="); name[kv[1]] = kv[2] } }
      { printf "%-9s | %-9s | %-9s | %-10s | %s\n", name[$1], $2, $3, $4, $5 }' | sort
}
caught_up() { # wait until a replica has replayed everything on the primary
  local p; p=$(sql primary "SELECT pg_current_wal_lsn()")
  until [ "$(sql "$1" "SELECT pg_last_wal_replay_lsn() >= '$p'")" = t ]; do sleep 0.2; done
  sleep 0.3   # let the app's 50 ms poll see it
  echo "$1 has replayed up to $p or later"
}
```

| Helper | What it shows |
|---|---|
| `sql <node> <query>` | Runs one query on `primary`, `replica-a` or `replica-b` |
| `pos` | The position cookie that the app set in the jar |
| `state` | On each node: the balance, the WAL position (replay position on a replica), and whether replay is paused |
| `repl` | The primary's view from `pg_stat_replication`: what it sent to each replica and what each replica replayed |
| `caught_up <replica>` | Waits until that replica has replayed everything on the primary |

## Setup: one primary, two replicas

Video stage 2. Pattern: leader-follower replication, async.

1. Start the four containers. `--wait` returns when the health checks pass.
2. Set the balance to 0, and wait for both replicas to replay that change.
3. Look at the state of each node and at the primary's replication view.

```bash
docker compose up -d --build --wait >/dev/null 2>&1
docker compose ps --format 'table {{.Service}}\t{{.Image}}\t{{.Status}}'
```

```text
SERVICE     IMAGE         STATUS
app         demo-app      Up 58 minutes
primary     postgres:17   Up 19 seconds (healthy)
replica-a   postgres:17   Up 41 seconds (healthy)
replica-b   postgres:17   Up 41 seconds (healthy)
# exit 0
```

```bash
rm -f "$JAR"
sql primary "UPDATE accounts SET balance = 0 WHERE user_id = 'ana'"
caught_up replica-a
caught_up replica-b
state
```

```text
UPDATE 1
replica-a has replayed up to 0/4045900 or later
replica-b has replayed up to 0/4045900 or later
node      | balance | WAL position | replay paused
primary   | 0 | 0/4045900 | -
replica-a | 0 | 0/4045900 | false
replica-b | 0 | 0/4045900 | false
# exit 0
```

```bash
repl
```

```text
replica   | state     | sent_lsn  | replay_lsn | bytes_behind
replica-a | streaming | 0/4045900 | 0/4045900  | 0
replica-b | streaming | 0/4045900 | 0/4045900  | 0
# exit 0
```

All three nodes show balance 0 at the same WAL position. Both replicas stream from the primary and are 0 bytes behind.

> **Say it in the interview:** "One primary takes all writes. The read replicas use async streaming
> replication. They replay the primary's WAL in order, so each replica holds a prefix of the log."

## Step 1. Pause replica A

Video stage 3, setup for the problem. Real lag on one machine is a few milliseconds, too short to see.
So the demo holds replica A behind on purpose.

1. Pause WAL replay on replica A. It still receives WAL from the primary. It stops applying it.
2. Check the state.

```text
  primary  ──── WAL ────▶  replica-a   REPLAY PAUSED at 0/4045900
           ──── WAL ────▶  replica-b   replaying
```

```bash
sql replica-a "SELECT pg_wal_replay_pause()" >/dev/null
sql replica-a "SELECT pg_is_wal_replay_paused()"
```

```text
t
# exit 0
```

```bash
state
```

```text
node      | balance | WAL position | replay paused
primary   | 0 | 0/4045900 | -
replica-a | 0 | 0/4045900 | true
replica-b | 0 | 0/4045900 | false
# exit 0
```

`t` means paused. Replica A stays at `0/4045900` until the demo resumes it.

**Result: PASS.** Replica A replay is paused.

## Step 2. Deposit $100

Video stage 3, the write. Pattern: consistency token.

1. Send `POST /deposit`. The app adds $100 on the primary and commits.
2. After the commit, the app reads the primary's WAL position. It returns it in the body and in a cookie.
3. Read the WAL records that the deposit wrote, with `pg_waldump`.
4. Wait for replica B to replay the deposit. Replica A is paused, so it does not.
5. Compare what each replica received with what it replayed.

```text
  you ──POST /deposit──▶ app ──UPDATE … +100, COMMIT──▶ primary   WAL now at 0/4045970
  you ◀──200, Set-Cookie: position=0/4045970──── app

  primary ── WAL to 0/4045970 ──▶ replica-a   received, NOT replayed (still at 0/4045900): balance 0
          ── WAL to 0/4045970 ──▶ replica-b   received and replayed:                  balance 100
```

The code:

[`app/app.py:95-109`](app/app.py#L95-L109) `Handler.do_POST`

```python
    def do_POST(self) -> None:
        if self.path != "/deposit":
            return self.reply(404, {"error": "use POST /deposit or GET /balance"})

        def action():
            with connect(PRIMARY_DSN) as conn:
                balance = conn.execute(
                    "UPDATE accounts SET balance = balance + 100 WHERE user_id = %s RETURNING balance",
                    (USER,)).fetchone()[0]
                conn.commit()
                # After a synchronous commit, the WAL write position is at or past the commit record.
                position = conn.execute("SELECT pg_current_wal_lsn()::text").fetchone()[0]
            self.reply(200, {"deposited": 100, "balance": balance, "position": position}, position)

        self.handle_request(action)
```

[`app/app.py:75-83`](app/app.py#L75-L83) `Handler.reply`

```python
    def reply(self, code: int, body: dict, position: str | None = None) -> None:
        data = json.dumps(body).encode() + b"\n"
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        if position:  # the app remembers the position for this browser
            self.send_header("Set-Cookie", f"position={position}; HttpOnly; Path=/; SameSite=Strict")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
```

The position is read after `conn.commit()`. With `synchronous_commit` on (the default), the commit record is
flushed before `commit()` returns. So `pg_current_wal_lsn()` is at or past the end of the commit record.

```bash
BEFORE=$(sql primary "SELECT pg_current_wal_lsn()")
echo "primary WAL before the deposit: $BEFORE"
curl -s -c "$JAR" -X POST localhost:8080/deposit
echo "cookie jar now holds: position=$(pos)"
echo "WAL records the deposit wrote ($BEFORE to $(pos)):"
docker compose exec -T primary pg_waldump -p /var/lib/postgresql/data/pg_wal -s "$BEFORE" -e "$(pos)"
```

```text
primary WAL before the deposit: 0/4045900
{"deposited": 100, "balance": 100, "position": "0/4045970"}
cookie jar now holds: position=0/4045970
WAL records the deposit wrote (0/4045900 to 0/4045970):
rmgr: Heap        len (rec/tot):     71/    71, tx:        778, lsn: 0/04045900, prev 0/040458D8, desc: HOT_UPDATE old_xmax: 778, old_off: 26, old_infobits: [], flags: 0x60, new_xmax: 0, new_off: 27, blkref #0: rel 1663/5/16385 blk 0
rmgr: Transaction len (rec/tot):     34/    34, tx:        778, lsn: 0/04045948, prev 0/04045900, desc: COMMIT 2026-12-25 14:53:46.197794 UTC
# exit 0
```

The `Heap ... HOT_UPDATE` record is the `UPDATE` of user `ana`. The `Transaction COMMIT` record ends at or before
the position in the cookie. That is why the position proves the deposit is in the log up to that point.

```bash
caught_up replica-b
state
```

```text
replica-b has replayed up to 0/4045970 or later
node      | balance | WAL position | replay paused
primary   | 100 | 0/4045970 | -
replica-a | 0 | 0/4045900 | true
replica-b | 100 | 0/4045970 | false
# exit 0
```

```bash
repl
```

```text
replica   | state     | sent_lsn  | replay_lsn | bytes_behind
replica-a | streaming | 0/4045970 | 0/4045900  | 112
replica-b | streaming | 0/4045970 | 0/4045970  | 0
# exit 0
```

```bash
for r in replica-a replica-b; do
  echo "$r  received=$(sql $r 'SELECT pg_last_wal_receive_lsn()')  replayed=$(sql $r 'SELECT pg_last_wal_replay_lsn()')"
done
```

```text
replica-a  received=0/4045970  replayed=0/4045900
replica-b  received=0/4045970  replayed=0/4045970
# exit 0
```

This is the core of the problem. Replica A **received** the deposit's WAL but did not **replay** it. A query
on replica A sees only what it has replayed. So the app must compare the replay position
(`pg_last_wal_replay_lsn()`), not the received position.

**Result: PASS.** The deposit committed at `0/4045970`. The cookie holds `0/4045970`. Replica B has it. Replica A does not.

> **Say it in the interview:** "The write returns its commit LSN as a token. I read `pg_current_wal_lsn()`
> after the commit and send it back as a cookie or a header. The client sends it on the next read."

## Step 3. Refresh without the fix: $0

Video stage 3, the problem. Pattern: none. This is what a plain round-robin read can do.

1. Send `GET /balance?routing=naive`. That flag tells the app to skip the check and read replica A.
2. Run the same query by hand on replica A and on the primary.

```text
  you ──GET /balance?routing=naive──▶ app ──(no check)──▶ replica-a (at 0/4045900)
  you ◀────────── balance 0  (WRONG: you deposited $100) ──────────┘
```

The code. `NAIVE_REPLICA` is `replica-a`. The flag exists only to show the problem.

[`app/app.py:111-133`](app/app.py#L111-L133) `Handler.do_GET`

```python
    def do_GET(self) -> None:
        url = urlparse(self.path)
        if url.path == "/status":
            return self.reply(200, {"replay_lsn": self.positions()})
        if url.path != "/balance":
            return self.reply(404, {"error": "use POST /deposit or GET /balance"})
        cookie = SimpleCookie(self.headers.get("Cookie", "")).get("position")
        position = cookie.value if cookie else None
        naive = parse_qs(url.query).get("routing") == ["naive"]
        try:
            needed = lsn_to_int(position) if position else None
        except ValueError:
            needed = float("inf")  # unreadable cookie: only the primary is safe

        def action():
            node = NAIVE_REPLICA if naive else pick_node(needed)
            with connect(dsn_for(node), autocommit=True) as conn:
                balance = conn.execute("SELECT balance FROM accounts WHERE user_id = %s",
                                       (USER,)).fetchone()[0]
            self.reply(200, {"balance": balance, "served_by": node, "needed": position,
                             "replay_lsn": self.positions()})

        self.handle_request(action)
```

```bash
curl -s -b "$JAR" -w 'HTTP %{http_code}\n' 'localhost:8080/balance?routing=naive'
```

```text
{"balance": 0, "served_by": "replica-a", "needed": "0/4045970", "replay_lsn": {"replica-a": "0/4045900", "replica-b": "0/4045970"}}
HTTP 200
# exit 0
```

```bash
echo "replica-a: $(sql replica-a "SELECT balance FROM accounts WHERE user_id = 'ana'")"
echo "primary:   $(sql primary "SELECT balance FROM accounts WHERE user_id = 'ana'")"
```

```text
replica-a: 0
primary:   100
# exit 0
```

**Result: PASS.** You deposited $100 and see $0. The primary has 100. Replica A has not replayed the deposit.

> **Say it in the interview:** "With async replicas, a read right after a write can go to a replica that has
> not replayed it yet. The user sees their own write disappear."

## Step 4. Refresh with the fix: $100 from replica B

Video stage 4, the fix. Pattern: read-your-writes, by routing on the token.

1. Look at the replay positions that the app polled, and at the position in the cookie.
2. Do the app's comparison by hand on each replica.
3. Send `GET /balance` with the cookie.
4. Try to disprove it: send the same read 20 times. A read from replica A would show balance 0.

```text
  you ──GET /balance + cookie 0/4045970──▶ app
                                       │ replica-a  0/4045900 >= 0/4045970 ?  no  → skip
                                       │ replica-b  0/4045970 >= 0/4045970 ?  yes → use
                                       ▼
                                   replica-b ──▶ balance 100 ✔
```

The code. The poller keeps each replica's replay position in memory, so a read does not wait on the replicas:

[`app/app.py:44-58`](app/app.py#L44-L58) `poll_replica`

```python
def poll_replica(name: str, dsn: str) -> None:
    """Keep replay_lsn[name] current. The value can only be older than the truth,
    never newer, because replay only moves forward. So a stale poll can send a read
    to the primary when it did not need to, but never to a replica that is behind."""
    while True:
        try:
            with connect(dsn, autocommit=True) as conn:
                while True:
                    row = conn.execute("SELECT pg_last_wal_replay_lsn()::text").fetchone()
                    replay_lsn[name] = lsn_to_int(row[0]) if row[0] else None
                    time.sleep(POLL_S)
        except psycopg.Error as e:
            replay_lsn[name] = None
            print(f"poll {name}: {e}", flush=True)
            time.sleep(1)
```

[`app/app.py:61-67`](app/app.py#L61-L67) `pick_node`

```python
def pick_node(needed: int | float | None) -> str:
    """A replica at or past the position, round robin. None: any replica. Else the primary."""
    ready = [n for n, pos in replay_lsn.items()
             if pos is not None and (needed is None or pos >= needed)]
    if not ready:
        return "primary"
    return ready[next(_rr) % len(ready)]
```

```bash
curl -s localhost:8080/status
echo "position in the cookie: $(pos)"
```

```text
{"replay_lsn": {"replica-a": "0/4045900", "replica-b": "0/4045970"}}
position in the cookie: 0/4045970
# exit 0
```

```bash
for r in replica-a replica-b; do
  echo "$r: $(sql $r "SELECT pg_last_wal_replay_lsn() || ' >= $(pos) is ' || (pg_last_wal_replay_lsn() >= '$(pos)')")"
done
```

```text
replica-a: 0/4045900 >= 0/4045970 is false
replica-b: 0/4045970 >= 0/4045970 is true
# exit 0
```

```bash
curl -s -b "$JAR" -w 'HTTP %{http_code}\n' localhost:8080/balance
```

```text
{"balance": 100, "served_by": "replica-b", "needed": "0/4045970", "replay_lsn": {"replica-a": "0/4045900", "replica-b": "0/4045970"}}
HTTP 200
# exit 0
```

```bash
for i in $(seq 20); do
  curl -s -b "$JAR" localhost:8080/balance | jq -r '"\(.served_by) balance=\(.balance)"'
done | sort | uniq -c
```

```text
  20 replica-b balance=100
# exit 0
```

All 20 reads went to replica B and showed 100. No read went to replica A, which is behind.

A polled position can only be older than the real one, because replay only moves forward. So a slow poll can
send a read to the primary when a replica was ready. It cannot send a read to a replica that is behind.

**Result: PASS.** The app skipped replica A at `0/4045900` and read replica B at `0/4045970`. Balance 100.

> **Say it in the interview:** "The router keeps each replica's `pg_last_wal_replay_lsn()`, polled every
> 50 ms. For a read with a token, it uses only replicas at or past the token, round robin, else the primary.
> A read with no token can go to any replica."

## Step 5. No replica has caught up: the primary answers

Video stage 4, the fallback. Video stage 6, the scope.

1. Pause replica B too.
2. Deposit $100 again. The cookie now holds the new, higher position.
3. Check the state and do the comparison by hand.
4. Send `GET /balance` with the cookie.
5. Try to disprove it: send a cookie that is not an LSN. The app must not trust it.
6. Read with no cookie. This is another user, who did not write.

```text
  you ──POST /deposit──▶ app ──▶ primary   WAL now at 0/40459E0, cookie = 0/40459E0
  you ──GET /balance + cookie 0/40459E0──▶ app
                                       │ replica-a  0/4045900 >= 0/40459E0 ?  no
                                       │ replica-b  0/4045970 >= 0/40459E0 ?  no
                                       ▼ no replica is ready
                                    primary ──▶ balance 200 ✔
```

```bash
sql replica-b "SELECT pg_wal_replay_pause()" >/dev/null
curl -s -b "$JAR" -c "$JAR" -X POST localhost:8080/deposit
echo "cookie jar now holds: position=$(pos)"
```

```text
{"deposited": 100, "balance": 200, "position": "0/40459E0"}
cookie jar now holds: position=0/40459E0
# exit 0
```

```bash
state
```

```text
node      | balance | WAL position | replay paused
primary   | 200 | 0/40459E0 | -
replica-a | 0 | 0/4045900 | true
replica-b | 100 | 0/4045970 | true
# exit 0
```

```bash
for r in replica-a replica-b; do
  echo "$r: $(sql $r "SELECT pg_last_wal_replay_lsn() || ' >= $(pos) is ' || (pg_last_wal_replay_lsn() >= '$(pos)')")"
done
```

```text
replica-a: 0/4045900 >= 0/40459E0 is false
replica-b: 0/4045970 >= 0/40459E0 is false
# exit 0
```

```bash
curl -s -b "$JAR" -w 'HTTP %{http_code}\n' localhost:8080/balance
```

```text
{"balance": 200, "served_by": "primary", "needed": "0/40459E0", "replay_lsn": {"replica-a": "0/4045900", "replica-b": "0/4045970"}}
HTTP 200
# exit 0
```

```bash
curl -s -b 'position=not-an-lsn' -w 'HTTP %{http_code}\n' localhost:8080/balance
```

```text
{"balance": 200, "served_by": "primary", "needed": "not-an-lsn", "replay_lsn": {"replica-a": "0/4045900", "replica-b": "0/4045970"}}
HTTP 200
# exit 0
```

An unreadable cookie counts as "position unknown". Only the primary is safe, so the primary answers.

```bash
for i in 1 2 3 4; do
  curl -s localhost:8080/balance | jq -r '"\(.served_by) balance=\(.balance)"'
done
```

```text
replica-b balance=100
replica-a balance=0
replica-b balance=100
replica-a balance=0
# exit 0
```

A user with no cookie gets a replica, and sees 0 or 100, not 200. That is the scope from video stage 6:
read-your-writes covers only the user who wrote. When every user must see the latest value, read from the
primary, or use synchronous replication.

**Result: PASS.** Neither replica has `0/40459E0`, so the primary answered with 200.

> **Say it in the interview:** "If no replica has reached the token, the read falls back to the primary.
> That costs primary load only in the short time after a write, so read scaling still works."

## Step 6. The primary is down: an error, not an old balance

Video stage 5, the consistency choice. Video stage 1, why. Pattern: fail closed (CP in CAP terms).

1. Stop the primary.
2. Send `GET /balance` with the cookie. No replica is at the cookie, and the primary is down.
3. Look at the app log.
4. For contrast, send the naive read. It returns an old balance with HTTP 200.

```text
  you ──GET /balance + cookie 0/40459E0──▶ app
                                       │ replica-a, replica-b: behind 0/40459E0
                                       ▼
                                    primary  ✖ STOPPED (connection fails)
  you ◀── 503 "Can't confirm your latest balance. Try again." ──┘
          (NOT the stale 0 or 100 that the replicas hold)
```

The code. Each request opens its connection with `connect_timeout=2`, so a down node fails in 2 seconds or less:

[`app/app.py:40-41`](app/app.py#L40-L41) `connect`

```python
def connect(dsn: str, **kwargs) -> psycopg.Connection:
    return psycopg.connect(dsn, connect_timeout=2, **kwargs)
```

[`app/app.py:85-90`](app/app.py#L85-L90) `Handler.handle_request`

```python
    def handle_request(self, action) -> None:
        try:
            action()
        except psycopg.OperationalError as e:
            print(f"database unreachable: {str(e).strip()}", flush=True)
            self.reply(503, {"error": UNREACHABLE})
```

```bash
docker compose stop primary 2>&1
state
```

```text
 Container demo-primary-1 Stopping
 Container demo-primary-1 Stopped
node      | balance | WAL position | replay paused
primary   | stopped
replica-a | 0 | 0/4045900 | true
replica-b | 100 | 0/4045970 | true
# exit 0
```

```bash
curl -s -b "$JAR" -w 'HTTP %{http_code}\n' localhost:8080/balance
```

```text
{"error": "Can't confirm your latest balance. Try again."}
HTTP 503
# exit 0
```

```bash
docker compose logs app --since 1m --no-log-prefix | grep unreachable | tail -1
```

```text
database unreachable: failed to resolve host 'primary': [Errno -2] Name or service not known
# exit 0
```

Compose takes a stopped container off the network, so the name `primary` does not resolve and the
connection fails at once. A primary that hangs instead fails after the 2 second `connect_timeout`.

```bash
curl -s -b "$JAR" -w 'HTTP %{http_code}\n' 'localhost:8080/balance?routing=naive'
```

```text
{"balance": 0, "served_by": "replica-a", "needed": "0/40459E0", "replay_lsn": {"replica-a": "0/4045900", "replica-b": "0/4045970"}}
HTTP 200
# exit 0
```

The naive read says 0 with HTTP 200. For a bank, that answer is worse than the error.

**Result: PASS.** HTTP 503 with "Can't confirm your latest balance. Try again."

> **Say it in the interview:** "For a bank I choose consistency. If the only node that can prove the
> balance is down, I return 503 and let the client retry. I never fall back to a stale replica for a user
> who just wrote. A replica that has reached the token can still answer during the outage, because it has
> the write."

## Step 7. Restore, and run the automated check

1. Start the primary, and resume replay on both replicas.
2. Wait until both replicas catch up.
3. Run `demo.sh`. It does steps 1 to 6 again, checks each answer, and exits 1 on a wrong one.

```bash
docker compose up -d --wait primary >/dev/null 2>&1
sql replica-a "SELECT pg_wal_replay_resume()" >/dev/null
sql replica-b "SELECT pg_wal_replay_resume()" >/dev/null
caught_up replica-a
caught_up replica-b
state
rm -f "$JAR"
```

```text
replica-a has replayed up to 0/4045A58 or later
replica-b has replayed up to 0/4045A58 or later
node      | balance | WAL position | replay paused
primary   | 200 | 0/4045A58 | -
replica-a | 200 | 0/4045A58 | false
replica-b | 200 | 0/4045A58 | false
# exit 0
```

All nodes are back at the same position with balance 200.

```bash
./demo.sh | tail -3
echo "demo.sh exit: ${PIPESTATUS[0]}"
```

```text
   OK: HTTP 503 and .error == "Can't confirm your latest balance. Try again."

All six steps gave the expected answer.
demo.sh exit: 0
# exit 0
```

**Result: PASS.**

## Verdict

| Step | Video stage | Must see | Seen |
|---|---|---|---|
| 1. Pause replica A | 3 | replica-a paused | paused at `0/4045900` |
| 2. Deposit $100 | 3 | A position in a cookie | `0/4045970`. Replica A received it, did not replay it |
| 3. Read without the fix | 3 | 0 | 0 from replica-a |
| 4. Read with the fix | 4 | 100 from replica B | 100 from replica-b, 20 of 20 reads |
| 5. No replica ready | 4, 6 | 200 from the primary | 200 from primary. A bad cookie also went to the primary |
| 6. Primary down | 5, 1 | HTTP 503 | HTTP 503. The naive read gave a stale 0 |
| 7. Automated run | all | exit 0 | exit 0 |

**Result: PASS.** The app returned the user's own deposit at every step, or an error when it could not.
No read with a cookie went to a replica behind the cookie.

## How to answer the interview question

"How would you implement read-your-writes with sharded writes and read replicas?"

1. The partition key picks the shard, for writes and reads. Each shard has one primary and async replicas.
2. On a write, after the commit, I read the shard primary's WAL position (`pg_current_wal_lsn()` in
   PostgreSQL). I return it as a token: a cookie, or a header such as `X-Consistency-Token: shard2:0/4000168`.
3. The client keeps the latest token per shard. Middleware sends it on every read.
4. The router polls each replica's `pg_last_wal_replay_lsn()` every few milliseconds and keeps it in memory.
5. A read with a token goes to a replica of that shard at or past the token, round robin. If none is
   ready, it goes to the primary. No token: any replica.
6. If the primary is needed and down, I return 503. For a bank, an error is better than a wrong balance.
7. For a new device, I store the latest token per user in Redis. To cap staleness for everyone, I take a
   replica out of rotation when its lag passes a limit (bounded staleness).
8. In Cosmos DB this is built in: the session token. Tokens from different shards do not compare, because
   each shard has its own log.

| Pattern | Where it is in this demo |
|---|---|
| Leader-follower replication | Setup: one primary, two streaming replicas |
| Consistency token (LSN) | Step 2: `position` cookie from `pg_current_wal_lsn()` |
| Read-your-writes routing | Step 4: `pick_node` |
| Primary fallback | Step 5 |
| Fail closed | Step 6: HTTP 503 |
| Session scope | Step 5: a user with no cookie can see an older value |

## How to re-run

1. Do [Before you start](#before-you-start), then each step in order. Each block can be pasted as is.
2. Or run `./demo.sh` for the automated check.
3. To start from an empty database: `docker compose down -v`. This deletes the containers and the data.
