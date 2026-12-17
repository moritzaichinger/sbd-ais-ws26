#!/bin/sh
# Exit if any command fails
set -e
cd "$(dirname "$0")"

# Remove containers from a previous run (the volume with the data stays)
docker stop orderservice orderdb >/dev/null 2>&1 || true
docker rm orderservice orderdb >/dev/null 2>&1 || true

# docker build
docker build -t orderservice .

# docker run db
docker run -d \
  --name orderdb \
  --network host \
  --env-file debug.env \
  -v orderdb-data:/var/lib/postgresql/18/docker \
  postgres:18

# Wait until PostgreSQL accepts connections
echo "Waiting for the database ..."
tries=0
until docker exec orderdb sh -c 'pg_isready -h 127.0.0.1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" -q'; do
  tries=$((tries + 1))
  if [ "$tries" -ge 30 ]; then
    echo "Database did not start, check: docker logs orderdb"
    exit 1
  fi
  sleep 1
done

# docker run orderservice
docker run -d \
  --name orderservice \
  --network host \
  --env-file debug.env \
  orderservice

echo "Order System: http://localhost:3000"
