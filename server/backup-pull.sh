#!/usr/bin/env bash
# Fetches an Aret server's encrypted backups (server/backup.sh) onto this machine (e.g. a home NAS) and
# keeps the newest nights. Run nightly after the server's backup (02:30), e.g. at 05:00:
#
#   backup-pull.sh <ssh key> <aret-backup@server> <folder> [nights to keep, default 14]
#
# The server's `aret-backup` account only lets this key read its backup folder (rrsync, read-only): no
# shell, no other files. The files are age-encrypted: this machine stores them without being able to
# read them. 14 nights: a deleted account is gone from the backups 14 days later (ADR-0020, ADR-0023).
set -euo pipefail

key="${1:?usage: backup-pull.sh <ssh key> <aret-backup@server> <folder> [nights to keep]}"
remote="${2:?usage: backup-pull.sh <ssh key> <aret-backup@server> <folder> [nights to keep]}"
folder="${3:?usage: backup-pull.sh <ssh key> <aret-backup@server> <folder> [nights to keep]}"
keep="${4:-14}"
[[ "$keep" =~ ^[1-9][0-9]*$ ]] || { echo "nights to keep must be a positive number" >&2; exit 1; }

mkdir -p "$folder"
# Only finished backups (the server writes under a temporary .partial name first)
rsync -a --include='aret-????-??-??.tar.age' --exclude='*' \
  -e "ssh -i $key -o BatchMode=yes -o IdentitiesOnly=yes" "$remote:./" "$folder/"
find "$folder" -maxdepth 1 -name 'aret-????-??-??.tar.age' | sort -r | tail -n "+$((keep + 1))" | xargs -r rm -f
newest="$(find "$folder" -maxdepth 1 -name 'aret-????-??-??.tar.age' | sort | tail -n 1)"
[[ -n "$newest" ]] || { echo "backup-pull: no backup fetched" >&2; exit 1; }
# rsync keeps the server's times: a newest backup over 2 days old means the server stopped making them
if [[ -z "$(find "$newest" -mtime -2)" ]]; then
  echo "backup-pull: the newest backup, $(basename "$newest"), is over 2 days old:" \
    "check aret-backup on the server (journalctl -u aret-backup)" >&2
  exit 1
fi
echo "backup-pull: newest $(basename "$newest") ($(du -h "$newest" | cut -f1))," \
  "$(find "$folder" -maxdepth 1 -name 'aret-????-??-??.tar.age' | wc -l) kept"
