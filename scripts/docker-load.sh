#!/bin/bash

set -eu

# Runtime Environment: remote via terraform/ssh

# KEEP_RELEASES=   how many deploys stay on the server to roll back to (default 5)
# START_TIMEOUT=   seconds the containers get to come up before the deploy rolls back (default 300, 0 = don't wait)
# DEPLOY_ROOT=     only for testing the script somewhere else than /root

DEPLOY_ROOT="${DEPLOY_ROOT:-/root}"
KEEP_RELEASES="${KEEP_RELEASES:-5}"
START_TIMEOUT="${START_TIMEOUT:-300}"
RELEASES_FILE="${DEPLOY_ROOT}/releases"
CURRENT_FILE="${DEPLOY_ROOT}/release-current"
RELEASE="$(date -u +%Y%m%d-%H%M%S)"

cd "${DEPLOY_ROOT}"

# The server's image store is the registry: every deploy tags its images <name>:release-<time>, the list of
# releases is ${RELEASES_FILE} (oldest first), the one that runs is in ${CURRENT_FILE}.
names=""
for tar_file in "${DEPLOY_ROOT}"/container-artifacts/*.tar; do
  [ -f "${tar_file}" ] || continue
  names="${names} $(basename "${tar_file}" .tar)"
done

# First deploy with releases on a server that is already running: what runs now becomes the first release.
if [ ! -f "${RELEASES_FILE}" ]; then
  : > "${RELEASES_FILE}"
  for name in ${names}; do
    if docker image inspect "${name}:latest" >/dev/null 2>&1; then
      docker tag "${name}:latest" "${name}:release-initial"
      echo "initial" > "${CURRENT_FILE}"
    fi
  done
  [ ! -f "${CURRENT_FILE}" ] || echo "initial" >> "${RELEASES_FILE}"
fi

previous="$(cat "${CURRENT_FILE}" 2>/dev/null || true)"

for name in ${names}; do
  echo "Loading Docker image: ${name}"
  docker load -i "${DEPLOY_ROOT}/container-artifacts/${name}.tar"
  docker tag "${name}:latest" "${name}:release-${RELEASE}"
done
echo "${RELEASE}" >> "${RELEASES_FILE}"

# Create volume folders
yq -r "
  .services
  | to_entries[]
  | select(.value.user)
  | .value as \$svc
  | \$svc.user    as \$ug
  | (\$svc.volumes[]? | split(\":\")[0]) + \" \" + \$ug
" docker-compose.yml \
| while read -r host ug; do
  mkdir -p "$host"
  chown -R "$ug" "$host"
  chmod -R 775 "$host"
done

# Pull latest container images.
docker compose pull --ignore-pull-failures

# Start. "up" recreates only the containers whose image or configuration changed — a database that did not
# change keeps running (a restart of the whole project took every container down on every deploy).
started=0
docker compose up -d --remove-orphans && started=1

# Came up means: for ten seconds in a row every container is running (or a one-off that ended with 0), none
# restarted, none is unhealthy or still "starting". Compose's own --wait is no use here: it reports a container
# in a crash loop with "restart: always" as started.
containers_settled() {
  end=$(( $(date +%s) + START_TIMEOUT ))
  stable=0
  last_restarts=""
  while :; do
    state="$(docker compose ps -aq | xargs -r docker inspect -f '{{.Name}} {{.State.Status}} {{.RestartCount}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}} {{.State.ExitCode}} {{.HostConfig.RestartPolicy.Name}}')"
    waiting="$(echo "${state}" | awk 'NF && ($4 == "unhealthy" || $4 == "starting" || ($2 != "running" && !($2 == "exited" && $5 == 0 && $6 == "no")))')"
    restarts="$(echo "${state}" | awk '{ s += $3 } END { print s + 0 }')"
    if [ -z "${waiting}" ] && [ "${restarts}" = "${last_restarts}" ]; then
      stable=$((stable + 1))
    else
      stable=0
    fi
    last_restarts="${restarts}"
    [ "${stable}" -lt 5 ] || return 0
    if [ "$(date +%s)" -ge "${end}" ]; then
      echo "${state}"
      return 1
    fi
    sleep 2
  done
}

if [ "${started}" = "1" ] && [ "${START_TIMEOUT}" != "0" ]; then
  containers_settled || started=0
fi

if [ "${started}" = "0" ]; then
  echo "The containers did not come up:"
  docker compose ps -a || true
  # forget the failed release, go back to the one that ran before
  grep -vx "${RELEASE}" "${RELEASES_FILE}" > "${RELEASES_FILE}.tmp" || true
  mv "${RELEASES_FILE}.tmp" "${RELEASES_FILE}"
  for name in ${names}; do
    docker rmi "${name}:release-${RELEASE}" >/dev/null 2>&1 || true
  done
  if [ -n "${previous}" ]; then
    echo "Rolling back to ${previous}"
    DEPLOY_ROOT="${DEPLOY_ROOT}" sh "${DEPLOY_ROOT}/docker-rollback.sh" "${previous}" || echo "Rollback failed!"
  fi
  exit 1
fi

echo "${RELEASE}" > "${CURRENT_FILE}"

# Keep the newest ${KEEP_RELEASES} releases, delete the tags of older ones.
total="$(wc -l < "${RELEASES_FILE}" | tr -d ' ')"
if [ "${total}" -gt "${KEEP_RELEASES}" ]; then
  for old in $(head -n "$((total - KEEP_RELEASES))" "${RELEASES_FILE}"); do
    for image in $(docker image ls --format '{{.Repository}}:{{.Tag}}' | grep ":release-${old}\$" || true); do
      docker rmi "${image}" >/dev/null 2>&1 || true
    done
  done
  tail -n "${KEEP_RELEASES}" "${RELEASES_FILE}" > "${RELEASES_FILE}.tmp"
  mv "${RELEASES_FILE}.tmp" "${RELEASES_FILE}"
fi

# Delete old container images.
docker image prune -f

echo "Release ${RELEASE} is running."
