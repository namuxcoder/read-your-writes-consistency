$ docker compose up -d --build --wait >/dev/null 2>&1
docker compose ps --format 'table {{.Service}}\t{{.Image}}\t{{.Status}}'
SERVICE     IMAGE         STATUS
app         demo-app      Up 58 minutes
primary     postgres:17   Up 19 seconds (healthy)
replica-a   postgres:17   Up 41 seconds (healthy)
replica-b   postgres:17   Up 41 seconds (healthy)
# exit 0

$ docker compose images
CONTAINER           REPOSITORY          TAG                 PLATFORM            IMAGE ID            SIZE                CREATED
demo-app-1          demo-app            latest              linux/amd64         a2155723403f        141MB               58 minutes ago
demo-primary-1      postgres            17                  linux/amd64         4b444e65387d        471MB               6 days ago
demo-replica-a-1    postgres            17                  linux/amd64         4b444e65387d        471MB               6 days ago
demo-replica-b-1    postgres            17                  linux/amd64         4b444e65387d        471MB               6 days ago
# exit 0

$ docker image inspect --format '{{index .RepoTags 0}}  {{index .RepoDigests 0}}' postgres:17
grep FROM app/Dockerfile
docker image inspect --format 'demo-app:latest  {{.Id}}  built {{.Created}}' demo-app
docker compose exec -T app python -c "import psycopg, sys; print('python', sys.version.split()[0], 'psycopg', psycopg.__version__)"
docker compose exec -T primary postgres --version
postgres:17  postgres@sha256:00bac32e99d4924150fa2a55aa5ae7ef0cea493b04f9484af55219ca20152a57
FROM python:3.13-slim
demo-app:latest  sha256:a2155723403f63a9fc60ead609ee0ada0725d9565148772e9feecb4bdcc6a3eb  built 2026-12-25T07:55:29.052161228-06:00
python 3.13.18 psycopg 3.2.13
postgres (PostgreSQL) 17.12 (Debian 17.12-1.pgdg13+1)
# exit 0

$ rm -f "$JAR"
sql primary "UPDATE accounts SET balance = 0 WHERE user_id = 'ana'"
caught_up replica-a
caught_up replica-b
state
UPDATE 1
replica-a has replayed up to 0/4045900 or later
replica-b has replayed up to 0/4045900 or later
node      | balance | WAL position | replay paused
primary   | 0 | 0/4045900 | -
replica-a | 0 | 0/4045900 | false
replica-b | 0 | 0/4045900 | false
# exit 0

$ repl
replica   | state     | sent_lsn  | replay_lsn | bytes_behind
replica-a | streaming | 0/4045900 | 0/4045900  | 0
replica-b | streaming | 0/4045900 | 0/4045900  | 0
# exit 0

$ sql replica-a "SELECT pg_wal_replay_pause()" >/dev/null
sql replica-a "SELECT pg_is_wal_replay_paused()"
t
# exit 0

$ state
node      | balance | WAL position | replay paused
primary   | 0 | 0/4045900 | -
replica-a | 0 | 0/4045900 | true
replica-b | 0 | 0/4045900 | false
# exit 0

$ BEFORE=$(sql primary "SELECT pg_current_wal_lsn()")
echo "primary WAL before the deposit: $BEFORE"
curl -s -c "$JAR" -X POST localhost:8080/deposit
echo "cookie jar now holds: position=$(pos)"
echo "WAL records the deposit wrote ($BEFORE to $(pos)):"
docker compose exec -T primary pg_waldump -p /var/lib/postgresql/data/pg_wal -s "$BEFORE" -e "$(pos)"
primary WAL before the deposit: 0/4045900
{"deposited": 100, "balance": 100, "position": "0/4045970"}
cookie jar now holds: position=0/4045970
WAL records the deposit wrote (0/4045900 to 0/4045970):
rmgr: Heap        len (rec/tot):     71/    71, tx:        778, lsn: 0/04045900, prev 0/040458D8, desc: HOT_UPDATE old_xmax: 778, old_off: 26, old_infobits: [], flags: 0x60, new_xmax: 0, new_off: 27, blkref #0: rel 1663/5/16385 blk 0
rmgr: Transaction len (rec/tot):     34/    34, tx:        778, lsn: 0/04045948, prev 0/04045900, desc: COMMIT 2026-12-25 14:53:46.197794 UTC
# exit 0

$ caught_up replica-b
state
replica-b has replayed up to 0/4045970 or later
node      | balance | WAL position | replay paused
primary   | 100 | 0/4045970 | -
replica-a | 0 | 0/4045900 | true
replica-b | 100 | 0/4045970 | false
# exit 0

$ repl
replica   | state     | sent_lsn  | replay_lsn | bytes_behind
replica-a | streaming | 0/4045970 | 0/4045900  | 112
replica-b | streaming | 0/4045970 | 0/4045970  | 0
# exit 0

$ for r in replica-a replica-b; do
  echo "$r  received=$(sql $r 'SELECT pg_last_wal_receive_lsn()')  replayed=$(sql $r 'SELECT pg_last_wal_replay_lsn()')"
done
replica-a  received=0/4045970  replayed=0/4045900
replica-b  received=0/4045970  replayed=0/4045970
# exit 0

