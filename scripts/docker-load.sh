#!/bin/bash
# Runtime Environment: remote via terraform/ssh
#
# One deploy. What happens, in order, is the list at the end of this file.
#
# The server's image store is the registry: every deploy tags its images <name>:release-<time>. A release is
# its images plus the configuration they ran with (compose file, .env, proxy files).
#
# KEEP_RELEASES=    how many releases stay on the server to roll back to (default 5)
# START_TIMEOUT=    seconds the containers get to come up before the deploy rolls back (default 300, 0 = don't wait)
# FAIL_FAST_AFTER=  seconds after which a container in a crash loop ends the wait early (default 60)
# DISK_RESERVE_KB=  free space that has to remain after the images are loaded (default 1 GB)
# ROLLING_SERVICES= compose services behind the proxy, replaced without a gap (set by the module from var.domains)
# DEPLOY_ROOT=      only for testing the script somewhere else than /root

set -eu

DEPLOY_ROOT="${DEPLOY_ROOT:-/root}"
KEEP_RELEASES="${KEEP_RELEASES:-5}"
START_TIMEOUT="${START_TIMEOUT:-300}"
FAIL_FAST_AFTER="${FAIL_FAST_AFTER:-60}"
DISK_RESERVE_KB="${DISK_RESERVE_KB:-1048576}"

RELEASE="$(date -u +%Y%m%d-%H%M%S)"
RELEASES_FILE="${DEPLOY_ROOT}/releases"       # every release on the server, oldest first
CURRENT_FILE="${DEPLOY_ROOT}/release-current" # the one that runs
CONFIG_DIR="${DEPLOY_ROOT}/release-config"    # each release's configuration, readable by root only (.env)
ARTIFACTS="${DEPLOY_ROOT}/container-artifacts"

cd "${DEPLOY_ROOT}"

# one line per event instead of a redrawn progress display (thousands of lines in a CI log)
export COMPOSE_PROGRESS=plain COMPOSE_ANSI=never

# docker-restart-unhealthy.sh keeps its hands off while a deploy runs
touch "${DEPLOY_ROOT}/deploy-running"
trap 'rm -f "${DEPLOY_ROOT}/deploy-running"' EXIT

# tells var.alert_webhook (the pipeline that ran the deploy sees the failure anyway; whoever is on call may not)
alert() { [ ! -f "${DEPLOY_ROOT}/alert.sh" ] || sh "${DEPLOY_ROOT}/alert.sh" "$1" || true; }

# The project's containers without those of scheduled jobs ("compose run"): a job that ends while the deploy
# waits would be a container that vanished, and one built from a web image never passes its health check.
service_containers() {
  jobs="$(docker ps -aq --no-trunc --filter label=com.docker.compose.oneoff=True)"
  docker compose ps -aq | grep -vxF "${jobs:-none}" || true
}

# ---------------------------------------------------------------------------------------------- releases

# Removes a release: its image tags, its configuration, its line in the list.
forget_release() { # release
  for image in $(docker image ls --format '{{.Repository}}:{{.Tag}}' | grep ":release-$1\$" || true); do
    docker rmi "${image}" >/dev/null 2>&1 || true
  done
  rm -rf "${CONFIG_DIR:?}/$1"
  grep -vx "$1" "${RELEASES_FILE}" > "${RELEASES_FILE}.tmp" || true
  mv "${RELEASES_FILE}.tmp" "${RELEASES_FILE}"
}

# First deploy with releases on a server that is already running: what runs now becomes the release "initial".
# (Its configuration was put aside by the upload step, before the new files replaced it.)
adopt_running_release() {
  [ ! -f "${RELEASES_FILE}" ] || return 0
  : > "${RELEASES_FILE}"
  for name in ${names}; do
    if docker image inspect "${name}:latest" >/dev/null 2>&1; then
      docker tag "${name}:latest" "${name}:release-initial"
      echo "initial" > "${CURRENT_FILE}"
    fi
  done
  if [ -f "${CURRENT_FILE}" ]; then
    echo "initial" >> "${RELEASES_FILE}"
  else
    rm -rf "${CONFIG_DIR}/initial"
  fi
}

