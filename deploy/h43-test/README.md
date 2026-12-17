# HN Reader staging on h43

Target: `https://test.hn-reader.whoareyou.ren` → `43.142.113.109` (Tencent CVM, Rocky Linux 9.4).

Purpose: validate a change end to end before it reaches production — the preload
fix, the English build, anything that only shows up against the real LLM provider
and a real Postgres. It is disposable by design: losing its database costs
nothing.

## Topology

```
Internet ──80/443──▶ edge (independent project, /root/edge)
                      │  sites/hn-reader-test.caddy  ← installed by deploy.sh
                      │  reverse_proxy hn-reader-test-server:8080
                      ▼
                    hn-reader-test-server ── hn-reader-test-db (PostgreSQL 16)
                      │  shared `edge` network (so the edge can resolve it)
                      │  loopback 127.0.0.1:8083 (smoke tests, no allowlist)
```

| | production | staging |
|---|---|---|
| compose project | `hn-reader` | `hn-reader-test` |
| container | `hn-reader-server` / `hn-reader-db` | `hn-reader-test-server` / `hn-reader-test-db` |
| volume | `hn-reader_pgdata` | `hn-reader-test_pgdata` |
| loopback port | `127.0.0.1:8082` | `127.0.0.1:8083` |
| site | `hn-reader.whoareyou.ren` | `test.hn-reader.whoareyou.ren` |
| access | public (rate limits + quota) | IP allowlist |
| lifecycle | manual deploy | from the workstation: `pwsh -File scripts/deploy-staging.ps1` (git push → `post-receive` hook on h43) |

They share exactly one thing: the `edge` network. A staging deploy cannot
restart, replace or reconfigure a production container.

The compose service is named `web`, not `server`: a service name becomes a DNS
alias on every network it joins, and production's `hn-reader-server` already
answers to `server` there. The edge proxies to the container name instead.

## Prerequisites

- DNS: `test.hn-reader.whoareyou.ren A 43.142.113.109` (already in place).
- The edge is installed and owns 80/443 (`/root/edge`, container `edge-caddy`).
- SSH access to h43 as root from the workstation (SSH alias `h43`); `git` installed on h43 (see Deploying).

## One-time bootstrap

Neither the deploy script nor the hook creates the environment, and neither
writes `.env` (that is where the secrets live). Run this once, on the workstation:

```bash
ssh h43 'install -d -m 755 /root/hn-reader-test'

scp deploy/h43-test/{docker-compose.yml,Caddyfile.site,.env.example,.dockerignore,deploy.sh,smoke.sh} \
    h43:/root/hn-reader-test/
scp deploy/h43/Dockerfile h43:/root/hn-reader-test/Dockerfile

# .env: random DB password, LLM settings copied from the production .env
ssh h43 'set -e; cd /root/hn-reader-test; umask 077
  pw=$(openssl rand -hex 24)
  key=$(grep -m1 "^LLM_API_KEY=" /root/hn-reader/.env | cut -d= -f2-)
  base=$(grep -m1 "^LLM_BASE_URL=" /root/hn-reader/.env | cut -d= -f2-)
  model=$(grep -m1 "^LLM_MODEL=" /root/hn-reader/.env | cut -d= -f2-)
  sed -e "s|^POSTGRES_PASSWORD=.*|POSTGRES_PASSWORD=$pw|" \
      -e "s|^LLM_API_KEY=.*|LLM_API_KEY=$key|" \
      -e "s|^LLM_BASE_URL=.*|LLM_BASE_URL=$base|" \
      -e "s|^LLM_MODEL=.*|LLM_MODEL=$model|" \
      .env.example > .env
  chmod 600 .env'
```

Then do the one-time hook setup below and deploy once from the workstation:

```powershell
pwsh -File scripts/deploy-staging.ps1
```

## Deploying

### From the workstation: git push → `post-receive` hook on h43

