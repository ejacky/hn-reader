#!/bin/bash
# Promote the staging build on h43 to production. Runs ON h43 (piped over SSH
# from the publish-release workflow):
#
#   bash -s -- --version X.Y.Z --commit <40-hex>
#
# Preconditions (checked before touching production):
#   - staging loopback :8083 /health says status ok, version X.Y.Z, commit <sha>
#   - X.Y.Z must be a plain release version (the tag build of deploy-staging.yml)
#
# What it does:
#   1. copies ONLY the program files from /root/hn-reader-test to /root/hn-reader:
#        hn-reader-cloud  (atomic, sha256 verified)
#        Dockerfile
#      It never copies .env, docker-compose.yml, Caddyfile.site, deploy.sh,
#      smoke.sh or .last-good-image - those are staging-specific (different DB
#      password, port 8083, IP allowlist, compose project name).
#   2. backs up the production binary / compose / Dockerfile
#   3. docker build hn-reader-cloud:<X.Y.Z> from the copied binary
#   4. updates the production compose image line and recreates only `server`
#   5. gates on 127.0.0.1:8082 /health (status ok + commit + version + env=production)
#   6. on failure restores the previous compose/image and waits for status ok
set -uo pipefail

PROD=/root/hn-reader
STAGE=/root/hn-reader-test
STAGE_HEALTH=http://127.0.0.1:8083/health
PROD_HEALTH=http://127.0.0.1:8082/health
KEEP_IMAGES=5

VERSION=""
COMMIT=""
while [ $# -gt 0 ]; do
	case "$1" in
		--version) VERSION="${2:-}"; shift 2 ;;
		--commit)  COMMIT="${2:-}"; shift 2 ;;
		*) echo "unknown argument: $1" >&2; exit 2 ;;
	esac
done

fail() { echo "FAIL $*" >&2; exit 1; }
ok()   { echo "OK   $*"; }

[ -n "$VERSION" ] || fail "--version is required"
printf '%s' "$VERSION" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' || fail "version must be X.Y.Z, got '$VERSION'"
printf '%s' "$COMMIT" | grep -Eq '^[0-9a-f]{40}$' || fail "--commit must be a full 40-hex sha, got '$COMMIT'"

cd "$PROD" 2>/dev/null || fail "cannot cd to $PROD"
[ -f docker-compose.yml ] || fail "$PROD/docker-compose.yml is missing"
[ -s .env ] || fail "$PROD/.env is missing"
[ -s "$STAGE/hn-reader-cloud" ] || fail "staging binary $STAGE/hn-reader-cloud is missing"
command -v docker >/dev/null 2>&1 || fail "docker not on PATH"
command -v curl >/dev/null 2>&1 || fail "curl not on PATH"

health() { curl -fsS -m 5 "$1" 2>/dev/null; }
field() { printf '%s' "$2" | sed -n "s/.*\"$1\":\"\([^\"]*\)\".*/\1/p"; }

# ---- 1. staging must be exactly the tag build -----------------------------
stage="$(health "$STAGE_HEALTH")" || fail "staging /health unreachable at $STAGE_HEALTH"
stage_status="$(field status "$stage")"
stage_version="$(field version "$stage")"
stage_commit="$(field commit "$stage")"
stage_env="$(field env "$stage")"
[ "$stage_status" = "ok" ] || fail "staging is not healthy: $stage"
[ "$stage_commit" = "$COMMIT" ] || fail "staging commit '$stage_commit' != tag commit '$COMMIT' - deploy this tag to staging first"
[ "$stage_version" = "$VERSION" ] || fail "staging version '$stage_version' != tag version '$VERSION' - the tag build must be deployed to staging first"
[ "$stage_env" = "staging" ] || fail "staging /health env is '$stage_env', not 'staging' - staging is misconfigured and must not be promoted"
ok "staging is the verified tag build: $VERSION ($COMMIT, env=$stage_env)"

# ---- 2. backup -------------------------------------------------------------
ts="$(date -u +%Y%m%d-%H%M%S)"
bak="$PROD/backups/promote-$ts"
mkdir -p "$bak" || fail "cannot create backup dir"
cp -p docker-compose.yml "$bak/docker-compose.yml" || fail "backup compose"
cp -p Dockerfile "$bak/Dockerfile" 2>/dev/null || true
cp -p hn-reader-cloud "$bak/hn-reader-cloud" 2>/dev/null || true
ok "backup in $bak"

image_line() { grep -nE '^[[:space:]]+image:.*hn-reader-cloud:' docker-compose.yml | head -n 1; }
line="$(image_line)"
[ -n "$line" ] || fail "cannot find the server image line in docker-compose.yml"
old_image="$(printf '%s' "$line" | sed -E 's/^[0-9]+:[[:space:]]*image:[[:space:]]*//')"
# template form: ${IMAGE_TAG:-hn-reader-cloud:1.3.2}
case "$old_image" in
	*'${'*) old_image="$(printf '%s' "$old_image" | sed -E 's/.*:-([^}]*)\}.*/\1/')" ;;
