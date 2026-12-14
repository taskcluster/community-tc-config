#!/usr/bin/env bash

# One-time setup of a new macOS worker, run as root on it (see README.md),
# before imagesets/imageset.sh installs the rest.

set -eu

mkdir -p /etc/generic-worker /var/log/genericworker /usr/local/bin
if ! grep -q '^  staticSecret: ' /etc/generic-worker/runner.yml 2> /dev/null; then
  read -r -s -p "The worker's staticSecret: " secret
  echo
  (umask 077 && printf 'provider:\n  staticSecret: %s\n' "${secret}" > /etc/generic-worker/runner.yml)
fi

# The worker's signing key, only readable by root. Only created here, once:
# nothing recreates or fixes it later (see check-signing-key.sh).
key=/etc/generic-worker/ed25519_key
if ! [ -e "${key}" ] && ! [ -L "${key}" ]; then
  tmp="$(mktemp -d)"
  curl -fsSL -o "${tmp}/generic-worker" https://github.com/taskcluster/taskcluster/releases/latest/download/generic-worker-multiuser-darwin-arm64
  chmod 755 "${tmp}/generic-worker"
  (umask 077 && "${tmp}/generic-worker" new-ed25519-keypair --file "${key}")
  rm -rf "${tmp}"
fi
