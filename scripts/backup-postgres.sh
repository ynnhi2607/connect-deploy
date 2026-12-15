#!/usr/bin/env bash
# Daily logical backup of the production PostgreSQL database.
# Custom-format dump (compressed, restorable selectively), verified with pg_restore --list,
# written atomically, uploaded to Azure Blob with the VM's managed identity, pruned locally.

set -Eeuo pipefail

deploy_path="${DEPLOY_PATH:-/opt/connect}"
backup_dir="${BACKUP_DIR:-$deploy_path/backups}"
retention_days="${BACKUP_RETENTION_DAYS:-7}"
azure_backup_container_url="${AZURE_BACKUP_CONTAINER_URL:-}"

if [[ ! "$retention_days" =~ ^[0-9]+$ ]]; then
  echo "BACKUP_RETENTION_DAYS must be a non-negative integer" >&2
  exit 1
fi

cd "$deploy_path"

if [[ ! -f .env.prod ]]; then
  echo "Missing $deploy_path/.env.prod" >&2
  exit 1
fi

mkdir -p "$backup_dir"
chmod 700 "$backup_dir"
umask 077

timestamp="$(date -u +%Y%m%dT%H%M%SZ)"
backup="$backup_dir/connect-$timestamp.dump"
temp="$backup.tmp"

cleanup() {
  rm -f "$temp"
}
trap cleanup EXIT

compose=(
  docker compose
  --env-file .env.prod
  -f compose.prod.yaml
)

"${compose[@]}" exec -T postgres sh -c \
  'exec pg_dump --format=custom --compress=9 --no-owner -U "$POSTGRES_USER" -d "$POSTGRES_DB"' > "$temp"
test -s "$temp"
# A truncated or corrupt archive fails to list its table of contents.
"${compose[@]}" exec -T postgres pg_restore --list < "$temp" > /dev/null
mv "$temp" "$backup"

if [[ -n "$azure_backup_container_url" ]]; then
  if ! command -v azcopy > /dev/null 2>&1; then
    echo "azcopy is required when AZURE_BACKUP_CONTAINER_URL is set" >&2
    exit 1
  fi

  destination="${azure_backup_container_url%/}/$(basename "$backup")"
  AZCOPY_AUTO_LOGIN_TYPE=MSI azcopy copy \
    "$backup" \
    "$destination" \
    --overwrite=false \
    --check-length=true
fi

find "$backup_dir" \
  -type f \
  -name 'connect-*.dump' \
  -mtime "+$retention_days" \
  -print \
  -delete

if [[ -n "$azure_backup_container_url" ]]; then
  echo "Backup verified and uploaded: $backup"
else
  echo "Backup verified: $backup"
fi
