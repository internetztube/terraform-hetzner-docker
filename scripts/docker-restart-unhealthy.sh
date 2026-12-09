#!/bin/sh
# Runtime Environment: remote, every minute by docker-restart-unhealthy.timer.
# Docker restarts a container that crashed, never one that runs and fails its health check. This does:
# every compose container whose health check says "unhealthy" is restarted. Not while a deploy runs, and never the
# container of a scheduled job (a job built from a web image fails the web server's health check by design).
# It also tells var.alert_webhook what nobody would see otherwise: a restart, a disk that fills up, a waiting reboot.
set -eu
DEPLOY_ROOT="${DEPLOY_ROOT:-/root}"
alert() { [ ! -f "${DEPLOY_ROOT}/alert.sh" ] || sh "${DEPLOY_ROOT}/alert.sh" "$1" || true; }

for mount in $(df -P / "${DEPLOY_ROOT}/volume" 2>/dev/null | awk 'NR > 1 && $5 + 0 >= 90 { print $6 }' | sort -u); do
  alert "the disk at ${mount} is more than 90% full"
done
[ ! -f /var/run/reboot-required ] || alert "a security update needs a reboot to take effect"

# (a marker older than 30 minutes is left over from a deploy that was cut off, not a running one)
[ -z "$(find "${DEPLOY_ROOT}/deploy-running" -mmin -30 2>/dev/null)" ] || exit 0
jobs="$(docker ps -q --filter label=com.docker.compose.oneoff=True)"
for id in $(docker ps -q --filter health=unhealthy --filter label=com.docker.compose.project | grep -vxF "${jobs:-none}" || true); do
  name="$(docker inspect -f '{{.Name}}' "${id}")"
  echo "restarting unhealthy container ${name}"
  docker restart "${id}" > /dev/null
  alert "the container ${name#/} failed its health check and was restarted"
done
