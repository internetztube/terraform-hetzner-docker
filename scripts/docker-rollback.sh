#!/bin/bash

set -eu

# Runtime Environment: remote, by hand (ssh root@server sh /root/docker-rollback.sh)

# Back to the images of the deploy before: every <name>:previous becomes <name>:latest again and the
# compose project restarts. One step only, and only the images: a database that the failed deploy already
# migrated stays migrated.

found=0
for tar_file in /root/container-artifacts/*.tar; do
  [ -f "${tar_file}" ] || continue
  name="$(basename "${tar_file}" .tar)"
  if docker image inspect "${name}:previous" >/dev/null 2>&1; then
    echo "Rolling back ${name}"
    docker tag "${name}:previous" "${name}:latest"
    found=1
  else
    echo "${name}: no previous image"
  fi
done

if [ "${found}" = "0" ]; then
  echo "Nothing to roll back."
  exit 1
fi

systemctl restart docker-compose
