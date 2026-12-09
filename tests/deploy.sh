#!/bin/bash
# Real test of docker-load.sh / docker-rollback.sh against the local Docker engine.
# Builds a throwaway image four times (one of them broken), deploys each and checks releases, the automatic and
# the manual rollback, and that an unchanged container is not restarted. Needs a running Docker engine.
# Usage: sh tests/deploy.sh   (leaves its logs in a temp folder, prints its path on failure)
set -eu
MOD="$(cd "$(dirname "$0")/.." && pwd)"; T="$(mktemp -d)"
mkdir -p "$T/container-artifacts" "$T/bin" "$T/build"
cp "$MOD/scripts/docker-load.sh" "$MOD/scripts/docker-rollback.sh" "$T/"
# the server has python-yq; this machine's yq speaks another dialect — a stand-in that answers what the server's
# would for a service with "user:" and two volumes (a folder on the host, a named volume)
printf '#!/bin/sh\necho "./storage/app %s:%s"\necho "named-volume %s:%s"\n' "$(id -u)" "$(id -g)" "$(id -u)" "$(id -g)" > "$T/bin/yq"; chmod +x "$T/bin/yq"
export PATH="$T/bin:$PATH" DEPLOY_ROOT="$T" START_TIMEOUT=20 KEEP_RELEASES=2

cat > "$T/docker-compose.yml" <<'YML'
services:
  web:
    image: mtweb:latest
    restart: always
  db:
    image: busybox:1.36
    command: sleep 100000
    restart: always
  # a one-off whose image has a health check it never passes (a migration container built from a web image)
  once:
    image: busybox:1.36
    command: "true"
    healthcheck:
      test: ["CMD", "false"]
      interval: 1s
  # a worker that does its batch, exits with 0 and is started again by the restart policy: not a crash loop
  batch:
    image: busybox:1.36
    command: sleep 1
    restart: always
YML

build() { # $1 = marker, $2 = command
  printf 'FROM busybox:1.36\nRUN echo %s > /version\nCMD %s\n' "$1" "$2" > "$T/build/Dockerfile"
  docker build -q -t mtweb:latest "$T/build" > /dev/null
  docker save -o "$T/container-artifacts/mtweb.tar" mtweb:latest
}
ver() { docker compose -f "$T/docker-compose.yml" exec -T web cat /version 2>/dev/null || echo none; }
dbid() { docker compose -f "$T/docker-compose.yml" ps -q db; }
check() { if [ "$2" = "$3" ]; then echo "ok   $1: $2"; else echo "FAIL $1: got '$2', want '$3'"; FAILED=1; fi; }
FAILED=0

build v1 '["sleep","100000"]'; sh "$T/docker-load.sh" > "$T/log1" 2>&1; check "deploy 1 runs" "$(ver)" v1
db1=$(dbid); sleep 1
mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
check "volume folder created for the service's user" "$(mode "$T/storage/app")" 775
check "a named volume is not a folder" "$([ -e "$T/named-volume" ] && echo there || echo none)" none
# what the service does with its folder afterwards is the service's business
chmod 700 "$T/storage/app"; touch "$T/storage/app/private.key"; chmod 600 "$T/storage/app/private.key"
build v2 '["sleep","100000"]'; sh "$T/docker-load.sh" > "$T/log2" 2>&1; check "deploy 2 runs" "$(ver)" v2
check "db container untouched by deploy 2" "$(dbid)" "$db1"
check "an existing volume folder keeps its mode" "$(mode "$T/storage/app")" 700
check "and so do the files in it" "$(mode "$T/storage/app/private.key")" 600
r2=$(cat "$T/release-current"); sleep 1

build v3 '["sh","-c","exit 1"]'
if sh "$T/docker-load.sh" > "$T/log3" 2>&1; then echo "FAIL broken deploy returned 0"; FAILED=1; else echo "ok   broken deploy exits non-zero"; fi
check "auto rollback runs v2 again" "$(ver)" v2
check "current release after auto rollback" "$(cat "$T/release-current")" "$r2"
check "failed release forgotten" "$(wc -l < "$T/releases" | tr -d ' ')" 2
check "db container untouched by failed deploy" "$(dbid)" "$db1"

