#!/bin/sh
# The nightly proxy update against a local Docker engine: sh tests/proxy-update.sh
# "The image" is busybox:1.36.1; an older busybox tagged with that name plays the outdated proxy.
set -u
MOD="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"
FAILED=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1: $2"; else echo "FAIL $1: got '$2', expected '$3'"; FAILED=1; fi; }
export DEPLOY_ROOT="$T" SETTLE_SECONDS=3 COMPOSE_PROJECT_NAME=mtproxy
image_of() { docker inspect -f '{{.Image}}' "$(docker compose -f "$T/docker-compose.yml" ps -q edge-proxy)"; }
outdated() { docker tag busybox:1.35 busybox:1.36.1; }

docker pull -q busybox:1.35 > /dev/null; docker pull -q busybox:1.36.1 > /dev/null
current="$(docker image inspect -f '{{.Id}}' busybox:1.36.1)"
old="$(docker image inspect -f '{{.Id}}' busybox:1.35)"
write_compose() { printf 'services:\n  edge-proxy:\n    image: busybox:1.36.1\n    restart: always\n    command: %s\n    stop_grace_period: 1s\n' "$1" > "$T/docker-compose.yml"; }

# nothing new: the proxy is left alone
write_compose '["sleep", "100000"]'
docker compose -f "$T/docker-compose.yml" up -d > /dev/null 2>&1
id="$(docker compose -f "$T/docker-compose.yml" ps -q edge-proxy)"
sh "$MOD/scripts/docker-update-proxy.sh" > "$T/log1" 2>&1
check "no new image: same container" "$(docker compose -f "$T/docker-compose.yml" ps -q edge-proxy)" "$id"

# an outdated proxy gets the new image
docker compose -f "$T/docker-compose.yml" down -t 1 > /dev/null 2>&1
outdated; docker compose -f "$T/docker-compose.yml" up -d > /dev/null 2>&1
check "starts outdated" "$(image_of)" "$old"
touch "$T/deploy-running"; sh "$MOD/scripts/docker-update-proxy.sh" > /dev/null 2>&1
check "waits while a deploy runs" "$(image_of)" "$old"
rm -f "$T/deploy-running"
sh "$MOD/scripts/docker-update-proxy.sh" > "$T/log2" 2>&1; check "update returns" "$?" 0
check "runs the new image" "$(image_of)" "$current"

# a new image that does not stay up: back to the one before. (The command works in 1.35 only: it asks for the version.)
docker compose -f "$T/docker-compose.yml" down -t 1 > /dev/null 2>&1
write_compose '["sh", "-c", "busybox | head -n 1 | grep -q v1.35 && sleep 100000"]'
outdated; docker compose -f "$T/docker-compose.yml" up -d > /dev/null 2>&1
sh "$MOD/scripts/docker-update-proxy.sh" > "$T/log3" 2>&1; check "a broken update fails" "$?" 1
check "runs the old image again" "$(image_of)" "$old"
check "and is up" "$(docker inspect -f '{{.State.Status}}' "$(docker compose -f "$T/docker-compose.yml" ps -q edge-proxy)")" running

docker compose -f "$T/docker-compose.yml" down -t 1 > /dev/null 2>&1
docker pull -q busybox:1.36.1 > /dev/null
[ "$FAILED" = "0" ] && echo "ALL OK" || { echo "FAILED — logs in $T"; exit 1; }
