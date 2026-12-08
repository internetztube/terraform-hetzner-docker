#!/bin/sh
# Runtime Environment: remote, every minute by docker-restart-unhealthy.timer.
# Docker restarts a container that crashed, never one that runs and fails its health check. This does:
# every compose container whose health check says "unhealthy" is restarted. Not while a deploy runs.
set -eu
DEPLOY_ROOT="${DEPLOY_ROOT:-/root}"
[ ! -f "${DEPLOY_ROOT}/deploy-running" ] || exit 0
for id in $(docker ps -q --filter health=unhealthy --filter label=com.docker.compose.project); do
  echo "restarting unhealthy container $(docker inspect -f '{{.Name}}' "${id}")"
  docker restart "${id}" > /dev/null
done
