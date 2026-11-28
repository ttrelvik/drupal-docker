#!/bin/bash
set -euo pipefail

# --- ARGUMENT PARSING ---
if [ -z "${1:-}" ]; then
  echo "Usage: ./restore.sh <stack_name> [path_to_backup_file]"
  echo "Examples:"
  echo "  ./restore.sh drupal-dev"
  echo "  ./restore.sh drupal ./backups/2023-10-27_10-00-00/drupal-backup.tar.gz"
  exit 1
fi

STACK_NAME="$1"
MANUAL_BACKUP_PATH="${2:-}"

# --- CONFIGURATION ---
CONTAINER_FILTER="^${STACK_NAME}_drupal"
BACKUP_FILENAME="drupal-backup.tar.gz"
RESTORE_DEST_IN_CONTAINER="/tmp/$BACKUP_FILENAME"
EXTRACT_DIR="/tmp/restore_temp"
BACKUP_DIR_BASE="./backups"

# --- DETERMINE BACKUP TO RESTORE ---
if [ -n "$MANUAL_BACKUP_PATH" ]; then
  BACKUP_PATH="$MANUAL_BACKUP_PATH"
else
  # Find the most recent backup directory
  LATEST_BACKUP_DIR=$(find "$BACKUP_DIR_BASE" -mindepth 1 -maxdepth 1 -type d -printf '%T@ %p\n' 2>/dev/null | sort -nr | awk 'NR==1 { print $2 }')
  if [ -z "$LATEST_BACKUP_DIR" ]; then
    echo "Error: No backups found in $BACKUP_DIR_BASE"
    exit 1
  fi
  BACKUP_PATH="$LATEST_BACKUP_DIR/$BACKUP_FILENAME"
  echo "Found latest backup: $BACKUP_PATH"
fi

if [ ! -f "$BACKUP_PATH" ]; then
  echo "Error: Backup file not found at $BACKUP_PATH"
  exit 1
fi

# --- HELPER FUNCTIONS ---
get_container_id() {
  local id
  id=$(docker ps -q --filter "name=${CONTAINER_FILTER}" | head -n 1)
  if [ -z "$id" ]; then
    echo "Error: Could not find a running container with filter '${CONTAINER_FILTER}'." >&2
    exit 1
  fi
  echo "$id"
}

CONTAINER_ID=$(get_container_id)

run_in_container() {
  docker exec "$CONTAINER_ID" "$@"
}

cleanup_temp() {
  docker exec "$CONTAINER_ID" rm -rf "$RESTORE_DEST_IN_CONTAINER" "$EXTRACT_DIR" 2>/dev/null || true
}
trap cleanup_temp EXIT

run_psql() {
  docker exec "$CONTAINER_ID" sh -c '
    set -eu
    if [ -n "${POSTGRES_PASSWORD_FILE:-}" ] && [ -f "$POSTGRES_PASSWORD_FILE" ]; then
      PGPASSWORD=$(tr -d "\r\n" < "$POSTGRES_PASSWORD_FILE")
    elif [ -n "${DB_PASSWORD:-}" ]; then
      PGPASSWORD="$DB_PASSWORD"
    else
      echo "Error: Neither POSTGRES_PASSWORD_FILE nor DB_PASSWORD is available in the container." >&2
      exit 1
    fi
    export PGPASSWORD
    exec psql -h "$DB_HOST" -p "${DB_PORT:-5432}" -U "$DB_USER" -d "$DB_NAME" \
      -v ON_ERROR_STOP=1 -q -o /dev/null "$@"
  ' _ "$@"
}

# --- MAIN LOGIC ---
echo "Starting restore process for stack '$STACK_NAME'..."

echo "Step 1: Preparing settings.php..."
run_in_container cp /app/web/sites/default/default.settings.php /app/web/sites/default/settings.php
run_in_container chmod 664 /app/web/sites/default/settings.php
HASH_SALT=$(run_in_container php -r 'echo bin2hex(random_bytes(32));')
run_in_container sh -c 'printf "\n\$settings['\''hash_salt'\''] = '\''%s'\'';\n" "$1" >> /app/web/sites/default/settings.php' _ "$HASH_SALT"
run_in_container chown www-data:www-data /app/web/sites/default/settings.php

echo "Step 2: Copying backup archive into the container..."
docker cp "$BACKUP_PATH" "$CONTAINER_ID:$RESTORE_DEST_IN_CONTAINER"

echo "Step 3: Extracting the archive inside the container..."
run_in_container mkdir -p "$EXTRACT_DIR"
run_in_container tar -xzf "$RESTORE_DEST_IN_CONTAINER" -C "$EXTRACT_DIR"

echo "Step 4: Restoring the database..."
run_in_container drush sql:drop -y --quiet
echo "Ensuring required PostgreSQL extensions exist..."
run_psql -c "CREATE EXTENSION IF NOT EXISTS vector; CREATE EXTENSION IF NOT EXISTS pg_trgm;"
SQL_FILE="$EXTRACT_DIR/database/database.sql"
run_in_container sh -c '
  set -eu
  sql_file="$1"
  if awk "/^-- Name:/ { exit } /^DROP [A-Z]+ / && !/^DROP [A-Z]+ IF EXISTS / { found=1; exit } END { exit !found }" "$sql_file"; then
    sed -i -E "1,/^-- Name:/{
      s/^DROP (INDEX|SEQUENCE|TABLE|FUNCTION|EXTENSION|VIEW|TYPE|DOMAIN|TRIGGER|RULE|POLICY|SCHEMA) (IF EXISTS )?/DROP \1 IF EXISTS /
      s/^ALTER TABLE (IF EXISTS )?(ONLY )?([^ ]+) DROP CONSTRAINT (IF EXISTS )?/ALTER TABLE IF EXISTS \2\3 DROP CONSTRAINT IF EXISTS /
      s/^ALTER TABLE (IF EXISTS )?(ONLY )?([^ ]+) ALTER COLUMN (.+) DROP DEFAULT;/ALTER TABLE IF EXISTS \2\3 ALTER COLUMN \4 DROP DEFAULT;/
    }" "$sql_file"
  fi
' _ "$SQL_FILE"
run_psql -f "$SQL_FILE"

echo "Step 5: Restoring the files..."
run_in_container rsync -a --delete "$EXTRACT_DIR/files/" /app/web/sites/default/files/

echo "Step 6: Cleaning up temporary files in container..."
run_in_container rm -f "$RESTORE_DEST_IN_CONTAINER"
run_in_container rm -rf "$EXTRACT_DIR"

echo "Step 7: Finalizing the site..."
echo "Setting file permissions..."
run_in_container chown -R www-data:www-data /app/web/sites/default/files
echo "Running database updates..."
run_in_container drush updb -y
echo "Disabling maintenance mode..."
run_in_container drush sset system.maintenance_mode 0 -y
echo "Clearing caches..."
run_in_container drush cr

echo "✅ Restore complete!"

