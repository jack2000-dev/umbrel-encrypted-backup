#!/usr/bin/env bash
# Encrypted offsite backup script for Umbrel using Kopia + Rclone.
#
# - Safely dumps all running PostgreSQL & MySQL/MariaDB Docker containers using
#   each container's own internal environment variables (no hardcoded secrets).
# - Safely dumps all SQLite 3 databases using `sqlite3 .backup`.
# - Automatically excludes live Postgres/MySQL data directories, Redis, caches,
#   and temp files from the raw app-data snapshot.
# - Encrypts and deduplicates everything client-side with Kopia before Rclone
#   uploads it to Google Drive (or any other Rclone remote).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

# Load optional user overrides
if [[ -f "${REPO_DIR}/config.env" ]]; then
    # shellcheck disable=SC1091
    source "${REPO_DIR}/config.env"
fi

# --- Configuration (override via config.env) ---
UMBREL_HOME="${UMBREL_HOME:-/home/umbrel}"
APP_DATA_DIR="${APP_DATA_DIR:-${UMBREL_HOME}/umbrel/app-data}"
STAGING_DIR="${STAGING_DIR:-${UMBREL_HOME}/backup-staging}"
PASS_FILE="${PASS_FILE:-${UMBREL_HOME}/.kopia-pass}"
LOG_FILE="${LOG_FILE:-${REPO_DIR}/backup.log}"
CUSTOM_EXCLUDES_FILE="${CUSTOM_EXCLUDES_FILE:-${REPO_DIR}/custom-excludes.txt}"

# Ensure Kopia and Rclone use the umbrel user's config even when run via root/systemd
export KOPIA_CONFIG_PATH="${KOPIA_CONFIG_PATH:-${UMBREL_HOME}/.config/kopia/repository.config}"
export RCLONE_CONFIG="${RCLONE_CONFIG:-${UMBREL_HOME}/.config/rclone/rclone.conf}"

# Ensure PATH includes standard binary directories for unattended systemd/cron runs
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

ERRORS=0
DOCKER_CMD=()

# --- Logging ---
log_msg() {
    local level="$1"
    shift
    local ts
    ts="$(date -u '+%Y-%m-%d %H:%M:%S UTC')"
    mkdir -p "$(dirname "$LOG_FILE")"
    printf '[%s] [%s] %s\n' "$ts" "$level" "$*" >> "$LOG_FILE"
}

cleanup() {
    unset KOPIA_PASSWORD || true
}
trap cleanup EXIT

# --- Pre-flight checks ---
log_msg "INFO" "Starting Umbrel encrypted backup run"

if [[ ! -f "$PASS_FILE" || ! -r "$PASS_FILE" ]]; then
    log_msg "FAIL" "Kopia password file not found or not readable: ${PASS_FILE}"
    exit 1
fi

IFS= read -r KOPIA_PASSWORD < "$PASS_FILE" || true
if [[ -z "${KOPIA_PASSWORD:-}" ]]; then
    log_msg "FAIL" "Kopia password file is empty: ${PASS_FILE}"
    exit 1
fi
export KOPIA_PASSWORD

if ! command -v kopia >/dev/null 2>&1; then
    log_msg "FAIL" "kopia binary not found in PATH"
    exit 1
fi

if [[ ! -d "$APP_DATA_DIR" ]]; then
    log_msg "FAIL" "Umbrel app-data directory not found: ${APP_DATA_DIR}"
    exit 1
fi

# Determine how to invoke docker (direct if root/docker group, else passwordless sudo)
if docker info >/dev/null 2>&1; then
    DOCKER_CMD=(docker)
elif sudo -n docker info >/dev/null 2>&1; then
    DOCKER_CMD=(sudo -n docker)
else
    log_msg "FAIL" "Cannot access Docker daemon. Run via root systemd timer/sudo or add user to the docker group."
    exit 1
fi

# --- Prepare staging directory ---
mkdir -p "${STAGING_DIR:?}/postgres" "${STAGING_DIR}/mysql" "${STAGING_DIR}/sqlite"
rm -rf "${STAGING_DIR:?}/postgres/"* "${STAGING_DIR:?}/mysql/"* "${STAGING_DIR:?}/sqlite/"*