$ curl -s -b "$JAR" -w 'HTTP %{http_code}\n' 'localhost:8080/balance?routing=naive'
{"balance": 0, "served_by": "replica-a", "needed": "0/4045970", "replay_lsn": {"replica-a": "0/4045900", "replica-b": "0/4045970"}}
HTTP 200
# exit 0

$ echo "replica-a: $(sql replica-a "SELECT balance FROM accounts WHERE user_id = 'ana'")"
echo "primary:   $(sql primary "SELECT balance FROM accounts WHERE user_id = 'ana'")"
replica-a: 0
primary:   100
# exit 0

$ curl -s localhost:8080/status
echo "position in the cookie: $(pos)"
{"replay_lsn": {"replica-a": "0/4045900", "replica-b": "0/4045970"}}
position in the cookie: 0/4045970
# exit 0

$ for r in replica-a replica-b; do
  echo "$r: $(sql $r "SELECT pg_last_wal_replay_lsn() || ' >= $(pos) is ' || (pg_last_wal_replay_lsn() >= '$(pos)')")"
done
replica-a: 0/4045900 >= 0/4045970 is false
replica-b: 0/4045970 >= 0/4045970 is true
# exit 0

$ curl -s -b "$JAR" -w 'HTTP %{http_code}\n' localhost:8080/balance
{"balance": 100, "served_by": "replica-b", "needed": "0/4045970", "replay_lsn": {"replica-a": "0/4045900", "replica-b": "0/4045970"}}
HTTP 200
# exit 0

$ for i in $(seq 20); do
  curl -s -b "$JAR" localhost:8080/balance | jq -r '"\(.served_by) balance=\(.balance)"'
done | sort | uniq -c
  20 replica-b balance=100
# exit 0

$ sql replica-b "SELECT pg_wal_replay_pause()" >/dev/null
curl -s -b "$JAR" -c "$JAR" -X POST localhost:8080/deposit
echo "cookie jar now holds: position=$(pos)"
{"deposited": 100, "balance": 200, "position": "0/40459E0"}
cookie jar now holds: position=0/40459E0
# exit 0

$ state
node      | balance | WAL position | replay paused
primary   | 200 | 0/40459E0 | -
replica-a | 0 | 0/4045900 | true
replica-b | 100 | 0/4045970 | true
# exit 0

$ for r in replica-a replica-b; do
  echo "$r: $(sql $r "SELECT pg_last_wal_replay_lsn() || ' >= $(pos) is ' || (pg_last_wal_replay_lsn() >= '$(pos)')")"
done
replica-a: 0/4045900 >= 0/40459E0 is false
replica-b: 0/4045970 >= 0/40459E0 is false
# exit 0

$ curl -s -b "$JAR" -w 'HTTP %{http_code}\n' localhost:8080/balance
{"balance": 200, "served_by": "primary", "needed": "0/40459E0", "replay_lsn": {"replica-a": "0/4045900", "replica-b": "0/4045970"}}
HTTP 200
# exit 0

$ curl -s -b 'position=not-an-lsn' -w 'HTTP %{http_code}\n' localhost:8080/balance
{"balance": 200, "served_by": "primary", "needed": "not-an-lsn", "replay_lsn": {"replica-a": "0/4045900", "replica-b": "0/4045970"}}
HTTP 200
# exit 0

$ for i in 1 2 3 4; do
  curl -s localhost:8080/balance | jq -r '"\(.served_by) balance=\(.balance)"'
done
replica-b balance=100
replica-a balance=0
replica-b balance=100
replica-a balance=0
# exit 0

$ docker compose stop primary 2>&1
state
 Container demo-primary-1 Stopping
 Container demo-primary-1 Stopped
node      | balance | WAL position | replay paused
primary   | stopped
replica-a | 0 | 0/4045900 | true
replica-b | 100 | 0/4045970 | true
# exit 0

$ curl -s -b "$JAR" -w 'HTTP %{http_code}\n' localhost:8080/balance
{"error": "Can't confirm your latest balance. Try again."}
HTTP 503
# exit 0

$ docker compose logs app --since 1m --no-log-prefix | grep unreachable | tail -1
database unreachable: failed to resolve host 'primary': [Errno -2] Name or service not known
# exit 0

$ curl -s -b "$JAR" -w 'HTTP %{http_code}\n' 'localhost:8080/balance?routing=naive'
{"balance": 0, "served_by": "replica-a", "needed": "0/40459E0", "replay_lsn": {"replica-a": "0/4045900", "replica-b": "0/4045970"}}
HTTP 200
# exit 0

$ docker compose up -d --wait primary >/dev/null 2>&1
sql replica-a "SELECT pg_wal_replay_resume()" >/dev/null
sql replica-b "SELECT pg_wal_replay_resume()" >/dev/null
caught_up replica-a
caught_up replica-b
state
rm -f "$JAR"
replica-a has replayed up to 0/4045A58 or later
replica-b has replayed up to 0/4045A58 or later
node      | balance | WAL position | replay paused
primary   | 200 | 0/4045A58 | -
replica-a | 200 | 0/4045A58 | false
replica-b | 200 | 0/4045A58 | false
# exit 0

$ ./demo.sh | tail -3
echo "demo.sh exit: ${PIPESTATUS[0]}"
   OK: HTTP 503 and .error == "Can't confirm your latest balance. Try again."

All six steps gave the expected answer.
demo.sh exit: 0
# exit 0