sh "$T/docker-rollback.sh" > "$T/log4" 2>&1; check "manual rollback one step" "$(ver)" v1
sh "$T/docker-rollback.sh" "$r2" > "$T/log5" 2>&1; check "rollback to a named release" "$(ver)" v2
if sh "$T/docker-rollback.sh" nonsense > "$T/log6" 2>&1; then echo "FAIL unknown release accepted"; FAILED=1; else echo "ok   unknown release refused"; fi
sleep 1
build v4 '["sleep","100000"]'; sh "$T/docker-load.sh" > "$T/log7" 2>&1; check "deploy 4 runs" "$(ver)" v4
check "releases kept (KEEP_RELEASES=2)" "$(wc -l < "$T/releases" | tr -d ' ')" 2
check "release tags on the engine" "$(docker image ls --format '{{.Tag}}' mtweb | grep -c '^release-')" 2

sleep 1
printf '#!/bin/sh\nset -e\necho migrating\nfalse\n' > "$T/post-deploy.sh"
build v5 '["sleep","100000"]'
if sh "$T/docker-load.sh" > "$T/log8" 2>&1; then echo "FAIL deploy with a failing post-deploy script returned 0"; FAILED=1; else echo "ok   failing post-deploy script fails the deploy"; fi
check "rolled back to v4 after the post-deploy script failed" "$(ver)" v4
printf '#!/bin/sh\nset -e\necho ok > "%s/post-deploy-ran"\n' "$T" > "$T/post-deploy.sh"
sleep 1
# a scheduled job is running (its image's health check never passes): the deploy does not wait for it
docker compose -f "$T/docker-compose.yml" run -d --name mt-job once sleep 100000 > /dev/null 2>&1
build v6 '["sleep","100000"]'; sh "$T/docker-load.sh" > "$T/log9" 2>&1; check "deploy 6 runs" "$(ver)" v6
check "beside a running job" "$(docker inspect -f '{{.State.Status}} {{.State.Health.Status}}' mt-job)" "running unhealthy"
docker rm -f mt-job > /dev/null 2>&1
check "post-deploy script ran" "$(cat "$T/post-deploy-ran" 2>/dev/null)" ok
check "no pull attempt for the loaded image" "$(grep -ci 'mtweb.*pull\|pull.*mtweb' "$T/log9" || true)" 0

# a deploy that changes the compose file and does not come up: the rollback takes the file back too
cp "$T/docker-compose.yml" "$T/compose.before"
cat > "$T/docker-compose.yml" <<'YML'
services:
  web:
    image: mtweb:latest
    restart: always
    environment:
      MARK: new
  db:
    image: busybox:1.36
    command: sleep 100000
    restart: always
YML
sleep 1
# the broken container prints a secret from .env before it dies: the deploy log must not show it
# (.env as the module writes it: in double quotes, with \ " $ and line breaks escaped)
printf '%s\n' 'API_TOKEN="s3cr3t-\$marker-\"4711"' 'PRIVATE_KEY="-----BEGIN-----\nk3y-line-one\n-----END-----"' > "$T/.env"
build v7 '["sh","-c","echo connecting with s3cr3t-\\$marker-\\\"4711 and k3y-line-one; exit 1"]'
if sh "$T/docker-load.sh" > "$T/log10" 2>&1; then echo "FAIL broken deploy with a new compose file returned 0"; FAILED=1; else echo "ok   broken deploy with a new compose file fails"; fi
check "compose file restored by the rollback" "$(cmp -s "$T/docker-compose.yml" "$T/compose.before" && echo same || echo differs)" same
check "runs v6 again" "$(ver)" v6
check "the container's last lines are in the deploy log" "$(grep -c 'connecting with' "$T/log10" | sed 's/[1-9][0-9]*/yes/')" yes
check "with the secret masked" "$(grep -c 's3cr3t-' "$T/log10")" 0
check "and each line of a secret over several lines" "$(grep -c 'k3y-line-one' "$T/log10")" 0
check "without the new configuration" "$(docker compose -f "$T/docker-compose.yml" exec -T web sh -c 'echo ${MARK:-none}')" none
check "configurations kept (KEEP_RELEASES=2)" "$(ls "$T/release-config" | wc -l | tr -d ' ')" 2