CI no longer deploys staging: GitHub runners to h43 were slow and brittle
(26 MB `scp` timed out at 25 minutes; GHCR layers download at ~10 KB/s on
h43). Deployment is now a plain `git push` from the workstation to a bare
repository on h43; a `post-receive` hook does the rest.

One-time setup on h43 (already done on the current host):

```bash
ssh h43 'dnf install -y git'                    # h43 had no git
ssh h43 'git init --bare /root/hn-reader-deploy.git'
scp deploy/git-hook/post-receive h43:/root/hn-reader-deploy.git/hooks/post-receive
ssh h43 'chmod 755 /root/hn-reader-deploy.git/hooks/post-receive'
```

Deploy (from the repository root; clean working tree; Go toolchain; SSH alias
`h43` that logs in as root):

```powershell
pwsh -File scripts/deploy-staging.ps1
```

What happens:

1. `scripts/deploy-staging.ps1` refuses a dirty tree, builds
   `server/cmd/hn-reader-cloud` for linux/amd64 (`-tags cloud -trimpath`,
   `-X main.buildSuffix=-staging.<sha7>`), and creates a self-contained deploy
   commit: the HEAD tree plus `deploy-out/hn-reader-cloud` (the binary) and
   `deploy-out/meta` (`source_commit=<40 hex>`).
2. `git push --force h43:/root/hn-reader-deploy.git <commit>:refs/heads/staging`.
3. The hook (`deploy/git-hook/post-receive`) validates `source_commit`, extracts
   the binary to `/root/hn-reader-test/hn-reader-cloud.new`, prints its
   sha256, refreshes `deploy.sh` / `docker-compose.yml` / `Caddyfile.site` from
   the same commit, and runs `./deploy.sh --sha <sha7> --sha256 <sum>`.
4. `deploy.sh` verifies the checksum, installs the site fragment only when it
   changed (validate before reload), builds `hn-reader-cloud:staging-<sha7>`,
   recreates **only** `web`, polls `http://127.0.0.1:8083/health` for
   `1.3.2-staging.<sha7>`, and on failure recreates the previously recorded
   image and says plainly whether that restored service.
5. Hook output appears in the `git push` output. A failed deploy makes the hook
   — and therefore the push and the script — exit non-zero. After a successful
   deploy the bare repo is garbage-collected, so it only holds the latest
   pushed binary.

Only `refs/heads/staging` triggers a deploy; other refs pushed to the bare repo
are ignored. The old `H43_SSH_KEY` / `H43_SSH_KNOWN_HOSTS` / `H43_HOST` CI
secrets are no longer used for deployment and can be removed from the repo.

### Manual fallback on the host

```bash
ssh h43 'cd /root/hn-reader-test && ./deploy.sh --rollback'
```

`deploy.sh` refuses to run outside `/root/hn-reader-test`. A deploy is always
driven from the workstation; there is no manual upload path anymore.

## The IP allowlist

`Caddyfile.site` is the only gate in front of a real LLM key:

```caddyfile
@blocked not remote_ip 171.88.165.161
respond @blocked "hn-reader staging: source IP not allowlisted" 403
```

Adding or replacing an address:

1. edit `deploy/h43-test/Caddyfile.site`;
2. deploy from the workstation with `pwsh -File scripts/deploy-staging.ps1` — the
   push ships the new fragment together with the binary; the fragment step
   compares, validates and reloads the edge;
3. if a browser still gets 403, read the address that actually connected:

   ```bash
   docker logs edge-caddy --since 10m 2>&1 | grep test.hn-reader.whoareyou.ren | tail -5
   ```

   and add that `remote_ip`. A browser behind `127.0.0.1:7897` leaves from the
   proxy's address, not the local one; either allowlist the proxy's egress or add
   a direct-connection rule for `*.whoareyou.ren`.

Keep single addresses. A `/24` would let strangers spend the staging budget.

## Why these values differ from production

