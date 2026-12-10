#!/bin/sh
# Runtime Environment: remote. Usage: sh /root/alert.sh "what happened"
# Posts {"text": "<server name>: what happened"} to the webhook of var.alert_webhook (/root/alert-webhook); if that
# is a Sentry DSN, the message goes there as an error event.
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
case "${url}" in
  # A Sentry DSN (https://<key>@<host>/<project id>): the message becomes an error event there, as an envelope
  *://*@*/*[0-9])
    key="${url#*://}"
    key="${key%%@*}"
    host="${url#*@}"
    jq -cn --arg id "$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')" --arg message "$1" --arg host "$(hostname)" \
      '{event_id: $id}, {type: "event"}, {message: $message, level: "error", logger: "server", server_name: $host, platform: "other"}' |
      curl -fsS -m 10 -H 'Content-Type: application/x-sentry-envelope' \
        -H "X-Sentry-Auth: Sentry sentry_version=7, sentry_key=${key%%:*}" \
        --data-binary @- "${url%%://*}://${host%%/*}/api/${host##*/}/envelope/" > /dev/null
    ;;
  *)
    jq -cn --arg text "$(hostname): $1" '{text: $text}' | curl -fsS -m 10 -H 'Content-Type: application/json' -d @- "${url}" > /dev/null
    ;;
esac
touch "${stamp}"
