#!/bin/bash

set -eu

# Runtime Environment: local via terraform

# CREATE_FINAL_SNAPSHOT=
# SERVER_NAME=
# SERVER_LOCATION=
# SERVER_ID=

if [ "${CREATE_FINAL_SNAPSHOT}" = "true" ]; then
  HCLOUD_TOKEN="${HCLOUD_TOKEN:-${TF_VAR_hcloud_token:-""}}"

  if [ -z "${HCLOUD_TOKEN}" ]; then
    echo "Error: Neither HCLOUD_TOKEN nor TF_VAR_hcloud_token is set."
    exit 1
  fi

  echo "Creating Final Snapshot ..."
  RESPONSE="$(
    curl -sS -X POST \
      -H "Authorization: Bearer ${HCLOUD_TOKEN}" \
      -H "Content-Type: application/json" \
      -d "{\"description\": \"Final Snapshot for ${SERVER_NAME} / ${SERVER_LOCATION}\", \"labels\": {\"server-name\": \"${SERVER_NAME}\", \"server-id\": \"${SERVER_ID}\", \"server-location\": \"${SERVER_LOCATION}\"}, \"type\": \"snapshot\"}" \
      "https://api.hetzner.cloud/v1/servers/${SERVER_ID}/actions/create_image"
  )"

  ACTION_ID="$(printf '%s\n' "${RESPONSE}" | jq -r '.action.id // empty')"
  STATUS="$(printf '%s\n' "${RESPONSE}" | jq -r '.action.status // empty')"

  if [ -z "${ACTION_ID}" ]; then
    echo "Creating Final Snapshot failed!"
    printf '%s\n' "${RESPONSE}" | jq -r '.error.message // .'
    exit 1
  fi

  # Terraform deletes the server as soon as this script returns: wait until the snapshot is finished
  # (up to 60 minutes), and stop the destroy if it fails.
  i=0
  while [ "${STATUS}" = "running" ]; do
    i=$((i + 1))
    if [ "${i}" -gt 360 ]; then
      echo "Final Snapshot still running after 60 minutes. Aborting."
      exit 1
    fi
    sleep 10
    STATUS="$(
      curl -sS -H "Authorization: Bearer ${HCLOUD_TOKEN}" "https://api.hetzner.cloud/v1/actions/${ACTION_ID}" \
        | jq -r '.action.status // empty'
    )"
    echo "Final Snapshot: ${STATUS:-unknown}"
    # a failed poll (network) is not a failed snapshot: keep waiting
    [ -n "${STATUS}" ] || STATUS="running"
  done

  if [ "${STATUS}" != "success" ]; then
    echo "Creating Final Snapshot failed!"
    echo "Action status is \"${STATUS}\". Aborting."
    exit 1
  fi
  echo "Final Snapshot created."

else
  echo "Not creating final snapshot, since label is \"${CREATE_FINAL_SNAPSHOT}\""
fi
