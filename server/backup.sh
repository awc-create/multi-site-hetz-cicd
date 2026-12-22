#!/usr/bin/env bash
# Nightly backup of every site's data. Installed on the server by the
# "Server maintenance" workflow and run by cron. Safe to run by hand:
#   /opt/awc/backup.sh
#
# Saves   Postgres  -> /opt/backups/postgres/<site>/<db>-<time>.sql.gz
#         SQLite    -> /opt/backups/data/<site>/<file>-<time>.gz
# Keeps the newest 14 of each. Old copies go only after a new one succeeds.
#
# To restore a Postgres site (this REPLACES its data):
#   zcat FILE.sql.gz | docker exec -i postgres-SITE-postgres-1 \
#     psql -U DBUSER -d DBNAME -v ON_ERROR_STOP=1 --single-transaction
#   into an EMPTY database. DBUSER and DBNAME are in /opt/services/postgres-SITE/.env
#
# One site failing never stops the others. Exits 1 if any failed.
# Output can end up in a public GitHub log: print site names only.
set -uo pipefail
umask 077

SERVICES="${SERVICES:-/opt/services}"
SITES="${SITES:-/opt/sites}"
OUT="${OUT:-/opt/backups}"
KEEP="${KEEP:-14}"
MIN_FREE_MB="${MIN_FREE_MB:-1024}"
TS="$(date -u +%Y%m%d-%H%M%S)"

exec 9>"${LOCK:-/run/lock/awc-backup.lock}"
flock -n 9 || { echo "Another backup is already running"; exit 0; }

ok=0; failed=()
fail() { echo "  FAILED: $2"; failed+=("$1"); }

# Read one value without running the file as shell code. These files hold
# values like "PgBouncer (site)", which is a syntax error in a shell.
env_get() { sed -n "s/^$2=//p" "$1" | tail -n1 | tr -d '\r'; }

keep_newest() { # dir, pattern
  find "$1" -maxdepth 1 -type f -name "$2" -printf '%T@ %p\n' | sort -rn | tail -n +"$((KEEP + 1))" | cut -d' ' -f2- |
    while IFS= read -r f; do rm -f -- "$f"; done
}

enough_space() {
  local free; free="$(df -Pm "$OUT" | awk 'NR==2{print $4}')"
  [ "$free" -ge "$MIN_FREE_MB" ]
}

mkdir -p "$OUT/postgres" "$OUT/data"
# Left behind if an earlier run was cut off.
find "$OUT" -name '*.partial' -type f -delete

for dir in "$SERVICES"/postgres-*/; do
  [ -d "$dir" ] || continue
  site="$(basename "$dir")"; site="${site#postgres-}"
  box="postgres-${site}-postgres-1"
  echo "• $site (Postgres)"

  if [ "$(docker inspect -f '{{.State.Running}}' "$box" 2>/dev/null)" != "true" ]; then
    # A removed site can leave its folder behind. A live site must have its database up.
    if [ -d "$SITES/$site" ]; then fail "$site" "database container is not running"; else echo "  skipped: site no longer deployed"; fi
    continue
  fi
  enough_space || { fail "$site" "less than ${MIN_FREE_MB} MB of disk left"; continue; }

  user="$(env_get "$dir/.env" POSTGRES_USER)"; db="$(env_get "$dir/.env" POSTGRES_DB)"
  PGPASSWORD="$(env_get "$dir/.env" POSTGRES_PASSWORD)"; export PGPASSWORD
  [ -n "$user" ] && [ -n "$db" ] || { fail "$site" "database settings missing"; continue; }

  dest="$OUT/postgres/$site"; mkdir -p "$dest"
  file="$dest/$db-$TS.sql.gz"
  if docker exec -e PGPASSWORD "$box" pg_dump -h 127.0.0.1 -U "$user" -d "$db" --no-owner --no-privileges 2>"$dest/.error" </dev/null | gzip -c >"$file.partial" &&
     gzip -t "$file.partial" 2>/dev/null &&
     # pg_dump writes this last, so without it the dump was cut short.
     zcat "$file.partial" | tail -n 20 | grep 'PostgreSQL database dump complete' >/dev/null; then
    mv "$file.partial" "$file"; rm -f "$dest/.error"
    keep_newest "$dest" '*.sql.gz'
    echo "  saved, $(du -h "$file" | cut -f1)"; ok=$((ok + 1))
  else
    rm -f "$file.partial"
    fail "$site" "dump did not finish (reason on the server: $dest/.error)"
  fi
done
unset PGPASSWORD

# Sites that keep SQLite files in a data folder (.cicd-config.yml -> data_volume).
for data in "$SITES"/*/data/; do
  [ -d "$data" ] || continue
  site="$(basename "$(dirname "$data")")"
  while IFS= read -r -d '' src; do
    echo "• $site (SQLite)"
    enough_space || { fail "$site" "less than ${MIN_FREE_MB} MB of disk left"; continue; }
    dest="$OUT/data/$site"; mkdir -p "$dest"
    name="$(basename "$src")"; file="$dest/$name-$TS.gz"
    uid="$(stat -c %u "$src")"; gid="$(stat -c %g "$src")"
    tmp="$(mktemp -d)"; chown "$uid:$gid" "$tmp"
    # SQLite's own backup call gives a consistent copy while the app is writing.
    # Run as the file's owner, so no root-owned files are left for the app to trip on.
    if setpriv --reuid="$uid" --regid="$gid" --clear-groups python3 - "$src" "$tmp/copy" <<'PY' && gzip -c "$tmp/copy" >"$file.partial" && mv "$file.partial" "$file"; then
import pathlib, sqlite3, sys
src = sqlite3.connect(pathlib.Path(sys.argv[1]).absolute().as_uri() + "?mode=ro", uri=True, timeout=30)
dst = sqlite3.connect(sys.argv[2])
src.backup(dst)
assert dst.execute("PRAGMA integrity_check").fetchone()[0] == "ok"
dst.close(); src.close()
PY
      keep_newest "$dest" "$name-*.gz"
      echo "  saved, $(du -h "$file" | cut -f1)"; ok=$((ok + 1))
    else
      rm -f "$file.partial"; fail "$site" "SQLite copy failed"
    fi
    rm -rf "$tmp"
  done < <(find "$data" -maxdepth 2 -type f \( -name '*.sqlite' -o -name '*.sqlite3' -o -name '*.db' \) -print0)
done

echo
echo "$ok saved, ${#failed[@]} failed${failed:+: ${failed[*]}}"
[ "$ok" -gt 0 ] || { echo "Nothing was backed up"; exit 1; }
[ "${#failed[@]}" -eq 0 ]
