# aret-infra
Aret deployment: Docker Compose, k3s manifests, runbooks

## Shared CI workflows
Reusable [GitHub Actions workflows](https://docs.github.com/actions/sharing-automations/reusing-workflows)
that the other Aret repositories call, so every repo runs the same checks. All run on standard
GitHub-hosted runners, free for public repositories (including ARM).

| Workflow | What it does |
|---|---|
| [`rust-ci.yml`](.github/workflows/rust-ci.yml) | `cargo fmt --check`, `clippy -D warnings`, `cargo test`, `cargo deny check` (Rust version from the caller's `rust-toolchain.toml`). The test job has a **PostgreSQL 18 + PostGIS** service (`TEST_DATABASE_URL`, throwaway password `postgres`, CI only) and sets `REQUIRE_DB=1` so DB tests can't silently skip. |
| [`container-image.yml`](.github/workflows/container-image.yml) | Builds a Docker image natively for the servers' CPUs (**amd64** by default; org variable `SERVER_ARCHITECTURES`, e.g. `["arm64"]`, for every repo); with `push: true`, publishes one image to `ghcr.io/aret-app/<image>` tagged `sha-<commit>` and `latest` (default branch) |

### Using them
```yaml
# .github/workflows/ci.yml in a Rust service repo
name: CI
on:
  pull_request:
  push:
    branches: [main]

permissions:
  contents: read
  packages: write   # lets the image workflow push to GHCR

jobs:
  rust:
    uses: aret-app/aret-infra/.github/workflows/rust-ci.yml@main

  images:
    needs: rust
    strategy:
      matrix:
        service: [aret-identity, aret-tracks]
    uses: aret-app/aret-infra/.github/workflows/container-image.yml@main
    with:
      image: ${{ matrix.service }}
      build-args: SERVICE=${{ matrix.service }}
      push: ${{ github.event_name == 'push' }}   # pull requests only build
```

Check names appear as `rust / fmt`, `rust / clippy`, `rust / test`, `rust / cargo-deny` and
`images (…) / build (amd64|arm64)`; the Rust ones are required in each repo's `protect-main` ruleset.

Dependabot keeps the actions used here up to date ([`.github/dependabot.yml`](.github/dependabot.yml)).

## Security audit
[`.github/workflows/security-audit.yml`](.github/workflows/security-audit.yml): a daily check of what each
repo's `main` ships against vulnerability databases: Rust crates (cargo-deny: RustSec, yanked), Dart
packages (OSV-Scanner) and the container images `compose.yaml` runs (Trivy, HIGH/CRITICAL with a fix). It
keeps **one issue** labelled `security` open while anything is found, comments when the findings change,
and closes it when an audit finds nothing. Dependabot alerts and security-fix PRs are on for every repo.

## Server scan
`server/harden.sh` installs [`server/trivy-scan.sh`](server/trivy-scan.sh) as `/usr/local/sbin/aret-trivy-scan`
with a weekly timer (Sunday 04:00). Trivy checks the images of the running containers (what really runs,
even if it lags behind `main`) and the server's own packages for HIGH/CRITICAL vulnerabilities with a fix,
capped at 1 GB of memory and one CPU at the lowest priority. The full report: `sudo cat /var/log/aret/trivy.txt`.

To get a GitHub issue **"Server scan: production"** (label `security`) in this repository while anything is
found, closed by itself when a scan finds nothing:

1. GitHub → Settings → Developer settings → Fine-grained tokens → *Generate new token*: resource owner
   `aret-app`, **only** the repository `aret-infra`, permission **Issues: Read and write**, expiry 1 year.
2. On the server, type it in (it isn't shown or kept in the shell history):
   ```bash
   sudo bash -c 'umask 077; mkdir -p /etc/aret; read -rsp "Token: " t; echo; printf %s "$t" > /etc/aret/github-issues-token'
   ```
3. Try it: `sudo /usr/local/sbin/aret-trivy-scan`.

This repository is public, so the issue gives only **counts** per image and for the server's packages,
never which packages are vulnerable: those stay in the report on the server. When the token expires the
issue stops updating: make a new one the same way.

## Image updates
The service images on ghcr.io are private, and GitHub's free plan allows **1 GB of package downloads a
month**. [`server/update-images.sh`](server/update-images.sh) updates a server's services downloading only
what changed:

```bash
sudo server/update-images.sh --dry-run ~/aret-backend   # what an update would download, nothing pulled
sudo server/update-images.sh ~/aret-backend             # pull the changed images, restart only their services
```

It asks the registry for each image's digest (a few KB), skips the ones the server already has, counts the
layers a pull really downloads for this CPU, and keeps a monthly total in `/var/lib/aret/ghcr-<YYYY-MM>`
(warning past 800 MB). Third-party images (Docker Hub and others) don't count.

The token: GitHub → Settings → Developer settings → **Tokens (classic)** → *Generate new token*, scope
**`read:packages` only** (the registry doesn't take fine-grained tokens), expiry 1 year. Type it in on the
server (not shown, not in the shell history):
```bash
sudo bash -c 'umask 077; mkdir -p /etc/aret; read -rsp "Token: " t; echo; printf %s "$t" > /etc/aret/ghcr-token'
```
Docker's login is made in a throwaway folder for the pulls only, so no credential stays in Docker's config.

## Deploys
Production updates itself: [`server/auto-deploy.sh`](server/auto-deploy.sh), installed by `harden.sh` with a
timer, runs **every 15 minutes**. It's a pull: the server fetches from GitHub, and GitHub holds no key to the
server.
1. aret-infra and aret-backend fast-forward to `main` (`git pull --ff-only`). A local change on the server
   stops the deploy there, and nothing else is touched.
2. The server scripts in `/usr/local/sbin` are refreshed from aret-infra. Changed systemd units still need
   `harden.sh` again.
3. If the compose configuration changed (compose files, `.env`), `docker compose up -d` applies it.
4. [`update-images.sh`](server/update-images.sh) pulls the images that changed, downloading only new layers,
   and restarts only their services. Migrations run when a service restarts.

A merge reaches production about 20 minutes later: CI publishes the images (~5 min), then the next deploy
picks them up.
- **A failure** leaves the stack running as it was. With the issues token (see "Server scan") it opens the
  issue *Deploy failed: production*, which names only the failed step, and closes it after the next good
  deploy.
- **Log:** `sudo journalctl -u aret-deploy`.
- **Deploy now:** `sudo systemctl start aret-deploy`.
- **Pause deploys:** `sudo systemctl stop aret-deploy.timer`, and `start` to resume.

## Image refresh
The images an Aret server builds itself (aret-backend `compose.prod.yaml`: Postgres, NATS, Mailpit, Valhalla)
only add their distribution's packages to an official image. [`server/refresh-images.sh`](server/refresh-images.sh),
installed by `harden.sh` with a weekly timer (Sunday 03:30, before the scan), rebuilds them from fresh bases
with the latest security fixes (PostgreSQL's minor releases too) and restarts only those whose packages
changed (Postgres: ~10 s at night). Nothing comes from ghcr.io/aret-app. By hand, and its log:
```bash
sudo systemctl start aret-refresh-images && sudo journalctl -u aret-refresh-images
```

## Server hardening
[`server/harden.sh`](server/harden.sh): run **once** on a new Aret server (Debian 13 or Ubuntu 24.04),
as root, after adding your SSH key: `sudo bash server/harden.sh <your-user>`. Safe to run again.

- **Firewall (ufw):** nothing comes in but SSH, rate-limited. The app needs no open port: the Cloudflare
  tunnel (aret-backend `compose.yaml`, profile `tunnel`) dials out.
- **SSH:** keys only, no root login, only your user. The script refuses to run until your user has a key
  and can `sudo`, so it can't lock you out. Check a new login works before closing your session.
- **Updates:** security updates install by themselves; a reboot they need happens at 04:30, and the
  stack comes back by itself (`restart: unless-stopped`).
- **Docker logs:** capped at 20 MB × 5 per container (left alone if `/etc/docker/daemon.json` exists).
- **Swap:** 2 GB in `/swapfile` if the server has none, swappiness 10. A safety net for memory peaks on
  4 GB (places-svc building the trail network of all of Italy): slower instead of a killed Postgres.
- **Security scan:** weekly, see *Server scan*.

Docker publishes ports **past** ufw: keep every port in `compose.yaml` bound to `127.0.0.1`, as it is.

## Backups
Every night at 02:30 [`server/backup.sh`](server/backup.sh) (`aret-backup.timer`, installed by `harden.sh`)
saves what can't be rebuilt: every database (accounts, tracks, identity-svc, Kratos; one dump per database, checked to be
complete; not the places catalogue, which places-svc reloads), `.env`, the login-signing keys (`dev/secrets`) and the server's own untracked files
(`.git/info/exclude`). The maps, catalogue, weather cache, routing graph and monitoring history come back by
themselves.

- **Encrypted on the server** with [age](https://age-encryption.org) to the public key in
  `/etc/aret/backup-recipients`: one file `/var/backups/aret/aret-<date>.tar.age`, the last 3 nights kept.
- **Kept on another machine** (e.g. a home NAS), which fetches them with
  [`server/backup-pull.sh`](server/backup-pull.sh) and keeps **14 nights**. A deleted account is gone from
  the backups 14 days later (ADR-0020).
- **The private key is offline** (the admin's password manager). Neither the server nor the machine
  storing the backups can read them: a stolen NAS leaks nothing.
- The puller logs in as `aret-backup`, which may only **read `/var/backups/aret` over rsync** (sshd
  `ForceCommand rrsync -ro`): no shell, no other files, no forwarding. The server holds no key to the NAS.

**Set up once.**
1. On the admin's computer, make a **classic** key pair: `age-keygen -pq=false -o aret-backup.key`. age 1.4
   makes post-quantum keys (`age1pq1…`) by default, which Debian 13's age 1.2 can't read ("malformed
   recipient"); switch to one when the server has age ≥ 1.3. Save the file's whole content in the password
   manager, then delete the file. The `# public key: age1…` line (62 characters) is the public key.
2. On the server: `echo 'age1…' | sudo tee /etc/aret/backup-recipients`, then
   `sudo systemctl start aret-backup` and `journalctl -u aret-backup` to see the first backup.
3. On the storing machine: `ssh-keygen -t ed25519 -N '' -f ~/.ssh/aret-backup`, then put its `.pub` line in
   the server's `/etc/ssh/aret-backup.keys` (`sudo tee -a`).
4. Run nightly on the storing machine, after 02:30 (e.g. 05:00), and let its scheduler report failures:

   ```bash
   backup-pull.sh ~/.ssh/aret-backup aret-backup@<server> /volume1/backup/aret
   ```

   It fails when nothing was fetched or the newest backup is over 2 days old: the server stopped making them.
   The machine's own settings stay off GitHub.

**Restore**, on a machine with the stack's files and the private key:

```bash
age -d -i aret-backup.key aret-YYYY-MM-DD.tar.age | tar -xf -   # → aret/
cp aret/env .env && tar -xzf aret/secrets.tgz                   # dev/secrets
docker compose up -d postgres
zcat aret/postgres.sql.gz | docker compose exec -T postgres psql -U postgres -q -f -
docker compose up -d
```

`role "postgres" already exists` is the one expected error. The places catalogue isn't in the backup (it would be
~200 MB a night): places-svc loads it again from aret-maps when it starts, which takes a few minutes. Try a restore now and then: a backup nobody has
restored isn't known to work.

## Maps
[`server/fetch-maps.sh`](server/fetch-maps.sh) `<maps folder>` downloads aret-maps' newest releases (built on
GitHub; nothing is built on a server): `italy-*` monthly (basemap, Valhalla's graph and its `admins.sqlite`,
~4 GB) and `routes-*` weekly (route and relief tiles, the catalogue). Files that already match a release's
`SHA256SUMS` aren't downloaded again; everything is checked before the files in use are replaced. Already up
to date: nothing is downloaded. Then restart what it names (aret-backend README, "Maps"), or pass the
aret-backend folder as a second argument and it restarts them itself.

On a server set up by `harden.sh` it runs **every night at 05:15** (`aret-fetch-maps.timer`, maps in
`/srv/aret/maps`): GitHub starts aret-maps' scheduled publishes hours late, so a nightly check picks a new
release up by the next morning. Services restart only when a release changed; `journalctl -u aret-fetch-maps`.
Needs `curl` and `python3`.
