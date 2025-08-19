#!/usr/bin/env bash
set -euo pipefail

# Safe PATH for cron environments
export PATH="${PATH:-/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin}"
if ! command -v mongodump >/dev/null 2>&1; then
  echo "[$(date -Is)] [mongo] ERROR: mongodump not found in PATH=${PATH}"
  exit 1
fi

DATE="$(date +'%Y-%m-%d')"
TIME="$(date +'%H-%M')"
STAMP="${DATE}_${TIME}"

BACKUP_DIR="${BACKUP_DIR:-/var/backup}"
RETENTION_DAYS="${RETENTION_DAYS:-14}"

mkdir -p "${BACKUP_DIR}"

# Prefer full URI if provided; else build it from parts
build_uri() {
  if [[ -n "${MONGO_URI:-}" ]]; then
    echo "${MONGO_URI}"
    return
  fi
  : "${MONGO_HOST:?MONGO_HOST required if MONGO_URI not set}"
  local port="${MONGO_PORT:-27017}"
  if [[ -n "${MONGO_USER:-}" && -n "${MONGO_PASSWORD:-}" ]]; then
    local authdb="${MONGO_AUTH_DB:-admin}"
    echo "mongodb://${MONGO_USER}:${MONGO_PASSWORD}@${MONGO_HOST}:${port}/?authSource=${authdb}"
  else
    echo "mongodb://${MONGO_HOST}:${port}"
  fi
}
MURI="$(build_uri)"

# Check if mongodump supports --nsExclude
supports_ns_exclude=false
if mongodump --help 2>&1 | grep -q -- '--nsExclude'; then
  supports_ns_exclude=true
fi

# Parse list helpers
parse_list() { local raw="${1:-}"; echo "${raw//,/ }" | awk '{$1=$1;print}'; }

NS_EXCLUDE_ARGS=()
if $supports_ns_exclude; then
  if [[ -n "${MONGO_EXCLUDE_DBS:-}" ]]; then
    while read -r db; do
      [[ -n "$db" ]] && NS_EXCLUDE_ARGS+=( "--nsExclude=${db}.*" )
    done < <(parse_list "${MONGO_EXCLUDE_DBS}")
  fi
  if [[ -n "${MONGO_EXCLUDE_COLLECTIONS:-}" ]]; then
    while read -r coll; do
      [[ -n "$coll" ]] && NS_EXCLUDE_ARGS+=( "--nsExclude=${coll}" )
    done < <(parse_list "${MONGO_EXCLUDE_COLLECTIONS}")
  fi
else
  if [[ -n "${MONGO_EXCLUDE_DBS:-}${MONGO_EXCLUDE_COLLECTIONS:-}" ]]; then
    echo "[$(date -Is)] [mongo] WARNING: mongodump lacks --nsExclude; exclusions will be ignored. Upgrade Database Tools."
  fi
fi

# Optional SSH identity
if [[ -f /root/.ssh/id_rsa ]]; then
  SSH_ID_OPT="-i /root/.ssh/id_rsa"
else
  SSH_ID_OPT=""
fi

transfer_file() {
  local file="$1"
  if [[ -n "${REMOTE_USER:-}" && -n "${REMOTE_HOST:-}" && -n "${REMOTE_DIR:-}" ]]; then
    echo "[$(date -Is)] [mongo] Transferring ${file} to ${REMOTE_USER}@${REMOTE_HOST}:${REMOTE_DIR}"
    scp -o StrictHostKeyChecking=accept-new ${SSH_ID_OPT:-} "${file}" "${REMOTE_USER}@${REMOTE_HOST}:${REMOTE_DIR}" \
      && echo "[$(date -Is)] [mongo] Transfer OK: ${file}" \
      || echo "[$(date -Is)] [mongo] WARNING: Transfer failed for ${file}"
  else
    echo "[$(date -Is)] [mongo] REMOTE_* not set; skipping transfer for ${file}"
  fi
}

echo "[$(date -Is)] [mongo] Backup start. Mode=$([[ -z ${MONGO_DB:-} ]] && echo all-dbs || echo single-db:${MONGO_DB})"

OUT=""
if [[ -z "${MONGO_DB:-}" ]]; then
  OUT="${BACKUP_DIR}/mongo-all-${STAMP}.archive.gz"
  if $supports_ns_exclude; then
    mongodump --uri="${MURI}" --archive="${OUT}" --gzip "${NS_EXCLUDE_ARGS[@]}"
  else
    mongodump --uri="${MURI}" --archive="${OUT}" --gzip
  fi
  echo "[$(date -Is)] [mongo] Dump OK (all DBs) -> ${OUT}"
  touch /tmp/last_backup_ok
  transfer_file "${OUT}" || true
else
  OUT="${BACKUP_DIR}/mongo-${MONGO_DB}-${STAMP}.archive.gz"
  if $supports_ns_exclude; then
    mongodump --uri="${MURI}" --db="${MONGO_DB}" --archive="${OUT}" --gzip "${NS_EXCLUDE_ARGS[@]}"
  else
    mongodump --uri="${MURI}" --db="${MONGO_DB}" --archive="${OUT}" --gzip
  fi
  echo "[$(date -Is)] [mongo] Dump OK (db=${MONGO_DB}) -> ${OUT}"
  touch /tmp/last_backup_ok
  transfer_file "${OUT}" || true
fi

# Retention
find "${BACKUP_DIR}" -type f -name "mongo-*.archive.gz" -mtime +"${RETENTION_DAYS}" -print -delete || true

echo "[$(date -Is)] [mongo] Backup finished."