# A full disk in the middle of "docker load" leaves half an image and a database that cannot write. Needed: the
# archives' size (layers that did not change take no new space, so this is the upper bound) plus the reserve.
# If it is short, the oldest releases go first — never the one that runs — and if that is not enough the deploy
# stops here, before anything was touched.
free_kb() { df -Pk "${disk_path}" 2>/dev/null | awk 'NR == 2 { print $4 }'; }
make_room() {
  disk_path="${DISK_CHECK_PATH:-$(docker info -f '{{.DockerRootDir}}' 2>/dev/null || true)}"
  if [ -z "${names}" ] || [ -z "${disk_path}" ] || [ -z "$(free_kb)" ]; then
    return 0
  fi
  need_kb=$(( $(du -sk "${ARTIFACTS}" | awk '{ print $1 }') + DISK_RESERVE_KB ))
  while [ "$(free_kb)" -lt "${need_kb}" ]; do
    oldest="$(grep -vx "${previous}" "${RELEASES_FILE}" | head -n 1 || true)"
    [ -n "${oldest}" ] || break
    echo "Low on disk space: removing release ${oldest}"
    forget_release "${oldest}"
    docker image prune -f > /dev/null
  done
  echo "Disk: $(( $(free_kb) / 1024 )) MB free, $(( need_kb / 1024 )) MB needed (new images plus reserve)"
  if [ "$(free_kb)" -lt "${need_kb}" ]; then
    echo "Not enough disk space for this deploy. Nothing was changed. What takes the space:"
    docker system df || true
    alert "a deploy stopped before it changed anything: not enough disk space"
    exit 1
  fi
}

load_images() {
  for name in ${names}; do
    echo "Loading Docker image: ${name}"
    docker load -q -i "${ARTIFACTS}/${name}.tar"
    docker tag "${name}:latest" "${name}:release-${RELEASE}"
  done
  echo "${RELEASE}" >> "${RELEASES_FILE}"
}

