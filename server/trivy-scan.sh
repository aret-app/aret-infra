#!/usr/bin/env bash
# Weekly security scan of an Aret server, run as root by the systemd timer server/harden.sh installs
# (aret-trivy-scan.timer, Sunday 04:00):
#
#   sudo /usr/local/sbin/aret-trivy-scan [name]      # by hand; name: "production" by default
#
# Trivy (official image, pinned) looks for known vulnerabilities, HIGH and CRITICAL with a fix
# available (the CI audit's rule), in every image a running container uses (what actually runs, even
# if it lags behind main) and in the server's own packages. Capped at 1 GB of memory and one CPU at
# the lowest priority, so it can't starve the stack.
#
# The full report goes to /var/log/aret/trivy.txt. With a GitHub token in /etc/aret/github-issues-token
# (fine-grained, aret-infra only, Issues: read and write; README, "Server scan"), one issue
# "Server scan: <name>" (label security) stays open while anything is found and closes when a scan
# finds nothing. aret-infra is public: the issue gives only counts, never which packages are
# vulnerable on the server.
set -euo pipefail

name="${1:-production}"
TRIVY_IMAGE="aquasec/trivy:0.77.0"   # the same as .github/workflows/security-audit.yml
REPO="aret-app/aret-infra"
TOKEN_FILE="/etc/aret/github-issues-token"
CACHE="/var/cache/aret-trivy"
REPORT="/var/log/aret/trivy.txt"
title="Server scan: $name"

[[ $EUID -eq 0 ]] || { echo "Run it as root" >&2; exit 1; }
mkdir -p "$CACHE" "$(dirname "$REPORT")"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

trivy() {
  docker run --rm --memory 1g --cpus 1 --cpu-shares 128 \
    -v "$CACHE:/root/.cache/trivy" -v /var/run/docker.sock:/var/run/docker.sock:ro -v /:/host:ro \
    "$TRIVY_IMAGE" "$@" --quiet --scanners vuln --severity HIGH,CRITICAL --ignore-unfixed \
    --db-repository mirror.gcr.io/aquasec/trivy-db,ghcr.io/aquasecurity/trivy-db \
    --format json
}

# count <json>: findings in a Trivy JSON report
count() { jq '[.Results[]?.Vulnerabilities[]?] | length' "$1"; }

summary=()
total=0
scan() {   # scan <label> <trivy arguments…>
  local label="$1" json="$work/$(( ${#summary[@]} )).json" found
  shift
  if ! trivy "$@" > "$json" 2>> "$work/errors.txt"; then
    summary+=("| $label | scan failed |")
    return
  fi
  found="$(count "$json")"
  total=$(( total + found ))
  summary+=("| $label | $found |")
  {
    echo "== $label: $found"
    jq -r '.Results[]? | .Target as $t | .Vulnerabilities[]? |
      "\(.Severity)\t\(.VulnerabilityID)\t\(.PkgName) \(.InstalledVersion) → \(.FixedVersion)\t\($t)"' "$json"
    echo
  } >> "$work/report.txt"
}

# The images of the running containers, then the server's packages (OS only: the dpkg database)
for image in $(docker ps --format '{{.Image}}' | sort -u); do
  scan "$image" image "$image"
done
scan "server packages" rootfs --pkg-types os \
  --skip-dirs /host/proc,/host/sys,/host/var/lib/docker,/host/srv,/host/home,/host/tmp /host

failed=$(printf '%s\n' "${summary[@]}" | grep -c "scan failed" || true)
{
  echo "Server scan '$name', $(date -u '+%Y-%m-%d %H:%M') UTC: $total findings (HIGH/CRITICAL with a fix), $failed failed scans"
  echo
  cat "$work/report.txt" 2>/dev/null || true
  [[ -s "$work/errors.txt" ]] && { echo "Errors:"; cat "$work/errors.txt"; }
} > "$REPORT"
chmod 600 "$REPORT"
echo "aret-trivy-scan: $total findings, $failed failed scans; report in $REPORT"

[[ -s "$TOKEN_FILE" ]] || { echo "aret-trivy-scan: no $TOKEN_FILE, no GitHub issue"; exit 0; }
api() {   # api <method> <path> [json]
  curl -fsS -X "$1" -H "Authorization: Bearer $(cat "$TOKEN_FILE")" \
    -H "Accept: application/vnd.github+json" "https://api.github.com/repos/$REPO$2" ${3:+--data "$3"}
}
api POST /labels '{"name":"security","color":"B60205","description":"Found by a security scan"}' \
  >/dev/null 2>&1 || true
open="$(api GET "/issues?state=open&labels=security&per_page=100" |
  jq -r --arg title "$title" '[.[] | select(.title == $title)][0].number // empty')"

if (( total == 0 && failed == 0 )); then
  if [[ -n "$open" ]]; then
    api POST "/issues/$open/comments" '{"body":"Nothing found any more."}' >/dev/null
    api PATCH "/issues/$open" '{"state":"closed"}' >/dev/null
  fi
  exit 0
fi

# Counts only: the details stay on the server
findings="$(printf '%s\n' "The weekly scan of the **$name** server found known vulnerabilities (HIGH/CRITICAL with a fix available). Details on the server only (this repository is public): \`sudo cat $REPORT\`." \
  "" "Update what it names (new images via the usual deploy, \`apt upgrade\` for the server's packages), then run \`sudo /usr/local/sbin/aret-trivy-scan\`: this issue closes by itself when nothing is found." \
  "" "| Scanned | Findings |" "|---|---|" "${summary[@]}")"
body="$(printf '%s\n\nLatest scan: %s UTC' "$findings" "$(date -u '+%Y-%m-%d %H:%M')")"
payload="$(jq -n --arg title "$title" --arg body "$body" '{title: $title, body: $body, labels: ["security"]}')"
if [[ -z "$open" ]]; then
  api POST /issues "$payload" >/dev/null
else
  before="$(api GET "/issues/$open" | jq -r .body | sed '/^Latest scan: /d')"
  api PATCH "/issues/$open" "$(jq -n --arg body "$body" '{body: $body}')" >/dev/null
  # Only a change of findings notifies anyone ($(…) drops the blank line before "Latest scan")
  if [[ "$before" != "$findings" ]]; then
    api POST "/issues/$open/comments" '{"body":"The findings changed."}' >/dev/null
  fi
fi
