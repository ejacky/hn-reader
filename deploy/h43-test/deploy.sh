#!/bin/bash
# Deploy a staging build on h43. Runs ON h43.
#
#   bash <incoming-dir>/deploy.sh --incoming-dir <dir> \
#        --sha <sha7> --sha256 <hex> --version <expected> \
#        --ref-kind main|tag --generation <N> [--force]
#   ./deploy.sh --rollback
#
# The binary and deploy files are uploaded to a unique <incoming-dir> first
# (Actions: .incoming/run-<run_id>-<attempt>/; workstation fallback:
# .incoming/local-<timestamp>-<pid>/). This script is the single authority for
# touching /root/hn-reader-test:
#
#   * it takes /usr/bin/flock on .deploy.lock for the whole install -> build ->
#     compose up -> health gate -> rollback sequence (so Actions, local
#     fallbacks, other clones and manual runs are serialized on h43);
#   * inside the lock it checks whether this exact build is already live
#     (status ok + commit prefix + version == expected) and skips idempotently;
#   * a main build whose generation (git rev-list --count) is not newer than a
#     previously deployed generation is skipped as stale; a tag build is NEVER
#     skipped for being older - a vX.Y.Z tag must yield exactly version X.Y.Z
#     even if staging already runs the same commit as X.Y.Z+sha7 or a newer one;
#   * it only then installs files, builds hn-reader-cloud:staging-<sha7>,
#     recreates only `web`, gates on /health (status ok + commit prefix +
#     expected version) and rolls back to .last-good-image on failure.
#
# Set -u but no -e: every step checks and reports explicitly.
set -uo pipefail

DIR=/root/hn-reader-test
EDGE=/root/edge
SITES=$EDGE/sites
FRAGMENT=hn-reader-test.caddy
STATE=.last-good-image
GENSTATE=.last-deploy-generation
HEALTH=http://127.0.0.1:8083/health
EXPECTED_ENV=staging
KEEP_IMAGES=3

SHA=""
SUM=""
INCOMING=""
EXP_VERSION=""
REF_KIND=""
GENERATION=""
ROLLBACK=0
FORCE=0

while [ $# -gt 0 ]; do
	case "$1" in
		--sha)          SHA="${2:-}"; shift 2 ;;
		--sha256)       SUM="${2:-}"; shift 2 ;;
		--incoming-dir) INCOMING="${2:-}"; shift 2 ;;
		--version)      EXP_VERSION="${2:-}"; shift 2 ;;
		--ref-kind)     REF_KIND="${2:-}"; shift 2 ;;
		--generation)   GENERATION="${2:-}"; shift 2 ;;
		--force)        FORCE=1; shift ;;
		--rollback)     ROLLBACK=1; shift ;;
		*) echo "unknown argument: $1" >&2; exit 2 ;;
	esac
done

fail() { echo "FAIL $*" >&2; exit 1; }
ok()   { echo "OK   $*"; }

# The working directory decides which compose project is addressed. Refuse to
# guess: running this from /root/hn-reader would deploy staging over production.
cd "$DIR" 2>/dev/null || fail "cannot cd to $DIR"
[ "$(pwd)" = "$DIR" ] || fail "must run from $DIR (got $(pwd))"
[ -s .env ] || fail ".env is missing - run the bootstrap in README.md first"
command -v docker >/dev/null 2>&1 || fail "docker not on PATH"
command -v curl >/dev/null 2>&1 || fail "curl not on PATH"
command -v flock >/dev/null 2>&1 || fail "flock not on PATH"

# Serialize every deployer on the host: Actions, local watcher, other clones,
# manual invocations. fd 9 stays open for the lifetime of this script.
exec 9>"$DIR/.deploy.lock" || fail "cannot open $DIR/.deploy.lock"
flock -w 900 9 || fail "another staging deploy holds .deploy.lock (waited 900s)"

health_json() { curl -fsS -m 5 "$HEALTH" 2>/dev/null; }
health_field() { printf '%s' "$1" | sed -n "s/.*\"$2\":\"\([^\"]*\)\".*/\1/p"; }

