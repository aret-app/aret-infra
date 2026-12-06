#!/usr/bin/env bash
# Downloads the newest all-of-Italy maps release of aret-maps (`italy-YYYY-MM-DD`, built monthly on
# GitHub; nothing is built here) into a maps folder (README, "Maps"):
#
#   server/fetch-maps.sh <maps folder>
#
#   <maps folder>/italy.pmtiles                   the basemap, served by places-svc
#   <maps folder>/routing/valhalla_tiles.tar      Valhalla's routing graph (ARET_ROUTING_DIR)
#   <maps folder>/routing/admins.sqlite           the boundaries it was built with (without them,
#                                                 Valhalla's image starts a rebuild)
#   <maps folder>/VERSION                         the release in use
#
# Files that already match the release's SHA256SUMS aren't downloaded again; the others are, parts
# joined. Everything is checked before anything is replaced: a failed or interrupted run leaves the
# files in use untouched. Already up to date: nothing downloaded. Afterwards restart the services
# that read them:
#   docker compose restart routing places
set -euo pipefail

maps="${1:?usage: fetch-maps.sh <maps folder>}"
repo="aret-app/aret-maps"
fail() { echo "fetch-maps: $*" >&2; exit 1; }
fetch() { curl -fL --retry 5 --retry-all-errors --retry-delay 30 --connect-timeout 30 "$@"; }

mkdir -p "$maps/routing"
releases="$(fetch -sS "https://api.github.com/repos/$repo/releases?per_page=30")"
read -r tag urls < <(python3 -c '
import json, sys
releases = [r for r in json.load(sys.stdin) if r["tag_name"].startswith("italy-") and not r["draft"]]
if not releases:
    sys.exit("no italy-* release yet")
newest = max(releases, key=lambda r: r["tag_name"])
print(newest["tag_name"], " ".join(a["browser_download_url"] for a in newest["assets"]))
' <<<"$releases") || fail "no all-of-Italy release found in $repo"

if [[ "$(cat "$maps/VERSION" 2>/dev/null)" == "$tag" ]]; then
  echo "fetch-maps: already $tag"
  exit 0
fi

# On the same disk as the maps, so the final moves are instant renames
work="$(mktemp -d "$maps/.download-XXXXXX")"
trap 'rm -rf "$work"' EXIT
echo "fetch-maps: downloading $tag"
url_of() { local url; for url in $urls; do [[ "$(basename "$url")" == "$1" ]] && echo "$url"; done; true; }
in_use() { if [[ "$1" == italy.pmtiles ]]; then echo "$maps/$1"; else echo "$maps/routing/$1"; fi; }
sums="$(url_of SHA256SUMS)"
[[ -n "$sums" ]] || fail "$tag has no SHA256SUMS"
fetch -sS -o "$work/SHA256SUMS" "$sums"
while read -r sum name; do
  current="$(in_use "$name")"
  if [[ -f "$current" && "$(sha256sum "$current" | cut -d' ' -f1)" == "$sum" ]]; then
    ln "$current" "$work/$name"   # the same file: no download
    echo "fetch-maps: $name unchanged"
    continue
  fi
  whole="$(url_of "$name")"
  if [[ -n "$whole" ]]; then
    fetch -sS -o "$work/$name" "$whole"
  else
    for url in $urls; do
      if [[ "$(basename "$url")" == "$name".part-* ]]; then fetch -sS -o "$work/$(basename "$url")" "$url"; fi
    done
    compgen -G "$work/$name.part-*" >/dev/null || fail "$tag has no $name"
    cat "$work/$name".part-* > "$work/$name"
    rm "$work/$name".part-*
  fi
done < "$work/SHA256SUMS"
# All three, or Valhalla would start rebuilding the graph on the server
for name in italy.pmtiles valhalla_tiles.tar admins.sqlite; do
  [[ -s "$work/$name" ]] || fail "$tag has no $name"
done
(cd "$work" && sha256sum --check --quiet SHA256SUMS) || fail "$tag: checksums don't match"

while read -r _ name; do
  # An unchanged file is a link to the one in use: nothing to replace
  [[ "$work/$name" -ef "$(in_use "$name")" ]] || mv "$work/$name" "$(in_use "$name")"
done < "$work/SHA256SUMS"
echo "$tag" > "$maps/VERSION"
echo "fetch-maps: now $tag ($(du -sh "$maps" --exclude='.download-*' | cut -f1));" \
  "restart the services that read it: docker compose restart routing places"
