# HN Reader Cloud on h43

Target: `https://hn-reader.whoareyou.ren` → `43.142.113.109` (Tencent CVM, Rocky Linux 9.4).

## Topology

```
Internet
  │  80/443
  ▼
edge (independent project, /root/edge, TLS + HSTS)
  │  sites/hn-reader.caddy  →  reverse_proxy hn-reader-server:8080
  │  (Docker network `edge`, shared with every application on this host)
  ▼
hn-reader-server (Go, -tags cloud) ── hn-reader-db (PostgreSQL 16, no public port)
  │  /            landing page (embedded, see below)
  │  /api/*       JSON API used by the extension
```

- The edge remains the only process bound to 80/443. It is its own compose
  project: each application installs one fragment into `/root/edge/sites/`, so no
  application's deploy can reach another's ingress.
- The cloud server is not published publicly; `127.0.0.1:8082` is a loopback-only
  debug port for smoke tests.
- The server joins the shared external network `edge` so the edge can resolve it
  by name. Do not run `docker compose down` in `/root/edge` while HN Reader is
  meant to stay online: that removes the container serving every site here.

## Current deployment

- Image `hn-reader-cloud:1.3.2`; `/health` reports `1.3.2`.
- Since the release-promotion flow, production runs the program files verified
  in `/root/hn-reader-test` (see "Releasing" below): on a GitHub Release the
  staged `hn-reader-cloud` + `Dockerfile` are copied to `/root/hn-reader`,
  built as `hn-reader-cloud:<X.Y.Z>` and gated on `/health` version + commit +
  `env=production` (the production container gets `production` by default when
  `APP_ENV` is unset; the tracked compose also declares it explicitly).
- PostgreSQL 16 pinned by digest; data in volume `hn-reader_pgdata`.
- Site installed as `/root/edge/sites/hn-reader.caddy` from this directory's
  `Caddyfile.site`, with `request_body` limit and `header_up` overwrites for
  `X-Forwarded-For` / `X-Real-IP`.
- The temporary IP allowlist was removed on 2026-10-22 after the P0 checks;
  anonymous signup, per-user rate limits, SSRF protection, and the global LLM
  budget are now the public-facing controls.
- Daily backup: `/etc/cron.d/hn-reader-backup` at 03:30 UTC, 14-day retention,
  dumps are mode 600.
- Fixed blocking bug: anonymous signup previously failed because `users.email`
  was NULL and scanned into a Go string; schema/queries now use `''`/`COALESCE`.
- Staging (`https://test.hn-reader.whoareyou.ren`) lives in `deploy/h43-test/` and
  is deployed by CI; it shares only the `edge` network with this stack.

## Prerequisites

- DNS: `hn-reader.whoareyou.ren A 43.142.113.109`.
- Ports 80/443 reachable from the Internet (already used by STT).
- The edge project is running and owns 80/443:
  `docker compose -f /root/edge/docker-compose.yml up -d`.

## Build and upload

```bash
cd server
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -tags cloud -trimpath \
  -ldflags "-s -w" -o hn-reader-cloud ./cmd/hn-reader-cloud

ssh h43 'mkdir -p /root/hn-reader/backups'
scp deploy/h43/Dockerfile deploy/h43/docker-compose.yml \
    deploy/h43/Caddyfile.site deploy/h43/.env.example \
    h43:/root/hn-reader/
scp server/hn-reader-cloud h43:/root/hn-reader/
```

`-tags cloud` is mandatory. Without it the build fails by design (build
constraint in `cmd/hn-reader-cloud/main.go`), which prevents shipping the local
no-op authentication by accident.

## Environment

Copy `deploy/h43/.env.example` to `/root/hn-reader/.env`, set
`POSTGRES_PASSWORD`, `LLM_API_KEY`, and the URL/model, then `chmod 600 .env`.
The server reads all values through Compose `env_file`; no rebuild is needed
for limit/budget changes, but the container must be recreated:

```bash
cd /root/hn-reader
docker compose up -d --force-recreate server
```

Key values:

| Variable | Default | Purpose |
|---|---|---|
| `TRUSTED_PROXIES` | `127.0.0.1,172.16.0.0/12` | Gin trusted proxy CIDRs |
| `FREE_QUOTA_LIMIT` | `50` | New anonymous account monthly quota |
| `LLM_DAILY_BUDGET` | `2000` | Process-wide daily LLM call cap |
| `LLM_MAX_CONCURRENCY` | `4` | Concurrent LLM calls |
| `LLM_TIMEOUT_SECONDS` | `90` | Per-call timeout |
| `LLM_MAX_OUTPUT_TOKENS` | `1500` | Output cost cap; raised automatically on `finish_reason=length` |
| `LLM_REASONING_EFFORT` | `none` | Passed as `reasoning_effort`; `none` disables chain-of-thought for summaries |
| `SIGNUP_RATE_PER_HOUR` / `_PER_DAY` | `5` / `20` | Anonymous signup per IP |
| `SUMMARIZE_RATE_PER_MIN` | `20` | Summary requests per user |
| `PRELOAD_MAX_PER_REQUEST` | `20` | Preload batch cap |
| `PRELOAD_MAX_PENDING_PER_USER` | `20` | Per-user queue cap |
| `PRELOAD_QUEUE_SIZE` | `200` | Global queue cap |

## Start

```bash
cd /root/hn-reader
docker compose config >/dev/null          # syntax check
docker compose pull db
docker compose build server
docker compose up -d
docker compose ps
docker exec hn-reader-server wget -qO- http://127.0.0.1:8080/health
```

## Caddy

The edge imports one fragment per application, so this site is a file of its own:
`/root/edge/sites/hn-reader.caddy`, copied from this directory's `Caddyfile.site`.
It must keep the forwarded-header overwrites and the body limit:

```caddyfile
hn-reader.whoareyou.ren {
	encode zstd gzip

	request_body {
		max_size 256KB
	}

	# Temporary gate while validating the P0 hardening. Remove after acceptance.
	# @blocked not remote_ip <operator-ip> <proxy-egress-ip>
	# respond @blocked "HN Reader cloud is not public yet" 403

	reverse_proxy hn-reader-server:8080 {
		header_up X-Forwarded-For {remote_host}
		header_up X-Real-IP {remote_host}
	}

	header {
		Strict-Transport-Security "max-age=31536000"
		-Server
	}

	log {
		output stdout
		format console
	}
}
```

Apply (validate first; a rejected reload leaves the running configuration in
place):

```bash
install -m 644 deploy/h43/Caddyfile.site /root/edge/sites/hn-reader.caddy
docker compose -f /root/edge/docker-compose.yml exec -T caddy \
  caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
docker compose -f /root/edge/docker-compose.yml exec -T caddy \
  caddy reload --config /etc/caddy/Caddyfile --adapter caddyfile
```

