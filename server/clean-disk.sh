#!/usr/bin/env bash
# Frees disk space taken by old Docker images and build cache. Installed on the
# server by the "Server maintenance" workflow and run by cron after the backup.
#   /opt/awc/clean-disk.sh           normal clean
#   /opt/awc/clean-disk.sh --report  only show what is using space
#
# The fuller the disk, the more it clears:
#   under 80%   unused images older than 7 days
#   80% to 89%  unused images older than 1 day
#   90% or more unused images older than 1 hour (so a deploy in progress is safe)
#
# It never touches volumes (where the databases live), containers, networks or
# backups, and Docker never removes an image that a container is using.
set -uo pipefail

used() { df -P / | awk 'NR==2{sub("%","",$5); print $5}'; }

report() {
  echo "Disk:   $(df -h / | awk 'NR==2{print $3" used of "$2", "$4" free ("$5")"}')"
  echo "Memory: $(free -h | awk '/^Mem/{print $3" used of "$2", "$7" available"}')"
  echo; docker system df
  echo; echo "Largest folders in /opt:"; du -sh /opt/* 2>/dev/null | sort -rh | head -n 6
  echo; echo "Largest container logs:"; du -h /var/lib/docker/containers/*/*-json.log 2>/dev/null | sort -rh | head -n 3 | awk '{print $1}'
  echo; echo "Most memory:"; docker stats --no-stream --format '{{.MemUsage}}\t{{.Name}}' | sort -rh | head -n 6
}

if [ "${1:-}" = "--report" ]; then report; exit 0; fi

before="$(used)"
if   [ "$before" -ge 90 ]; then age=1h
elif [ "$before" -ge 80 ]; then age=24h
else age=168h; fi

echo "Disk at ${before}%, clearing unused images older than $age"
rc=0
docker image prune -af --filter "until=$age" | tail -n 1 || rc=1
docker builder prune -af --filter "until=$age" | tail -n 1 || rc=1
if command -v journalctl >/dev/null; then journalctl --vacuum-size=500M >/dev/null 2>&1; fi
if command -v apt-get >/dev/null; then apt-get clean || true; fi

after="$(used)"
echo "Disk now at ${after}%"
[ "$after" -lt 90 ] || { echo "Still nearly full. Something other than Docker images is using the space."; rc=1; }
exit "$rc"