# Host folders of services that run as their own user (compose "user:") are created for that user. Only a folder
# that is new: one that exists keeps its owner and modes (a recursive chown and chmod 775 on every deploy walked
# a database's whole data folder and opened files the service had made private). Named volumes are Docker's.
create_volume_folders() {
  yq -r "
    .services
    | to_entries[]
    | select(.value.user)
    | .value as \$svc
    | \$svc.user    as \$ug
    | (\$svc.volumes[]? | split(\":\")[0]) + \" \" + \$ug
  " docker-compose.yml \
  | while read -r host ug; do
    case "${host}" in /* | ./* | ../*) ;; *) continue ;; esac
    [ ! -e "${host}" ] || continue
    mkdir -p "${host}"
    chown "${ug}" "${host}"
    chmod 775 "${host}"
  done
}

save_release() {
  echo "${RELEASE}" > "${CURRENT_FILE}"
  ( umask 077
    mkdir -p "${CONFIG_DIR}/${RELEASE}"
    cp docker-compose.yml "${CONFIG_DIR}/${RELEASE}/"
    [ ! -f .env ] || cp .env "${CONFIG_DIR}/${RELEASE}/"
    [ ! -d proxy ] || cp -R proxy "${CONFIG_DIR}/${RELEASE}/proxy" )
}

drop_old_releases() {
  total="$(wc -l < "${RELEASES_FILE}" | tr -d ' ')"
  if [ "${total}" -gt "${KEEP_RELEASES}" ]; then
    for old in $(head -n "$((total - KEEP_RELEASES))" "${RELEASES_FILE}"); do
      forget_release "${old}"
    done
  fi
  docker image prune -f
}

# Forgets the release that failed and puts back the one that ran before.
roll_back() {
  echo ""
  echo "The deploy did not come up (the reason is above). All containers:"
  docker compose ps -a --format 'table {{.Service}}\t{{.State}}\t{{.Status}}' || true
  forget_release "${RELEASE}"
  if [ -n "${previous}" ]; then
    echo "Rolling back to ${previous}"
    if DEPLOY_ROOT="${DEPLOY_ROOT}" sh "${DEPLOY_ROOT}/docker-rollback.sh" "${previous}"; then
      alert "the deploy ${RELEASE} did not come up, release ${previous} is running again"
    else
      echo "Rollback failed!"
      alert "the deploy ${RELEASE} did not come up, and the rollback to ${previous} failed"
    fi
  else
    alert "the first deploy (${RELEASE}) did not come up"
  fi
}

# ------------------------------------------------------------------------------------------------- start

# Replaces every value of ${DEPLOY_ROOT}/.env (six characters or longer) in its input with ***. The module writes
# the values in double quotes with \\ \" \$ \n \r escaped; a value over several lines is masked line by line.
mask_secrets() {
  awk -v env="${DEPLOY_ROOT}/.env" '
    function remember(v) { if (length(v) >= 6) values[v] = 1 }
    BEGIN {
      while ((getline line < env) > 0) {
        i = index(line, "=")
        if (i == 0) continue
        v = substr(line, i + 1)
        if (v ~ /^".*"$/) {
          quoted = substr(v, 2, length(v) - 2)
          v = ""
          for (j = 1; j <= length(quoted); j++) {
            c = substr(quoted, j, 1)
            if (c == "\\") {
              j++
              c = substr(quoted, j, 1)
              if (c == "n" || c == "r") { remember(v); v = ""; continue }
            }
            v = v c
          }
        }
        remember(v)
      }
    }
    {
      for (v in values) {
        out = ""
        while ((p = index($0, v)) > 0) { out = out substr($0, 1, p - 1) "***"; $0 = substr($0, p + length(v)) }
        $0 = out $0
      }
      print
    }
  '
}

# Came up means: for ten seconds in a row every container is running (or ended with 0), none is unhealthy,
# still "starting" or between two attempts of a crash loop. Compose's own --wait is no use here: it reports a
# container in a crash loop with "restart: always" as started.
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

# A service behind the proxy is replaced without a gap: the new container starts beside the old one, and the old
# one goes only when the new one has settled — the proxy sends requests to whichever answers. Only for a changed
# image with exactly one container running; everything else (first start, changed configuration, a dependency
# that is not running, a service with a fixed container name or host port) is left to "up". Fails only when the
# new container did not come up.
roll_service() { # service
  old="$(docker compose ps -q "$1" 2>/dev/null || true)"
  [ "$(echo "${old}" | grep -c .)" = "1" ] || return 0
  config="$(docker compose config --format json)"
  # (printf, not echo: the server's sh turns the backslashes of the JSON — a quote or a backslash in a secret —
  # into something jq cannot read, and the service was then replaced in place, with a gap)
  image="$(printf '%s\n' "${config}" | jq -r --arg s "$1" '.services[$s].image // empty')"
  [ -n "${image}" ] || return 0
  for dependency in $(printf '%s\n' "${config}" | jq -r --arg s "$1" '.services[$s].depends_on // {} | keys[]'); do
    [ -n "$(docker compose ps -q "${dependency}" 2>/dev/null || true)" ] || return 0
  done
  want="$(docker image inspect -f '{{.Id}}' "${image}" 2>/dev/null || true)"
  if [ -z "${want}" ] || [ "${want}" = "$(docker inspect -f '{{.Image}}' "${old}")" ]; then
    return 0
  fi

  echo "Rolling $1: starting the new container beside ${old}"
  if ! docker compose up -d --no-deps --no-recreate --scale "$1=2" "$1"; then
    echo "$1 cannot run twice (fixed name or host port?) — replacing it in place"
    return 0
  fi
  new="$(docker compose ps -q "$1" | grep -v "${old}" || true)"
  if [ -n "${new}" ] && containers_settled ${new}; then
    docker stop "${old}" > /dev/null
    docker rm "${old}" > /dev/null
    echo "Rolling $1: done"
  else
    echo "Rolling $1: the new container did not come up, the old one keeps running"
    [ -z "${new}" ] || docker rm -f ${new} > /dev/null
    return 1
  fi
}

# Everything that can make a deploy fail after the images are on the server. Any step failing = roll back.
start_release() {
  for service in ${ROLLING_SERVICES:-}; do
    roll_service "${service}" || return 1
  done

  # "up" recreates only the containers whose image or configuration changed — a database that did not change
  # keeps running. No "pull": it moved floating tags (mysql:9) to whatever was newest that day; "up" fetches
  # an image that is missing, and nothing else.
  docker compose up -d --remove-orphans || return 1
  containers_settled $(service_containers) || return 1

  # the proxy reads its Caddyfile once: tell it about changed domains (a reload keeps connections open)
  if [ -n "$(docker compose ps -q edge-proxy 2>/dev/null || true)" ]; then
    if ! docker compose exec -T edge-proxy caddy reload --config /etc/caddy/Caddyfile; then
      echo "The proxy refused its new configuration."
      return 1
    fi
  fi

  # the project's own steps (var.post_deploy_script), a migration for example
  if [ -f "${DEPLOY_ROOT}/post-deploy.sh" ] && ! sh "${DEPLOY_ROOT}/post-deploy.sh"; then
    echo "The post-deploy script failed."
    return 1
  fi
}

# ---------------------------------------------------------------------------------------------- the deploy

names=""
for tar_file in "${ARTIFACTS}"/*.tar; do
  [ -f "${tar_file}" ] || continue
  names="${names} $(basename "${tar_file}" .tar)"
done

adopt_running_release
previous="$(cat "${CURRENT_FILE}" 2>/dev/null || true)"

make_room
load_images
create_volume_folders

if start_release; then
  save_release
  drop_old_releases
  echo "Release ${RELEASE} is running."
  # updates install themselves, a reboot is never automatic: say when one is waiting
  if [ -f /var/run/reboot-required ]; then
    echo ""
    echo "NOTE: a security update on this server needs a reboot to take effect (ssh root@<server> reboot)."
  fi
else
  roll_back
  exit 1
fi
