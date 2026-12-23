#!/bin/bash
# Clone the primary once, then run as a hot standby (async streaming replication).
set -euo pipefail
if [ ! -s "$PGDATA/PG_VERSION" ]; then
  until pg_isready -q -h primary -U postgres; do sleep 1; done
  PGPASSWORD="$REPL_PASSWORD" pg_basebackup -h primary -U replicator -D "$PGDATA" -R -X stream
  chmod 700 "$PGDATA"
fi
exec postgres
