#!/bin/bash

set -eu

# Runtime Environment: remote via terraform/ssh

# KEEP_RELEASES=   how many deploys stay on the server to roll back to (default 5)
# START_TIMEOUT=   seconds the containers get to come up before the deploy rolls back (default 300, 0 = don't wait)
# FAIL_FAST_AFTER= seconds after which a container in a crash loop ends the wait early (default 60)
# DISK_RESERVE_KB= free space that has to remain after the images are loaded (default 1 GB)
# ROLLING_SERVICES= compose services behind the proxy, replaced without a gap (set by the module from var.domains)
# DEPLOY_ROOT=     only for testing the script somewhere else than /root

DEPLOY_ROOT="${DEPLOY_ROOT:-/root}"
KEEP_RELEASES="${KEEP_RELEASES:-5}"
START_TIMEOUT="${START_TIMEOUT:-300}"
FAIL_FAST_AFTER="${FAIL_FAST_AFTER:-60}"
DISK_RESERVE_KB="${DISK_RESERVE_KB:-1048576}"
RELEASES_FILE="${DEPLOY_ROOT}/releases"
CURRENT_FILE="${DEPLOY_ROOT}/release-current"
RELEASE="$(date -u +%Y%m%d-%H%M%S)"
# A release is its images and the configuration they ran with (compose file, .env, proxy files): kept per
# release in ${CONFIG_DIR}, so a rollback also takes back a changed compose file. Readable by root only (.env).
CONFIG_DIR="${DEPLOY_ROOT}/release-config"

cd "${DEPLOY_ROOT}"

# docker-restart-unhealthy.sh keeps its hands off while a deploy runs
touch "${DEPLOY_ROOT}/deploy-running"
trap 'rm -f "${DEPLOY_ROOT}/deploy-running"' EXIT

# one line per event instead of a redrawn progress display (thousands of lines in a CI log)
export COMPOSE_PROGRESS=plain COMPOSE_ANSI=never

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
  # (its configuration was put aside by the upload step, before the new files replaced it)
  [ -f "${CURRENT_FILE}" ] || rm -rf "${CONFIG_DIR}/initial"
fi

previous="$(cat "${CURRENT_FILE}" 2>/dev/null || true)"

# Enough room for the new images? A full disk in the middle of "docker load" leaves half an image and a database
# that cannot write. Needed: the archives' size (layers that did not change take no new space, so this is the upper
# bound) plus ${DISK_RESERVE_KB}. If it is short, the oldest releases go first — never the one that runs — and
# if that is not enough the deploy stops here, before anything was touched.
disk_path="${DISK_CHECK_PATH:-$(docker info -f '{{.DockerRootDir}}' 2>/dev/null || true)}"
free_kb() { df -Pk "${disk_path}" 2>/dev/null | awk 'NR == 2 { print $4 }'; }
if [ -n "${names}" ] && [ -n "${disk_path}" ] && [ -n "$(free_kb)" ]; then
  need_kb=$(( $(du -sk "${DEPLOY_ROOT}/container-artifacts" | awk '{ print $1 }') + DISK_RESERVE_KB ))
  while [ "$(free_kb)" -lt "${need_kb}" ]; do
    oldest="$(grep -vx "${previous}" "${RELEASES_FILE}" | head -n 1 || true)"
    [ -n "${oldest}" ] || break
    echo "Low on disk space: removing release ${oldest}"
    for image in $(docker image ls --format '{{.Repository}}:{{.Tag}}' | grep ":release-${oldest}\$" || true); do
      docker rmi "${image}" >/dev/null 2>&1 || true
    done
    rm -rf "${CONFIG_DIR:?}/${oldest}"
    grep -vx "${oldest}" "${RELEASES_FILE}" > "${RELEASES_FILE}.tmp" || true
    mv "${RELEASES_FILE}.tmp" "${RELEASES_FILE}"
    docker image prune -f > /dev/null
  done
  echo "Disk: $(( $(free_kb) / 1024 )) MB free, $(( need_kb / 1024 )) MB needed (new images plus reserve)"
  if [ "$(free_kb)" -lt "${need_kb}" ]; then
    echo "Not enough disk space for this deploy. Nothing was changed. What takes the space:"
    docker system df || true
    exit 1
  fi
fi

