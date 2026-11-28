#!/usr/bin/env bash
# The Docker Hub mirror after its cache expiry removed a layer file: the next fetch must get the
# layer again, not "200 OK" with an empty body (pulls then fail with "short read: expected N bytes
# but got 0"; registry's in-memory blob descriptor cache kept the removed layer; distribution
# issue #2367). Talks to the registry API with curl (no Docker daemon settings involved).
# Needs Docker, curl, python3 and Docker Hub.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
compose="$here/../../services/pkg-cache/docker-compose.yml"
port=$((20000 + RANDOM % 10000)); base="http://127.0.0.1:$port/v2/library/alpine"
work=$(mktemp -d); chmod 755 "$work"
dc() { MIRROR_PORT=$port CACHE_DIR="$work" docker compose -p "pkgcache-test-$port" -f "$compose" "$@"; }
cleanup() {
    dc exec -T registry-mirror sh -c 'rm -rf /var/lib/registry/*' >/dev/null 2>&1 || true   # root-owned files
    dc down -v >/dev/null 2>&1 || true; rm -rf "$work" || true
}
trap cleanup EXIT

dc up -d --wait registry-mirror >/dev/null 2>&1
accept='application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.v2+json'
index=$(curl -fsS -H "Accept: $accept" "$base/manifests/3.20")
amd64=$(python3 -c 'import json,sys; print(next(m["digest"] for m in json.load(sys.stdin)["manifests"] if m["platform"]["architecture"]=="amd64"))' <<<"$index")
layer=$(curl -fsS -H "Accept: $accept" "$base/manifests/$amd64" | python3 -c 'import json,sys; l=json.load(sys.stdin)["layers"][0]; print(l["digest"], l["size"])')
read -r digest size <<<"$layer"
fetch() {  # fetch → "<bytes> <sha256:…>" of the layer as the mirror serves it
    rm -f "$work/blob"; curl -sS "$base/blobs/$digest" -o "$work/blob" 2>/dev/null || true; touch "$work/blob"
    echo "$(stat -c %s "$work/blob" 2>/dev/null || echo 0) sha256:$(sha256sum "$work/blob" | cut -d' ' -f1)"
}
first=$(fetch)
[ "$first" = "$size $digest" ] || { echo "FAIL: the first fetch through the mirror: got $first, want $size $digest"; exit 1; }
# what the expiry does: the layer file goes, the registry keeps running
dc exec -T registry-mirror sh -c "rm -f /var/lib/registry/docker/registry/v2/blobs/sha256/${digest:7:2}/${digest#sha256:}/data"
second=$(fetch)
if [ "$second" = "$size $digest" ]; then
    echo "ok   the mirror fetches an expired layer again (no empty body after the cache expiry)"
else
    echo "FAIL: the layer after it expired: got ${second%% *} of $size bytes (pulls fail with 'short read ... got ${second%% *}')"; exit 1
fi
