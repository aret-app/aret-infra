#!/usr/bin/env bash
# One-time hardening of an Aret server (Debian 13 or Ubuntu 24.04), run as root by its admin:
#
#   sudo bash server/harden.sh <admin-user>
#
# - Firewall: nothing comes in but SSH (rate-limited). The app needs no open port: the Cloudflare
#   tunnel (aret-backend compose.yaml, profile `tunnel`) dials out.
# - SSH: keys only, no root login, only <admin-user>. It refuses to run until that user has a key
#   and can sudo, so it can't lock you out.
# - Security updates install by themselves; when one needs a reboot it happens at 04:30 (the stack
#   comes back by itself: every service has `restart: unless-stopped`).
# - Docker's logs are capped (20 MB × 5 per container) if Docker has no log settings yet.
# - 2 GB of swap, if the server has none: a memory peak (places-svc building the trail network of
#   all of Italy on 4 GB) then slows things down instead of Linux killing Postgres. Swappiness 10:
#   used only under pressure.
# - Automatic deploys (server/auto-deploy.sh, every 15 minutes): what is merged on main reaches the
#   server by itself, pulled by the server (GitHub holds no key to it); README, "Deploys".
# - A weekly refresh (server/refresh-images.sh, Sunday 03:30) of the images the server builds itself
#   (Postgres, NATS, Mailpit, Valhalla) with their distribution's latest security fixes, for the
#   aret-backend clone in /opt/aret-backend.
# - A weekly security scan (server/trivy-scan.sh, Sunday 04:00) of the running images and the
#   server's packages; README, "Server scan" for its GitHub issue.
# - A nightly check for new maps (server/fetch-maps.sh, 05:15): downloads aret-maps' newer releases
#   into /srv/aret/maps and restarts what reads them; nothing happens when they're up to date.
# - An encrypted nightly backup (server/backup.sh, 02:30) to /var/backups/aret, and the account
#   `aret-backup` that another machine (e.g. a home NAS) uses to fetch it: read-only rsync of that
#   folder, nothing else. README, "Backups".
#
# Docker publishes ports past ufw: keep every port in compose.yaml on 127.0.0.1, as it is.
# Safe to run again.
set -euo pipefail

user="${1:?usage: sudo bash server/harden.sh <admin-user>}"
[[ $EUID -eq 0 ]] || { echo "Run it as root: sudo bash $0 $user" >&2; exit 1; }
home="$(getent passwd "$user" | cut -d: -f6)" || { echo "No user $user" >&2; exit 1; }
if [[ ! -s "$home/.ssh/authorized_keys" ]]; then
  echo "$user has no SSH key in $home/.ssh/authorized_keys: add one first (ssh-copy-id), or" >&2
  echo "turning passwords off would lock you out." >&2
  exit 1
fi
if ! id -nG "$user" | tr ' ' '\n' | grep -qx -e sudo -e wheel; then
  echo "$user can't sudo: with root login off nobody could administer the server." >&2
  exit 1
fi

echo "==> Packages"
apt-get update -q
DEBIAN_FRONTEND=noninteractive apt-get install -y -q ufw unattended-upgrades jq curl age rsync

echo "==> Firewall: deny incoming, SSH rate-limited"
ufw default deny incoming
ufw default allow outgoing
ufw limit 22/tcp comment 'SSH (6 tries in 30 s per address)'
ufw --force enable

echo "==> SSH: keys only, no root, only $user"
cat > /etc/ssh/sshd_config.d/10-aret.conf <<EOF
# server/harden.sh (aret-infra)
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
AllowUsers $user aret-backup

# The backup puller: its key (README, "Backups") may only read /var/backups/aret over rsync
Match User aret-backup
  AuthorizedKeysFile /etc/ssh/aret-backup.keys
  ForceCommand /usr/bin/rrsync -ro /var/backups/aret
  AllowTcpForwarding no
  AllowAgentForwarding no
  X11Forwarding no
  PermitTTY no
EOF
id aret-backup >/dev/null 2>&1 ||
  useradd --system --user-group --home-dir /nonexistent --no-create-home --shell /bin/sh aret-backup
install -d -o root -g aret-backup -m 750 /var/backups/aret
[[ -e /etc/ssh/aret-backup.keys ]] || install -o root -g root -m 644 /dev/null /etc/ssh/aret-backup.keys
sshd -t
systemctl reload ssh

echo "==> Automatic security updates, reboot at 04:30 when needed"
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
cat > /etc/apt/apt.conf.d/52aret-upgrades <<'EOF'
// server/harden.sh (aret-infra)
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-Time "04:30";
EOF

if [[ -e /etc/docker/daemon.json ]]; then
  echo "==> Docker already has /etc/docker/daemon.json: check it caps logs (log-opts max-size)"
else
  echo "==> Docker logs: 20 MB × 5 per container"
  mkdir -p /etc/docker
  cat > /etc/docker/daemon.json <<'EOF'
{
  "log-opts": { "max-size": "20m", "max-file": "5" }
}
EOF
  if systemctl is-active -q docker; then systemctl restart docker; fi
fi

if [[ -n "$(swapon --show --noheadings)" ]]; then
  echo "==> Swap already on: left as it is"
  swapon --show
else
  echo "==> Swap: 2 GB in /swapfile, swappiness 10"
  fallocate -l 2G /swapfile || dd if=/dev/zero of=/swapfile bs=1M count=2048
  chmod 600 /swapfile
  mkswap /swapfile
  swapon /swapfile
  grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi
