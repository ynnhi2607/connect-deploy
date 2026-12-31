# Connect Deploy

[![Deploy Config CI](https://github.com/ynnhi2607/connect-deploy/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/ynnhi2607/connect-deploy/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

Docker Compose configuration, production scripts and runbooks for Connect, a real-time community chat.
The project overview and architecture are in the [backend README](https://github.com/ynnhi2607/connect-be).

[Live demo](https://connect-nanest.duckdns.org) ·
[Backend](https://github.com/ynnhi2607/connect-be) ·
[Frontend](https://github.com/ynnhi2607/connect)

Production runs on a single Azure VM (PostgreSQL, Redis, the API, the web client and a TURN server);
voice rooms use LiveKit Cloud. Releases go through a manual GitHub Actions workflow.
Capacity under load (k6, production-sized limits) is measured in [loadtest/](loadtest/README.md).

## Architecture

```text
Browser ──HTTPS──> host Nginx (TLS, :443) ──> frontend Nginx (127.0.0.1:3000)
                                                 │  /api, /oauth2, /login/oauth2
                                                 v
                                       backend / Spring Boot (:8080)
                                         │                    │
                                         v                    v
                                 PostgreSQL 18          Redis 8 (sessions)
```

- `application` network: frontend ↔ backend. `database` network (internal in production):
  backend ↔ PostgreSQL/Redis. The frontend cannot reach the databases.
- Authentication uses server-side sessions in Redis and an HttpOnly cookie (backend ADR-0003).
- Production runs on a single 1 GB Azure VM, so `compose.prod.yaml` sets hard memory limits
  (postgres 256m, redis 64m, backend 512m, frontend 48m) and expects a swap file on the host.

## Local stack

The local Compose file builds the sibling repositories, so the layout must be:

```text
resumeproject/
|-- be/
|-- fe/
`-- deploy/
```

Requirements: Docker Engine with Compose v2, OpenSSL.

```bash
cp .env.example .env
# fill POSTGRES_PASSWORD and REDIS_PASSWORD, e.g. with: openssl rand -hex 24
docker compose config --quiet
docker compose up -d --build --wait --wait-timeout 240
docker compose ps
```

| Service | Address | Notes |
| --- | --- | --- |
| Frontend | `http://localhost:3000` | Entry point; proxies the API |
| Backend | `http://localhost:8080` | Local machine only |
| PostgreSQL | `127.0.0.1:5433` | For psql/IDE access |
| Redis | internal only | |

Health and a smoke test through Nginx (CSRF token first, as the SPA does):

```bash
curl -s http://localhost:3000/health
curl -s http://localhost:8080/actuator/health

jar="$(mktemp)"
curl -s -c "$jar" http://localhost:3000/api/v1/auth/csrf > /dev/null
token="$(awk '$6 == "XSRF-TOKEN" { print $7 }' "$jar")"
curl -s -b "$jar" -c "$jar" -o /dev/null -w "HTTP %{http_code}\n" \
  -H "Content-Type: application/json" -H "X-XSRF-TOKEN: $token" \
  -d '{"email":"smoke@example.com","displayName":"Smoke","password":"smoke-test-1"}' \
  http://localhost:3000/api/v1/auth/register
```

The first registration returns `HTTP 201` (`409` if the account exists). Useful commands:

```bash
docker compose logs -f backend                                   # follow one service
docker compose up -d --build --wait --wait-timeout 240 backend   # rebuild after code changes
docker compose down                                              # keep data
docker compose down -v                                           # DELETE local data
```

## Scripts

| Script | Purpose | Test |
| --- | --- | --- |
| `scripts/deploy-production.sh` | Run by the CD workflow on the VM | `scripts/test-deploy-production.sh` |
| `scripts/backup-postgres.sh` | Daily verified dump to disk and Azure Blob | `scripts/test-backup-postgres.sh` |
| `scripts/migrate-mysql-users.sh` | One-off copy of legacy MySQL users | `scripts/test-migrate-mysql-users.sh` (real MySQL + PostgreSQL containers) |

CI runs all script tests and validates both Compose files.

## Production

`compose.prod.yaml` pulls prebuilt images from GHCR (`ghcr.io/ynnhi2607/connect-be`,
`ghcr.io/ynnhi2607/connect-frontend`) and publishes only the frontend on `127.0.0.1:3000`.

```bash
cp .env.prod.example .env.prod
# replace every placeholder; generate secrets with: openssl rand -hex 24
docker compose --env-file .env.prod -f compose.prod.yaml config --quiet
docker compose --env-file .env.prod -f compose.prod.yaml up -d --wait --wait-timeout 240
```

For real releases set `BACKEND_TAG`/`FRONTEND_TAG` to version tags such as `v1.0.0`; never deploy
the moving `develop` tag. Never run `down -v` in production.

### Swap (1 GB VM)

The memory limits leave little headroom. A swap file absorbs short peaks instead of the kernel
OOM-killing a container:

```bash
sudo fallocate -l 2G /swapfile
sudo chmod 600 /swapfile
sudo mkswap /swapfile
sudo swapon /swapfile
echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab
echo 'vm.swappiness=10' | sudo tee /etc/sysctl.d/99-swappiness.conf
sudo sysctl --system
```

### Google sign-in

In Google Cloud Console create an OAuth client (type *Web application*) with the redirect URI
`https://connect-nanest.duckdns.org/login/oauth2/code/google`, then set `GOOGLE_CLIENT_ID` and
`GOOGLE_CLIENT_SECRET` in `.env.prod` on the VM. Keep `SPRING_PROFILES_ACTIVE=prod,google`.
While the consent screen is in *Testing* mode only listed test users can sign in.

### Calls: coturn (TURN/STUN)

One-to-one calls are peer-to-peer WebRTC; peers behind strict NATs relay media through coturn on the
VM. The backend hands each user short-lived TURN credentials derived from `TURN_SECRET` (coturn
`use-auth-secret`), so no long-lived TURN password ever reaches a browser.

1. In `.env.prod` set `TURN_SECRET` (`openssl rand -hex 32`), `TURN_HOST` (the public host name) and
   `TURN_EXTERNAL_IP` (the VM's public IP).
2. Azure network security group, inbound: `3478/udp`, `3478/tcp` and `49160-49200/udp` from any source.
   If `ufw` is enabled on the host, allow the same ports there.
3. `docker compose --env-file .env.prod -f compose.prod.yaml up -d coturn backend`

Check it from a browser at <https://webrtc.github.io/samples/src/content/peerconnection/trickle-ice/>
with a credential from `GET /api/v1/calls/ice-servers` (signed in): a `relay` candidate means TURN
works. coturn refuses to relay into private ranges (VNet, Docker, loopback).

### Voice channels: LiveKit Cloud (optional)

Voice channels need a LiveKit SFU, which does not fit next to the stack on a 1 GB VM, so production
uses LiveKit Cloud. Media goes from browsers straight to LiveKit; the backend only signs short-lived
join tokens with the API secret and calls LiveKit's room service to remove people who lose access.

1. Create a project at <https://cloud.livekit.io>. Under *Settings > Keys* create an API key.
2. In `.env.prod` set `LIVEKIT_URL` (the project URL, `wss://<project>.livekit.cloud`),
   `LIVEKIT_API_KEY` and `LIVEKIT_API_SECRET`. Never commit them.
3. `docker compose --env-file .env.prod -f compose.prod.yaml up -d backend`

Nothing to open on the VM: browsers connect to LiveKit Cloud directly. The frontend's CSP allows
`https://*.livekit.cloud` and `wss:`. Leave the variables empty to disable voice channels.

### HTTPS edge proxy

The frontend container listens only on `127.0.0.1:3000`; host Nginx owns ports 80 and 443.

```bash
sudo apt update && sudo apt install -y nginx
sudo cp nginx/connect-nanest.conf /etc/nginx/sites-available/connect-nanest
sudo ln -s /etc/nginx/sites-available/connect-nanest /etc/nginx/sites-enabled/connect-nanest
sudo unlink /etc/nginx/sites-enabled/default
sudo nginx -t && sudo systemctl reload nginx

sudo apt install -y certbot python3-certbot-nginx
sudo certbot --nginx -d connect-nanest.duckdns.org
sudo certbot renew --dry-run
```

The repository file is the bootstrap configuration. On a host where Certbot has already edited the
site, do not overwrite it; instead add the `map $http_upgrade` block and the `X-Forwarded-Host`,
`X-Forwarded-Port`, `Upgrade` and `Connection` headers to the existing TLS server block by hand. The
backend builds OAuth redirect URIs from the forwarded headers, so they must describe the public URL.

### Manual production CD

Deployment is intentionally manual. Run the **Production CD** workflow only after the image
workflows for `main` have finished.

One-time setup: create a dedicated key (`ssh-keygen -t ed25519 -f ~/.ssh/connect_prod_actions -N ""`),
install it on the VM with `ssh-copy-id`, and pin the host key after comparing fingerprints
(`sudo ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` on the VM vs.
`ssh-keyscan -t ed25519 connect-nanest.duckdns.org | ssh-keygen -lf -` locally). In the GitHub
environment `production` (deployment branch restricted to `main`) configure:

| Type | Name | Value |
| --- | --- | --- |
| Secret | `PROD_SSH_PRIVATE_KEY` | Contents of `~/.ssh/connect_prod_actions` |
| Secret | `PROD_SSH_KNOWN_HOSTS` | Verified known_hosts line |
| Variable | `PROD_HOST` | `connect-nanest.duckdns.org` |
| Variable | `PROD_SSH_USER` | `azureuser` |
| Variable | `PROD_PATH` | `/opt/connect` |

To deploy: **Actions → Production CD → Run workflow** on `main`, type `deploy`. The workflow
verifies branch and confirmation, connects with the pinned host key, fast-forwards `/opt/connect`
to the selected commit, validates Compose, pulls images, ensures PostgreSQL and Redis are up
(recreated only if their configuration changed), recreates backend then frontend waiting for health
checks, and finally checks `https://connect-nanest.duckdns.org/health`.

## Runbook: cut over from MySQL to PostgreSQL (one time)

Production data before this release is a MySQL `users` table in the volume
`connect-prod_mysql_data`. The new release does not use MySQL. Plan a short maintenance window:
users are signed out because sessions move from JWTs to Redis.

1. **Back up MySQL** with the previous release's backup service and confirm the dump exists locally
   and in Azure Blob (`mysql-backups`).
2. **Update the VM checkout and environment** (do not run CD yet):

   ```bash
   cd /opt/connect
   git fetch origin && git checkout main && git pull --ff-only origin main
   cp .env.prod .env.prod.mysql-backup
   # Edit .env.prod to match .env.prod.example: add POSTGRES_*, REDIS_PASSWORD, PUBLIC_URL,
   # SPRING_PROFILES_ACTIVE, GOOGLE_*; keep the MYSQL_* values for step 5, then remove them.
   ```

3. **Stop the old stack's application services** so no new users register in MySQL. Leave the old
   `connect-prod-mysql-1` container running: it is the source for step 5. Never start a second MySQL
   on the same volume while it runs.

   ```bash
   docker stop connect-prod-frontend-1 connect-prod-backend-1
   docker rm connect-prod-frontend-1 connect-prod-backend-1
   ```

4. **Start the new stack** and let the backend create the schema (all Flyway migrations, V1 onwards):

   ```bash
   docker compose --env-file .env.prod -f compose.prod.yaml pull
   docker compose --env-file .env.prod -f compose.prod.yaml up -d --wait --wait-timeout 240 \
     postgres redis coturn backend
   ```

   The frontend stays down, so nobody can register before the data is copied. Compose warns about
   the orphaned `mysql` container; that is expected. On a 1 GB host this step is the tightest on
   memory, so confirm swap is active first.

5. **Copy the users** from the still-running legacy MySQL container:

   ```bash
   set -a; . ./.env.prod.mysql-backup; set +a
   MYSQL_CONTAINER=connect-prod-mysql-1 \
   POSTGRES_CONTAINER=connect-prod-postgres-1 \
     scripts/migrate-mysql-users.sh
   ```

   The script is idempotent and fails unless every legacy email exists in PostgreSQL. Each user gets
   a generated username (slug of the name + random suffix, changeable in Settings). Passwords keep
   working: legacy BCrypt hashes are stored with the `{bcrypt}` prefix. Legacy Google rows had no
   working sign-in and are copied without a password; those users sign in with Google again.

6. **Open the frontend and verify**:

   ```bash
   docker compose --env-file .env.prod -f compose.prod.yaml up -d --wait frontend
   curl -fsS https://connect-nanest.duckdns.org/health
   ```

   Sign in with an existing account and with Google.

7. **Clean up** once satisfied: `docker rm -f connect-prod-mysql-1`, remove the `MYSQL_*` variables,
   switch backups to PostgreSQL (next section). Keep the `connect-prod_mysql_data` volume and the
   MySQL dumps for at least 30 days before deleting them (`docker volume rm connect-prod_mysql_data`).

**Rollback** (before step 7): `docker compose -f compose.prod.yaml down` (keeps volumes), restore the
previous `.env.prod` and `compose.prod.yaml` from git history, and start the previous release; the
MySQL volume was never modified.

## PostgreSQL backups

A systemd timer runs `scripts/backup-postgres.sh` daily around 02:30 UTC. It writes a custom-format
`pg_dump` atomically (mode 600) under `/opt/connect/backups`, verifies it with `pg_restore --list`,
uploads it with AzCopy using the VM's managed identity (no keys on disk) to the private
`postgres-backups` container of the `stconnectnanest2607` storage account, and deletes local copies
older than seven days.

One-time Azure setup: install AzCopy on the VM, enable the VM's system-assigned managed identity,
create the `postgres-backups` container, grant the identity *Storage Blob Data Contributor* on it,
and add a lifecycle rule deleting `postgres-backups/connect-` blobs 30 days after modification.

```bash
cd /opt/connect
sudo install -m 644 systemd/connect-backup.service /etc/systemd/system/connect-backup.service
sudo install -m 644 systemd/connect-backup.timer /etc/systemd/system/connect-backup.timer
sudo systemctl daemon-reload
sudo systemctl enable --now connect-backup.timer
sudo systemctl start connect-backup.service
journalctl -u connect-backup.service -n 50 --no-pager
```

### Restore drill

Restore into a disposable database, never over production:

```bash
cd /opt/connect
backup="$(ls -1 backups/connect-*.dump | tail -1)"
compose=(docker compose --env-file .env.prod -f compose.prod.yaml)
"${compose[@]}" exec -T postgres sh -c 'createdb -U "$POSTGRES_USER" connect_restore_check'
"${compose[@]}" exec -T postgres sh -c \
  'pg_restore --no-owner -U "$POSTGRES_USER" -d connect_restore_check' < "$backup"
"${compose[@]}" exec -T postgres sh -c \
  'psql -U "$POSTGRES_USER" -d connect_restore_check -c "SELECT count(*) FROM users"'
"${compose[@]}" exec -T postgres sh -c 'dropdb -U "$POSTGRES_USER" connect_restore_check'
```

Periodically repeat the drill with a copy downloaded from Azure Blob as well.

## Troubleshooting

- **Container unhealthy**: `docker compose logs --tail 200 <service>` and
  `docker inspect --format '{{json .State.Health}}' <container>`.
- **OOM kills** (`dmesg | grep -i kill`, `docker inspect <container> --format '{{.State.OOMKilled}}'`):
  confirm swap is active (`swapon --show`) before raising limits.
- **Google sign-in redirects to http:// or the wrong host**: the host Nginx is not sending
  `X-Forwarded-Proto`/`X-Forwarded-Host`.
- **Everyone signed out after a restart**: Redis lost its data; check the `redis_data` volume and AOF.

## License

[MIT](LICENSE)
