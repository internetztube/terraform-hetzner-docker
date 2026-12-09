#!/bin/sh
# Runtime Environment: remote.
# var.schedules: commands that run at set times, each in a new container of a compose service (systemd timers).
#   sh /root/docker-schedule.sh          every deploy: writes the timers for /root/schedules.json and removes those
#                                        that are no longer in it
#   sh /root/docker-schedule.sh <name>   runs one job: the timer does, and you can by hand to try it
# A job's output: journalctl -u schedule-<name>. What is planned: systemctl list-timers 'schedule-*'.
set -eu
DEPLOY_ROOT="${DEPLOY_ROOT:-/root}"
SYSTEMD_DIR="${SYSTEMD_DIR:-/etc/systemd/system}"
JOBS="${DEPLOY_ROOT}/schedules.json"

if [ "$#" -gt 0 ]; then
  # not in the middle of a deploy: the images are being replaced
  if [ -n "$(find "${DEPLOY_ROOT}/deploy-running" -mmin -30 2>/dev/null)" ]; then
    echo "A deploy is running: skipped."
    exit 0
  fi
  cd "${DEPLOY_ROOT}"
  service="$(jq -er --arg n "$1" '.[$n].service' "${JOBS}")"
  command="$(jq -er --arg n "$1" '.[$n].command' "${JOBS}")"
  code=0
  # ponytail: the command runs through the image's sh — an image without a shell needs its own entrypoint script
  docker compose run --rm -T "${service}" sh -c "${command}" || code=$?
  if [ "${code}" != "0" ] && [ -f "${DEPLOY_ROOT}/alert.sh" ]; then
    sh "${DEPLOY_ROOT}/alert.sh" "the scheduled job \"$1\" failed with exit code ${code} (journalctl -u schedule-$1)" || true
  fi
  exit "${code}"
fi

names="$(jq -r 'keys[]' "${JOBS}")"
# every time is checked before anything is written: a typo stops the deploy before it changed the server
for name in ${names}; do
  schedule="$(jq -r --arg n "${name}" '.[$n].schedule' "${JOBS}")"
  if ! systemd-analyze calendar "${schedule}" > /dev/null; then
    echo "schedules.${name}: \"${schedule}\" is not a time systemd understands (examples: hourly, *:0/15, Mon *-*-* 03:00 — man systemd.time)"
    exit 1
  fi
done

for timer in "${SYSTEMD_DIR}"/schedule-*.timer; do
  [ -f "${timer}" ] || continue
  name="$(basename "${timer}" .timer)"
  systemctl disable --now "${name}.timer" > /dev/null 2>&1 || true
  rm -f "${timer}" "${SYSTEMD_DIR}/${name}.service"
done
for name in ${names}; do
  schedule="$(jq -r --arg n "${name}" '.[$n].schedule' "${JOBS}")"
  printf '[Unit]\nDescription=Scheduled job %s\nRequires=docker.service\nAfter=docker.service docker-compose.service\n\n[Service]\nType=oneshot\nExecStart=/bin/sh /root/docker-schedule.sh %s\n' \
    "${name}" "${name}" > "${SYSTEMD_DIR}/schedule-${name}.service"
  printf '[Unit]\nDescription=Scheduled job %s\n\n[Timer]\nOnCalendar=%s\n\n[Install]\nWantedBy=timers.target\n' \
    "${name}" "${schedule}" > "${SYSTEMD_DIR}/schedule-${name}.timer"
done
systemctl daemon-reload
for name in ${names}; do
  systemctl enable --now "schedule-${name}.timer" > /dev/null 2>&1
  echo "Scheduled: ${name}"
done