for name in ${names}; do
  echo "Loading Docker image: ${name}"
  docker load -q -i "${DEPLOY_ROOT}/container-artifacts/${name}.tar"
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

# No "docker compose pull": "up" fetches an image that is missing, and nothing else. A pull on every deploy
# moved floating tags (mysql:9) to whatever was newest that day — an upgrade nobody asked for. To update such an
# image, change its tag (or pull it by hand on the server).

# Start. "up" recreates only the containers whose image or configuration changed — a database that did not
# change keeps running (a restart of the whole project took every container down on every deploy).
# Came up means: for ten seconds in a row every container is running (or ended with 0), none is unhealthy,
# still "starting" or between two attempts of a crash loop. Compose's own --wait is no use here: it reports a container
# in a crash loop with "restart: always" as started.
# Replaces every value of ${DEPLOY_ROOT}/.env (six characters or longer) in its input with ***.
mask_secrets() {
  awk '
    NR == FNR { i = index($0, "="); v = substr($0, i + 1); if (i > 0 && length(v) >= 6) values[v] = 1; next }
    {
      for (v in values) {
        out = ""
        while ((p = index($0, v)) > 0) { out = out substr($0, 1, p - 1) "***"; $0 = substr($0, p + length(v)) }
        $0 = out $0
      }
      print
    }
  ' "$( [ -f "${DEPLOY_ROOT}/.env" ] && echo "${DEPLOY_ROOT}/.env" || echo /dev/null )" -
}

containers_settled() { # container ids
  [ "${START_TIMEOUT}" != "0" ] || return 0
  [ "$#" -gt 0 ] || return 0
  end=$(( $(date +%s) + START_TIMEOUT ))
  stable=0
  while :; do
    state="$(docker inspect -f '{{.Name}} {{.State.Status}} {{.RestartCount}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}} {{.State.ExitCode}} {{.HostConfig.RestartPolicy.Name}}' "$@" 2>&1 || true)"
    # A container that ended with 0 is fine, whatever its image's health check last said and whether or not it
    # is started again: a one-off (migration), or a worker that does its batch, exits and is restarted by
    # "restart: always". A crash loop ends with a non-zero code and waits in "restarting" between its attempts.
    waiting="$(echo "${state}" | awk 'NF && !(($2 == "exited" || $2 == "restarting") && $5 == 0) && ($4 == "unhealthy" || $4 == "starting" || $2 != "running")')"
    if [ -z "${waiting}" ]; then
      stable=$((stable + 1))
    else
      stable=0
    fi
    [ "${stable}" -lt 5 ] || return 0
    # No point in waiting out the whole timeout for a container that has crashed five times in a row
    # (not before ${FAIL_FAST_AFTER}s: a service may fail a few times until its database answers)
    crashing="$(echo "${waiting}" | awk '$2 == "restarting" && $5 != 0 && $3 >= 5')"
    if [ -n "${crashing}" ] && [ "$(date +%s)" -ge "$(( end - START_TIMEOUT + FAIL_FAST_AFTER ))" ]; then
      end=0
    fi
    if [ "$(date +%s)" -ge "${end}" ]; then
      # say which container held the deploy up, why, and what it last printed
      echo "${waiting}" | while read -r name status restarts health code policy; do
        [ -n "${name}" ] || continue
        if [ "${health}" = "unhealthy" ] || [ "${health}" = "starting" ]; then
          reason="its health check says \"${health}\""
        elif [ "${status}" = "restarting" ]; then
          reason="it keeps crashing (exit code ${code}, ${restarts} restarts)"
        else
          reason="it is \"${status}\" (exit code ${code})"
        fi
        echo ""
        echo "NOT UP: ${name#/} — ${reason}. Its last lines:"
        # (the deploy log may be public: every value from .env is masked before a line is printed)
        docker logs --tail 20 "${name#/}" 2>&1 | mask_secrets | sed 's/^/    | /' || true
      done
      return 1
    fi
    sleep 2
  done
}

started=1

