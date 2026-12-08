#!/bin/bash

set -eu

# Runtime Environment: remote — by hand (ssh root@server sh /root/docker-rollback.sh [release]), by
# docker-load.sh when the containers of a deploy do not come up, or by your own deploy steps when one fails.

# Without an argument: back to the release before the one that runs. With one: to that release
# (the list is /root/releases, oldest first; the one that runs is in /root/release-current).
# Images and configuration (compose file, .env, proxy files) — not data: a database that a deploy already
# migrated stays migrated.

DEPLOY_ROOT="${DEPLOY_ROOT:-/root}"
RELEASES_FILE="${DEPLOY_ROOT}/releases"
CURRENT_FILE="${DEPLOY_ROOT}/release-current"

current="$(cat "${CURRENT_FILE}" 2>/dev/null || true)"
target="${1:-}"

if [ -z "${target}" ]; then
  target="$(awk -v c="${current}" '$0 == c { print prev } { prev = $0 }' "${RELEASES_FILE}")"
fi

if [ -z "${target}" ] || ! grep -qx "${target}" "${RELEASES_FILE}"; then
  echo "No release to roll back to. Running: ${current:-unknown}. Known releases:"
  cat "${RELEASES_FILE}"
  exit 1
fi

found=0
for image in $(docker image ls --format '{{.Repository}}:{{.Tag}}' | grep ":release-${target}\$" || true); do
  echo "${image} → ${image%%:*}:latest"
  docker tag "${image}" "${image%%:*}:latest"
  found=1
done

if [ "${found}" = "0" ]; then
  echo "No images of release ${target} on this server."
  exit 1
fi

cd "${DEPLOY_ROOT}"
export COMPOSE_PROGRESS=plain COMPOSE_ANSI=never
config="${DEPLOY_ROOT}/release-config/${target}"
if [ -f "${config}/docker-compose.yml" ]; then
  echo "Configuration of release ${target} restored"
  cp "${config}/docker-compose.yml" docker-compose.yml
  [ ! -f "${config}/.env" ] || cp "${config}/.env" .env
  if [ -d "${config}/proxy" ]; then
    rm -rf proxy
    cp -R "${config}/proxy" proxy
  fi
else
  echo "No stored configuration for release ${target}: the files on the server stay as they are"
fi
docker compose up -d --remove-orphans
# the proxy reads its Caddyfile once
[ -z "$(docker compose ps -q edge-proxy 2>/dev/null || true)" ] || docker compose exec -T edge-proxy caddy reload --config /etc/caddy/Caddyfile || true
echo "${target}" > "${CURRENT_FILE}"
echo "Release ${target} is running."
