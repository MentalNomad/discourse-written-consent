#!/usr/bin/env bash
# Disposable PostgreSQL, no host ports. Build dependencies before creating the
# internal test network. Only synthetic fixtures run on the isolated network.
set -euo pipefail
cd "$(dirname "$0")/../.."
case "${1:-}" in
  "") ;;
  --integration) test -f tests/integration_entry.rb ;;
  *) echo "Usage: bash scripts/storage/run.sh [--integration]" >&2; exit 2 ;;
esac

token="excom-check-$(cat /proc/sys/kernel/random/uuid)"
pg_image='postgres:16.11-alpine@sha256:4327b9fd295502f326f44153a1045a7170ddbfffed1c3829798328556cfd09e2'
db_id=""
network_id=""
runner_id=""
cleanup() {
  if [[ -n "$runner_id" ]]; then docker rm --force --volumes "$runner_id" >/dev/null; fi
  if [[ -n "$db_id" ]]; then docker rm --force --volumes "$db_id" >/dev/null; fi
  if [[ -n "$network_id" ]]; then docker network rm "$network_id" >/dev/null; fi
}
trap cleanup EXIT

runner_image=$(docker build --quiet scripts/storage)
export POSTGRES_PASSWORD
POSTGRES_PASSWORD=$(cat /proc/sys/kernel/random/uuid)
docker image inspect "$pg_image" >/dev/null 2>&1 || docker pull "$pg_image"
network_id=$(docker network create --internal "$token")
db_id=$(docker run --detach --name "$token-db" --network "$token" --network-alias db \
  --tmpfs /var/lib/postgresql/data:rw --env POSTGRES_DB=consent_synthetic \
  --env POSTGRES_PASSWORD "$pg_image")
for ((i=0; i<60; i++)); do
  if docker exec "$db_id" pg_isready -h 127.0.0.1 -U postgres -d consent_synthetic >/dev/null; then break; fi
  sleep .25
done
docker exec "$db_id" pg_isready -h 127.0.0.1 -U postgres -d consent_synthetic
mounts=()
for item in lib config db tests app jobs plugin.rb scripts/storage; do
  if [[ -e "$item" ]]; then
    mounts+=(--mount "type=bind,src=$PWD/$item,dst=/project/$item,readonly")
  fi
done
runner_id=$(docker create --name "$token-ruby" --network "$token" --read-only \
  --tmpfs /tmp:rw --env RAILS_ENV=test --env RACK_ENV=test --env HOME=/tmp --env POSTGRES_PASSWORD \
  "${mounts[@]}" "$runner_image" ruby scripts/storage/check.rb "$@")
docker start --attach "$runner_id"
test "$(docker inspect --format '{{.State.ExitCode}}' "$runner_id")" = 0
