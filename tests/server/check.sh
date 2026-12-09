#!/bin/bash
# Checks the server tests/server/main.tf made. Usage: bash tests/server/check.sh <ip> <private key file> <version>
set -u
IP="$1"; KEY="$2"; VERSION="$3"
FAILED=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1: $2"; else echo "FAIL $1: got '$2', want '$3'"; FAILED=1; fi; }
# (the host key was not seen before: a server made a minute ago, at an address from Hetzner's API)
remote() { ssh -i "$KEY" -o IdentitiesOnly=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=10 "root@$IP" "$@"; }

check "the app answers through the proxy" "$(curl -s -m 10 -H 'Host: test.example' "http://$IP/")" "$VERSION"

# secrets arrive exactly as given, in the container and through ${…} in the compose file
awkward='pa$word "quoted" it'"'"'s #hash \ back`tick` a=b'
check "awkward secret in the container" "$(remote 'cd /root && docker compose exec -T app printenv AWKWARD')" "$awkward"
check "the same through the compose file" "$(remote 'cd /root && docker compose exec -T app printenv INTERPOLATED')" "$awkward"
check "secret over several lines" "$(remote 'cd /root && docker compose exec -T app printenv SEVERAL_LINES')" "first line
second line"
check ".env readable by root only" "$(remote 'stat -c %a /root/.env')" 600

# the volume, and Docker waiting for it
check "volume mounted" "$(remote 'mountpoint -q /root/volume && echo yes')" yes
check "the app's folder is on the volume, owned by its user" "$(remote 'stat -c %u:%g /root/volume/app')" "1000:1000"
check "docker waits for the volume" "$(remote 'systemctl show docker -p RequiresMountsFor | grep -c /root/volume')" 1

check "watchdog timer" "$(remote 'systemctl is-active docker-restart-unhealthy.timer')" active
check "proxy update timer" "$(remote 'systemctl is-active docker-update-proxy.timer')" active
# scheduled jobs: the timers are there, a job runs in its own container and writes to the service's volume
check "schedule timer" "$(remote 'systemctl is-active schedule-heartbeat.timer')" active
remote 'rm -f /root/volume/app/heartbeat; systemctl start schedule-heartbeat.service'
check "a scheduled job ran" "$(remote 'wc -l < /root/volume/app/heartbeat')" 1
check "a failing job fails" "$(remote 'systemctl start schedule-broken.service 2> /dev/null; systemctl show schedule-broken.service -p ExecMainStatus')" "ExecMainStatus=3"
check "no job container is left behind" "$(remote 'docker ps -aq --filter label=com.docker.compose.oneoff=True | wc -l')" 0
check "the webhook is readable by root only" "$(remote 'stat -c %a /root/alert-webhook')" 600
check "compose service starts at boot" "$(remote 'systemctl is-enabled docker-compose')" enabled
check "sshd refuses passwords" "$(remote 'sshd -T | grep -i "^passwordauthentication"')" "passwordauthentication no"
check "releases on the server" "$(remote 'wc -l < /root/releases')" "${VERSION#v}"

[ "$FAILED" = "0" ] && echo "ALL OK" || exit 1
