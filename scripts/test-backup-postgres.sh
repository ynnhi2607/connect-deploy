#!/usr/bin/env bash
# Unit test for backup-postgres.sh with fake docker/azcopy binaries.

set -Eeuo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
test_root="$(mktemp -d)"
trap 'rm -rf "$test_root"' EXIT

mkdir -p "$test_root/bin" "$test_root/deploy/backups"
touch "$test_root/deploy/.env.prod" "$test_root/deploy/compose.prod.yaml"

cat > "$test_root/bin/docker" <<'SCRIPT'
#!/usr/bin/env bash
if [[ "$*" == *pg_dump* ]]; then
  [[ "${FAKE_DUMP_FAIL:-0}" == "1" ]] && exit 1
  printf 'PGDMP fake archive'
  exit 0
fi
if [[ "$*" == *pg_restore* ]]; then
  cat > /dev/null
  [[ "${FAKE_RESTORE_FAIL:-0}" == "1" ]] && exit 1
  exit 0
fi
exit 0
SCRIPT
chmod +x "$test_root/bin/docker"

cat > "$test_root/bin/azcopy" <<'SCRIPT'
#!/usr/bin/env bash
if [[ "${FAKE_AZCOPY_FAIL:-0}" == "1" ]]; then
  exit 1
fi
if [[ "${AZCOPY_AUTO_LOGIN_TYPE:-}" != "MSI" ]]; then
  echo "AzCopy was not configured to use Managed Identity" >&2
  exit 1
fi
echo "$*" > "$FAKE_AZCOPY_LOG"
SCRIPT
chmod +x "$test_root/bin/azcopy"

printf 'old backup' > "$test_root/deploy/backups/connect-old.dump"
touch -d '10 days ago' "$test_root/deploy/backups/connect-old.dump"

run_backup() {
  PATH="$test_root/bin:$PATH" DEPLOY_PATH="$test_root/deploy" BACKUP_RETENTION_DAYS=7 \
    FAKE_AZCOPY_LOG="$test_root/azcopy.log" "$repo_root/scripts/backup-postgres.sh"
}

AZURE_BACKUP_CONTAINER_URL="https://example.blob.core.windows.net/postgres-backups" run_backup > /dev/null

mapfile -t backups < <(find "$test_root/deploy/backups" -name 'connect-*.dump')
test "${#backups[@]}" -eq 1
grep -q '^PGDMP' "${backups[0]}"
test ! -e "$test_root/deploy/backups/connect-old.dump"
grep -Eq '^copy .*/connect-[0-9]{8}T[0-9]{6}Z\.dump https://example\.blob\.core\.windows\.net/postgres-backups/connect-[0-9]{8}T[0-9]{6}Z\.dump --overwrite=false --check-length=true$' \
  "$test_root/azcopy.log"

expect_failure() {
  local description="$1"
  shift
  sleep 1
  if env "$@" bash -c "$(declare -f run_backup); test_root='$test_root'; repo_root='$repo_root'; run_backup" \
    > /dev/null 2>&1; then
    echo "Backup script unexpectedly accepted $description" >&2
    exit 1
  fi
  if find "$test_root/deploy/backups" -name '*.tmp' -print -quit | grep -q .; then
    echo "Backup script left a temporary file after $description" >&2
    exit 1
  fi
}

expect_failure "a failed dump" FAKE_DUMP_FAIL=1
expect_failure "an archive that fails verification" FAKE_RESTORE_FAIL=1
test "$(find "$test_root/deploy/backups" -name 'connect-*.dump' | wc -l)" -eq 1

expect_failure "a failed Azure upload" FAKE_AZCOPY_FAIL=1 \
  AZURE_BACKUP_CONTAINER_URL="https://example.blob.core.windows.net/postgres-backups"

echo "PostgreSQL backup script tests passed"