# --- 1. Dump running PostgreSQL and MySQL/MariaDB containers ---
dump_container_databases() {
    local cname image out_file

    while IFS=$'\t' read -r cname image; do
        [[ -z "$cname" ]] && continue
        local image_lc="${image,,}"

        # PostgreSQL (including pgvecto.rs, VectorChord, TimescaleDB, PostGIS, pgautoupgrade)
        if [[ "$image_lc" =~ (postgres|pgvecto|vectorchord|timescaledb|postgis|pgautoupgrade) ]]; then
            out_file="${STAGING_DIR}/postgres/${cname}.sql.gz"
            log_msg "INFO" "Dumping PostgreSQL container: ${cname}"
            if "${DOCKER_CMD[@]}" exec "$cname" sh -c 'pg_dumpall --clean --if-exists -U "${POSTGRES_USER:-postgres}"' \
                | gzip -c > "$out_file"; then
                log_msg "INFO" "PostgreSQL dump succeeded: ${cname}"
            else
                log_msg "FAIL" "PostgreSQL dump failed: ${cname}"
                rm -f "$out_file"
                ERRORS=$((ERRORS + 1))
            fi

        # MySQL / MariaDB
        elif [[ "$image_lc" =~ (mysql|mariadb) ]]; then
            out_file="${STAGING_DIR}/mysql/${cname}.sql.gz"
            log_msg "INFO" "Dumping MySQL/MariaDB container: ${cname}"
            if "${DOCKER_CMD[@]}" exec "$cname" sh -c '
                dump_bin="$(command -v mariadb-dump || command -v mysqldump || true)"
                if [ -z "$dump_bin" ]; then
                    exit 127
                fi
                pw="${MARIADB_ROOT_PASSWORD:-${MYSQL_ROOT_PASSWORD:-}}"
                if [ -n "$pw" ]; then
                    MYSQL_PWD="$pw" "$dump_bin" --all-databases --single-transaction --quick -u root
                else
                    "$dump_bin" --all-databases --single-transaction --quick -u root
                fi
            ' | gzip -c > "$out_file"; then
                log_msg "INFO" "MySQL/MariaDB dump succeeded: ${cname}"
            else
                log_msg "FAIL" "MySQL/MariaDB dump failed: ${cname}"
                rm -f "$out_file"
                ERRORS=$((ERRORS + 1))
            fi
        fi
    done < <("${DOCKER_CMD[@]}" ps --format '{{.Names}}\t{{.Image}}')
}

dump_container_databases

# --- 2. Dump SQLite 3 databases safely using sqlite3 .backup ---
SQLITE_DUMPED=0
dump_sqlite_databases() {
    if ! command -v sqlite3 >/dev/null 2>&1; then
        log_msg "WARN" "sqlite3 not installed; skipping online SQLite .backup (install with: sudo apt-get install -y sqlite3)"
        return 0
    fi

    local db_file magic rel_path dest_file
    while IFS= read -r -d '' db_file; do
        # Verify 15-byte SQLite 3 header (skips BoltDB and other binary .db files)
        magic="$(LC_ALL=C head -c 15 "$db_file" 2>/dev/null | tr -d '\0' || true)"
        if [[ "$magic" != "SQLite format 3" ]]; then
            continue
        fi

        rel_path="${db_file#"${APP_DATA_DIR}/"}"
        dest_file="${STAGING_DIR}/sqlite/${rel_path}"
        mkdir -p "$(dirname "$dest_file")"

        log_msg "INFO" "Dumping SQLite database: ${rel_path}"
        if sqlite3 "$db_file" ".timeout 10000" ".backup '${dest_file}'"; then
            SQLITE_DUMPED=$((SQLITE_DUMPED + 1))
        else
            log_msg "FAIL" "SQLite dump failed: ${rel_path}"
            rm -f "$dest_file"
            ERRORS=$((ERRORS + 1))
        fi
    done < <(
        find "$APP_DATA_DIR" \
            \( -path '*/data/postgres' -o -path '*/data/postgresql' \
               -o -path '*/data/mysql' -o -path '*/data/mariadb' \
               -o -path '*/data/redis' -o -path '*/data/docker' \
               -o -path '*/model-cache' -o -path '*/cover_cache' -o -path '*/cover_thumbs' \
               -o -path '*/cache' -o -path '*/caches' -o -path '*/transcodes' \) -prune \
            -o -type f \( -name '*.db' -o -name '*.sqlite' -o -name '*.sqlite3' \) -print0
    )

    log_msg "INFO" "SQLite backup complete (${SQLITE_DUMPED} database(s) dumped)"
}

