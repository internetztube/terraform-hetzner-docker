#!/bin/bash
# The module on a real server at Hetzner: first deploy, a reboot, a second deploy — and then everything is
# deleted again, whether the test passed, failed or was interrupted.
# Usage: HCLOUD_TOKEN=<token of a project that holds nothing else> bash tests/server/run.sh
set -euo pipefail
cd "$(dirname "$0")"

if [ -z "${HCLOUD_TOKEN:-}" ]; then
  echo "::notice::No HCLOUD_TOKEN: the test on a real server was skipped."
  exit 0
fi

KEY="$(mktemp -d)/key"
ssh-keygen -q -t ed25519 -N "" -f "${KEY}"
TF_VAR_name="tf-docker-test-${GITHUB_RUN_ID:-$(date +%s)}"
TF_VAR_ssh_public_key="$(cat "${KEY}.pub")"
TF_VAR_ssh_private_key="$(cat "${KEY}")"
export TF_VAR_name TF_VAR_ssh_public_key TF_VAR_ssh_private_key TF_IN_AUTOMATION=1

terraform init -input=false
bash sweep.sh # what a run that was killed left behind (and: is the token good? before anything is made)

cleanup() {
  code=$?
  trap - EXIT INT TERM
  echo "== cleaning up"
  echo v1 > containers/app/version
  terraform destroy -auto-approve -input=false || true
  bash sweep.sh || code=1
  exit "${code}"
}
trap cleanup EXIT INT TERM


remote() { ssh -i "${KEY}" -o IdentitiesOnly=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=10 "root@${IP}" "$@"; }
answers() { [ "$(curl -s -m 5 -H 'Host: test.example' "http://${IP}/" || true)" = "$1" ]; }

echo "== first deploy"
# Hetzner sometimes has no room for the server type in one location ("error during placement"): try the next one
applied=""
for location in nbg1 fsn1 hel1; do
  export TF_VAR_location="${location}"
  if terraform apply -auto-approve -input=false 2>&1 | tee "${KEY}.apply1.log"; then
    applied=1
    break
  fi
  grep -q "resource_unavailable" "${KEY}.apply1.log" || break
  echo "== no capacity in ${location}"
  terraform destroy -auto-approve -input=false
done
if [ -z "${applied}" ]; then
  # what the module pinned, and what the server answers with now
  IP="$(terraform state show module.server.hcloud_server.default | awk '$1 == "ipv4_address" { gsub(/"/, "", $3); print $3 }')"
  echo "== pinned host key"; terraform state show module.server.terraform_data.ssh_host_key | grep -E "input|output" || true
  echo "== the server's host keys now"; ssh-keyscan -T 5 "${IP}" 2>/dev/null | cut -c1-90 || true
  remote 'cloud-init status --long; ls -la --time-style=full-iso /etc/ssh/ssh_host_*.pub; uptime -s; journalctl -u ssh -u ssh.socket -u cloud-init --no-pager | tail -40' || true
  exit 1
fi
IP="$(terraform output -raw ip)"
bash check.sh "${IP}" "${KEY}" v1

echo "== reboot: the volume is mounted again and the containers come back on their own"
remote 'touch /root/volume/app/before-reboot; reboot' || true
sleep 20
i=0
until answers v1; do
  i=$((i + 1))
  [ "${i}" -lt 60 ] || { echo "FAIL the app did not come back after the reboot"; exit 1; }
  sleep 5
done
bash check.sh "${IP}" "${KEY}" v1
[ "$(remote 'ls /root/volume/app/before-reboot')" = "/root/volume/app/before-reboot" ] || { echo "FAIL the file on the volume is gone"; exit 1; }

echo "== second deploy: a new image, replaced without a gap"
echo v2 > containers/app/version
terraform apply -auto-approve -input=false | tee "${KEY}.apply2.log"
grep -q "Rolling app: done" "${KEY}.apply2.log" || { echo "FAIL the app was not replaced by a rolling start"; exit 1; }
bash check.sh "${IP}" "${KEY}" v2

echo "ALL OK"
