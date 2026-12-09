#!/bin/sh
# Runtime Environment: remote via terraform/ssh, on a new server and whenever the module's setup changes.
# The server's own defences. Safe to run again.
set -eu

# SSH: keys only. (Hetzner sets no root password when a key is given; this makes it a rule of the server.)
# The file sorts first: sshd takes the first value it reads.
cat > /etc/ssh/sshd_config.d/00-keys-only.conf <<'CONF'
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin prohibit-password
CONF
chmod 600 /etc/ssh/sshd_config.d/00-keys-only.conf
sshd -t

# Security updates install themselves — Ubuntu's and Docker's (Docker's repository is not in Ubuntu's default
# list, so the engine would never be updated) — and a kernel or library update that needs a reboot gets one
# at 04:00. The containers come back on their own (restart policy, docker-compose.service).
cat > /etc/apt/apt.conf.d/52unattended-upgrades-module <<'CONF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
Unattended-Upgrade::Origins-Pattern { "origin=Docker"; };
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-Time "04:00";
CONF

# Docker: containers keep running while the engine restarts (its own updates), and their logs rotate — an
# unbounded log fills the disk. An existing daemon.json is the project's and stays as it is.
mkdir -p /etc/docker
if [ ! -f /etc/docker/daemon.json ]; then
  cat > /etc/docker/daemon.json <<'CONF'
{
  "live-restore": true,
  "log-driver": "json-file",
  "log-opts": { "max-size": "10m", "max-file": "3" }
}
CONF
fi

# (no systemd in the module's own test container)
if [ -d /run/systemd/system ]; then
  systemctl reload ssh
  # live-restore takes effect on a reload; the log settings apply to containers created from now on
  ! systemctl is-active -q docker || systemctl reload docker
fi
