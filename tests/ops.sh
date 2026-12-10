#!/bin/sh
# Alerts and scheduled jobs, with stand-ins for curl, systemd and docker: sh tests/ops.sh
# (The real systemd and "compose run" are covered by tests/server.)
set -u
MOD="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"
FAILED=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1: $2"; else echo "FAIL $1: got '$2', want '$3'"; FAILED=1; fi; }
mkdir -p "$T/bin" "$T/systemd"
cp "$MOD/scripts/alert.sh" "$T/"
printf '#!/bin/sh\nfor a in "$@"; do url="$a"; done\necho "$url" >> "%s/curl-urls"\ncat >> "%s/posted"\nexit "${CURL_EXIT:-0}"\n' "$T" "$T" > "$T/bin/curl"
printf '#!/bin/sh\necho "$*" >> "%s/systemctl-calls"\n' "$T" > "$T/bin/systemctl"
printf '#!/bin/sh\ncase "$2" in *nonsense*) exit 1 ;; esac\n' > "$T/bin/systemd-analyze"
printf '#!/bin/sh\nprintf "%%s\\n" "$@" > "%s/docker-args"\nexit "${DOCKER_EXIT:-0}"\n' "$T" > "$T/bin/docker"
chmod +x "$T"/bin/*
export PATH="$T/bin:$PATH" DEPLOY_ROOT="$T" SYSTEMD_DIR="$T/systemd"
posted() { wc -l < "$T/posted" 2>/dev/null | tr -d ' ' || echo 0; }

# ------------------------------------------------------------------------------------------------ alerts
sh "$T/alert.sh" "nobody listens"; check "without a webhook nothing is sent" "$([ -f "$T/posted" ] && echo sent || echo none)" none
echo "https://hooks.example/abc" > "$T/alert-webhook"
sh "$T/alert.sh" 'the disk is "full"'
check "the message, as JSON" "$(head -n 1 "$T/posted" | jq -r .text)" "$(hostname): the disk is \"full\""
check "to the webhook" "$(cat "$T/curl-urls")" "https://hooks.example/abc"
sh "$T/alert.sh" 'the disk is "full"'; check "the same message is not repeated" "$(posted)" 1
sh "$T/alert.sh" "something else"; check "another one goes out" "$(posted)" 2
CURL_EXIT=22 sh "$T/alert.sh" "not delivered" 2> /dev/null; check "a failed delivery fails" "$?" 22
sh "$T/alert.sh" "not delivered"; check "and is tried again" "$(posted)" 4
echo "https://abc123@o1.ingest.example/42" > "$T/alert-webhook"
sh "$T/alert.sh" "to sentry"
check "a Sentry DSN gets an envelope" "$(tail -n 1 "$T/curl-urls")" "https://o1.ingest.example/api/42/envelope/"
check "its item header" "$(tail -n 2 "$T/posted" | head -n 1)" '{"type":"event"}'
check "and the message as an event" "$(tail -n 1 "$T/posted" | jq -r '.message + " on " + .server_name')" "to sentry on $(hostname)"
echo "https://hooks.example/abc" > "$T/alert-webhook"

# -------------------------------------------------------------------------------------------- schedules
sync() { sh "$MOD/scripts/docker-schedule.sh"; }
echo '{"import":{"service":"web","command":"php craft import && echo \"done\"","schedule":"*:0/15"}}' > "$T/schedules.json"
sync > /dev/null; check "sync returns" "$?" 0
check "timer written" "$(grep OnCalendar "$T/systemd/schedule-import.timer")" "OnCalendar=*:0/15"
check "service runs the job" "$(grep ExecStart "$T/systemd/schedule-import.service")" "ExecStart=/bin/sh /root/docker-schedule.sh import"
check "timer switched on" "$(grep -c 'enable --now schedule-import.timer' "$T/systemctl-calls")" 1

echo '{"other":{"service":"web","command":"true","schedule":"nonsense"}}' > "$T/schedules.json"
sync > /dev/null; check "a time systemd does not understand fails" "$?" 1
check "and changes nothing" "$(ls "$T/systemd" | tr '\n' ' ')" "schedule-import.service schedule-import.timer "

echo '{"other":{"service":"web","command":"true","schedule":"daily"}}' > "$T/schedules.json"
sync > /dev/null
check "a job that left the list is removed" "$(ls "$T/systemd" | tr '\n' ' ')" "schedule-other.service schedule-other.timer "
check "its timer switched off" "$(grep -c 'disable --now schedule-import.timer' "$T/systemctl-calls")" 1

echo '{"import":{"service":"web","command":"php craft import && echo \"done\"","schedule":"hourly"}}' > "$T/schedules.json"
sh "$MOD/scripts/docker-schedule.sh" import; check "a job runs" "$?" 0
check "in a new container of its service, command intact" "$(tr '\n' '|' < "$T/docker-args")" 'compose|run|--rm|-T|web|sh|-c|php craft import && echo "done"|'
before="$(posted)"
DOCKER_EXIT=3 sh "$MOD/scripts/docker-schedule.sh" import; check "a failing job fails with its code" "$?" 3
check "and is reported" "$(tail -n 1 "$T/posted" | jq -r .text | grep -c 'scheduled job "import" failed with exit code 3')" 1
rm -f "$T/docker-args"; touch "$T/deploy-running"
sh "$MOD/scripts/docker-schedule.sh" import > /dev/null; check "no job while a deploy runs" "$([ -f "$T/docker-args" ] && echo ran || echo skipped)" skipped

[ "$FAILED" = "0" ] && echo "ALL OK" || { echo "FAILED — files in $T"; exit 1; }
