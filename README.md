# aret-infra
Aret's shared CI workflows and the scripts that set up and run the production server. Design:
[aret-docs/docs/design.md](https://github.com/aret-app/aret-docs/blob/main/docs/design.md).

## Shared CI workflows
Reusable workflows the other repos call with `uses: aret-app/aret-infra/.github/workflows/<file>@main`
(see aret-backend's `ci.yml`). Standard GitHub-hosted runners; Dependabot keeps their actions current.

| Workflow | What it does |
|---|---|
| [`rust-ci.yml`](.github/workflows/rust-ci.yml) | `cargo fmt --check`, `clippy -D warnings`, `cargo test` (PostgreSQL 18 + PostGIS service, `REQUIRE_DB=1`), `cargo deny check`. Checks `rust / fmt`, `rust / clippy`, `rust / test`, `rust / cargo-deny` |
| [`container-image.yml`](.github/workflows/container-image.yml) | Builds an image for the servers' CPUs (amd64; org variable `SERVER_ARCHITECTURES`), with `push: true` publishes `ghcr.io/aret-app/<image>` as `sha-<commit>` and `latest` |
| [`security-audit.yml`](.github/workflows/security-audit.yml) | Daily: cargo-deny, OSV-Scanner (Dart) and Trivy (compose images) on each repo's `main`; keeps one `security` issue open while anything is found |
| [`actions-security.yml`](.github/workflows/actions-security.yml) | zizmor on a repo's workflows (`zizmor.yml` per repo) |

## Server setup (once)
On a new server (Debian 13 or Ubuntu 24.04), after adding your SSH key, with aret-backend cloned in
`/opt/aret-backend` (its `.env` and `COMPOSE_FILE=compose.yaml:compose.prod.yaml`):
```bash
sudo bash server/harden.sh <your-user>     # safe to run again; check a new SSH login before closing
```
It sets up: ufw (only SSH in, rate-limited; the Cloudflare tunnel dials out), SSH keys only and no root
login, automatic security updates (reboot at 04:30), Docker log caps (20 MB × 5), 2 GB swap, and these
timers, installing the scripts as `/usr/local/sbin/aret-*`:

| Timer | When | Script |
|---|---|---|
| `aret-deploy` | every 15 min | [`auto-deploy.sh`](server/auto-deploy.sh) |
| `aret-backup` | 02:30 | [`backup.sh`](server/backup.sh) |
| `aret-fetch-maps` | 05:15 | [`fetch-maps.sh`](server/fetch-maps.sh) into `/srv/aret/maps` |
| `aret-refresh-images` | Sunday 03:30 | [`refresh-images.sh`](server/refresh-images.sh) |
| `aret-trivy-scan` | Sunday 04:00 | [`trivy-scan.sh`](server/trivy-scan.sh) |

Run any of them now with `sudo systemctl start <timer>`, read its log with `sudo journalctl -u <timer>`.
Docker publishes ports past ufw: keep every port in `compose.yaml` bound to `127.0.0.1`.

## Deploys
Pulled by the server every 15 minutes; GitHub holds no key to it. `auto-deploy.sh` fast-forwards
aret-infra and aret-backend to `main` (a local change on the server stops it), refreshes the scripts in
`/usr/local/sbin` (changed systemd units need `harden.sh` again), runs `docker compose up -d` if the compose
files or `.env` changed, then `update-images.sh` pulls only changed images and restarts their services
(migrations run on start). A merge is live about 20 minutes later. A failure leaves the stack as it was and
opens the issue *Deploy failed: production* (token: *Server scan*), closed after the next good deploy.
```bash
sudo systemctl start aret-deploy          # deploy now
sudo systemctl stop aret-deploy.timer     # pause (start to resume)
```
The images the server builds itself (Postgres, NATS, Mailpit, Valhalla) are rebuilt from fresh bases every
Sunday by `refresh-images.sh`, restarting only those whose packages changed.

## Image updates
ghcr.io images are private and the free plan allows 1 GB of downloads a month, so `update-images.sh`
downloads only changed layers and keeps a monthly total in `/var/lib/aret/ghcr-<YYYY-MM>` (warns past 800 MB).
```bash
sudo server/update-images.sh --dry-run /opt/aret-backend   # what an update would download
sudo server/update-images.sh /opt/aret-backend             # pull changed images, restart only those
```
Its token: GitHub → Settings → Developer settings → Tokens (classic), scope **`read:packages` only**,
1 year. Type it on the server (not shown, not in the shell history):
```bash
sudo bash -c 'umask 077; mkdir -p /etc/aret; read -rsp "Token: " t; echo; printf %s "$t" > /etc/aret/ghcr-token'
```

## Server scan
Trivy, weekly, checks the running images and the server's packages (HIGH/CRITICAL with a fix). The full
report stays on the server, `sudo cat /var/log/aret/trivy.txt`; the issue *Server scan: production* in this
public repo shows only counts. That issue and *Deploy failed: production* need a token: Fine-grained
tokens, owner `aret-app`, only `aret-infra`, **Issues: Read and write**, 1 year.
```bash
sudo bash -c 'umask 077; mkdir -p /etc/aret; read -rsp "Token: " t; echo; printf %s "$t" > /etc/aret/github-issues-token'
sudo /usr/local/sbin/aret-trivy-scan      # try it
```
When a token expires its job stops working: make a new one the same way.

## Maps
`fetch-maps.sh <maps folder> [aret-backend folder]` downloads aret-maps' newest `italy-*` and `routes-*`
releases, skips files that match `SHA256SUMS`, checks everything before replacing the files in use, and
with the second argument restarts what reads them. Nightly on the server; by hand on a laptop:
```bash
server/fetch-maps.sh ../aret-backend/dev/maps && (cd ../aret-backend && docker compose restart routing places)
```
Needs `curl` and `python3`.

## Backups
Nightly, `backup.sh` saves every database (one checked dump each), `.env`, the login keys (`dev/secrets`)
and the server's untracked files, encrypted with [age](https://age-encryption.org) to
`/etc/aret/backup-recipients`, as `/var/backups/aret/aret-<date>.tar.age`; 3 nights kept there. Another
machine pulls them with `backup-pull.sh` and keeps 14 nights (not set up yet). The private key is offline,
so neither machine can read them. The puller's account `aret-backup` may only rsync that folder read-only.

**Set up once.**
1. Admin's computer: `age-keygen -pq=false -o aret-backup.key` (classic key: Debian 13's age 1.2 rejects
   post-quantum ones). Save the file in the password manager, then delete it; its `# public key: age1…`
   line is the public key.
2. Server: `echo 'age1…' | sudo tee /etc/aret/backup-recipients`, then `sudo systemctl start aret-backup`
   and `journalctl -u aret-backup`.
3. Storing machine: `ssh-keygen -t ed25519 -N '' -f ~/.ssh/aret-backup`; append its `.pub` line to the
   server's `/etc/ssh/aret-backup.keys` (`sudo tee -a`).
4. Storing machine, nightly after 02:30 (e.g. 05:00), with failures reported by its scheduler (it fails when
   nothing came or the newest backup is over 2 days old):
   ```bash
   backup-pull.sh ~/.ssh/aret-backup aret-backup@<server> /volume1/backup/aret
   ```

**Restore**, in an aret-backend folder with the private key:
```bash
age -d -i aret-backup.key aret-YYYY-MM-DD.tar.age | tar -xf -   # → aret/
cp aret/env .env && tar -xzf aret/secrets.tgz                   # dev/secrets
docker compose up -d postgres
zcat aret/postgres.sql.gz | docker compose exec -T postgres psql -U postgres -q -f -
docker compose up -d
```
`role "postgres" already exists` is expected. places-svc reloads the catalogue from the maps (a few
minutes). Try a restore now and then.

## Licence
AGPL-3.0.
