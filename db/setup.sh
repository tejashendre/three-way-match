#!/bin/bash
# Runs once, when the PostgreSQL volume is empty. init.sql creates the supply_chain database;
# everything after it must run inside that database, not in the default one.
set -e
run() { psql -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$1" -f "$2"; }
run postgres /db/init.sql
for file in /db/migrations/*.sql; do run supply_chain "$file"; done
run supply_chain /db/seed_phase2.sql
