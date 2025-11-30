#!/bin/bash

set -e

# Wait for PostgreSQL to be ready
until pg_isready -U "$POSTGRES_USER" -d "$POSTGRES_DB"; do
  echo "Waiting for PostgreSQL to be ready..."
  sleep 2
done

# Create replication user
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" <<-EOSQL
    -- Create replication user if not exists
    DO \$\$
    BEGIN
        IF NOT EXISTS (SELECT FROM pg_user WHERE usename = 'replicator') THEN
            CREATE USER replicator WITH REPLICATION ENCRYPTED PASSWORD '$POSTGRES_PASSWORD';
        END IF;
    END
    \$\$;

    -- Create replication
    SELECT pg_create_physical_replication_slot('replica_slot_1')
    WHERE NOT EXISTS (SELECT FROM pg_replication_slots WHERE slot_name = 'replica_slot_1');

    -- Grant necessary permissions
    GRANT CONNECT ON DATABASE "$POSTGRES_DB" TO replicator;
    GRANT USAGE ON SCHEMA spire TO replicator;
    GRANT SELECT ON ALL TABLES IN SCHEMA spire TO replicator;
    ALTER DEFAULT PRIVILEGES IN SCHEMA spire GRANT SELECT ON TABLES TO replicator;
EOSQL

if ! grep -q "host replication replicator" "$PGDATA/pg_hba.conf"; then
    echo "host replication replicator all md5" >> "$PGDATA/pg_hba.conf"
    echo "host all all all md5" >> "$PGDATA/pg_hba.conf"
    pg_ctl reload -D "$PGDATA"
fi

echo "Primary initialization complete!"