`/root/edge/sites/` is a directory bind mount, so replacing a fragment is safe —
the running container picks the new file up on reload. (The single-file gotcha
that used to bite here belonged to the old setup, where the whole Caddyfile was
hand-appended to STT's stack; that file is no longer read by anything.)

Removing the gate is the same procedure with the `@blocked`/`respond` lines
deleted; validate and reload again.

The staging environment has its own fragment (`hn-reader-test.caddy`) and its own
README: `deploy/h43-test/README.md`.

## Landing page

`https://hn-reader.whoareyou.ren/` serves the marketing page from this same
container. `server/internal/site/` embeds `static/` and registers `/`,
`/assets/*` and `/favicon.ico` in `cmd/hn-reader-cloud`, so the edge needs no
`file_server`, no bind mount and no second site fragment: the existing
`reverse_proxy` covers it.

- **Copy** lives in `server/internal/site/static/index.html` (English). The
  Chinese strings are the `ZH` table in `assets/site.js`, keyed by the
  `data-i18n` attributes; English stays in the HTML so the page reads correctly
  with JavaScript disabled.
- **Install button**: `storeUrl` at the top of `assets/site.js`. While it is
  empty every CTA points at GitHub Releases and the page shows the "listing in
  review" note. Set it to the Chrome Web Store URL once the listing is live.
- **Assets are embedded**: a copy or screenshot change needs
  `go build -tags cloud` plus a container rebuild. There is no separate upload
  step, and no way for the page to drift from the binary that is running.
- **Preview without a database**: serve `server/internal/site/static/` with any
  static file server — `/assets/...` resolves exactly as in production.
- **Headers** are set by the handler: a `default-src 'none'` CSP, `nosniff` and
  `Referrer-Policy`. The page loads no third-party script, font or CDN, so it
  renders in mainland China without a proxy.

Smoke test:

```bash
curl -fsS https://hn-reader.whoareyou.ren/ | head -5
curl -fsSI https://hn-reader.whoareyou.ren/assets/site.css | head -3
```

## Smoke tests

```bash
curl -sS http://127.0.0.1:8082/health

TOKEN=$(curl -sS -X POST http://127.0.0.1:8082/auth/anonymous \
  -H 'Content-Type: application/json' -d '{}' \
  | sed -E 's/.*"token":"([^"]+)".*/\1/')

curl -sS http://127.0.0.1:8082/auth/me -H "Authorization: Bearer $TOKEN"

# one real summary
curl -sS -m 120 -X POST http://127.0.0.1:8082/api/summarize/article \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d '{"hn_id":1,"url":"https://example.com","title":"Example Domain","lang":"en"}'

# SSRF guard: expect 400. The summarizer resolves the story through the HN API
# and uses that canonical URL, so for a REAL id the client's URL is ignored
# entirely (this returns 200). The guard is exercised by an id the API cannot
# resolve, which leaves no canonical URL to fall back on.
curl -sS -X POST http://127.0.0.1:8082/api/summarize/article \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d '{"hn_id":999999999,"url":"http://169.254.169.254/latest/meta-data","title":"x","lang":"en"}'

# public TLS
curl -sSI https://hn-reader.whoareyou.ren/health

# landing page (200 text/html, CSP present)
curl -sSI https://hn-reader.whoareyou.ren/ | grep -iE 'HTTP/|content-type|content-security'
```

## Updating

Production is promoted from the h43 staging environment when a **GitHub Release
is published** (`.github/workflows/release-artifacts.yml` job
`promote-production`, running `deploy/h43/promote.sh` over SSH stdin).

1. `git push origin main` → staging deploys automatically with
   `version = X.Y.Z+<sha7>`, `commit = <full sha>`.
2. Verify staging (`https://test.hn-reader.whoareyou.ren`, loopback
   `127.0.0.1:8083/health`): `status=ok`, `commit` equals the commit to release,
   and `env=staging`.
3. `git tag vX.Y.Z && git push origin vX.Y.Z` → **does not** trigger
   `Release artifacts`; it redeploys staging with the exact `version = X.Y.Z`.
4. Publish the GitHub Release for that tag → release assets are built and
   `promote-production` runs on h43:
   - preconditions: staging `:8083/health` must be ok with `version == X.Y.Z`,
     `commit == tag commit` and `env=staging`, else it aborts and production is
     untouched;
   - copies ONLY `hn-reader-cloud` (atomic, sha256 verified) and `Dockerfile`
     from `/root/hn-reader-test` to `/root/hn-reader`; it never copies `.env`,
     `docker-compose.yml`, `Caddyfile.site`, `deploy.sh`, `smoke.sh` or
     `.last-good-image` (staging-specific secrets/ports/allowlist);
   - backs up compose/binary/Dockerfile under
     `/root/hn-reader/backups/promote-<timestamp>/`, builds
     `hn-reader-cloud:X.Y.Z` from the copied binary, rewrites the server
     `image:` line in the production compose, runs
     `docker compose up -d --force-recreate server` (database untouched), and
     gates on `127.0.0.1:8082/health` (`status=ok`, `version=X.Y.Z`,
     `commit=tag commit`, `env=production`);
   - on failure it restores the previous compose/image and waits for
     `status=ok` (old images without `env` still roll back); on success it
     records `.last-good-image`.

Manual promotion if the release job failed (same precondition checks):

```bash
ssh h43 "bash -s -- --version X.Y.Z --commit <full sha>" < deploy/h43/promote.sh
```

Keep the previous image tag for rollback (`.last-good-image`).

## Rollback

- Server: change the image tag in `docker-compose.yml` back to the previous
  version, `docker compose up -d server`.
- Caddy: restore the most recent `Caddyfile.bak.*`, validate, reload.
- Database: migrations are additive (`global_articles`, email default/not-null);
  the previous binary ignores the new table and remains compatible.
- Limits/budget: change `.env`, then `docker compose up -d --force-recreate server`;
  no code rollback needed.

## Backups

```bash
#!/bin/sh
set -eu
umask 077
cd /root/hn-reader
install -d -m 700 backups
ts=$(date -u +%Y%m%d-%H%M%S)
docker exec hn-reader-db sh -c 'PGPASSWORD=$POSTGRES_PASSWORD pg_dump -U hn_reader -d hn_reader' \
  | gzip > "backups/hn-reader-$ts.sql.gz"
chmod 600 "backups/hn-reader-$ts.sql.gz"
find backups -type f -name '*.sql.gz' -mtime +14 -delete
```

Installed as `/etc/cron.d/hn-reader-backup` (03:30 UTC).

## Remaining non-P0 work

- Recommendation top-stories cache and profile ranking.
- Comment global cache.
- Multi-instance support (rate limits/budget would move to Redis).
- Metrics/alerting and a public status page.
- Payment/Pro implementation (upgrade CTAs are hidden for the free launch).
