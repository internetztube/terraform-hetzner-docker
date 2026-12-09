#!/bin/sh
# Runtime Environment: remote, every night by docker-update-proxy.timer.
# The built-in proxy faces the internet, so it gets its updates on its own: this pulls its image (caddy:2 — the
# newest release of major version 2) and, if a new one arrived, recreates the proxy. That takes a second or two.
# A new version that does not stay up is replaced by the one that ran before. Not while a deploy runs.
set -eu
DEPLOY_ROOT="${DEPLOY_ROOT:-/root}"
SETTLE_SECONDS="${SETTLE_SECONDS:-15}"
cd "${DEPLOY_ROOT}"

[ -z "$(find "${DEPLOY_ROOT}/deploy-running" -mmin -30 2>/dev/null)" ] || exit 0
[ -n "$(docker compose ps -q edge-proxy 2>/dev/null || true)" ] || exit 0

image="$(docker compose config --format json | jq -r '.services["edge-proxy"].image')"
before="$(docker image inspect -f '{{.Id}}' "${image}")"
docker pull -q "${image}" > /dev/null
[ "$(docker image inspect -f '{{.Id}}' "${image}")" != "${before}" ] || exit 0

up() { # says whether the proxy is running afterwards and stayed up
  docker compose up -d --no-deps edge-proxy > /dev/null 2>&1 || return 1
  sleep "${SETTLE_SECONDS}"
  [ "$(docker inspect -f '{{.State.Status}} {{.RestartCount}}' "$(docker compose ps -q edge-proxy)" 2>/dev/null)" = "running 0" ]
}

echo "New proxy image: $(docker image inspect -f '{{index .RepoDigests 0}}' "${image}" 2>/dev/null || echo "${image}")"
if up; then
  echo "The proxy runs the new image."
  docker image prune -f > /dev/null
else
  echo "The new proxy image does not stay up. Going back to the one before."
  docker tag "${before}" "${image}"
  up || echo "The proxy does not come up with the old image either!"
  [ ! -f "${DEPLOY_ROOT}/alert.sh" ] || sh "${DEPLOY_ROOT}/alert.sh" "the proxy's nightly update did not stay up (journalctl -u docker-update-proxy)" || true
  exit 1
fi
