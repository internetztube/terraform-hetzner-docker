#!/bin/bash

set -eu

# Runtime Environment: local via terraform

# CONTAINERS_FOLDER_PATH=
# CONTAINERS_ARTIFACTS_FOLDER_PATH=

# Layer cache between runs — a CI runner is new every time and would build every layer again:
#   BUILD_CACHE_DIR=<folder>   a folder that survives between runs (actions/cache, a runner of your own)
#   otherwise, on GitHub Actions with the cache runtime exposed (ACTIONS_RUNTIME_TOKEN): GitHub's own cache
# Both need a buildx builder with the docker-container driver as the current one (docker/setup-buildx-action);
# with the default docker driver nothing is cached and the build runs as before.
# The flags are in DOCKER_BUILD_ARGS. The default build uses them; a docker-build.sh of your own passes them on:
#   docker build ${DOCKER_BUILD_ARGS:-} -t "${CONTAINER_TAG}" .

cd "${CONTAINERS_FOLDER_PATH}" || exit 1

mkdir -p "${CONTAINERS_ARTIFACTS_FOLDER_PATH}"

container_driver=0
if docker buildx inspect 2>/dev/null | grep -Eq '^Driver: *docker-container'; then
  container_driver=1
fi

for dir in */; do
  CONTAINER_NAME="$(basename "${dir}")"
  export CONTAINER_NAME
  CONTAINER_TAG="${CONTAINER_NAME}:latest"
  export CONTAINER_TAG

  # (--load: a docker-container builder keeps its result to itself otherwise, and "docker save" finds nothing)
  DOCKER_BUILD_ARGS=""
  cache_new=""
  if [ "${container_driver}" = "1" ]; then
    DOCKER_BUILD_ARGS="--load"
    if [ -n "${BUILD_CACHE_DIR:-}" ]; then
      cache="${BUILD_CACHE_DIR}/${CONTAINER_NAME}"
      cache_new="${cache}.new"
      [ ! -d "${cache}" ] || DOCKER_BUILD_ARGS="${DOCKER_BUILD_ARGS} --cache-from type=local,src=${cache}"
      # into a new folder that replaces the old one below: a local cache only ever grows otherwise
      DOCKER_BUILD_ARGS="${DOCKER_BUILD_ARGS} --cache-to type=local,dest=${cache_new},mode=max"
    elif [ -n "${ACTIONS_RUNTIME_TOKEN:-}" ]; then
      DOCKER_BUILD_ARGS="${DOCKER_BUILD_ARGS} --cache-from type=gha,scope=${CONTAINER_NAME} --cache-to type=gha,mode=max,scope=${CONTAINER_NAME}"
    fi
  fi
  export DOCKER_BUILD_ARGS

  cd "${CONTAINERS_FOLDER_PATH}/${CONTAINER_NAME}" || exit 1

  if [ -f "docker-build.sh" ]; then
    echo "${CONTAINER_NAME}: found custom build script"
    echo "=============================="
    sh docker-build.sh
    echo "=============================="
  else
    echo "${CONTAINER_NAME}: use default build script"
    # shellcheck disable=SC2086
    docker build ${DOCKER_BUILD_ARGS} -t "${CONTAINER_TAG}" -f Dockerfile .
  fi

  if [ -n "${cache_new}" ] && [ -d "${cache_new}" ]; then
    rm -rf "${cache}"
    mv "${cache_new}" "${cache}"
  fi

  if ! docker image inspect "${CONTAINER_TAG}" > /dev/null 2>&1; then
    echo "${CONTAINER_NAME}: the build left no image ${CONTAINER_TAG} in the Docker engine."
    echo "With a buildx builder (docker/setup-buildx-action) a docker-build.sh of its own has to pass the module's flags on:"
    echo "  docker build \${DOCKER_BUILD_ARGS:-} -t \"\${CONTAINER_TAG}\" ."
    exit 1
  fi

  cd "${CONTAINERS_FOLDER_PATH}/${CONTAINER_NAME}" || exit 1
  docker save -o "${CONTAINERS_ARTIFACTS_FOLDER_PATH}/${CONTAINER_NAME}.tar" "${CONTAINER_TAG}"
done
