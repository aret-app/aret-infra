#!/usr/bin/env bash
# Updates an Aret server's own services (ghcr.io/aret-app images), downloading only what changed:
# the images are private, and GitHub's free plan gives 1 GB of package downloads a month.
#
#   sudo server/update-images.sh <aret-backend folder>            # update
#   sudo server/update-images.sh --dry-run <aret-backend folder>  # only say what an update costs
#
# - Asks the registry for each image's current digest (a few KB) and compares it with the image the
#   server has: unchanged images aren't pulled at all.
# - Counts what a pull really downloads: the layers of the new image (for this CPU) that the server's
#   copy doesn't have. Docker downloads only those.
# - Pulls the changed images and restarts only the services that use them.
# - Adds the bytes to /var/lib/aret/ghcr-<YYYY-MM> and warns past 800 MB in a month.
#
# The read:packages token is read from /etc/aret/ghcr-token (README, "Image updates"); Docker's login
# lives in a throwaway folder deleted at the end, so no credential stays in Docker's config.
set -euo pipefail

dry_run=false
if [[ "${1:-}" == --dry-run ]]; then dry_run=true; shift; fi
folder="${1:?usage: update-images.sh [--dry-run] <aret-backend folder>}"
PREFIX="${GHCR_PREFIX:-ghcr.io/aret-app/}"
TOKEN_FILE="/etc/aret/ghcr-token"
TALLY="/var/lib/aret/ghcr-$(date -u +%Y-%m)"
WARN_BYTES=$(( 800 * 1000 * 1000 ))
ACCEPT="application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.v2+json"

cd "$folder"
token=""
[[ -s "$TOKEN_FILE" ]] && token="$(cat "$TOKEN_FILE")"
case "$(uname -m)" in
  x86_64) arch=amd64 ;;
  aarch64 | arm64) arch=arm64 ;;
  *) echo "update-images: unknown CPU $(uname -m)" >&2; exit 1 ;;
esac

# bearer <repository>: a pull token for the registry API (anonymous for public images)
bearer() {
  curl -fsS ${token:+-u "x:$token"} "https://ghcr.io/token?scope=repository:$1:pull" | jq -r .token
}
# manifest <repository> <tag or digest> <bearer> [-I]: the manifest, or with -I only its headers
manifest() {
  curl -fsS ${4:-} -H "Authorization: Bearer $3" -H "Accept: $ACCEPT" "https://ghcr.io/v2/$1/manifests/$2"
}
# layers <repository> <digest> <bearer>: "digest size" of each layer of this CPU's image
layers() {
  local json platform
  json="$(manifest "$1" "$2" "$3")"
  platform="$(jq -r --arg arch "$arch" \
    '.manifests[]? | select(.platform.os == "linux" and .platform.architecture == $arch) | .digest' <<< "$json" | head -1)"
  [[ -n "$platform" ]] && json="$(manifest "$1" "$platform" "$3")"
  jq -r '.layers[] | "\(.digest) \(.size)"' <<< "$json" | sort
}

changed=()
total=0
for image in $(docker compose config --images | grep "^$PREFIX" | sort -u); do
  repository="${image#ghcr.io/}"
  repository="${repository%:*}"
  tag="${image##*:}"
  auth="$(bearer "$repository")"
  remote="$(manifest "$repository" "$tag" "$auth" -I | tr -d '\r' |
    awk -F': ' 'tolower($1) == "docker-content-digest" {print $2}')"
  here="$(docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$image" 2>/dev/null |
    sed -n "s|^ghcr.io/$repository@||p" | head -1 || true)"
  if [[ "$remote" == "$here" ]]; then
    echo "  $image: up to date"
    continue
  fi
  old=""
  [[ -n "$here" ]] && old="$(layers "$repository" "$here" "$auth" || true)"
  bytes="$(comm -23 <(layers "$repository" "$remote" "$auth") <(printf '%s\n' "$old") | awk '{s += $2} END {print s + 0}')"
  echo "  $image: changed, $(( bytes / 1000000 )) MB to download"
  changed+=("$image")
  total=$(( total + bytes ))
done

month=$(( $(cat "$TALLY" 2>/dev/null || echo 0) ))
echo "update-images: ${#changed[@]} changed, $(( total / 1000000 )) MB; this month so far $(( month / 1000000 )) MB of 1000"
if (( month + total > WARN_BYTES )); then
  echo "update-images: WARNING: this month would reach $(( (month + total) / 1000000 )) MB of GitHub's 1000 MB" >&2
fi
if $dry_run || (( ${#changed[@]} == 0 )); then exit 0; fi

# Logged in only for the pulls, in a throwaway config folder (same Docker daemon as before)
config="$(mktemp -d)"
trap 'rm -rf "$config"' EXIT
(
  DOCKER_HOST="$(docker context inspect --format '{{.Endpoints.docker.Host}}')"
  export DOCKER_HOST DOCKER_CONFIG="$config"
  [[ -n "$token" ]] && printf '%s' "$token" | docker login ghcr.io -u x --password-stdin >/dev/null
  for image in "${changed[@]}"; do
    docker pull -q "$image" >/dev/null
  done
)
mkdir -p "$(dirname "$TALLY")"
echo $(( month + total )) > "$TALLY"

# Restart only the services whose image changed. Their dependencies come up too if they aren't
# running (a first start: Kratos's migration needs Postgres); running, unchanged ones are left alone.
services=()
for image in "${changed[@]}"; do
  while read -r service; do services+=("$service"); done < <(docker compose config --format json |
    jq -r --arg image "$image" '.services | to_entries[] | select(.value.image == $image) | .key')
done
if (( ${#services[@]} )); then
  docker compose up -d "${services[@]}"
  echo "update-images: restarted ${services[*]}"
fi
