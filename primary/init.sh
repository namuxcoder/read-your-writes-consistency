#!/bin/bash
# Runs once, at first start of the primary (empty data directory only).
set -euo pipefail
psql -v ON_ERROR_STOP=1 -U postgres <<SQL
CREATE ROLE replicator WITH REPLICATION LOGIN PASSWORD '${REPL_PASSWORD}';
CREATE TABLE accounts (
  user_id text PRIMARY KEY,
  balance int  NOT NULL
);
INSERT INTO accounts VALUES ('ana', 0);
SQL
# "all" in the database column does not match replication connections.
echo "host replication replicator all scram-sha-256" >> "$PGDATA/pg_hba.conf"