# a crash loop ends the wait early: with five minutes of timeout the deploy still fails within one
sleep 1
build v8 '["false"]'
start=$(date +%s)
if START_TIMEOUT=300 FAIL_FAST_AFTER=10 sh "$T/docker-load.sh" > "$T/log11" 2>&1; then echo "FAIL crash loop returned 0"; FAILED=1; fi
took=$(( $(date +%s) - start ))
[ "$took" -lt 90 ] && echo "ok   crash loop fails fast (${took}s of 300s)" || { echo "FAIL crash loop took ${took}s"; FAILED=1; }
check "runs v6 after the fast failure" "$(ver)" v6

# no room for the images: the deploy stops before it touches anything
before="$(cat "$T/release-current")"
sleep 1
build v9 '["sleep","100000"]'
if DISK_CHECK_PATH="$T" DISK_RESERVE_KB=999999999999 sh "$T/docker-load.sh" > "$T/log12" 2>&1; then echo "FAIL deploy without disk space returned 0"; FAILED=1; else echo "ok   deploy without disk space fails"; fi
check "says so" "$(grep -c 'Not enough disk space' "$T/log12")" 1
check "still runs v6" "$(ver)" v6
check "the running release was not removed" "$(grep -cx "$before" "$T/releases")" 1

# the watchdog restarts a container that fails its health check — and not while a deploy runs
docker rm -f mt-unhealthy > /dev/null 2>&1 || true
docker run -d --name mt-unhealthy --label com.docker.compose.project=mt --health-cmd false --health-interval 1s --health-retries 1 busybox:1.36 sleep 100000 > /dev/null
i=0; until [ "$(docker inspect -f '{{.State.Health.Status}}' mt-unhealthy)" = "unhealthy" ] || [ $i -ge 20 ]; do i=$((i + 1)); sleep 1; done
started="$(docker inspect -f '{{.State.StartedAt}}' mt-unhealthy)"
touch "$T/deploy-running"; sh "$MOD/scripts/docker-restart-unhealthy.sh" > /dev/null
check "watchdog waits while a deploy runs" "$(docker inspect -f '{{.State.StartedAt}}' mt-unhealthy)" "$started"
# a marker left behind by a deploy that was cut off (older than 30 minutes) does not switch the watchdog off
touch -t 202001010000 "$T/deploy-running"; sh "$MOD/scripts/docker-restart-unhealthy.sh" > /dev/null
[ "$(docker inspect -f '{{.State.StartedAt}}' mt-unhealthy)" != "$started" ] && echo "ok   watchdog restarted the unhealthy container" || { echo "FAIL watchdog did not restart it"; FAILED=1; }
docker run -d --name mt-job --label com.docker.compose.project=mt --label com.docker.compose.oneoff=True --health-cmd false --health-interval 1s --health-retries 1 busybox:1.36 sleep 100000 > /dev/null
i=0; until [ "$(docker inspect -f '{{.State.Health.Status}}' mt-job)" = "unhealthy" ] || [ $i -ge 20 ]; do i=$((i + 1)); sleep 1; done
started="$(docker inspect -f '{{.State.StartedAt}}' mt-job)"
sh "$MOD/scripts/docker-restart-unhealthy.sh" > /dev/null
check "watchdog leaves a scheduled job alone" "$(docker inspect -f '{{.State.StartedAt}}' mt-job)" "$started"
docker rm -f mt-job > /dev/null 2>&1 || true
check "watchdog leaves healthy containers alone" "$(dbid)" "$db1"
docker rm -f mt-unhealthy > /dev/null 2>&1 || true

docker compose -f "$T/docker-compose.yml" down -t 1 > /dev/null 2>&1
docker image ls --format '{{.Repository}}:{{.Tag}}' mtweb | xargs docker rmi > /dev/null 2>&1 || true
[ "$FAILED" = "0" ] && echo "ALL OK" || { echo "FAILED — logs in $T"; exit 1; }
