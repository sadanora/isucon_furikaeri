#!/bin/sh
set -eu
export PGHOST=/nonexistent PGPORT="$ISUREAL_DB_PORT" PGDATABASE="$ISUREAL_DB_NAME"
export PGUSER="$ISUREAL_DB_USER" PGPASSWORD="$ISUREAL_DB_PASSWORD"
exec /usr/local/bin/isureal-spinel -p 8082 -w 1
