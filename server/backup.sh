#!/usr/bin/env bash
# Encrypted nightly backup of an Aret server, run as root by the systemd timer server/harden.sh installs
# (aret-backup.timer, 02:30). Another machine (e.g. a home NAS, server/backup-pull.sh) fetches the files
# over SSH: the server is not where backups are kept (README, "Backups").
#
#   sudo server/backup.sh <aret-backend folder> [backup folder] [nights to keep here]
#
# Saves what can't be rebuilt, as one file aret-<date>.tar.age:
# - every database (accounts and their Kratos sessions, tracks, identity-svc; not the places
#   catalogue's rows, which places-svc reloads), gzipped and checked to be complete;
# - the secrets: .env (database passwords, Kratos secrets) and dev/secrets (the login-signing keys);
# - the files git ignores on purpose in .git/info/exclude (a server's own overrides).
# Not saved, because they come back by themselves: the maps and catalogue, the weather cache, the
# routing graph, the monitoring history.
#
# Encrypted with age (https://age-encryption.org) to the public keys in /etc/aret/backup-recipients.
# The private key is kept offline by the admin: neither this server nor the machine that stores the
# backups can read them. Only the last few nights stay here (default 3), for the puller to fetch.
set -euo pipefail

source_dir="${1:?usage: backup.sh <aret-backend folder> [backup folder] [nights to keep here]}"
backup_dir="${2:-/var/backups/aret}"
keep="${3:-3}"
RECIPIENTS="${ARET_BACKUP_RECIPIENTS:-/etc/aret/backup-recipients}"
fail() { echo "backup failed: $*" >&2; exit 1; }
# Any other failing command (set -e) still says where, instead of exiting silently
trap 'echo "backup failed at line $LINENO: $BASH_COMMAND" >&2' ERR

[[ -s "$RECIPIENTS" ]] || fail "no public key in $RECIPIENTS (README, \"Backups\")"
[[ "$keep" =~ ^[1-9][0-9]*$ ]] || fail "nights to keep must be a positive number, not $keep"
umask 077
cd "$source_dir"

name="aret-$(date +%F).tar.age"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir "$work/aret"

# The database, read while the stack runs: the roles, then each database (one consistent snapshot
# each), recreated on restore. Without the places catalogue's rows (~200 MB compressed for Italy):
# places-svc loads them again from aret-maps when its `catalogue` table is empty.
psql() { docker compose exec -T postgres psql -U postgres -X -At "$@"; }
dump() {
  docker compose exec -T postgres pg_dumpall -U postgres --globals-only
  local dbs db
  # A failure here must stop the backup: inside `for … in $(…)` it would go unnoticed
  dbs="$(psql -c "SELECT datname FROM pg_database
                  WHERE datallowconn AND NOT datistemplate AND datname <> 'postgres'")"
  [[ -n "$dbs" ]] || { echo "no database to back up" >&2; return 1; }
  for db in $dbs; do
    docker compose exec -T postgres pg_dump -U postgres --create --clean --if-exists \
      --exclude-table-data=places.places --exclude-table-data=places.routes \
      --exclude-table-data=places.catalogue "$db"
  done
  echo "-- Aret backup: every database dumped"
}
dump | gzip > "$work/aret/postgres.sql.gz"
gzip -t "$work/aret/postgres.sql.gz" || fail "the database dump is not valid gzip"
zcat "$work/aret/postgres.sql.gz" | tail -n 1 | grep -q "Aret backup: every database dumped" ||
  fail "the database dump is incomplete"

# The secrets, and the server's own untracked files
cp .env "$work/aret/env"
tar -czf "$work/aret/secrets.tgz" dev/secrets
if [[ -f .git/info/exclude ]]; then
  # grep finds nothing (exit 1) when the file holds only comments: not an error
  { grep -v '^\s*\(#\|$\)' .git/info/exclude || true; } | while read -r path; do
    if [[ -e "$path" ]]; then tar -rf "$work/aret/excluded.tar" "$path"; fi
  done
fi

# One encrypted file; written under a temporary name so the puller never fetches half of it
mkdir -p "$backup_dir"
tar -C "$work" -cf - aret | age -R "$RECIPIENTS" -o "$backup_dir/.$name.partial"
mv "$backup_dir/.$name.partial" "$backup_dir/$name"
# The puller's account reads them (group), nobody else; they are encrypted anyway
if getent group aret-backup >/dev/null; then
  chgrp aret-backup "$backup_dir/$name" && chmod 640 "$backup_dir/$name"
fi

# Only the newest `keep` stay here
find "$backup_dir" -maxdepth 1 -name 'aret-????-??-??.tar.age' | sort -r | tail -n "+$((keep + 1))" | xargs -r rm -f
echo "backup $backup_dir/$name: $(du -h "$backup_dir/$name" | cut -f1)," \
  "$(find "$backup_dir" -maxdepth 1 -name 'aret-????-??-??.tar.age' | wc -l) kept here"