# wait_healthy <commit prefix|empty> <expected version|empty> <expected env|empty>
wait_healthy() {
	local want_c="$1" want_v="$2" want_e="$3" i h st c v e
	for i in $(seq 1 30); do
		h="$(health_json)" || { sleep 2; continue; }
		st="$(health_field "$h" status)"
		if [ "$st" = "ok" ]; then
			if [ -z "$want_c" ] && [ -z "$want_v" ] && [ -z "$want_e" ]; then
				ok "health ok"
				return 0
			fi
			c="$(health_field "$h" commit)"
			v="$(health_field "$h" version)"
			e="$(health_field "$h" env)"
			if [ -n "$c" ] && [[ "$c" == "$want_c"* ]] \
				&& { [ -z "$want_v" ] || [ "$v" = "$want_v" ]; } \
				&& { [ -z "$want_e" ] || [ "$e" = "$want_e" ]; }; then
				ok "health ok: version=$v commit=$c env=$e"
				return 0
			fi
		fi
		sleep 2
	done
	return 1
}

edge_caddy() {
	docker compose -f "$EDGE/docker-compose.yml" exec -T caddy \
		caddy "$@" --config /etc/caddy/Caddyfile --adapter caddyfile
}

if [ "$ROLLBACK" = 1 ]; then
	[ -s "$STATE" ] || fail "no $STATE yet - nothing to roll back to"
	tag="$(cat "$STATE")"
	docker image inspect "$tag" >/dev/null 2>&1 || fail "the recorded image $tag is gone; redeploy the commit instead"
	ok "rolling back to $tag"
	IMAGE_TAG="$tag" docker compose up -d --force-recreate web >/dev/null 2>&1 \
		|| fail "compose up failed while rolling back"
	wait_healthy "" "" "" || fail "rolled back to $tag but health still fails - this needs a human"
	ok "rollback complete: staging answers on $tag"
	exit 0
fi

[ -n "$SHA" ] || fail "--sha is required"
[ ${#SHA} -ge 7 ] || fail "--sha looks too short: $SHA"
[ -n "$SUM" ] || fail "--sha256 is required"
[ -n "$INCOMING" ] || fail "--incoming-dir is required"
[ -d "$INCOMING" ] || fail "incoming dir $INCOMING does not exist"
[ -s "$INCOMING/hn-reader-cloud" ] || fail "$INCOMING/hn-reader-cloud is missing"
for f in deploy.sh docker-compose.yml Caddyfile.site Dockerfile; do
	[ -s "$INCOMING/$f" ] || fail "incoming dir is missing $f"
done
[ -n "$EXP_VERSION" ] || fail "--version is required"
case "$REF_KIND" in
	main|tag) ;;
	*) fail "--ref-kind must be main or tag, got '$REF_KIND'" ;;
esac
case "$GENERATION" in
	''|*[!0-9]*) fail "--generation must be a non-negative integer, got '$GENERATION'" ;;
esac

got="$(sha256sum "$INCOMING/hn-reader-cloud" | cut -d' ' -f1)"
[ "$got" = "$SUM" ] || fail "sha256 mismatch: got $got, expected $SUM (truncated upload?)"
ok "sha256 verified"

# ---- inside the lock: idempotency / stale-main guard -----------------------
cur="$(health_json || true)"
cur_status="$(health_field "$cur" status)"
cur_commit="$(health_field "$cur" commit)"
cur_version="$(health_field "$cur" version)"
cur_env="$(health_field "$cur" env)"
if [ "$FORCE" = 0 ]; then
	if [ "$cur_status" = "ok" ] && [ -n "$cur_commit" ] && [[ "$cur_commit" == "$SHA"* ]] \
		&& [ "$cur_version" = "$EXP_VERSION" ] && [ "$cur_env" = "$EXPECTED_ENV" ]; then
		ok "target build already live (version=$cur_version commit=$cur_commit env=$cur_env) - nothing to do"
		exit 0
	fi
	if [ "$REF_KIND" = "main" ] && [ "$cur_status" = "ok" ] && [ "$cur_env" = "$EXPECTED_ENV" ]; then
		prev_gen=0
		if [ -s "$GENSTATE" ]; then
			prev_gen="$(cat "$GENSTATE")"
			case "$prev_gen" in ''|*[!0-9]*) prev_gen=0 ;; esac
		fi
		if [ "$GENERATION" -le "$prev_gen" ]; then
			ok "skip stale main build: generation $GENERATION <= $prev_gen (already deployed)"
			exit 0
		fi
	fi
fi

# ---- install files from the incoming dir (still under the lock) ------------
cp -p "$INCOMING/hn-reader-cloud" "$DIR/hn-reader-cloud.new" || fail "copy incoming binary"
chmod +x "$DIR/hn-reader-cloud.new" || fail "chmod incoming binary"
for f in deploy.sh docker-compose.yml Caddyfile.site Dockerfile; do
	cp -p "$INCOMING/$f" "$DIR/$f" || fail "copy incoming $f"
