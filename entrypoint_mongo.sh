#!/usr/bin/env bash
set -euo pipefail

# Timezone
if [[ -n "${TZ:-}" ]]; then
  ln -snf "/usr/share/zoneinfo/${TZ}" /etc/localtime && echo "${TZ}" > /etc/timezone || true
fi

# SSH key (optional)
if [[ -f "/run/secrets/ssh_private_key" ]]; then
  install -m 600 -o root -g root /run/secrets/ssh_private_key /root/.ssh/id_rsa
elif [[ -n "${SSH_PRIVATE_KEY:-}" ]]; then
  printf "%s\n" "${SSH_PRIVATE_KEY}" > /root/.ssh/id_rsa
  chmod 600 /root/.ssh/id_rsa
fi
touch /root/.ssh/known_hosts && chmod 600 /root/.ssh/known_hosts

# Prepare backup dir
mkdir -p "${BACKUP_DIR:-/var/backup}"
touch /var/log/mongo_backup.log

# Export envs for cron
CRON_ENV_FILE="/opt/bin/cron_env_mongo.sh"
{
  echo '#!/usr/bin/env bash'
  echo 'set -euo pipefail'
  for v in MONGO_URI MONGO_HOST MONGO_PORT MONGO_USER MONGO_PASSWORD MONGO_AUTH_DB \
           MONGO_DB MONGO_EXCLUDE_DBS MONGO_EXCLUDE_COLLECTIONS BACKUP_DIR \
           REMOTE_USER REMOTE_HOST REMOTE_DIR RETENTION_DAYS TZ; do
    if [[ -n "${!v:-}" ]]; then
      printf 'export %s=%q\n' "$v" "${!v}"
    fi
  done
  # Ensure cron finds tools installed to /usr/local/bin
  echo 'export PATH="/usr/local/bin:/usr/bin:/bin"'
} > "${CRON_ENV_FILE}"
chmod 700 "${CRON_ENV_FILE}"

# Wrapper to get timestamps around the job
cat > /opt/bin/cron_wrapper_mongo.sh << 'EOF'
#!/usr/bin/env bash
echo "$(date -Is): [mongo] Starting backup job"
. /opt/bin/cron_env_mongo.sh
/opt/bin/run_mongo_backup.sh
echo "$(date -Is): [mongo] Backup job completed"
EOF
chmod +x /opt/bin/cron_wrapper_mongo.sh

# Install crontab
: "${MONGO_CRON_SCHEDULE:?MONGO_CRON_SCHEDULE is required}"
echo "${MONGO_CRON_SCHEDULE} /opt/bin/cron_wrapper_mongo.sh >> /var/log/mongo_backup.log 2>&1" | crontab -

echo "[entrypoint_mongo] Installed cron job:"
crontab -l

# Tail logs and run cron
tail -f /var/log/mongo_backup.log &
if command -v cron >/dev/null 2>&1; then
  exec cron -f
elif command -v crond >/dev/null 2>&1; then
  exec crond -f
else
  echo "[entrypoint_mongo] ERROR: No cron daemon found"
  exit 1
fi
