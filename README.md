Last Updated: 2026-12-23 04:58 UTC

# Read-your-writes routing demo

One PostgreSQL primary, two async streaming replicas, and a small router. The router makes sure that a
client that wrote a row reads that row back, even when the replicas lag.

## How it works

1. `POST /orders` commits on the primary. The router reads `pg_current_wal_lsn()` and returns it in the
   `X-Consistency-Token` header.
2. The router polls `pg_last_wal_replay_lsn()` on each replica every 50 ms.
3. `GET /orders/<id>` with a token goes only to a replica whose replay LSN is at or past the token.
   The router round robins over those replicas. If none qualifies, the read goes to the primary.
4. A read with no token goes to any replica. That session never wrote, so it has nothing to miss.
5. `?routing=naive` skips the rule. Use it to see the stale read.

A polled LSN can only be older than the real one, because replay only moves forward. So a slow poll can
send a read to the primary when a replica was ready. It can never send a read to a replica that is behind.

The demo pauses WAL replay (`pg_wal_replay_pause()`) to hold the lag fixed. On a local network the real lag
is a few milliseconds, too short to show by hand.

| File | What it does |
|------|--------------|
| [compose.yml](compose.yml) | Primary, replica-a, replica-b, router |
| [primary/init.sh](primary/init.sh) | Creates the replication role and the `orders` table |
| [replica/replica.sh](replica/replica.sh) | `pg_basebackup -R` once, then runs as a hot standby |
| [router/router.py](router/router.py) | The routing logic (about 100 lines, stdlib HTTP and psycopg 3) |
| [demo.sh](demo.sh) | The walk-through below |

## Environment

- iMac, Docker 29.8.2, image `postgres:17` (postgres (PostgreSQL) 17.12 (Debian 17.12-1.pgdg13+1))
- Run at 2026-12-23 04:58 UTC

## Run it

```bash
cd read-your-writes-consistency/demo
./demo.sh
docker compose down -v
```

Try it by hand while the stack runs:

```bash
docker compose exec replica-a psql -U postgres -c "SELECT pg_wal_replay_pause()"
curl -si -d '{"item":"test"}' localhost:8080/orders      # note X-Consistency-Token
curl -s -H 'X-Consistency-Token: <token>' localhost:8080/orders/<id>
curl -s localhost:8080/status
```

## Result of the run

Full output: [demo-output.txt](demo-output.txt).

```text

=== 1. Start primary, replica-a, replica-b, router
{"replay_lsn":{"replica-a":"0/4000000","replica-b":"0/4000000"}}

=== 2. Pause WAL replay on both replicas (simulates replica lag)

=== 3. POST an order. The primary returns its WAL position as the token
order id=1 token=0/40001B0

=== 4. Naive read (round robin, no token): stale, the replica does not have the order
{"served_by":"replica-a","found":false,"replay_lsn":{"replica-a":"0/4000000","replica-b":"0/4000000"}}

=== 5. Read with the token: no replica is at the token, so the router uses the primary
{"served_by":"primary","found":true,"replay_lsn":{"replica-a":"0/4000000","replica-b":"0/4000000"}}

=== 6. Resume replica-b only. Read with the token: replica-b qualifies, replica-a does not
{"served_by":"replica-b","found":true,"replay_lsn":{"replica-a":"0/4000000","replica-b":"0/40001B0"}}
{"served_by":"replica-b","found":true,"replay_lsn":{"replica-a":"0/4000000","replica-b":"0/40001B0"}}
{"served_by":"replica-b","found":true,"replay_lsn":{"replica-a":"0/4000000","replica-b":"0/40001B0"}}

=== 7. Resume replica-a. Reads with the token now round robin over both replicas
{"served_by":"replica-a","found":true,"replay_lsn":{"replica-a":"0/40001B0","replica-b":"0/40001B0"}}
{"served_by":"replica-b","found":true,"replay_lsn":{"replica-a":"0/40001B0","replica-b":"0/40001B0"}}
{"served_by":"replica-a","found":true,"replay_lsn":{"replica-a":"0/40001B0","replica-b":"0/40001B0"}}
{"served_by":"replica-b","found":true,"replay_lsn":{"replica-a":"0/40001B0","replica-b":"0/40001B0"}}

=== 8. Read without a token (a session that never wrote): any replica
{"served_by":"replica-a","found":true,"replay_lsn":{"replica-a":"0/40001B0","replica-b":"0/40001B0"}}

Done. Clean up with: docker compose down -v
```

What each step shows:

| Step | Expected | Seen |
|------|----------|------|
| 4. Naive read, both replicas paused at 0/4000000 | Stale: not found on a replica | replica-a, found=false |
| 5. Token 0/40001B0, no replica at it | Primary, found | primary, found=true |
| 6. replica-b at 0/40001B0, replica-a at 0/4000000 | Only replica-b | replica-b x3 |
| 7. Both at 0/40001B0 | Round robin over both | a, b, a, b |
| 8. No token | Any replica | replica-a |

**Result: PASS.** The naive read returned stale data. Every read with the token found the order, and no
token read went to a replica behind the token.

## Interview notes

- The router compares two LSNs. This is safe because each replica applies the WAL in order, so it holds
  every change up to its replay LSN and nothing after it.
- With shards, keep one token per shard. LSNs from different primaries do not compare.
- Production versions of this: pgpool-II and some ORMs route on lag. Cosmos DB session tokens are the same idea.