| Variable | staging | production | Why |
|---|---|---|---|
| `LLM_DAILY_BUDGET` | 500 | 2000 | measured cost is ≈ $0.00003 per call, so 500/day ≈ $0.015; the cap exists to bound abuse, not to save money |
| `LLM_MAX_CONCURRENCY` | 2 | 4 | do not contend with production for the same provider account |
| `FREE_QUOTA_LIMIT` | 200 | 50 | repeated 15-article preload runs; set it to 5 and recreate to exercise the quota branch |
| `SIGNUP_RATE_*` | 20/h, 100/day | 5/h, 20/day | the allowlist already gates signup |
| `LLM_MAX_OUTPUT_TOKENS` | 1500 | 1500 (pending deploy) | staging is the evidence for that change, so the value must match |
| `LLM_REASONING_EFFORT` | `none` | `none` (pending deploy) | same reason |
| `PRELOAD_*`, `API_RATE_PER_MIN`, `MAX_BODY_BYTES`, `TRUSTED_PROXIES`, `HN_BASE_URL` | identical | identical | 15-of-20 pending with a 200-item queue is the configuration that exposed the "some articles never load" bug |

The LLM key is production's; the budget counter is per process, so staging spend
cannot exhaust production's allowance. To separate billing, change `LLM_API_KEY`
here only.

## Operating

```bash
# health, bypassing the allowlist and the edge
curl -sS http://127.0.0.1:8083/health

# smoke test (5 preloads + 1 summary; spends a little LLM budget)
/root/hn-reader-test/smoke.sh

# logs
docker logs -f hn-reader-test-server
docker logs --since 10m edge-caddy | grep test.hn-reader.whoareyou.ren
```

Every `docker compose` command in this directory needs `IMAGE_TAG`, which
`deploy.sh` exports and nothing stores in `.env`. Either read it back from
`.last-good-image` or export it once per shell:

```bash
cd /root/hn-reader-test
export IMAGE_TAG="$(cat .last-good-image)"
docker compose ps

# recreate only the app, keeping the database (also resets the in-process
# daily LLM counter)
docker compose up -d --force-recreate web

# wipe the database and start clean (schema is created on boot)
docker compose down -v && docker compose up -d
```

Rollback:

- automatic on a failed health gate (the image recorded in `.last-good-image`);
- `./deploy.sh --rollback` on the host;
- to a specific commit: check out that commit on the workstation (clean tree)
  and run `pwsh -File scripts/deploy-staging.ps1` again.

Tear down completely:

```bash
cd /root/hn-reader-test
IMAGE_TAG="$(cat .last-good-image)" docker compose down -v
rm -f /root/edge/sites/hn-reader-test.caddy
docker compose -f /root/edge/docker-compose.yml exec caddy \
  caddy reload --config /etc/caddy/Caddyfile --adapter caddyfile
cd / && rm -rf /root/hn-reader-test
```

## Things that will confuse you

| Symptom | Cause |
|---|---|
| `https://...` handshake fails (`000`) | certificate not issued yet, or DNS points elsewhere: `docker logs edge-caddy | grep -i acme` |
| 403 with "not allowlisted" | your current egress IP is not in the fragment |
| The site works but `/health` says a version you did not deploy | you are looking at production's `X-Env` — staging always sends `X-Env: staging` and a `-staging-` version suffix |
| `docker compose` complains about `IMAGE_TAG` | it is exported by `deploy.sh`, not stored in `.env` |
| A `git push` to the bare repo deployed nothing | only `refs/heads/staging` triggers the hook; other refs are ignored |
| Preloads fail with `daily LLM budget exceeded` | the 500-call cap: `IMAGE_TAG=$(cat .last-good-image) docker compose up -d --force-recreate web` resets the in-process counter, or wait for the UTC day to roll over |

## Not implemented here

No backups, no monitoring, no alerting, no automatic database snapshots — staging
data is disposable. Production keeps its own cron backup and is deployed by hand.
