#!/usr/bin/env bash
# Downloads aret-maps' newest releases (built on GitHub; nothing is built here) into a maps folder
# (aret-backend README, "Maps"):
#
#   server/fetch-maps.sh <maps folder> [aret-backend folder]
#
# With the aret-backend folder (as the nightly aret-fetch-maps.timer runs it), it also restarts the
# services that read what changed; without it, it only names them.
#
#   italy-*  (monthly)  italy.pmtiles                     the basemap
#                       routing/valhalla_tiles.tar        Valhalla's routing graph
#                       routing/admins.sqlite             the boundaries it was built with (without
#                                                         them, Valhalla's image starts a rebuild)
#   routes-* (weekly)   routes.pmtiles                    route tiles
#                       catalogue/                        routes and places for places-svc
#   terrain-* (rarely)  terrain.pmtiles                   relief tiles, elevation of planned routes
#   RELEASE-italy, RELEASE-routes, RELEASE-terrain        the releases in use
#
# Files that already match a release's SHA256SUMS aren't downloaded again; the others are, parts
# joined. Everything is checked before anything is replaced: a failed or interrupted run leaves the
# files in use untouched. Already up to date: nothing downloaded. Afterwards restart what it names.
set -euo pipefail

maps="${1:?usage: fetch-maps.sh <maps folder> [aret-backend folder]}"
backend="${2:-}"
repo="aret-app/aret-maps"
fail() { echo "fetch-maps: $*" >&2; exit 1; }
fetch() { curl -fL --retry 5 --retry-all-errors --retry-delay 30 --connect-timeout 30 "$@"; }

# Where each file of a release goes
in_use() {
  case "$1" in
    valhalla_tiles.tar | admins.sqlite) echo "$maps/routing/$1" ;;
    *.geojson.gz | version.json) echo "$maps/catalogue/$1" ;;
    *) echo "$maps/$1" ;;
  esac
}

mkdir -p "$maps/routing" "$maps/catalogue"
releases="$(fetch -sS "https://api.github.com/repos/$repo/releases?per_page=50")"
restart=()

# fetch_release <prefix> <files it must have…>
fetch_release() {
  local prefix="$1" tag urls work sums sum name current whole url
  shift
  read -r tag urls < <(PREFIX="$prefix-" python3 -c '
import json, os, sys
releases = [r for r in json.load(sys.stdin) if r["tag_name"].startswith(os.environ["PREFIX"]) and not r["draft"]]
if not releases:
    sys.exit("none")
newest = max(releases, key=lambda r: r["tag_name"])
print(newest["tag_name"], " ".join(a["browser_download_url"] for a in newest["assets"]))
' <<<"$releases") || fail "no $prefix-* release found in $repo"

  if [[ "$(cat "$maps/RELEASE-$prefix" 2>/dev/null)" == "$tag" ]]; then
    echo "fetch-maps: already $tag"
    return
  fi
  # On the same disk as the maps, so the final moves are instant renames
  work="$(mktemp -d "$maps/.download-XXXXXX")"
  trap 'rm -rf "$work"' EXIT
  echo "fetch-maps: downloading $tag"
  url_of() { local u; for u in $urls; do [[ "$(basename "$u")" == "$1" ]] && echo "$u"; done; true; }
  sums="$(url_of SHA256SUMS)"
  [[ -n "$sums" ]] || fail "$tag has no SHA256SUMS"
  fetch -sS -o "$work/SHA256SUMS" "$sums"
  while read -r sum name; do
    [[ "$name" == */* ]] && fail "$tag: unexpected path $name in SHA256SUMS"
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
  for name in "$@"; do
    [[ -s "$work/$name" ]] || fail "$tag has no $name"
  done
  (cd "$work" && sha256sum --check --quiet SHA256SUMS) || fail "$tag: checksums don't match"

  # In SHA256SUMS order, which is alphabetical: the catalogue's version.json comes last, so
  # places-svc never sees a new version.json before its files
  while read -r _ name; do
    # An unchanged file is a link to the one in use: nothing to replace
    [[ "$work/$name" -ef "$(in_use "$name")" ]] || mv "$work/$name" "$(in_use "$name")"
  done < "$work/SHA256SUMS"
  echo "$tag" > "$maps/RELEASE-$prefix"
  rm -rf "$work"
  trap - EXIT
  echo "fetch-maps: now $tag"
  [[ "$prefix" == italy ]] && restart+=(routing)
  restart+=(places)
}

# All three, or Valhalla would start rebuilding the graph on the server
fetch_release italy italy.pmtiles valhalla_tiles.tar admins.sqlite
fetch_release routes routes.pmtiles version.json routes.geojson.gz places.geojson.gz
# After routes: routes releases before aret-maps#27 also carried a (pilot) terrain.pmtiles
fetch_release terrain terrain.pmtiles

if (( ${#restart[@]} )); then
  mapfile -t services < <(printf '%s\n' "${restart[@]}" | sort -u)
  echo "fetch-maps: $(du -sh "$maps" --exclude='.download-*' | cut -f1) in $maps"
  if [[ -n "$backend" ]]; then
    (cd "$backend" && docker compose restart "${services[@]}")
    echo "fetch-maps: restarted ${services[*]}"
  else
    echo "fetch-maps: restart what reads it: docker compose restart ${services[*]}"
  fi
fi