# Services behind the proxy (ROLLING_SERVICES) are replaced without a gap: the new container starts beside the
# old one, and the old one goes only when the new one has settled — the proxy sends requests to whichever
# answers. Only for a changed image with exactly one container running; everything else (first start, changed
# configuration, a service with a fixed container name or host port) takes the normal path below.
for service in ${ROLLING_SERVICES:-}; do
  old="$(docker compose ps -q "${service}" 2>/dev/null || true)"
  [ "$(echo "${old}" | grep -c .)" = "1" ] || continue
  image="$(docker compose config --format json | jq -r --arg s "${service}" '.services[$s].image // empty')"
  [ -n "${image}" ] || continue
  # a dependency that is not running (a one-off migration, a service that is new) has to come first: normal path
  ready=1
  for dependency in $(docker compose config --format json | jq -r --arg s "${service}" '.services[$s].depends_on // {} | keys[]'); do
    [ -n "$(docker compose ps -q "${dependency}" 2>/dev/null || true)" ] || ready=0
  done
  [ "${ready}" = "1" ] || continue
  want="$(docker image inspect -f '{{.Id}}' "${image}" 2>/dev/null || true)"
  have="$(docker inspect -f '{{.Image}}' "${old}")"
  if [ -z "${want}" ] || [ "${want}" = "${have}" ]; then
    continue
  fi
  echo "Rolling ${service}: starting the new container beside ${old}"
  if ! docker compose up -d --no-deps --no-recreate --scale "${service}=2" "${service}"; then
    echo "${service} cannot run twice (fixed name or host port?) — replacing it in place"
    continue
  fi
  new="$(docker compose ps -q "${service}" | grep -v "${old}" || true)"
  if [ -n "${new}" ] && containers_settled ${new}; then
    docker stop "${old}" > /dev/null
    docker rm "${old}" > /dev/null
    echo "Rolling ${service}: done"
  else
    echo "Rolling ${service}: the new container did not come up, the old one keeps running"
    [ -z "${new}" ] || docker rm -f ${new} > /dev/null
    started=0
    break
  fi
done

if [ "${started}" = "1" ]; then
  docker compose up -d --remove-orphans || started=0
fi

if [ "${started}" = "1" ]; then
  containers_settled $(docker compose ps -aq) || started=0
fi

# The proxy reads its Caddyfile once: tell it about changed domains (a reload keeps connections open)
if [ "${started}" = "1" ] && [ -n "$(docker compose ps -q edge-proxy 2>/dev/null || true)" ]; then
  if ! docker compose exec -T edge-proxy caddy reload --config /etc/caddy/Caddyfile; then
    echo "The proxy refused its new configuration and keeps the old one."
    exit 1
  fi
fi

# The project's own steps (var.post_deploy_script): a failing migration takes the same way back as a container
# that does not start.
if [ "${started}" = "1" ] && [ -f "${DEPLOY_ROOT}/post-deploy.sh" ]; then
  if ! sh "${DEPLOY_ROOT}/post-deploy.sh"; then
    echo "The post-deploy script failed."
    started=0
  fi
fi

if [ "${started}" = "0" ]; then
  echo ""
  echo "The deploy did not come up (the reason is above). All containers:"
  docker compose ps -a --format 'table {{.Service}}\t{{.State}}\t{{.Status}}' || true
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
( umask 077
  mkdir -p "${CONFIG_DIR}/${RELEASE}"
  cp docker-compose.yml "${CONFIG_DIR}/${RELEASE}/"
  [ ! -f .env ] || cp .env "${CONFIG_DIR}/${RELEASE}/"
  [ ! -d proxy ] || cp -R proxy "${CONFIG_DIR}/${RELEASE}/proxy" )

# Keep the newest ${KEEP_RELEASES} releases, delete the tags of older ones.
total="$(wc -l < "${RELEASES_FILE}" | tr -d ' ')"
if [ "${total}" -gt "${KEEP_RELEASES}" ]; then
  for old in $(head -n "$((total - KEEP_RELEASES))" "${RELEASES_FILE}"); do
    for image in $(docker image ls --format '{{.Repository}}:{{.Tag}}' | grep ":release-${old}\$" || true); do
      docker rmi "${image}" >/dev/null 2>&1 || true
    done
    rm -rf "${CONFIG_DIR:?}/${old}"
  done
  tail -n "${KEEP_RELEASES}" "${RELEASES_FILE}" > "${RELEASES_FILE}.tmp"
  mv "${RELEASES_FILE}.tmp" "${RELEASES_FILE}"
fi

# Delete old container images.
docker image prune -f

echo "Release ${RELEASE} is running."
