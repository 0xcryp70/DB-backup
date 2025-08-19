#!/usr/bin/env bash
set -euo pipefail

DATE="$(date +'%Y-%m-%d')"
TIME="$(date +'%H-%M')"
STAMP="${DATE}_${TIME}"

# Required connection vars
: "${PGHOST:?PGHOST is required}"
: "${PGUSER:?PGUSER is required}"
: "${PGPASSWORD:?PGPASSWORD is required}"
PGPORT="${PGPORT:-5432}"
BACKUP_DIR="${BACKUP_DIR:-/var/backup}"

mkdir -p "${BACKUP_DIR}"

# Parse EXCLUDE_* envs into arrays (split by spaces or commas)
parse_list() {
  local raw="${1:-}"
  echo "${raw//,/ }" | awk '{$1=$1;print}'
}

EXCLUDE_DBS_LIST=()
if [[ -n "${EXCLUDE_DBS:-}" ]]; then
  mapfile -t EXCLUDE_DBS_LIST < <(parse_list "${EXCLUDE_DBS}")
fi

EXCLUDE_TABLES_LIST=()
if [[ -n "${EXCLUDE_TABLES:-}" ]]; then
  mapfile -t EXCLUDE_TABLES_LIST < <(parse_list "${EXCLUDE_TABLES}")
fi

# Build common pg args (env carries PGPASSWORD)
export PGPASSWORD
COMMON_PSQL_ARGS=(-h "${PGHOST}" -p "${PGPORT}" -U "${PGUSER}")
COMMON_DUMP_ARGS=(-h "${PGHOST}" -p "${PGPORT}" -U "${PGUSER}")

echo "[$(date -Is)] Backup start. Host=${PGHOST} Port=${PGPORT} User=${PGUSER} Mode=$([[ -z ${PGDATABASE:-} ]] && echo all-dbs || echo single-db:${PGDATABASE})"

# Helper: scp file if REMOTE_* present
transfer_file() {
  local file="$1"
  if [[ -n "${REMOTE_USER:-}" && -n "${REMOTE_HOST:-}" && -n "${REMOTE_DIR:-}" ]]; then
    echo "[$(date -Is)] Transferring ${file} to ${REMOTE_USER}@${REMOTE_HOST}:${REMOTE_DIR}"
    scp -o StrictHostKeyChecking=accept-new ${SSH_ID_OPT:-} "${file}" "${REMOTE_USER}@${REMOTE_HOST}:${REMOTE_DIR}" \
      && echo "[$(date -Is)] Transfer OK: ${file}" \
      || { echo "[$(date -Is)] ERROR: Transfer failed for ${file}"; return 1; }
  else
    echo "[$(date -Is)] REMOTE_* not set; skipping transfer for ${file}"
  fi
}

# If we have a mounted SSH key at /root/.ssh/id_rsa, use it
if [[ -f /root/.ssh/id_rsa ]]; then
  SSH_ID_OPT="-i /root/.ssh/id_rsa"
else
  SSH_ID_OPT=""
fi

# Build exclude-table args array once
build_exclude_table_args() {
  local -n _out=$1
  _out=()
  if [[ ${#EXCLUDE_TABLES_LIST[@]} -gt 0 ]]; then
    for t in "${EXCLUDE_TABLES_LIST[@]}"; do
      [[ -n "$t" ]] && _out+=("--exclude-table=$t")
    done
  fi
}

if [[ -z "${PGDATABASE:-}" ]]; then
  #####################################################################
  # ALL-DBs MODE
  #####################################################################

  # 1) dump globals (roles, tablespaces)
  GLOBALS_FILE="${BACKUP_DIR}/globals-${STAMP}.sql"
  echo "[$(date -Is)] Dumping globals: ${GLOBALS_FILE}"
  if pg_dumpall "${COMMON_DUMP_ARGS[@]}" -g > "${GLOBALS_FILE}"; then
    echo "[$(date -Is)] Globals dump OK"
    transfer_file "${GLOBALS_FILE}" || true
  else
    echo "[$(date -Is)] ERROR: pg_dumpall -g failed"
    exit 1
  fi

  # 2) list databases (exclude templates) — connect to a known DB
  echo "[$(date -Is)] Enumerating databases…"
  mapfile -t DB_LIST < <(
    psql "${COMMON_PSQL_ARGS[@]}" -d postgres -At -c "SELECT datname
                                                      FROM pg_database
                                                      WHERE datallowconn
                                                        AND NOT datistemplate
                                                      ORDER BY 1;"
  )

  # 3) filter excluded DBs
  if [[ ${#EXCLUDE_DBS_LIST[@]} -gt 0 ]]; then
    echo "[$(date -Is)] Excluding DBs: ${EXCLUDE_DBS_LIST[*]}"
  fi

  FILTERED_DB_LIST=()
  for db in "${DB_LIST[@]}"; do
    skip=false
    for ex in "${EXCLUDE_DBS_LIST[@]}"; do
      if [[ "$db" == "$ex" ]]; then
        skip=true; break
      fi
    done
    $skip || FILTERED_DB_LIST+=("$db")
  done

  # 4) dump each DB (custom format)
  build_exclude_table_args EXCL_ARGS
  for db in "${FILTERED_DB_LIST[@]}"; do
    OUT="${BACKUP_DIR}/${db}-${STAMP}.dump"
    echo "[$(date -Is)] Dumping DB=${db} -> ${OUT}"
    if pg_dump "${COMMON_DUMP_ARGS[@]}" -Fc -d "${db}" "${EXCL_ARGS[@]}" > "${OUT}"; then
      echo "[$(date -Is)] OK: ${db}"
      touch /tmp/last_backup_ok
      transfer_file "${OUT}" || true
    else
      echo "[$(date -Is)] ERROR: dump failed for DB=${db}"
      exit 1
    fi
  done

  # Optional prune old files (14 days)
  find "${BACKUP_DIR}" -type f \( -name "*.dump" -o -name "globals-*.sql" \) -mtime +14 -print -delete || true

else
  #####################################################################
  # SINGLE-DB MODE
  #####################################################################
  DB="${PGDATABASE}"
  OUT="${BACKUP_DIR}/${DB}-${STAMP}.dump"
  echo "[$(date -Is)] Dumping single DB=${DB} -> ${OUT}"

  build_exclude_table_args EXCL_ARGS
  if pg_dump "${COMMON_DUMP_ARGS[@]}" -Fc -d "${DB}" "${EXCL_ARGS[@]}" > "${OUT}"; then
    echo "[$(date -Is)] OK: ${DB}"
    touch /tmp/last_backup_ok
    transfer_file "${OUT}" || true
  else
    echo "[$(date -Is)] ERROR: dump failed for DB=${DB}"
    exit 1
  fi

  # Optional prune old files (14 days)
  find "${BACKUP_DIR}" -type f -name "${DB}-*.dump" -mtime +14 -print -delete || true
fi

echo "[$(date -Is)] Backup finished."