done
ok "installed incoming files from $INCOMING"

# 1. Site fragment. Installed under its real name before validating, because the
#    edge imports sites/*.caddy: a *.new file would simply not be part of the
#    config that caddy validate reads, so the check would pass for the wrong
#    reason. A bad fragment is put back and the reload never happens.
if [ -s Caddyfile.site ]; then
	[ -d "$SITES" ] || fail "$SITES is missing - is the edge installed?"
	if cmp -s Caddyfile.site "$SITES/$FRAGMENT"; then
		ok "site fragment unchanged"
	else
		cp -p "$SITES/$FRAGMENT" "$SITES/$FRAGMENT.prev" 2>/dev/null || true
		install -m 644 Caddyfile.site "$SITES/$FRAGMENT" || fail "cannot install the site fragment"
		if ! edge_caddy validate >/dev/null 2>&1; then
			if [ -f "$SITES/$FRAGMENT.prev" ]; then
				cp -p "$SITES/$FRAGMENT.prev" "$SITES/$FRAGMENT"
			else
				rm -f "$SITES/$FRAGMENT"
			fi
			fail "the new site fragment is invalid; the running configuration was never touched"
		fi
		edge_caddy reload >/dev/null 2>&1 \
			|| fail "caddy refused the reload; the previous configuration is still serving"
		ok "edge reloaded with the new fragment (previous kept as .prev)"
	fi
else
	ok "Caddyfile.site not present - ingress left alone"
fi

# 2. Image + container. Only `web` is recreated; the database is left running so
#    the staging data survives a code deploy.
BINARY=hn-reader-cloud
NEW=$BINARY.new
PREV=$BINARY.prev
chmod +x "$NEW" || fail "chmod $NEW"
[ -f "$BINARY" ] && { cp -p "$BINARY" "$PREV" || fail "keep previous binary"; }
mv -f "$NEW" "$BINARY" || fail "replace $BINARY"
ok "binary in place ($(sha256sum "$BINARY" | cut -c1-12))"

export IMAGE_TAG="hn-reader-cloud:staging-$SHA"
docker build -f Dockerfile -t "$IMAGE_TAG" . >/dev/null 2>&1 || fail "docker build failed"
ok "image built: $IMAGE_TAG"
docker compose up -d --force-recreate web >/dev/null 2>&1 || fail "docker compose up failed"

# 3. Health gate.
if ! wait_healthy "$SHA" "$EXP_VERSION" "$EXPECTED_ENV"; then
	echo "FAIL the health endpoint never reported version=$EXP_VERSION commit=$SHA* env=$EXPECTED_ENV" >&2
	if [ -s "$STATE" ]; then
		prev_tag="$(cat "$STATE")"
		if docker image inspect "$prev_tag" >/dev/null 2>&1; then
			echo "FAIL rolling back to $prev_tag" >&2
			IMAGE_TAG="$prev_tag" docker compose up -d --force-recreate web >/dev/null 2>&1
			sleep 8
			if wait_healthy "" "" ""; then
				echo "FAIL rolled back to $prev_tag, which is serving again" >&2
			else
				echo "FAIL rolled back but staging is STILL unhealthy - this needs a human" >&2
			fi
		else
			echo "FAIL no local image $prev_tag to roll back to" >&2
		fi
	fi
	docker logs --tail 40 hn-reader-test-server 2>&1 | sed 's/^/    /' >&2
	exit 1
fi

printf '%s\n' "$IMAGE_TAG" > "$STATE"
ok "recorded $STATE = $IMAGE_TAG"

# Record the highest generation ever deployed; main builds at or below it are stale.
if [ "$GENERATION" -gt 0 ]; then
	prev_gen=0
	[ -s "$GENSTATE" ] && prev_gen="$(cat "$GENSTATE")"
	case "$prev_gen" in ''|*[!0-9]*) prev_gen=0 ;; esac
	if [ "$GENERATION" -gt "$prev_gen" ]; then
		printf '%s\n' "$GENERATION" > "$GENSTATE"
	fi
fi

# 4. Keep the last few staging images for rollbacks; the rest only eat disk.
docker images --format '{{.Repository}}:{{.Tag}}' \
	| grep '^hn-reader-cloud:staging-' \
	| tail -n +$((KEEP_IMAGES + 1)) \
	| xargs -r docker rmi >/dev/null 2>&1 || true

echo
echo "staging is up: https://test.hn-reader.whoareyou.ren (loopback: $HEALTH)"
