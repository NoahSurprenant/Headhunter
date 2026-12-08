#!/usr/bin/env bash
#
# The chart's sql-exporter against a real PostgreSQL, in plain Docker (run.sh covers SQL Server only):
# the chart's two images, its rendered config files, start script and env, and a password full of the
# characters a connection URL gives meaning to. A sql_exporter bump that breaks the pgx:// connection
# or a pg_* collector fails here. As .github/workflows/helm-chart.yml runs it; needs docker, helm and yq:
#
#   charts/headhunter/e2e/sql-exporter-postgres.sh
set -euo pipefail

CHART="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NAME=sql-exporter-pg
PASSWORD='a b:c@d/e?f#g%h+i&j=k\l'
WORK="$(mktemp -d)"
trap 'docker rm -f "$NAME" "$NAME-db" >/dev/null 2>&1; docker network rm "$NAME" >/dev/null 2>&1; rm -rf "$WORK"' EXIT
fail() { echo "::error::$*"; docker logs "$NAME" 2>&1 | tail -50; exit 1; }

render() {
  helm template ci "$CHART" -n ci -f "$CHART/ci/postgres-values.yaml" --show-only "templates/$1.yaml" | grep -v '^# Source:'
}
exporter="$(render sql-exporter)"
container() { yq "select(.kind == \"Deployment\") | .spec.template.spec.containers[0]$1" <<<"$exporter"; }
env_value() { container " | .env[] | select(.name == \"$1\") | .value"; }

mkdir "$WORK/config"
for key in $(yq 'select(.kind == "ConfigMap") | .data | keys | .[]' <<<"$exporter"); do
  key="$key" yq 'select(.kind == "ConfigMap") | .data[strenv(key)]' <<<"$exporter" >"$WORK/config/$key"
done
chmod -R a+rX "$WORK"

db_image="$(render postgres | yq 'select(.kind == "Deployment") | .spec.template.spec.containers[0].image')"
db_name="$(env_value DB_NAME)"
db_user="$(env_value DB_USER)"

docker network create "$NAME" >/dev/null
docker run -d --name "$NAME-db" --network "$NAME" --network-alias "$(env_value DB_HOST)" \
  -e POSTGRES_USER="$db_user" -e POSTGRES_PASSWORD="$PASSWORD" -e POSTGRES_DB="$db_name" \
  "$db_image" -c shared_preload_libraries=pg_stat_statements >/dev/null
# Over TCP: the server that initialises the data directory listens on its socket only.
for _ in $(seq 60); do
  docker exec "$NAME-db" pg_isready -q -h 127.0.0.1 && break
  sleep 2
done
docker exec "$NAME-db" psql -v ON_ERROR_STOP=1 -U "$db_user" -d "$db_name" -c 'CREATE EXTENSION pg_stat_statements'

docker run -d --name "$NAME" --network "$NAME" -p 127.0.0.1:19399:9399 \
  --user 65534 --read-only --tmpfs /tmp -v "$WORK/config:/config:ro" -e HOME=/tmp \
  -e DB_HOST="$(env_value DB_HOST)" -e DB_PORT="$(env_value DB_PORT)" -e DB_NAME="$db_name" \
  -e DB_USER="$db_user" -e DB_PASSWORD="$PASSWORD" -e DSN_OPTIONS="$(env_value DSN_OPTIONS)" \
  --entrypoint /bin/sh "$(container .image)" -c "$(container '.args[0]')" >/dev/null

metrics=""
for _ in $(seq 30); do
  metrics="$(curl -fs localhost:19399/metrics || true)"
  grep -q '^pg_max_connections' <<<"$metrics" && break
  sleep 2
done
# One metric from each of the four collectors.
for metric in pg_max_connections pg_blocked_requests 'pg_query_calls_total{' pg_wal_directory_bytes; do
  grep -q "^$metric" <<<"$metrics" || fail "No $metric from sql-exporter"
done
# A query that fails only drops its own metrics, and says so in the log.
if docker logs "$NAME" 2>&1 | grep -q 'level=ERROR'; then
  fail "sql-exporter logged errors"
fi
echo "sql-exporter reads PostgreSQL."
