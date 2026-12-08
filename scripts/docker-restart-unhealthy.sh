#!/bin/sh
# Runtime Environment: remote, every minute by docker-restart-unhealthy.timer.
# Docker restarts a container that crashed, never one that runs and fails its health check. This does:
# every compose container whose health check says "unhealthy" is restarted. Not while a deploy runs.
set -eu
DEPLOY_ROOT="${DEPLOY_ROOT:-/root}"
# (a marker older than 30 minutes is left over from a deploy that was cut off, not a running one)
[ -z "$(find "${DEPLOY_ROOT}/deploy-running" -mmin -30 2>/dev/null)" ] || exit 0
for id in $(docker ps -q --filter health=unhealthy --filter label=com.docker.compose.project); do
  echo "restarting unhealthy container $(docker inspect -f '{{.Name}}' "${id}")"
  docker restart "${id}" > /dev/null
done
