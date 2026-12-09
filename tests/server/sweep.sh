#!/bin/bash
# Deletes everything in the Hetzner project whose name starts with "tf-docker-test-", whatever Terraform knows
# or does not know about it, and fails if anything is left. Runs before and after every server test and once a
# night: a test must never leave something behind that costs money.
# Usage: HCLOUD_TOKEN=… bash tests/server/sweep.sh
set -euo pipefail
PREFIX="tf-docker-test-"
API="https://api.hetzner.cloud/v1"

if [ -z "${HCLOUD_TOKEN:-}" ]; then
  echo "No HCLOUD_TOKEN: nothing to sweep."
  exit 0
fi

api() { curl -fsS -H "Authorization: Bearer ${HCLOUD_TOKEN}" "$@"; }
# ids of one kind (servers, volumes, …) with the prefix; snapshots carry the server's name in a label
ids() {
  if [ "$1" = "images" ]; then
    api "${API}/images?type=snapshot&per_page=50" | jq -r --arg p "${PREFIX}" '.images[] | select((.labels["server-name"] // "") | startswith($p)) | .id'
  else
    api "${API}/$1?per_page=50" | jq -r --arg p "${PREFIX}" ".$1[] | select(.name | startswith(\$p)) | .id"
  fi
}

api "${API}/servers?per_page=1" > /dev/null || { echo "Hetzner does not accept HCLOUD_TOKEN."; exit 1; }

# servers first: a volume, a firewall or an address in use cannot be deleted. A few rounds, because Hetzner
# needs a moment between "server deleted" and "volume free".
# (a server's own addresses go with it)
# ponytail: the first 50 of each kind — pages if the project ever holds more
KINDS="servers volumes floating_ips firewalls ssh_keys images"
for round in 1 2 3 4 5 6 7 8 9 10; do
  left=0
  for kind in ${KINDS}; do
    for id in $(ids "${kind}" || true); do
      left=$((left + 1))
      echo "round ${round}: deleting ${kind}/${id}"
      [ "${kind}" != "volumes" ] || api -X POST "${API}/volumes/${id}/actions/detach" > /dev/null || true
      api -X DELETE "${API}/${kind}/${id}" > /dev/null || true
    done
  done
  [ "${left}" -gt 0 ] || break
  sleep 6
done

# (a list that cannot be read counts as "something is left": pipefail and set -e end the script here)
for kind in ${KINDS}; do
  remaining="$(ids "${kind}")"
  if [ -n "${remaining}" ]; then
    echo "LEFT BEHIND: ${kind} $(echo "${remaining}" | tr '\n' ' ')— delete by hand in the Hetzner console!"
    exit 1
  fi
done
echo "Nothing with the prefix ${PREFIX} is left in the project."