echo 'vm.swappiness = 10' > /etc/sysctl.d/90-aret-swap.conf
sysctl -q -p /etc/sysctl.d/90-aret-swap.conf

echo "==> Automatic deploys: aret-deploy.timer (every 15 minutes)"
install -m 755 "$(dirname "$0")/auto-deploy.sh" /usr/local/sbin/aret-deploy
cat > /etc/systemd/system/aret-deploy.service <<'UNIT'
# server/harden.sh (aret-infra)
[Unit]
Description=Aret: deploy what is merged on main (repositories, configuration, changed images)
After=docker.service network-online.target
Wants=network-online.target
Requires=docker.service
ConditionPathExists=/opt/aret-backend/compose.yaml

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/aret-deploy /opt/aret-backend
UNIT
cat > /etc/systemd/system/aret-deploy.timer <<'UNIT'
# server/harden.sh (aret-infra)
[Unit]
Description=Aret deploy every 15 minutes

[Timer]
OnBootSec=5min
OnUnitActiveSec=15min
RandomizedDelaySec=1min

[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload
systemctl enable --now aret-deploy.timer

echo "==> Weekly image refresh: aret-refresh-images.timer (Sunday 03:30)"
install -m 755 "$(dirname "$0")/refresh-images.sh" /usr/local/sbin/aret-refresh-images
cat > /etc/systemd/system/aret-refresh-images.service <<'UNIT'
# server/harden.sh (aret-infra)
[Unit]
Description=Aret: rebuild the images built on this server with the latest security fixes
After=docker.service
Requires=docker.service
ConditionPathExists=/opt/aret-backend/compose.yaml

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/aret-refresh-images /opt/aret-backend
Nice=19
IOSchedulingClass=idle
UNIT
cat > /etc/systemd/system/aret-refresh-images.timer <<'UNIT'
# server/harden.sh (aret-infra)
[Unit]
Description=Weekly Aret image refresh, before the security scan

[Timer]
OnCalendar=Sun 03:30
Persistent=true

[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload
systemctl enable --now aret-refresh-images.timer

echo "==> Weekly security scan: aret-trivy-scan.timer (Sunday 04:00)"
install -m 755 "$(dirname "$0")/trivy-scan.sh" /usr/local/sbin/aret-trivy-scan
cat > /etc/systemd/system/aret-trivy-scan.service <<'UNIT'
# server/harden.sh (aret-infra)
[Unit]
Description=Aret security scan (Trivy): running images and server packages
After=docker.service
Requires=docker.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/aret-trivy-scan
Nice=19
IOSchedulingClass=idle
UNIT
cat > /etc/systemd/system/aret-trivy-scan.timer <<'UNIT'
# server/harden.sh (aret-infra)
[Unit]
Description=Weekly Aret security scan

[Timer]
OnCalendar=Sun 04:00
RandomizedDelaySec=15min
Persistent=true

[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload
systemctl enable --now aret-trivy-scan.timer
[[ -s /etc/aret/github-issues-token ]] || echo "    No GitHub token yet: reports stay in /var/log/aret/trivy.txt (README, \"Server scan\")"

echo "==> Nightly maps check: aret-fetch-maps.timer (05:15)"
install -m 755 "$(dirname "$0")/fetch-maps.sh" /usr/local/sbin/aret-fetch-maps
cat > /etc/systemd/system/aret-fetch-maps.service <<'UNIT'
# server/harden.sh (aret-infra)
[Unit]
Description=Aret: download aret-maps' newer releases and restart what reads them
After=docker.service network-online.target
Wants=network-online.target
Requires=docker.service
ConditionPathExists=/opt/aret-backend/compose.yaml
ConditionPathIsDirectory=/srv/aret/maps

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/aret-fetch-maps /srv/aret/maps /opt/aret-backend
Nice=10
IOSchedulingClass=idle
UNIT
cat > /etc/systemd/system/aret-fetch-maps.timer <<'UNIT'
# server/harden.sh (aret-infra)
[Unit]
Description=Nightly check for new Aret maps (aret-maps publishes on GitHub at uneven times)

[Timer]
OnCalendar=*-*-* 05:15
RandomizedDelaySec=10min
Persistent=true

[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload
systemctl enable --now aret-fetch-maps.timer

echo "==> Nightly encrypted backup: aret-backup.timer (02:30)"
install -m 755 "$(dirname "$0")/backup.sh" /usr/local/sbin/aret-backup
cat > /etc/systemd/system/aret-backup.service <<'UNIT'
# server/harden.sh (aret-infra)
[Unit]
Description=Aret: encrypted backup of the database and secrets, fetched by the backup puller
After=docker.service
Requires=docker.service
ConditionPathExists=/opt/aret-backend/compose.yaml

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/aret-backup /opt/aret-backend
Nice=10
UNIT
cat > /etc/systemd/system/aret-backup.timer <<'UNIT'
# server/harden.sh (aret-infra)
[Unit]
Description=Nightly Aret backup

[Timer]
OnCalendar=*-*-* 02:30
Persistent=true

[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload
systemctl enable --now aret-backup.timer
[[ -s /etc/aret/backup-recipients ]] ||
  echo "    No public key in /etc/aret/backup-recipients yet: backups fail until there is (README, \"Backups\")"

echo
echo "Done. Before closing this session, check from another terminal that you can still log in:"
echo "  ssh $user@<server>"
ufw status verbose
