#!/usr/bin/env bash
# Puts the two scripts on a nightly schedule on the server. Safe to run again.
set -euo pipefail

chmod 700 /opt/awc /opt/awc/*.sh

# Cron on the server, not on GitHub: GitHub stops scheduled workflows in a
# public repo after 60 days without a commit, which is how backups went quiet.
if ! systemctl is-active --quiet cron; then
  apt-get update -qq && apt-get install -y -qq cron >/dev/null
  systemctl enable --now cron
fi

cat > /etc/cron.d/awc <<'CRON'
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
15 2 * * * root (date; /opt/awc/backup.sh)     >> /var/log/awc-backup.log 2>&1
30 3 * * * root (date; /opt/awc/clean-disk.sh) >> /var/log/awc-clean.log 2>&1
CRON
chmod 644 /etc/cron.d/awc

# Logs grow forever unless something trims them. Skip any that are already
# covered, because logrotate ignores a file that is listed twice.
command -v logrotate >/dev/null || apt-get install -y -qq logrotate >/dev/null
rm -f /etc/logrotate.d/awc
: > /tmp/awc-logrotate
printf '/var/log/awc-*.log {\n  monthly\n  rotate 3\n  compress\n  missingok\n  notifempty\n}\n' >> /tmp/awc-logrotate
if ! grep -rqs 'traefik/logs' /etc/logrotate.d /etc/logrotate.conf; then
  # The newest old file stays uncompressed: the dashboard reads it for "yesterday".
  printf '/opt/services/traefik/logs/access.log {\n  daily\n  rotate 14\n  copytruncate\n  compress\n  delaycompress\n  missingok\n  notifempty\n}\n' >> /tmp/awc-logrotate
fi
if ! grep -rqs 'docker/containers' /etc/logrotate.d /etc/logrotate.conf; then
  printf '/var/lib/docker/containers/*/*-json.log {\n  daily\n  minsize 50M\n  rotate 3\n  copytruncate\n  compress\n  missingok\n  notifempty\n}\n' >> /tmp/awc-logrotate
fi
install -m 644 /tmp/awc-logrotate /etc/logrotate.d/awc
rm -f /tmp/awc-logrotate
logrotate -d /etc/logrotate.d/awc >/dev/null 2>&1 || { echo "Log rotation settings were rejected"; exit 1; }

echo "Installed: backup at 02:15 and disk clean at 03:30, server time ($(date +%Z))"
