#!/usr/bin/env bash
set -euo pipefail

# Timezone
if [[ -n "${TZ:-}" ]]; then
  ln -snf "/usr/share/zoneinfo/${TZ}" /etc/localtime && echo "${TZ}" > /etc/timezone || true
fi

# SSH key setup (optional but recommended)
# Mount your private key to /run/secrets/ssh_private_key or set SSH_PRIVATE_KEY env
if [[ -f "/run/secrets/ssh_private_key" ]]; then
  install -m 600 -o root -g root /run/secrets/ssh_private_key /root/.ssh/id_rsa
elif [[ -n "${SSH_PRIVATE_KEY:-}" ]]; then
  printf "%s\n" "${SSH_PRIVATE_KEY}" > /root/.ssh/id_rsa
  chmod 600 /root/.ssh/id_rsa
fi

# Known hosts caching to avoid interactive prompt; accept on first connect
touch /root/.ssh/known_hosts
chmod 600 /root/.ssh/known_hosts

# Prepare backup dir
mkdir -p "${BACKUP_DIR}"

# Write cron line from env schedule
# Create cron environment file
CRON_ENV_FILE="/opt/bin/cron_env.sh"
{
  echo '#!/usr/bin/env bash'
  echo 'set -euo pipefail'
  # Export selected variables for the cron runtime
  for v in PGHOST PGUSER PGPASSWORD PGDATABASE BACKUP_DIR REMOTE_USER REMOTE_HOST REMOTE_DIR; do
    if [[ -n "${!v:-}" ]]; then
      printf 'export %s=%q\n' "$v" "${!v}"
    fi
  done
} > "${CRON_ENV_FILE}"
chmod 700 "${CRON_ENV_FILE}"

# Create crontab directory and set proper permissions
mkdir -p /var/spool/cron/crontabs
touch /var/log/backup.log

# Install the cron job using crontab command (more reliable than direct file write)
echo "${CRON_SCHEDULE} . ${CRON_ENV_FILE}; /opt/bin/run_backup.sh >> /var/log/backup.log 2>&1" | crontab -

# Verify the cron job was installed
echo "[entrypoint] Installed cron job:"
crontab -l

echo "[entrypoint] Starting cron with schedule: ${CRON_SCHEDULE}"

# Create a simple wrapper script that runs the backup and logs everything
cat > /opt/bin/cron_wrapper.sh << 'EOF'
#!/bin/bash
echo "$(date): Starting backup job"
. /opt/bin/cron_env.sh
/opt/bin/run_backup.sh
echo "$(date): Backup job completed"
EOF
chmod +x /opt/bin/cron_wrapper.sh

# Install the cron job with the wrapper
echo "${CRON_SCHEDULE} /opt/bin/cron_wrapper.sh >> /var/log/backup.log 2>&1" | crontab -

# Verify installation
echo "[entrypoint] Installed cron job:"
crontab -l

# Create the log file
touch /var/log/backup.log

# Start cron and tail the log in background so we can see output
tail -f /var/log/backup.log &

# Try different approaches to start cron
if command -v cron >/dev/null 2>&1; then
    echo "[entrypoint] Starting cron daemon"
    exec cron -f
elif command -v crond >/dev/null 2>&1; then
    echo "[entrypoint] Starting crond daemon"
    exec crond -f
else
    echo "[entrypoint] ERROR: No cron daemon found"
    exit 1
fi
