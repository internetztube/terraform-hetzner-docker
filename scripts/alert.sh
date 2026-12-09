#!/bin/sh
# Runtime Environment: remote. Usage: sh /root/alert.sh "what happened"
# Posts {"text": "<server name>: what happened"} to the webhook of var.alert_webhook (/root/alert-webhook).
# Without a webhook it does nothing. The same message goes out once a day at most: the watchdog calls this every
# minute for as long as the disk is full.
set -eu
DEPLOY_ROOT="${DEPLOY_ROOT:-/root}"
url="$(cat "${DEPLOY_ROOT}/alert-webhook" 2>/dev/null || true)"
[ -n "${url}" ] || exit 0

sent="${DEPLOY_ROOT}/alerts-sent"
mkdir -p "${sent}"
find "${sent}" -type f -mmin +1440 -delete
stamp="${sent}/$(printf '%s' "$1" | cksum | tr ' ' '-')"
[ ! -f "${stamp}" ] || exit 0

# (a message that could not be delivered leaves no stamp: the next call tries again)
jq -cn --arg text "$(hostname): $1" '{text: $text}' | curl -fsS -m 10 -H 'Content-Type: application/json' -d @- "${url}" > /dev/null
touch "${stamp}"
