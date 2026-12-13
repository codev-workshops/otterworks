#!/usr/bin/env bash
set -euo pipefail

source_host="${1:?usage: migrate-rds-to-k3s.sh SOURCE_RDS_HOST}"
[[ "$source_host" =~ ^[[:alnum:].-]+\.rds\.amazonaws\.com$ ]] || {
  echo "Expected an RDS hostname" >&2
  exit 2
}
: "${KUBECONFIG:?Set an explicit destination k3s kubeconfig}"
ns="${POSTGRES_NAMESPACE:-otterworks-platform}"

exec_db() { kubectl -n "$ns" exec -i postgres-0 -- "$@"; }
source_db() {
  # shellcheck disable=SC2016
  exec_db sh -ec 'export PGPASSWORD="$POSTGRES_PASSWORD" PGSSLMODE=require PGCONNECT_TIMEOUT=10; exec "$@"' sh \
    "$1" --host="$source_host" -U otterworks_admin "${@:2}"
}
target_db() { exec_db "$1" -U otterworks_admin "${@:2}"; }

unknown_roles="$(source_db psql -XAt -v ON_ERROR_STOP=1 -d postgres -c \
  "SELECT rolname FROM pg_roles WHERE rolname !~ '^(pg_|rds)' AND rolname <> 'otterworks_admin'")"
if [ -n "$unknown_roles" ]; then
  echo "Source has extra roles; migrate their ownership and privileges before using this script." >&2
  exit 1
fi

dbs="$(source_db psql -XAt -v ON_ERROR_STOP=1 -d postgres -c \
  "SELECT datname FROM pg_database WHERE datallowconn AND NOT datistemplate AND datname <> 'rdsadmin' ORDER BY datname")"
[[ -n "$dbs" ]]

table_counts() {
  "$1" psql -XAt -v ON_ERROR_STOP=1 -d "$2" <<'SQL'
SELECT format('SELECT json_build_array(%L, count(*)) FROM %I.%I',
              schemaname || '.' || tablename, schemaname, tablename)
FROM pg_tables
WHERE schemaname NOT IN ('pg_catalog', 'information_schema')
ORDER BY schemaname COLLATE "C", tablename COLLATE "C"
\gexec
SQL
}

while IFS= read -r db <&3; do
  [[ "$db" =~ ^[a-z_][a-z_0-9]*$ ]]
  if ! target_db psql -XAt -v ON_ERROR_STOP=1 -d postgres -c \
      "SELECT datname FROM pg_database WHERE datname = '${db}'" | grep -Fxq "$db"; then
    target_db createdb --template=template0 "$db"
  fi
  existing="$(table_counts target_db "$db")"
  if [ -n "$existing" ] && [ "${MIGRATION_VERIFY_EXISTING:-false}" != true ]; then
    echo "$db: destination is not empty; refusing to overwrite" >&2
    exit 1
  fi
  if [ -z "$existing" ]; then
    source_db pg_dump --format=custom --no-acl "$db" |
      target_db pg_restore --single-transaction --no-acl --no-owner -d "$db"
  fi
  before="$(table_counts source_db "$db")"
  after="$(table_counts target_db "$db")"
  [[ "$before" == "$after" ]] || { echo "$db: table row counts differ" >&2; exit 1; }
  printf '%s: verified %s tables, %s rows\n' "$db" \
    "$(printf '%s' "$after" | jq -s length)" \
    "$(printf '%s' "$after" | jq -s 'map(.[1]) | add // 0')"
done 3<<< "$dbs"
