#!/bin/bash

set -eu

# Runtime Environment: remote via terraform/ssh
# Safe to run again: every step looks first.

# VOLUME_ID=

DEVICE="/dev/disk/by-id/scsi-0HC_Volume_${VOLUME_ID}"
MOUNT_POINT="/root/volume"

# Wait up to a minute for the device to be available
i=0
while [ ! -b "${DEVICE}" ] && [ "${i}" -lt 30 ]; do
  i=$((i + 1))
  sleep 2
done

if [ ! -b "${DEVICE}" ]; then
  echo "Disk is not available!"
  exit 1
fi

if ! mountpoint -q "${MOUNT_POINT}"; then
  # Format the volume if not already formatted
  if ! blkid "${DEVICE}" >/dev/null 2>&1; then
    echo "Formatting ${DEVICE} with ext4 filesystem."
    mkfs.ext4 -F "${DEVICE}"
  fi

  mkdir -p "${MOUNT_POINT}"
  echo "Mounting ${DEVICE} to ${MOUNT_POINT}."
  mount -o discard,defaults "${DEVICE}" "${MOUNT_POINT}"
fi

# a volume that was made bigger
resize2fs "${DEVICE}"

# Mounted again after a reboot. "nofail": the server boots (and answers SSH) without the volume too; Docker does
# not — the module makes docker.service wait for this mount.
if ! grep -qs "${DEVICE}" /etc/fstab; then
  echo "Adding ${DEVICE} to /etc/fstab."
  echo "${DEVICE} ${MOUNT_POINT} ext4 discard,nofail,defaults 0 0" >> /etc/fstab
fi

echo "Volume ${DEVICE} is mounted at ${MOUNT_POINT}."