dump_sqlite_databases

# --- 3. Build dynamic Kopia ignore policy for app-data ---
POLICY_ARGS=(
    --clear-ignore
    --ignore-cache-dirs=true
    # Ephemeral Redis, caches, transcodes, Docker runtime, and temp files
    --add-ignore="*/data/redis"
    --add-ignore="*/data/docker"
    --add-ignore="**/model-cache"
    --add-ignore="**/cover_cache"
    --add-ignore="**/cover_thumbs"
    --add-ignore="**/cache"
    --add-ignore="**/caches"
    --add-ignore="**/transcodes"
    --add-ignore="**/tmp"
    --add-ignore="**/temp"
    --add-ignore="*.tmp"
    --add-ignore="*.temp"
    --add-ignore="*-wal"
    --add-ignore="*-shm"
)

# Automatically detect and exclude live PostgreSQL (PG_VERSION) & MySQL/MariaDB (ibdata1) directories
while IFS= read -r -d '' marker; do
    db_dir="$(dirname "$marker")"
    rel_dir="${db_dir#"${APP_DATA_DIR}/"}"
    [[ -n "$rel_dir" && "$rel_dir" != "$db_dir" ]] && POLICY_ARGS+=(--add-ignore="$rel_dir")
done < <(find "$APP_DATA_DIR" -maxdepth 5 -type f \( -name 'PG_VERSION' -o -name 'ibdata1' \) -print0 2>/dev/null)

# Exclude raw live SQLite files only when sqlite3 successfully dumped them
if command -v sqlite3 >/dev/null 2>&1 && [[ "$ERRORS" -eq 0 ]]; then
    POLICY_ARGS+=(
        --add-ignore="*.sqlite"
        --add-ignore="*.sqlite3"
    )
fi

# Append optional user-defined exclude patterns from custom-excludes.txt
if [[ -f "$CUSTOM_EXCLUDES_FILE" ]]; then
    while IFS= read -r pattern || [[ -n "$pattern" ]]; do
        pattern="${pattern#"${pattern%%[![:space:]]*}"}"
        pattern="${pattern%"${pattern##*[![:space:]]}"}"
        [[ -z "$pattern" || "$pattern" == \#* ]] && continue
        POLICY_ARGS+=(--add-ignore="$pattern")
    done < "$CUSTOM_EXCLUDES_FILE"
fi

if ! kopia policy set "$APP_DATA_DIR" "${POLICY_ARGS[@]}" >/dev/null 2>&1; then
    log_msg "FAIL" "Failed to apply Kopia ignore policy on ${APP_DATA_DIR} (is the Kopia repository connected?)"
    exit 1
fi

# --- 4. Create encrypted Kopia snapshots ---
SNAP_DESC="Umbrel backup $(date -u '+%Y-%m-%dT%H:%M:%SZ')"

log_msg "INFO" "Creating Kopia snapshot of ${STAGING_DIR} and ${APP_DATA_DIR}"
if ! kopia snapshot create --description "$SNAP_DESC" "$STAGING_DIR" "$APP_DATA_DIR" >/dev/null 2>&1; then
    log_msg "FAIL" "Kopia snapshot create failed"
    ERRORS=$((ERRORS + 1))
fi

# --- Final status ---
if [[ "$ERRORS" -eq 0 ]]; then
    log_msg "PASS" "Umbrel backup completed successfully"
    exit 0
else
    log_msg "FAIL" "Umbrel backup completed with ${ERRORS} error(s)"
    exit 1
fi
