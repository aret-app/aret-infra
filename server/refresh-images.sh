#!/usr/bin/env bash
# Weekly refresh of the images an Aret server builds itself (aret-backend compose.prod.yaml: Postgres,
# NATS, Mailpit, Valhalla), run as root by the systemd timer server/harden.sh installs
# (aret-refresh-images.timer, Sunday 03:30, before the 04:00 security scan):
#
#   sudo server/refresh-images.sh <aret-backend folder>
#
# Their builds only add the distribution's packages, so each is rebuilt from a fresh base with the
# latest security fixes (Debian, Alpine, Ubuntu; PostgreSQL's minor releases too). A service whose
# installed packages didn't change keeps its old image and isn't restarted; the others are restarted
# (Postgres: ~10 s, at night). Nothing comes from ghcr.io/aret-app: GHCR's monthly quota is untouched.
set -euo pipefail

folder="${1:?usage: refresh-images.sh <aret-backend folder>}"
[[ $EUID -eq 0 ]] || { echo "Run it as root" >&2; exit 1; }
cd "$folder"

# packages <image>: the image's installed packages and versions (Debian/Ubuntu or Alpine)
packages() {
  docker run --rm --entrypoint sh "$1" -c '(dpkg-query -W 2>/dev/null || apk info -v 2>/dev/null) | sort' </dev/null
}

changed=()
while read -r service image; do
  # The current image keeps a tag while the new one is built: Docker deletes an image left untagged
  previous="${image%:*}:refresh-previous"
  before=""
  if docker tag "$image" "$previous" 2>/dev/null; then before="$(packages "$previous")"; fi
  docker compose build -q --pull --no-cache "$service" </dev/null
  if [[ -n "$before" && "$(packages "$image")" == "$before" ]]; then
    # shortcut: only packages are compared; a base image change without one (rare) waits for the next
    # package update
    docker tag "$previous" "$image"
    echo "refresh-images: $service unchanged"
  else
    echo "refresh-images: $service has new packages"
    changed+=("$service")
  fi
  docker rmi "$previous" >/dev/null 2>&1 || true
done < <(docker compose config --format json |
  jq -r '.services | to_entries[] | select(.value.build) | "\(.key) \(.value.image)"')

if (( ${#changed[@]} )); then
  docker compose up -d --no-deps "${changed[@]}"
  echo "refresh-images: restarted ${changed[*]}"
fi
# The discarded builds and their cache (every build is --no-cache anyway)
docker image prune -f >/dev/null
docker builder prune -af >/dev/null
