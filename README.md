Last Updated: 2026-12-30 05:09 UTC

# Read your writes: build it yourself

A user deposits $100, refreshes, and sees $0. This page takes you from that problem to a working fix, in the same
order as the video. Each stage has three parts:

1. **The picture** from the video.
2. **How it's built**: the real code or configuration behind that picture.
3. **See it**: commands to run, with the output you should get.

By the end you should be able to explain the fix, build it on PostgreSQL, and answer the questions an interviewer
asks next.

| Stage | In the video | You will build |
|---|---|---|
| [1. The setup](#stage-1-the-setup) | 0:00 | A primary with two replicas that copy it |
| [2. The problem](#stage-2-the-problem) | 0:22 | A replica that is behind, and a wrong balance |
| [3. The question](#stage-3-the-question) | 0:42 | Nothing. This is where you name the problem |
| [4. The fix](#stage-4-the-fix) | 0:50 | The position, the check that uses it, and a balance that never goes backwards |
| [5. The harder part](#stage-5-the-harder-part) | 1:32 | Nothing. This is where you choose what matters more |
| [6. Choosing consistency](#stage-6-choosing-consistency) | 1:47 | An error instead of an old balance |
| [7. The recap](#stage-7-the-recap) | 2:06 | Your answer in the interview |
| [Beyond the video](#beyond-the-video-what-interviewers-ask-next) | | Five harder questions, with answers |
| [Now build it](#now-build-it-yourself) | | Take the fix out, and write it again |

## Words you need first

| Word | What it means here |
|---|---|
| Primary | The one database that accepts writes |
| Replica | A copy of the primary that only answers reads |
| Asynchronous | The primary says "saved" without waiting for the replicas. So they can be behind |
| WAL (write-ahead log) | The primary's list of every change, in order. Replicas copy this list |
| LSN (log sequence number) | A position in that log, such as `0/5000168`. It only goes up. The video calls it "position 1007" |
| Replay | A replica applying the changes from the log. A change can be read on a replica only after replay |

## Before you start

You need Docker with Compose v2, `bash`, `curl` and `jq`.

The demo uses port 8080. If another program already uses it, pick another port for either script:

```bash
PORT=18080 ./demo.sh
```

To watch the whole story first, run `./demo.sh`. Each stage first draws a chart of the messages: one line for each
part, and one arrow for each message, in time order. Then it runs the real commands, the same `curl` and `psql`
commands you could type, and shows their output. Last come the checks, one OK line each. If an answer is wrong, the
demo stops and says why.

The colors are the same in the chart and in the output: red is a wrong answer or an error, yellow is a replica that
is behind or paused, and green is an up-to-date answer. This is stage 2:

```text
=== Stage 2. The problem: replica A falls behind, a user deposits $100, and the refresh says $0

   Browser           App           Primary        Replica A       Replica B
      |               |               |               |               |
      |               |               |           [PAUSED]            |
      | deposit $100  |               |               |               |
      |-------------->|               |               |               |
      |               | add $100      |               |               |
      |               |-------------->|               |               |
      |               | $100, at position P1          |               |
      |               |<--------------|               |               |
      | $100, cookie P1               |               |               |
      |<--------------|               |               |               |
      |               |               | changes to P1 |               |
      |               |               |------------------------------>|
      | balance? (naive)              |               |               |
      |-------------->|               |               |               |
      |               | read balance  |               |               |
      |               |------------------------------>|               |
      |               | $0            |               |               |
      |               |<------------------------------|               |
      | $0            |               |               |               |
      |<--------------|               |               |               |
      |               |               |               |               |

   1. Stop replica A from applying changes
   $ docker compose exec replica-a psql -U postgres -c "SELECT pg_wal_replay_pause()"

   2. Deposit $100. The app keeps the position in a cookie
   $ curl -X POST -b jar -c jar localhost:8080/deposit | jq -c 'del(.replay_lsn)'
   {"deposited":100,"balance":100,"position":"0/5000168"} HTTP 200

   $ docker compose exec <server> psql -U postgres -c "SELECT balance, <position> FROM accounts WHERE user_id = 'ana'"
   (run once on each server. <position> is pg_current_wal_lsn() on the primary, pg_last_wal_replay_lsn() on a replica)
    server    | balance | position   | applying changes
   -----------+---------+------------+------------------
    primary   |     100 | 0/5000168  | it is the primary
    replica-a |       0 | 0/50000F8  | paused
    replica-b |     100 | 0/50001A0  | yes

   3. Refresh, with no read-your-writes rule
   $ curl -X GET -b jar -c jar 'localhost:8080/balance?routing=naive' | jq -c 'del(.replay_lsn)'
   {"balance":0,"served_by":"replica-a","needed":"0/5000168"} HTTP 200

   OK  replica A is paused
   OK  the deposit returned $100
   OK  the refresh went to replica A, and showed $0
```

Before each stage the demo waits: press Enter for the next stage, or `q` and Enter to quit. To run it without waiting,
use `./demo.sh --no-pause`.

To go step by step, start from an empty database and paste these lines. Then keep using the same terminal.

```bash
export PORT=8080          # change this if port 8080 is in use
docker compose down -v    # deletes this demo's database, so the balance starts at $0
docker compose up -d --build --wait
JAR=$(mktemp)    # plays the browser: it keeps the app's cookie between requests
sql() { docker compose exec -T "$1" psql -U postgres -tAc "$2"; }    # run SQL on one server
```

## Stage 1. The setup

<img src="images/1-setup.png" width="380" alt="One app. Writes go to the primary, reads go to replica A and replica B, and copies arrive a little late">

One app, one primary, two replicas. Writes go to the primary. Reads go to the replicas. The copies arrive a little
late, and that delay is called **replication lag**.

### How it's built

The primary needs a user that is allowed to copy it, and a rule that lets that user connect.
From [`primary/init.sh`](primary/init.sh):

```bash
psql -v ON_ERROR_STOP=1 -U postgres <<SQL
CREATE ROLE replicator WITH REPLICATION LOGIN PASSWORD '${REPL_PASSWORD}';
CREATE TABLE accounts (
  user_id text PRIMARY KEY,
  balance int  NOT NULL
);
INSERT INTO accounts VALUES ('ana', 0);
SQL
echo "host replication replicator all scram-sha-256" >> "$PGDATA/pg_hba.conf"
```

A replica starts as a full copy of the primary, then follows the log.
From [`replica/replica.sh`](replica/replica.sh):

```bash
PGPASSWORD="$REPL_PASSWORD" pg_basebackup -h primary -U replicator -D "$PGDATA" -R -X stream
```

The `-R` does two things. It writes an empty file called `standby.signal`, which tells PostgreSQL "you are a replica".
And it saves the primary's address, so the replica knows where to get the log.

One setting on the primary matters too. From [`compose.yml`](compose.yml):

```yaml
# Keep old log files, so a replica that is still cloning can fetch them. Without this, two replicas that
# clone at the same time can fail with "requested WAL segment ... has already been removed".
command: ["postgres", "-c", "wal_keep_size=256MB"]
```

### See it

Ask the primary who is copying it, and how:

```bash
docker compose exec -T primary psql -U postgres -c "SELECT state, sync_state FROM pg_stat_replication"
```

```text
   state   | sync_state 
-----------+------------
 streaming | async
 streaming | async
(2 rows)
```

Two replicas, both `async`. That word is the cause of everything below.

## Stage 2. The problem

<img src="images/2-problem.png" width="380" alt="The user deposits $100 on the primary, then refreshes. The read goes to replica A, which still says $0">

The deposit is saved on the primary. The refresh goes to a replica that doesn't have it yet. Nothing is broken.
The replica is just behind.

### How it's built

On one computer the real lag is a few milliseconds, too short to see. So we make replica A stop applying changes.
It still receives the log. It just doesn't replay it.

The app has a switch, `?routing=naive`, that reads replica A without checking anything. That is what most apps do
when someone adds replicas and changes nothing else.

### See it

```bash
sql replica-a "SELECT pg_wal_replay_pause()"
curl -s -c "$JAR" -X POST localhost:$PORT/deposit
sleep 1
curl -s -b "$JAR" "localhost:$PORT/balance?routing=naive" | jq -c '{balance, served_by}'
```

```text
{"deposited": 100, "balance": 100, "position": "0/50000F8"}
{"balance":0,"served_by":"replica-a"}
```

You deposited $100, and the app says $0. Now look at why:

```bash
for r in replica-a replica-b; do
  echo "$r received $(sql $r 'SELECT pg_last_wal_receive_lsn()'), replayed $(sql $r 'SELECT pg_last_wal_replay_lsn()')"
done
```

```text
replica-a received 0/50000F8, replayed 0/5000000
replica-b received 0/50000F8, replayed 0/50000F8
```

Replica A has **received** the deposit and has not **replayed** it. So when you check a replica, always check the
replayed position. The received one would tell you the deposit is there, and a read would still say $0.

## Stage 3. The question

<img src="images/3-question.png" width="380" alt="The user's deposit is on the primary, and the user's balance is read from replica A, which says $0. The name for this is read your writes, and the cause is replication lag">

**How do you guarantee users see their own deposits?** There is nothing to build here. The first thing to do in the
interview is to name the problem, because the name points to the fix.

- **The promise you need is called read-your-writes.** *You* always see *your own* changes. It says nothing about what
  other people see.
- **The cause is replication lag.** Nothing has failed. The replica is only late.

Many people say "CAP theorem" at this point. Hold it back for stage 5. CAP is about servers that can't reach each other,
and here they can.

> **Say it:** "This is a read-your-writes problem, caused by replication lag."

## Stage 4. The fix

### Remember the position

<img src="images/4a-position.png" width="380" alt="The deposit commits on the primary at position 1007">

The deposit gets a position in the primary's log. The video calls it 1007. The app remembers that number.

#### How it's built

From [`app/app.py`](app/app.py):

```python
with connect(PRIMARY_DSN) as conn:
    balance = conn.execute(
        "UPDATE accounts SET balance = balance + 100 WHERE user_id = %s RETURNING balance",
        (USER,)).fetchone()[0]
    conn.commit()
    # After a synchronous commit, the WAL write position is at or past the commit record.
    position = conn.execute("SELECT pg_current_wal_lsn()::text").fetchone()[0]
```

The order matters. Commit first, then read the position. A position from before the commit could point to a place in
the log just before the deposit, and a replica could reach it without having the money.

The app then sends the position to the browser in a cookie, and the browser returns it with every request. So any copy
of the app can do the check, and the app stores nothing.

#### See it

```bash
POSITION=$(awk '$6 == "position" {print $7}' "$JAR"); echo "the browser holds $POSITION"
docker compose exec -T primary pg_waldump -p /var/lib/postgresql/data/pg_wal -e "$POSITION" -s "$(sql replica-a 'SELECT pg_last_wal_replay_lsn()')" |
  sed -E 's/.* lsn: ([^,]+),.* desc: ([A-Z_]+).*/\1 \2/'
```

```text
the browser holds 0/50000F8
0/05000028 HOT_UPDATE
0/050000D0 COMMIT
```

That is the log itself. The first record changes the row, and the second one commits it. The cookie points just past
both.

### Check the replicas

<img src="images/4b-fix.png" width="380" alt="Replica A is at 1005 and is behind. Replica B is at 1008 and has the deposit, so the read goes to replica B">

Replica A is at 1005, so it can't have the deposit. Replica B is at 1008, so it must.

One comparison is enough because a replica replays the log **in order**. If it has reached 1008, it has everything
before 1008. There is no way for it to have skipped 1007.

#### How it's built

The app asks each replica for its position every 50 ms, in the background, so no read has to wait for that:

```python
row = conn.execute("SELECT pg_last_wal_replay_lsn()::text").fetchone()
replay_lsn[name] = lsn_to_int(row[0]) if row[0] else None
time.sleep(POLL_S)
```

Then each read picks a server:

```python
def pick_node(needed: float | None) -> str:
    """A replica at or past the position, round robin. None: any replica. Else the primary."""
    ready = [n for n, pos in replay_lsn.items()
             if pos is not None and (needed is None or pos >= needed)]
    if not ready:
        return "primary"
    return ready[next(_rr) % len(ready)]
```

An answer that is up to 50 ms old is safe here. Positions only go up, so an old answer can only make a replica look
*further behind* than it is. The worst case is a read that goes to the primary when a replica was ready.

If the cookie can't be read as a position, the app doesn't know what you need. It reads the primary, which has
everything.

#### See it

```bash
curl -s -b "$JAR" -c "$JAR" localhost:$PORT/balance | jq -c '{balance, served_by, needed, replay_lsn}'
```

```text
{"balance":100,"served_by":"replica-b","needed":"0/50000F8","replay_lsn":{"replica-a":"0/5000000","replica-b":"0/50000F8"}}
```

The same check as in the video, with your real numbers: `needed` is 1007, replica A is 1005, replica B is 1008.

Now make replica B fall behind too. No replica is ready, so the primary answers:

```bash
sql replica-b "SELECT pg_wal_replay_pause()"
curl -s -b "$JAR" -c "$JAR" -X POST localhost:$PORT/deposit
curl -s -b "$JAR" -c "$JAR" localhost:$PORT/balance | jq -c '{balance, served_by}'
```

```text
{"deposited": 100, "balance": 200, "position": "0/5000168"}
{"balance":200,"served_by":"primary"}
```

### Remember each read too

<img src="images/4c-reads.png" width="380" alt="After the read from replica B, the app remembers 1008 instead of 1007. Each read moves the position forward">

There is one more way to get a wrong balance. Say money arrives from another device. You refresh and see $300 from
replica B. You refresh again, land on replica A, and see $200. You wrote nothing in between, so a position that only
remembers your **writes** doesn't protect you.

So the app also remembers the position of every **read**. Replica B answered at 1008, so from now on you need at least
1008. This promise is called **monotonic reads**: what you see never goes back in time.

#### How it's built

The app gets the server's position together with the balance, and puts it in the cookie:

```python
# Read the node's position after the balance, so it is at or past what the user just saw.
seen = lsn_to_int(conn.execute(
    "SELECT CASE WHEN pg_is_in_recovery() THEN pg_last_wal_replay_lsn()"
    " ELSE pg_current_wal_lsn() END::text").fetchone()[0])
```

#### See it

Let both replicas catch up, stop replica A again, and deposit from "another device", which is a request without your
cookie. Then refresh four times:

```bash
sql replica-a "SELECT pg_wal_replay_resume()"; sql replica-b "SELECT pg_wal_replay_resume()"; sleep 1
sql replica-a "SELECT pg_wal_replay_pause()"
curl -s -X POST localhost:$PORT/deposit | jq -c '{balance}'; sleep 1
for i in 1 2 3 4; do curl -s -b "$JAR" -c "$JAR" localhost:$PORT/balance | jq -c '{balance, served_by}'; done
```

```text
{"balance":300}
{"balance":300,"served_by":"replica-b"}
{"balance":300,"served_by":"replica-b"}
{"balance":300,"served_by":"replica-b"}
{"balance":300,"served_by":"replica-b"}
```

Your first refresh may still say $200, from replica A. That is fine: you haven't seen the $300 yet. Once you have seen
$300, you never see $200 again.

> **Say it:** "After the commit I take the log position and give it to the client. On a read, I use any replica that has
> replayed past that position. If none has, I use the primary. I move the position forward on reads too, so the balance
> never goes backwards."

## Stage 5. The harder part

<img src="images/5-cap.png" width="380" alt="The primary and the replica can't reach each other. Consistency: the latest data, or an error. Availability: always an answer, maybe old. A bank chooses consistency">

So far every server could reach the others. Now the network fails between them. This is what the **CAP theorem** is
about: when servers can't reach each other, you must choose.

- **Consistency:** the latest data, or an error.
- **Availability:** always an answer, but maybe an old one.

There is nothing to build here either. You choose by asking what hurts more in *this* system. For a bank, a wrong
balance is worse than an error, so you choose consistency. For a social feed, an old post is better than an error.

Be careful with one word. The C in CAP means *everyone* sees the latest change. Read-your-writes is weaker, because it
only covers the user who wrote. An interviewer may ask you for the difference.

> **Say it:** "If the network also fails, CAP makes us choose. For a bank I choose consistency, so I would return an
> error before I return an old balance."

## Stage 6. Choosing consistency

<img src="images/6-choice.png" width="380" alt="The app needs 1007, both replicas are behind, and the primary can't be reached. So the app says try again instead of showing the old $0. When everyone needs the latest, all reads go to the primary">

No replica has the deposit, and the primary can't be reached. The app could show an old balance or an error. It shows
an error. That is the choice from stage 5, in code.

### How it's built

```python
def handle_request(self, action, error: str = UNREACHABLE) -> None:
    try:
        action()
    except psycopg.OperationalError as e:
        print(f"database unreachable: {str(e).strip()}", flush=True)
        self.reply(503, {"error": error})
```

It is short, but it is a decision. The easy mistake is to catch the error and "help" by trying any replica. Then your
fix works every day except the day something breaks.

### See it

Make replica B fall behind again, deposit, and stop the primary:

```bash
sql replica-b "SELECT pg_wal_replay_pause()"
curl -s -b "$JAR" -c "$JAR" -X POST localhost:$PORT/deposit
docker compose stop primary 2>/dev/null
curl -s -b "$JAR" -w 'HTTP %{http_code}\n' localhost:$PORT/balance
```

```text
{"deposited": 100, "balance": 400, "position": "0/5000248"}
{"error": "Can't confirm your latest balance. Try again."}
HTTP 503
```

The rule is not "the primary is down, so return an error". It is "**nobody who has your deposit** can answer, so
return an error". Let replica B catch up, while the primary is still down:

```bash
sql replica-b "SELECT pg_wal_replay_resume()"; sleep 1
curl -s -b "$JAR" -c "$JAR" localhost:$PORT/balance | jq -c '{balance, served_by}'
```

```text
{"balance":400,"served_by":"replica-b"}
```

Replica B already had the deposit in its log, so it could replay it without the primary. It can prove it has your
money, so it may answer.

### The limit

This only protects the browser that made the deposit. Someone else sends no position, so any replica may answer:

```bash
for i in 1 2; do curl -s localhost:$PORT/balance | jq -c '{balance, served_by}'; done
```

```text
{"balance":200,"served_by":"replica-a"}
{"balance":400,"served_by":"replica-b"}
```

For a balance on your own screen, that is fine. When everyone needs the latest, such as the last seat on a flight,
read from the primary.

## Stage 7. The recap

<img src="images/7-recap.png" width="380" alt="Remember the position and use a replica that has reached it. When everyone needs the latest, read from the primary. If no replica is fresh and there is no primary, return an error">

A full answer takes about a minute:

> "The replicas copy the primary asynchronously, so a read right after a write can miss that write. I need
> read-your-writes. When the deposit commits, I read the log position and return it to the client, in a cookie or a
> header. On the next read, the app compares it with how far each replica has replayed, and uses one that is past it.
> If none is, it reads the primary. It remembers the position of each read too, so the balance never goes backwards. If
> no replica is ready and the primary is down, a bank returns an error, not an old balance. This covers
> only the user who wrote. If everyone must see the latest, I read from the primary."

## Beyond the video: what interviewers ask next

### "The user switches from phone to laptop. Now what?"

The cookie stays on the phone, so the laptop has no position. Store the latest position per user on the server, for
example in Redis, and look it up on each read. That adds one lookup, and a store that can fail. If you can't read
the position, treat it as unknown and use the primary.

GitLab does this in production. It keeps the user's last write position in Redis, and sends that user's reads to the
primary until a replica passes it, or until 30 seconds have gone by.

### "The primary dies and a replica takes over. Is your position still good?"

No, and this is the hardest question here. The last stage of `./demo.sh` shows it. It breaks the copies on purpose,
so at the end it deletes the containers, and the next run builds them again:

```text
   2. Cut replica B off from the primary. Then deposit $100
   $ docker network disconnect read-your-writes-consistency_default read-your-writes-consistency-replica-b-1
   $ curl -X POST -b jar -c jar localhost:8080/deposit | jq -c 'del(.replay_lsn)'
   {"deposited":100,"balance":500,"position":"0/50004E8"} HTTP 200

   $ docker compose exec <server> psql -U postgres -c "SELECT balance, <position> FROM accounts WHERE user_id = 'ana'"
   (run once on each server. <position> is pg_current_wal_lsn() on the primary, pg_last_wal_replay_lsn() on a replica)
    server    | balance | position   | applying changes
   -----------+---------+------------+------------------
    primary   |     500 | 0/50004E8  | it is the primary
    replica-a |     500 | 0/50004E8  | yes
    replica-b |     400 | 0/5000368  | yes

   3. The primary dies. Replica B is promoted to be the new primary, and takes new writes
   $ docker compose kill primary
   $ docker compose exec replica-b psql -U postgres -c "SELECT pg_promote()"
   $ docker compose exec replica-b psql -U postgres -c "CREATE TABLE other_work AS SELECT generate_series(1, 1000)"

   4. Compare replica B's position with the cookie, as the app does
   $ docker compose exec replica-b psql -U postgres -c "SELECT pg_current_wal_lsn() AS position, pg_current_wal_lsn() >= '0/50004E8' AS past_the_cookie, balance, ('x' || left(pg_walfile_name(pg_current_wal_lsn()), 8))::bit(32)::int AS timeline FROM accounts WHERE user_id = 'ana'"
    position  | past_the_cookie | balance | timeline
   -----------+-----------------+---------+----------
    0/5024610 | t               |     400 |        2
   (1 row)

   OK  the deposit returned $500
   OK  replica B is the new primary
   OK  replica B is past the cookie's position 0/50004E8, so the check says yes
   OK  but replica B has $400: the $100 deposit is gone
   OK  the deposit was written on timeline 1. Replica B is on timeline 2, so the positions don't compare
```

The check passed, and the deposit is gone.

Two separate things went wrong:

1. **The deposit is lost.** The primary said "saved" before any replica had it. The position can't fix that. Only
   **synchronous** replication can: the primary waits for a second server to have the change before it says "saved".
   You pay with slower writes. For money, that is usually worth it.
2. **The check said yes when it should have said no.** After a failover the new primary writes its own log from its own
   position, so the numbers no longer mean the same thing. PostgreSQL calls each history a **timeline**. Put the
   timeline in the token next to the position. If it doesn't match, the position is unknown.

This demo doesn't do number 2. It is a good exercise.

### "What changes when the writes are sharded?"

Each shard has its own primary, its own replicas and its own log. So a position only means something inside one shard.

1. The key, such as the user id, picks the shard for writes and for reads.
2. After a write, return the position together with the shard, such as `shard2:0/4000168`.
3. The client keeps the latest position for each shard.
4. On a read, compare only with that shard's replicas. If none is ready, read that shard's primary.

Never compare positions from two shards. `0/5000000` on one says nothing about `0/4000000` on the other.

### "Does the app have to do all this?"

There are simpler and newer choices. Know at least the first two:

| Choice | Good | Bad |
|---|---|---|
| Read your own data from the primary for a few seconds after a write | Very simple. No positions | A guess. If the lag is longer than your few seconds, you are back at $0 |
| Always read this data from the primary | Always the latest | The replicas don't help |
| Compare positions (this demo) | Right, and the replicas do most of the work | More code, and you must think about failover |
| Let the replica wait: `WAIT FOR LSN` | No background checks | Needs PostgreSQL 19. The read waits a little |
| Synchronous replication with `synchronous_commit = remote_apply` | Every write can be read on the replicas you name before the primary says "saved" | Every write waits for those replicas |

PostgreSQL 19 came out in November 2026 with a command made for this problem. You send it to the replica just
before your read:

```sql
WAIT FOR LSN '0/05000108' WITH (TIMEOUT '500ms', NO_THROW);
```

It returned `timeout` on a paused replica and `success` on one that had caught up, when we ran this same setup on
version 19. This demo stays on version 17, so you can see the check happen in code you can read.

Other databases have the same idea under another name: MySQL has `WAIT_FOR_EXECUTED_GTID_SET`, and Azure Cosmos DB
has session tokens.

### "The deposit request timed out. Should the user press the button again?"

Not blindly. The deposit may have gone through, and only the answer got lost. So for a failed deposit this app says "check
your balance before you try again". The real fix is an idempotency key, which is
a separate system design topic.

## Now build it yourself

Reading a fix is not the same as writing it. Copy `app/app.py` somewhere safe, break one part, and let `./demo.sh` tell
you where the story goes wrong. Then write that part again without looking.

| Break this | `./demo.sh` stops at | What you are learning |
|---|---|---|
| Make `pick_node` always return `"replica-a"` | Stage 4, with a balance of $0 | The comparison |
| In `handle_request`, answer from replica A when the primary is down | Stage 6, with HTTP 200 and an old balance | Choosing an error on purpose |
| In `do_GET`, don't send the new position back | Stage 4, remember each read: $300, then $200 | Monotonic reads |

Then go further, without a safety net:

1. Keep the position in Redis per user, so a second browser is protected too.
2. Put the timeline in the token, and send the read to the primary when it doesn't match.
3. Move to PostgreSQL 19, and replace the background check with `WAIT FOR LSN`.

## Clean up

```bash
docker compose down -v    # deletes the containers and the database
```

## Files

| File | What it does |
|---|---|
| [`demo.sh`](demo.sh) | Plays every stage, draws it as a chart, and checks each answer |
| [`compose.yml`](compose.yml) | The primary, two replicas and the app |
| [`primary/init.sh`](primary/init.sh), [`replica/replica.sh`](replica/replica.sh) | Set up the copying |
| [`app/app.py`](app/app.py) | The app: deposit, balance, the position and the check |
| [`images/shots.sh`](images/shots.sh) | Takes the pictures on this page from the video |

The output on this page is from Linux, Docker 29 and PostgreSQL 17, on 2026-12-27. Your positions will be
different. The balances, and which server answers, should be the same. On 2026-12-30, `demo.sh` also
passed on macOS 15.5 (Intel, OrbStack).

## Sources

- PostgreSQL: [streaming replication](https://www.postgresql.org/docs/17/warm-standby.html), [`WAIT FOR` in version 19](https://www.postgresql.org/docs/current/sql-wait.html), which also warns about timelines
- GitLab: [database load balancing](https://docs.gitlab.com/development/database/load_balancing), on keeping positions in Redis
- MySQL: [GTID functions](https://dev.mysql.com/doc/refman/8.4/en/gtid-functions.html)
- Azure Cosmos DB: [consistency levels](https://learn.microsoft.com/azure/cosmos-db/consistency-levels), on session tokens
