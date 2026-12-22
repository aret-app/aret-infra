#!/usr/bin/env bash
# Pull-based deploy of an Aret server, run as root every 15 minutes by the systemd timer
# server/harden.sh installs (aret-deploy.timer):
#
#   sudo /usr/local/sbin/aret-deploy [aret-backend folder]     # by hand; /opt/aret-backend by default
#
# The server fetches what was merged on main itself: GitHub holds no key to it. In order:
#   1. aret-infra and aret-backend fast-forward to main (never a merge: a local change stops here)
#   2. the server scripts in /usr/local/sbin are refreshed from aret-infra
#   3. if the compose configuration changed (compose files, .env), `docker compose up -d` applies it
#   4. server/update-images.sh pulls the images that changed and restarts only their services
#      (downloads only new layers; GHCR's monthly quota)
# Migrations run when a service restarts. A step that fails leaves the running stack as it is.
#
# With /etc/aret/github-issues-token (README, "Server scan"), a failure opens the issue
# "Deploy failed: <name>" in aret-infra, naming only the step (the repository is public: the log
# stays on the server, `journalctl -u aret-deploy`); the next successful deploy closes it.
set -euo pipefail

folder="${1:-/opt/aret-backend}"
name="${ARET_SERVER_NAME:-production}"
INFRA="${ARET_INFRA:-/opt/aret-infra}"
SBIN="${ARET_SBIN:-/usr/local/sbin}"
STATE="${ARET_DEPLOY_STATE:-/var/lib/aret/deploy-config}"
LOCK="${ARET_DEPLOY_LOCK:-/run/aret-deploy.lock}"
TOKEN_FILE="/etc/aret/github-issues-token"
REPO="aret-app/aret-infra"
title="Deploy failed: $name"

[[ $EUID -eq 0 || -n "${ARET_INFRA:-}" ]] || { echo "Run it as root" >&2; exit 1; }
# One deploy at a time (a slow pull may outlast 15 minutes)
exec 9> "$LOCK"
flock -n 9 || { echo "aret-deploy: another deploy is running"; exit 0; }

step=""
# Each command returns on failure itself: `set -e` doesn't apply inside a function called by `if`
deploy() {
  step="update aret-infra"
  git -C "$INFRA" pull --ff-only --quiet || return 1

  step="install the server scripts"
  install -C -m 755 "$INFRA/server/auto-deploy.sh" "$SBIN/aret-deploy" || return 1
  install -C -m 755 "$INFRA/server/refresh-images.sh" "$SBIN/aret-refresh-images" || return 1
  install -C -m 755 "$INFRA/server/trivy-scan.sh" "$SBIN/aret-trivy-scan" || return 1
  install -C -m 755 "$INFRA/server/backup.sh" "$SBIN/aret-backup" || return 1
  install -C -m 755 "$INFRA/server/fetch-maps.sh" "$SBIN/aret-fetch-maps" || return 1

  step="update aret-backend"
  git -C "$folder" pull --ff-only --quiet || return 1

  step="apply the compose configuration"
  # A hash, not the configuration: it holds the .env's secrets
  local config
  config="$(set -o pipefail; cd "$folder" && docker compose config | sha256sum | cut -d' ' -f1)" ||
    return 1
  if [[ "$config" != "$(cat "$STATE" 2>/dev/null || true)" ]]; then
    (cd "$folder" && docker compose up -d --remove-orphans) || return 1
    mkdir -p "$(dirname "$STATE")" || return 1
    (umask 077; echo "$config" > "$STATE") || return 1
    echo "aret-deploy: configuration applied"
  fi

  step="update the images"
  bash "$INFRA/server/update-images.sh" "$folder" || return 1
}

api() {   # api <method> <path> [json]
  curl -fsS -X "$1" -H "Authorization: Bearer $(cat "$TOKEN_FILE")" \
    -H "Accept: application/vnd.github+json" "https://api.github.com/repos/$REPO$2" ${3:+--data "$3"}
}
open_issue() {
  api GET "/issues?state=open&labels=deploy&per_page=100" |
    jq -r --arg title "$title" '[.[] | select(.title == $title)][0].number // empty'
}

if deploy; then
  echo "aret-deploy: up to date with main"
  if [[ -s "$TOKEN_FILE" ]] && open="$(open_issue)" && [[ -n "$open" ]]; then
    api POST "/issues/$open/comments" '{"body":"Deployed successfully again."}' >/dev/null
    api PATCH "/issues/$open" '{"state":"closed"}' >/dev/null
  fi
  exit 0
fi

echo "aret-deploy: failed to $step" >&2
if [[ -s "$TOKEN_FILE" ]]; then
  api POST /labels '{"name":"deploy","color":"D93F0B","description":"A server deploy failed"}' \
    >/dev/null 2>&1 || true
  body="The automatic deploy of the **$name** server failed to **$step** ($(date -u '+%Y-%m-%d %H:%M') UTC). The stack keeps running as it was. Details on the server only: \`sudo journalctl -u aret-deploy\`. This issue closes by itself after the next successful deploy (every 15 minutes, or \`sudo systemctl start aret-deploy\`)."
  open="$(open_issue || true)"
  if [[ -z "$open" ]]; then
    api POST /issues "$(jq -n --arg title "$title" --arg body "$body" \
      '{title: $title, body: $body, labels: ["deploy"]}')" >/dev/null
  else
    api PATCH "/issues/$open" "$(jq -n --arg body "$body" '{body: $body}')" >/dev/null
  fi
fi
exit 1
