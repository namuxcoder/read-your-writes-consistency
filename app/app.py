"""Read-your-writes demo app: one primary, two async replicas, one bank balance.

Deposit: commit on the primary, then remember the WAL position (LSN) in a cookie.
Every read moves that position forward too, so a balance never goes backwards.
Balance: read from a replica whose replay LSN is at or past that position, else from
the primary. If the primary is needed and cannot be reached, return 503. For a bank,
an error is better than an old balance.
"""
import itertools
import json
import os
import threading
import time
from http.cookies import SimpleCookie
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

import psycopg

PRIMARY_DSN = os.environ["PRIMARY_DSN"]
REPLICAS = dict(item.split("=", 1) for item in os.environ["REPLICAS"].split(";"))
POLL_S = int(os.environ.get("POLL_MS", "50")) / 1000
USER = "ana"  # one hard-coded user: this is a local demo
NAIVE_REPLICA = next(iter(REPLICAS))  # the read without the fix always uses replica-a
UNREACHABLE = "Can't confirm your latest balance. Try again."
# A lost connection can hide a deposit that went through, so never tell the user to just try again.
DEPOSIT_UNKNOWN = "Can't confirm your deposit. Check your balance before you try again."

# Last polled replay LSN per replica, as an int. None means out of rotation.
replay_lsn = {name: None for name in REPLICAS}
_rr = itertools.count()


def lsn_to_int(lsn: str) -> int:
    hi, lo = lsn.split("/")
    return (int(hi, 16) << 32) + int(lo, 16)


def int_to_lsn(n: int) -> str:
    return f"{n >> 32:X}/{n & 0xFFFFFFFF:X}"


def connect(dsn: str, **kwargs) -> psycopg.Connection:
    return psycopg.connect(dsn, connect_timeout=2, **kwargs)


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


def pick_node(needed: float | None) -> str:
    """A replica at or past the position, round robin. None: any replica. Else the primary."""
    ready = [n for n, pos in replay_lsn.items()
             if pos is not None and (needed is None or pos >= needed)]
    if not ready:
        return "primary"
    return ready[next(_rr) % len(ready)]


def dsn_for(node: str) -> str:
    return PRIMARY_DSN if node == "primary" else REPLICAS[node]


class Handler(BaseHTTPRequestHandler):
    def reply(self, code: int, body: dict, position: str | None = None) -> None:
        data = json.dumps(body).encode() + b"\n"
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        if position:  # the app remembers the position for this browser
            self.send_header("Set-Cookie", f"position={position}; HttpOnly; Path=/; SameSite=Strict")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def handle_request(self, action, error: str = UNREACHABLE) -> None:
        try:
            action()
        except psycopg.OperationalError as e:
            print(f"database unreachable: {str(e).strip()}", flush=True)
            self.reply(503, {"error": error})

    def positions(self) -> dict:
        return {n: (int_to_lsn(p) if p is not None else None) for n, p in replay_lsn.items()}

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

        self.handle_request(action, DEPOSIT_UNKNOWN)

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
                # Read the node's position after the balance, so it is at or past what the user just saw.
                seen = lsn_to_int(conn.execute(
                    "SELECT CASE WHEN pg_is_in_recovery() THEN pg_last_wal_replay_lsn()"
                    " ELSE pg_current_wal_lsn() END::text").fetchone()[0])
            behind = needed is not None and needed != float("inf") and seen < needed  # only the naive read
            self.reply(200, {"balance": balance, "served_by": node, "needed": position,
                             "replay_lsn": self.positions()}, None if behind else int_to_lsn(seen))

        self.handle_request(action)

    def log_message(self, fmt, *args):
        print(f"{self.command} {self.path} cookie={self.headers.get('Cookie')}", flush=True)


if __name__ == "__main__":
    for name, dsn in REPLICAS.items():
        threading.Thread(target=poll_replica, args=(name, dsn), daemon=True).start()
    ThreadingHTTPServer(("0.0.0.0", 8080), Handler).serve_forever()
