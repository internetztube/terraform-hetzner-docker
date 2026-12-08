#!/bin/sh
# Runtime Environment: local via terraform (data "external"). Reads {"host": "..."} on stdin, prints
# {"key": "<type> AAAA..."}. A new server needs a moment until sshd answers: tries for three minutes.
set -eu
host="$(sed -n 's/.*"host" *: *"\([^"]*\)".*/\1/p')"
[ -n "${host}" ] || { echo "no host given" >&2; exit 1; }
port="${SSH_HOST_KEY_PORT:-22}"
i=0
while [ "${i}" -lt 36 ]; do
  # Terraform's SSH client asks for the ECDSA key first, then RSA, then Ed25519 — and verifies only the one it
  # negotiated. Pinning the Ed25519 key of a server that also has an ECDSA key ends in "key mismatch".
  keys="$(ssh-keyscan -T 5 -p "${port}" "${host}" 2>/dev/null || true)"
  key=""
  for type in ecdsa-sha2-nistp256 ecdsa-sha2-nistp384 ecdsa-sha2-nistp521 ssh-rsa ssh-ed25519; do
    key="$(echo "${keys}" | awk -v t="${type}" '$2 == t { print $2 " " $3; exit }')"
    [ -z "${key}" ] || break
  done
  if [ -n "${key}" ]; then
    printf '{"key": "%s"}\n' "${key}"
    exit 0
  fi
  i=$((i + 1))
  sleep 5
done
echo "no SSH host key from ${host}:${port} after three minutes" >&2
exit 1
