#!/bin/bash
# The primary lets its standby copy and follow it: replication connections with a password, and the standby's slot.
set -e
echo "host replication all all scram-sha-256" >> "$PGDATA/pg_hba.conf"
psql -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "SELECT pg_create_physical_replication_slot('standby1')"