esac
if [ -s .last-good-image ]; then old_image="$(cat .last-good-image)"; fi
docker image inspect "$old_image" >/dev/null 2>&1 || echo "WARN previous image $old_image not found locally; rollback may be limited" >&2

new_image="hn-reader-cloud:$VERSION"

# ---- 3. copy ONLY program files from staging -------------------------------
tmp="$PROD/hn-reader-cloud.incoming.$$"
cp -p "$STAGE/hn-reader-cloud" "$tmp" || fail "copy staging binary"
chmod +x "$tmp" || { rm -f "$tmp"; fail "chmod copied binary"; }
staged_sum="$(sha256sum "$STAGE/hn-reader-cloud" | cut -d' ' -f1)"
new_sum="$(sha256sum "$tmp" | cut -d' ' -f1)"
[ "$staged_sum" = "$new_sum" ] || { rm -f "$tmp"; fail "copied binary checksum mismatch"; }
if [ -f "$STAGE/Dockerfile" ]; then
	cp -p "$STAGE/Dockerfile" Dockerfile.new && mv -f Dockerfile.new Dockerfile || { rm -f "$tmp"; fail "copy staging Dockerfile"; }
fi
mv -f "$tmp" hn-reader-cloud || { rm -f "$tmp"; fail "replace production binary"; }
ok "copied program files from staging (binary sha256 $new_sum)"

# ---- 4. build image --------------------------------------------------------
if ! docker build -f Dockerfile -t "$new_image" . >/dev/null 2>&1; then
	cp -p "$bak/hn-reader-cloud" hn-reader-cloud 2>/dev/null || true
	fail "docker build failed - running container untouched, binary restored from backup"
fi
ok "image built: $new_image"

# ---- 5. switch compose and recreate only server ---------------------------
sed -i -E "s|^([[:space:]]+image:).*hn-reader-cloud:.*$|\1 ${new_image}|" docker-compose.yml || fail "update compose image tag"
if ! docker compose up -d --force-recreate server >/dev/null 2>&1; then
	echo "FAIL docker compose up failed; restoring previous compose/image" >&2
	cp -p "$bak/docker-compose.yml" docker-compose.yml
	IMAGE_TAG="$old_image" docker compose up -d --force-recreate server >/dev/null 2>&1 || true
	exit 1
fi

# ---- 6. health gate --------------------------------------------------------
wait_prod() { # $1=version $2=commit $3=env (all empty = any status ok, used by rollback)
	local want_v="$1" want_c="$2" want_e="$3" i h st v c e
	for i in $(seq 1 30); do
		h="$(health "$PROD_HEALTH" 2>/dev/null)" || { sleep 2; continue; }
		st="$(field status "$h")"
		if [ "$st" = "ok" ]; then
			if [ -z "$want_v" ] && [ -z "$want_c" ] && [ -z "$want_e" ]; then return 0; fi
			v="$(field version "$h")"
			c="$(field commit "$h")"
			e="$(field env "$h")"
			if [ "$v" = "$want_v" ] && [ "$c" = "$want_c" ] && [ "$e" = "$want_e" ]; then return 0; fi
		fi
		sleep 2
	done
	return 1
}

if wait_prod "$VERSION" "$COMMIT" "production"; then
	printf '%s\n' "$new_image" > .last-good-image
	ok "production is healthy: version=$VERSION commit=$COMMIT env=production image=$new_image"
	docker images --format '{{.Repository}}:{{.Tag}}' | grep -E '^hn-reader-cloud:[0-9]' | tail -n +$((KEEP_IMAGES + 1)) | xargs -r docker rmi >/dev/null 2>&1 || true
	echo
	echo "production promoted: https://hn-reader.whoareyou.ren (loopback: $PROD_HEALTH)"
	exit 0
fi

echo "FAIL production never reported version=$VERSION commit=$COMMIT env=production; rolling back to $old_image" >&2
cp -p "$bak/docker-compose.yml" docker-compose.yml
if docker image inspect "$old_image" >/dev/null 2>&1; then
	if IMAGE_TAG="$old_image" docker compose up -d --force-recreate server >/dev/null 2>&1 && wait_prod "" "" ""; then
		echo "FAIL rolled back to $old_image and production is serving again" >&2
	else
		echo "FAIL rolled back to $old_image but production is STILL unhealthy - needs a human" >&2
	fi
else
	echo "FAIL previous image $old_image is not available locally - needs a human" >&2
fi
docker logs --tail 40 hn-reader-server 2>&1 | sed 's/^/    /' >&2
exit 1
