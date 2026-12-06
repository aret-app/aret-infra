#!/usr/bin/env bash
# Backup of an Aret server, nightly by a systemd timer (README, "Backups"):
#
#   server/backup.sh <aret-backend folder> <backup folder> [nights to keep, default 14]
#
# Saves what can't be rebuilt:
# - the whole database (pg_dumpall: accounts and their Kratos sessions, tracks, identity-svc),
#   gzipped and checked to be complete;
# - the secrets: .env (database passwords, Kratos secrets) and dev/secrets (the login-signing keys);
# - the files git ignores on purpose in .git/info/exclude (a server's own overrides).
# Not saved, because they come back by themselves: the places catalogue, the weather cache, the
# routing graph, the monitoring history.
#
# The backup folder must be on another disk than the data, and contain a file named
# `.aret-backup` (created once by hand): without it the disk isn't mounted, and the backup would
# land on the system disk instead. The backups hold emails, password hashes and secrets, so they
# are readable by their owner only.
set -euo pipefail

source_dir="${1:?usage: backup.sh <aret-backend folder> <backup folder> [nights to keep]}"
backup_dir="${2:?usage: backup.sh <aret-backend folder> <backup folder> [nights to keep]}"
keep="${3:-14}"
fail() { echo "backup failed: $*" >&2; exit 1; }

[[ -e "$backup_dir/.aret-backup" ]] ||
  fail "$backup_dir/.aret-backup is missing: is the backup disk mounted?"
[[ "$keep" =~ ^[1-9][0-9]*$ ]] || fail "nights to keep must be a positive number, not $keep"
umask 077
cd "$source_dir"

name="aret-$(date +%F)"
work="$(mktemp -d "$backup_dir/.partial-XXXXXX")"
trap 'rm -rf "$work"' EXIT

# The database: one consistent snapshot of every database, read while the stack runs
docker compose exec -T postgres pg_dumpall -U postgres | gzip > "$work/postgres.sql.gz"
gzip -t "$work/postgres.sql.gz" || fail "the database dump is not valid gzip"
zcat "$work/postgres.sql.gz" | tail -n 5 | grep -q "PostgreSQL database cluster dump complete" ||
  fail "the database dump is incomplete"

# The secrets, and the server's own untracked files
mkdir "$work/files"
cp .env "$work/files/env"
tar -czf "$work/files/secrets.tgz" dev/secrets
if [[ -f .git/info/exclude ]]; then
  grep -v '^\s*\(#\|$\)' .git/info/exclude | while read -r path; do
    if [[ -e "$path" ]]; then tar -rf "$work/files/excluded.tar" "$path"; fi
  done
fi

# Done: the new backup replaces today's earlier one, if any, then only the newest `keep` stay
rm -rf "${backup_dir:?}/$name"
mv "$work" "$backup_dir/$name"
trap - EXIT
find "$backup_dir" -maxdepth 1 -name 'aret-????-??-??' -type d | sort | head -n "-$keep" |
  xargs -r rm -rf
echo "backup $backup_dir/$name: $(du -sh "$backup_dir/$name" | cut -f1)," \
  "$(find "$backup_dir" -maxdepth 1 -name 'aret-????-??-??' -type d | wc -l) kept"
