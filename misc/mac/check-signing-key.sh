#!/usr/bin/env bash

# This file is managed in https://github.com/taskcluster/community-tc-config
# (misc/mac/check-signing-key.sh), and installed on the macOS workers by imagesets/imageset.sh
# on every deployment. Don't change it on a worker, as the next deployment will
# overwrite it: change it in community-tc-config instead.
#
# Checks that /etc/generic-worker is a root:wheel directory that only root can
# write to, and that the worker's signing key in it is a regular file, owned by
# root and only readable by root (0600). Prints each problem and exits 1 if
# anything is wrong. Changes nothing: setup.sh creates the key, once.
#
# GW_DIR, ROOT_UID and ROOT_GID are only overridden for testing.

set -u

GW_DIR="${GW_DIR:-/etc/generic-worker}"
ROOT_UID="${ROOT_UID:-0}"
ROOT_GID="${ROOT_GID:-0}"
KEY="${GW_DIR}/ed25519_key"

status=0
problem() {
  echo "ERROR: $*" >&2
  status=1
}

if [ -L "${GW_DIR}" ] || ! [ -d "${GW_DIR}" ]; then
  problem "${GW_DIR} isn't a directory"
else
  read -r uid gid mode <<< "$(stat -f '%u %g %p' "${GW_DIR}")"
  if [ "${uid}" != "${ROOT_UID}" ] || [ "${gid}" != "${ROOT_GID}" ]; then
    problem "${GW_DIR} isn't owned by root:wheel"
  fi
  if (( 8#${mode} & 8#022 )); then
    problem "${GW_DIR} is writable by group or others"
  fi
fi

if ! [ -e "${KEY}" ] && ! [ -L "${KEY}" ]; then
  problem "${KEY} is missing"
elif [ -L "${KEY}" ] || ! [ -f "${KEY}" ]; then
  problem "${KEY} isn't a regular file"
else
  read -r uid mode <<< "$(stat -f '%u %p' "${KEY}")"
  if [ "${uid}" != "${ROOT_UID}" ]; then
    problem "${KEY} isn't owned by root"
  fi
  if (( (8#${mode} & 8#7777) != 8#600 )); then
    problem "${KEY} doesn't have mode 0600"
  fi
fi

exit "${status}"
