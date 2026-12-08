#!/bin/bash
# Real test of the layer cache in docker-build.sh against the local Docker engine: two containers (one with the
# default build, one with a docker-build.sh of its own), each with a slow step. Built once, then the builder is
# thrown away — like a new CI runner — and everything is built again: the slow steps must come from the cache.
# Needs a running Docker engine with buildx. Usage: sh tests/build-cache.sh        (cache in a folder)
#                                                 sh tests/build-cache.sh gha    (GitHub's cache, on Actions only)
set -eu
MOD="$(cd "$(dirname "$0")/.." && pwd)"; T="$(mktemp -d)"
BUILDER="module-cache-test"
# a token of this run in the slow step, and a builder with a new name each time: nothing but the cache folder
# can make the second build fast
TOKEN="$(date +%s)-$$"
N=0
was="$(docker buildx ls 2>/dev/null | awk '/\*/ { sub(/\*/, "", $1); print $1; exit }')"
mkdir -p "$T/containers/plain" "$T/containers/custom"
for name in plain custom; do
  printf 'FROM busybox:1.36\nRUN sleep 8 && echo slow-%s-%s > /slow\nCOPY marker /marker\n' "$name" "$TOKEN" > "$T/containers/$name/Dockerfile"
  echo one > "$T/containers/$name/marker"
done
printf '#!/bin/sh\nset -e\ndocker build ${DOCKER_BUILD_ARGS:-} -t "${CONTAINER_TAG}" -f Dockerfile .\n' > "$T/containers/custom/docker-build.sh"

MODE="${1:-dir}"
export CONTAINERS_FOLDER_PATH="$T/containers" CONTAINERS_ARTIFACTS_FOLDER_PATH="$T/artifacts"
if [ "$MODE" = "gha" ]; then
  [ -n "${ACTIONS_RUNTIME_TOKEN:-}" ] || { echo "gha mode needs ACTIONS_RUNTIME_TOKEN (crazy-max/ghaction-github-runtime)"; exit 1; }
else
  export BUILD_CACHE_DIR="$T/cache"
fi
FAILED=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1: $2"; else echo "FAIL $1: got '$2', want '$3'"; FAILED=1; fi; }
fresh_builder() {
  [ "$N" = "0" ] || docker buildx rm "$BUILDER-$N" > /dev/null 2>&1 || true
  N=$((N + 1))
  docker buildx create --name "$BUILDER-$N" --driver docker-container --use > /dev/null
}
run() { start=$(date +%s); sh "$MOD/scripts/docker-build.sh" > "$1" 2>&1; echo $(( $(date +%s) - start )); }

fresh_builder
first="$(run "$T/log1")"
check "archives after the first build" "$(ls "$T/artifacts" | tr '\n' ' ')" "custom.tar plain.tar "
[ "$MODE" = "gha" ] || check "cache folders after the first build" "$(ls "$T/cache" | tr '\n' ' ')" "custom plain "

for name in plain custom; do echo two > "$T/containers/$name/marker"; done
fresh_builder
second="$(run "$T/log2")"
echo "first build ${first}s, second build on a new builder ${second}s"
[ "$first" -ge 16 ] && echo "ok   first build ran the slow steps" || { echo "FAIL first build took only ${first}s: the test proves nothing"; FAILED=1; }
check "slow steps came from the cache" "$(grep -A1 'RUN sleep 8' "$T/log2" | grep -c 'CACHED')" 2
[ "$second" -lt 12 ] && echo "ok   second build did not wait for the slow steps" || { echo "FAIL second build took ${second}s"; FAILED=1; }
docker load -q -i "$T/artifacts/plain.tar" > /dev/null
check "the new image has the changed file" "$(docker run --rm plain:latest cat /marker)" two
[ "$MODE" = "gha" ] || check "no leftover cache folder" "$(ls "$T/cache" | tr '\n' ' ')" "custom plain "

docker buildx rm "$BUILDER-$N" > /dev/null 2>&1 || true
[ -z "$was" ] || docker buildx use "$was" > /dev/null 2>&1 || true
unset BUILD_CACHE_DIR ACTIONS_RUNTIME_TOKEN
third="$(run "$T/log3")"
check "default docker driver still builds (no cache flags)" "$(ls "$T/artifacts" | tr '\n' ' ')" "custom.tar plain.tar "
docker rmi plain:latest custom:latest > /dev/null 2>&1 || true
[ "$FAILED" = "0" ] && echo "ALL OK" || { echo "FAILED — logs in $T"; exit 1; }
