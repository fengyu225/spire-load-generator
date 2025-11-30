#!/bin/bash

while true; do
    clear
    echo "=== PostgreSQL Connection Monitor ==="
    echo "Time: $(date '+%H:%M:%S')"
    echo ""
    
    echo "PRIMARY (postgres) Connections:"
    docker exec spire-db-primary psql -U spire -d spire-db -t -c "
    SELECT COUNT(*) || ' active connections' 
    FROM pg_stat_activity 
    WHERE datname = 'spire-db' AND state = 'active';"
    
    docker exec spire-db-primary psql -U spire -d spire-db -t -c "
    SELECT usename || ': ' || COUNT(*) as conn_count
    FROM pg_stat_activity 
    WHERE datname = 'spire-db' 
    GROUP BY usename;"
    
    echo ""
    echo "REPLICA1 (postgres-replica1) Connections:"
    docker exec spire-db-replica1 psql -U spire -d spire-db -t -c "
    SELECT COUNT(*) || ' active connections' 
    FROM pg_stat_activity 
    WHERE datname = 'spire-db' AND state = 'active';"
    
    docker exec spire-db-replica1 psql -U spire -d spire-db -t -c "
    SELECT usename || ': ' || COUNT(*) as conn_count
    FROM pg_stat_activity 
    WHERE datname = 'spire-db' 
    GROUP BY usename;"
    
    sleep 2
done
EOF
