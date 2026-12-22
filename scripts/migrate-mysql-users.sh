#!/usr/bin/env bash
# One-off copy of users from the legacy MySQL schema into the PostgreSQL schema created by the
# backend's Flyway migrations (users as of V6: with a unique username). Idempotent: re-running skips
# emails that already exist.
#
# Required environment:
#   MYSQL_CONTAINER      running MySQL container holding the legacy `users` table
#   MYSQL_DATABASE       legacy database name (default: connectspace)
#   MYSQL_USER           legacy database user
#   MYSQL_PASSWORD       legacy database password
#   POSTGRES_CONTAINER   running PostgreSQL container (schema already migrated by the backend)
#   POSTGRES_DB          target database (default: connect)
#   POSTGRES_USER        target user (default: connect)

set -Eeuo pipefail

: "${MYSQL_CONTAINER:?MYSQL_CONTAINER is required}"
: "${MYSQL_USER:?MYSQL_USER is required}"
: "${MYSQL_PASSWORD:?MYSQL_PASSWORD is required}"
: "${POSTGRES_CONTAINER:?POSTGRES_CONTAINER is required}"
mysql_database="${MYSQL_DATABASE:-connectspace}"
postgres_db="${POSTGRES_DB:-connect}"
postgres_user="${POSTGRES_USER:-connect}"

work_dir="$(mktemp -d)"
trap 'rm -rf "$work_dir"' EXIT
umask 077

mysql_query() {
  docker exec -i -e MYSQL_PWD="$MYSQL_PASSWORD" "$MYSQL_CONTAINER" \
    mysql --batch --skip-column-names -u"$MYSQL_USER" "$mysql_database" -e "$1"
}

psql_exec() {
  docker exec -i "$POSTGRES_CONTAINER" \
    psql -v ON_ERROR_STOP=1 -X -q -U "$postgres_user" -d "$postgres_db" "$@"
}

# MySQL batch mode escapes tab/newline/backslash the same way PostgreSQL COPY text format expects;
# only NULL needs translating (MySQL prints the bare word NULL, COPY expects \N). Only the
# password column is nullable, and a real BCrypt hash is never the string "NULL".
mysql_query "SELECT email, name, password_hash, DATE_FORMAT(created_at, '%Y-%m-%d %H:%i:%s.%f')
             FROM users ORDER BY id" \
  | awk -F '\t' -v OFS='\t' '$3 == "NULL" { $3 = "\\N" } { print }' > "$work_dir/users.tsv"

source_count="$(wc -l < "$work_dir/users.tsv" | tr -d ' ')"
echo "Exported $source_count legacy users"

psql_exec -c "CREATE UNLOGGED TABLE IF NOT EXISTS legacy_users_import (
                email text NOT NULL, name text NOT NULL, password_hash text, created_at timestamp NOT NULL);
              TRUNCATE legacy_users_import;"
psql_exec -c "\\copy legacy_users_import FROM pstdin" < "$work_dir/users.tsv"

inserted="$(psql_exec -t -A <<'SQL'
WITH prepared AS (
  SELECT uuidv7() AS id,
         lower(btrim(email)) AS email,
         COALESCE(NULLIF(btrim(left(name, 80)), ''), split_part(lower(btrim(email)), '@', 1)) AS display_name,
         CASE
           WHEN password_hash IS NULL THEN NULL
           WHEN password_hash LIKE '{%' THEN password_hash
           ELSE '{bcrypt}' || password_hash
         END AS password_hash,
         created_at AT TIME ZONE 'UTC' AS created_at
  FROM legacy_users_import
), inserted AS (
  -- username: same rule as the backend's V6 backfill (slug of the display name + random tail of the
  -- UUIDv7 id); users can change it in Settings.
  INSERT INTO users (id, email, username, display_name, password_hash, created_at, updated_at)
  SELECT id,
         email,
         left(CASE WHEN length(regexp_replace(lower(display_name), '[^a-z0-9_.]', '', 'g')) >= 2
                   THEN regexp_replace(lower(display_name), '[^a-z0-9_.]', '', 'g')
                   ELSE 'user' END, 19)
           || '_' || right(replace(id::text, '-', ''), 12),
         display_name,
         password_hash,
         created_at,
         now()
  FROM prepared
  ON CONFLICT (email) DO NOTHING
  RETURNING 1
)
SELECT count(*) FROM inserted;
SQL
)"

missing="$(psql_exec -t -A -c "SELECT count(*) FROM legacy_users_import l
                                 WHERE NOT EXISTS (SELECT 1 FROM users u WHERE u.email = lower(btrim(l.email)));")"
psql_exec -c "DROP TABLE legacy_users_import;"

echo "Inserted $inserted users (already present: $((source_count - inserted)))"
if [[ "$missing" != "0" ]]; then
  echo "Verification failed: $missing legacy users are missing in PostgreSQL" >&2
  exit 1
fi
echo "Verified: every legacy user exists in PostgreSQL"
