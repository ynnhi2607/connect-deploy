#!/usr/bin/env bash
# Integration test for migrate-mysql-users.sh against real MySQL 8.4 and PostgreSQL 18 containers.
# The target schema mirrors the backend's users table after its Flyway migrations (V1 + V6 username).

set -Eeuo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
suffix="$$"
mysql_container="connect-test-mysql-$suffix"
postgres_container="connect-test-postgres-$suffix"

cleanup() {
  docker rm -f "$mysql_container" "$postgres_container" > /dev/null 2>&1 || true
}
trap cleanup EXIT

docker run -d --name "$mysql_container" \
  -e MYSQL_DATABASE=connectspace -e MYSQL_USER=connect -e MYSQL_PASSWORD=legacy-pass \
  -e MYSQL_ROOT_PASSWORD=root-pass mysql:8.4 > /dev/null
docker run -d --name "$postgres_container" \
  -e POSTGRES_DB=connect -e POSTGRES_USER=connect -e POSTGRES_PASSWORD=pg-pass postgres:18-alpine > /dev/null

for _ in $(seq 1 60); do
  if docker exec "$mysql_container" mysqladmin ping -h 127.0.0.1 -uroot -proot-pass --silent 2> /dev/null \
    && docker exec "$postgres_container" pg_isready -U connect -d connect > /dev/null 2>&1 \
    && docker exec -e MYSQL_PWD=legacy-pass "$mysql_container" mysql -uconnect connectspace -e 'SELECT 1' > /dev/null 2>&1; then
    break
  fi
  sleep 2
done

docker exec -i -e MYSQL_PWD=legacy-pass "$mysql_container" mysql -uconnect connectspace <<'SQL'
CREATE TABLE users (
  id bigint NOT NULL AUTO_INCREMENT PRIMARY KEY,
  auth_provider enum('GOOGLE','LOCAL') NOT NULL,
  created_at datetime(6) NOT NULL,
  email varchar(160) NOT NULL UNIQUE,
  name varchar(80) NOT NULL,
  password_hash varchar(255) DEFAULT NULL,
  provider_id varchar(160) DEFAULT NULL
) DEFAULT CHARSET=utf8mb4;
INSERT INTO users (auth_provider, created_at, email, name, password_hash) VALUES
  ('LOCAL', '2026-10-01 08:00:00.123456', 'Alice@Example.com', 'Alice', '$2a$10$abcdefghijklmnopqrstuuMEVd3a8m6lO2u4Y2PZr9F1v7vY0sY0a'),
  ('LOCAL', '2026-10-02 09:30:00.000000', 'tab@example.com', 'Tab\tName', '$2a$10$zyxwvutsrqponmlkjihgfeMEVd3a8m6lO2u4Y2PZr9F1v7vY0sY0b'),
  ('GOOGLE', '2026-10-03 10:00:00.000000', 'google@example.com', 'Nguyễn Văn A', NULL);
SQL

docker exec -i "$postgres_container" psql -v ON_ERROR_STOP=1 -q -U connect -d connect <<'SQL'
CREATE TABLE users (
    id uuid PRIMARY KEY, email varchar(254) NOT NULL, display_name varchar(80) NOT NULL,
    password_hash varchar(255), created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(), username varchar(32) NOT NULL,
    CONSTRAINT users_email_key UNIQUE (email),
    CONSTRAINT users_username_key UNIQUE (username),
    CONSTRAINT users_username_format CHECK (username ~ '^[a-z0-9_.]{2,32}$'),
    CONSTRAINT users_email_normalized CHECK (email = lower(btrim(email)) AND email <> ''),
    CONSTRAINT users_display_name_not_blank CHECK (btrim(display_name) <> ''));
SQL

run_migration() {
  MYSQL_CONTAINER="$mysql_container" MYSQL_USER=connect MYSQL_PASSWORD=legacy-pass \
    POSTGRES_CONTAINER="$postgres_container" "$repo_root/scripts/migrate-mysql-users.sh"
}

first_run="$(run_migration)"
grep -q 'Inserted 3 users' <<< "$first_run"
second_run="$(run_migration)"
grep -q 'Inserted 0 users (already present: 3)' <<< "$second_run"

query() {
  docker exec "$postgres_container" psql -t -A -U connect -d connect -c "$1"
}

test "$(query "SELECT count(*) FROM users")" = "3"
test "$(query "SELECT password_hash FROM users WHERE email = 'alice@example.com'")" \
  = '{bcrypt}$2a$10$abcdefghijklmnopqrstuuMEVd3a8m6lO2u4Y2PZr9F1v7vY0sY0a'
test "$(query "SELECT created_at = '2026-10-01 08:00:00.123456+00' FROM users WHERE email = 'alice@example.com'")" = "t"
test "$(query "SELECT display_name = E'Tab\\tName' FROM users WHERE email = 'tab@example.com'")" = "t"
test "$(query "SELECT display_name FROM users WHERE email = 'google@example.com'")" = "Nguyễn Văn A"
test "$(query "SELECT password_hash IS NULL FROM users WHERE email = 'google@example.com'")" = "t"
test "$(query "SELECT to_regclass('legacy_users_import') IS NULL")" = "t"
# Usernames follow the backend's V6 rule: slug of the display name (or "user") + "_" + 12 hex chars.
test "$(query "SELECT username ~ '^alice_[0-9a-f]{12}$' FROM users WHERE email = 'alice@example.com'")" = "t"
test "$(query "SELECT username ~ '^tabname_[0-9a-f]{12}$' FROM users WHERE email = 'tab@example.com'")" = "t"
test "$(query "SELECT username ~ '^[a-z0-9_.]{2,19}_[0-9a-f]{12}$' FROM users WHERE email = 'google@example.com'")" = "t"
test "$(query "SELECT count(DISTINCT username) FROM users")" = "3"

echo "migrate-mysql-users tests passed"
