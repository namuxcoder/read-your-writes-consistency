"""Read-your-writes router for one PostgreSQL primary and N async replicas.

Write: commit on the primary, return the WAL position (LSN) in X-Consistency-Token.
Read:  if the request carries a token, use only replicas whose replay LSN >= token.
       If no replica qualifies, read from the primary. No token: any replica.
"""
import itertools
import json
import os
import re
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

import psycopg

PRIMARY_DSN = os.environ["PRIMARY_DSN"]
REPLICAS = dict(item.split("=", 1) for item in os.environ["REPLICAS"].split(";"))
POLL_S = int(os.environ.get("POLL_MS", "50")) / 1000

# Last polled replay LSN per replica, as an int. None means out of rotation.
replay_lsn = {name: None for name in REPLICAS}
_rr = itertools.count()


def lsn_to_int(lsn: str) -> int:
    hi, lo = lsn.split("/")
    return (int(hi, 16) << 32) + int(lo, 16)


def int_to_lsn(n: int) -> str:
    return f"{n >> 32:X}/{n & 0xFFFFFFFF:X}"


def poll_replica(name: str, dsn: str) -> None:
    """Keep replay_lsn[name] current. The value can only be older than the truth,
    never newer, because replay only moves forward. So a stale poll can send a read
    to the primary when it did not need to, but never to a replica that is behind."""
    while True:
        try:
            with psycopg.connect(dsn, autocommit=True, connect_timeout=2) as conn:
                while True:
                    row = conn.execute("SELECT pg_last_wal_replay_lsn()::text").fetchone()
                    replay_lsn[name] = lsn_to_int(row[0]) if row[0] else None
                    time.sleep(POLL_S)
        except psycopg.Error as e:
            replay_lsn[name] = None
            print(f"poll {name}: {e}", flush=True)
            time.sleep(1)


def pick_node(needed: int | None, naive: bool) -> str:
    if naive:  # no routing rule: plain round robin, shows the stale-read problem
        ready = list(REPLICAS)
    else:
        ready = [n for n, pos in replay_lsn.items()
                 if pos is not None and (needed is None or pos >= needed)]
    if not ready:
        return "primary"
    return ready[next(_rr) % len(ready)]


def dsn_for(node: str) -> str:
    return PRIMARY_DSN if node == "primary" else REPLICAS[node]


class Handler(BaseHTTPRequestHandler):
    def send_json(self, code: int, body: dict, headers: dict | None = None) -> None:
        data = json.dumps(body, indent=2).encode() + b"\n"
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def positions(self) -> dict:
        return {n: (int_to_lsn(p) if p is not None else None) for n, p in replay_lsn.items()}

    def do_POST(self) -> None:
        if self.path != "/orders":
            return self.send_json(404, {"error": "not found"})
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        with psycopg.connect(PRIMARY_DSN) as conn:
            order_id = conn.execute(
                "INSERT INTO orders (customer_id, item) VALUES (%s, %s) RETURNING id",
                (body.get("customer_id", 123), body.get("item", "widget"))).fetchone()[0]
            conn.commit()
            # After a synchronous commit, the WAL write position is at or past the commit record.
            token = conn.execute("SELECT pg_current_wal_lsn()::text").fetchone()[0]
        self.send_json(201, {"id": order_id, "token": token},
                       {"X-Consistency-Token": token, "X-Served-By": "primary"})

    def do_GET(self) -> None:
        url = urlparse(self.path)
        if url.path == "/status":
            return self.send_json(200, {"replay_lsn": self.positions()})
        m = re.fullmatch(r"/orders/(\d+)", url.path)
        if not m:
            return self.send_json(404, {"error": "not found"})
        token = self.headers.get("X-Consistency-Token")
        naive = parse_qs(url.query).get("routing") == ["naive"]
        node = pick_node(lsn_to_int(token) if token else None, naive)
        with psycopg.connect(dsn_for(node), autocommit=True) as conn:
            row = conn.execute("SELECT id, customer_id, item FROM orders WHERE id = %s",
                               (int(m.group(1)),)).fetchone()
        body = {"served_by": node, "token": token, "replay_lsn": self.positions(),
                "order": dict(zip(("id", "customer_id", "item"), row)) if row else None}
        self.send_json(200 if row else 404, body, {"X-Served-By": node})

    def log_message(self, fmt, *args):
        print(f"{self.command} {self.path} token={self.headers.get('X-Consistency-Token')}", flush=True)


if __name__ == "__main__":
    for name, dsn in REPLICAS.items():
        threading.Thread(target=poll_replica, args=(name, dsn), daemon=True).start()
    ThreadingHTTPServer(("0.0.0.0", 8080), Handler).serve_forever()
