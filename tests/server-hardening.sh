#!/bin/sh
# The server's hardening script in an Ubuntu container: sh tests/server-hardening.sh
set -u
MOD="$(cd "$(dirname "$0")/.." && pwd)"
docker run --rm -v "$MOD/scripts/server-hardening.sh:/hardening.sh:ro" ubuntu:24.04 sh -c '
  set -eu
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq > /dev/null && apt-get install -y -qq openssh-server unattended-upgrades > /dev/null 2>&1
  mkdir -p /run/sshd
  sh /hardening.sh && sh /hardening.sh   # twice: it has to be safe to run again
  FAILED=0
  check() { if [ "$2" = "$3" ]; then echo "ok   $1: $2"; else echo "FAIL $1: got \"$2\", expected \"$3\""; FAILED=1; fi; }
  check "sshd refuses passwords" "$(sshd -T 2>/dev/null | grep -i "^passwordauthentication")" "passwordauthentication no"
  check "sshd refuses keyboard-interactive" "$(sshd -T 2>/dev/null | grep -i "^kbdinteractiveauthentication")" "kbdinteractiveauthentication no"
  check "root only with a key" "$(sshd -T 2>/dev/null | grep -i "^permitrootlogin")" "permitrootlogin without-password"
  check "updates run daily" "$(apt-config dump | grep -c "APT::Periodic::Unattended-Upgrade \"1\"")" 1
  check "Docker packages are updated too" "$(apt-config dump | grep -c "Origins-Pattern:: \"origin=Docker\"")" 1
  check "Ubuntu security is still in the list" "$(apt-config dump | grep -c "Allowed-Origins:: .*codename}-security\"")" 1
  check "reboots when an update needs it" "$(apt-config dump | grep -c "Automatic-Reboot \"true\"")" 1
  check "unattended-upgrades accepts the configuration" "$(unattended-upgrade --dry-run > /dev/null 2>&1; echo $?)" 0
  check "docker settings are valid JSON with live-restore" "$(python3 -c "import json; print(json.load(open(\"/etc/docker/daemon.json\"))[\"live-restore\"])")" True
  [ "$FAILED" = "0" ] && echo "ALL OK" || exit 1
'
