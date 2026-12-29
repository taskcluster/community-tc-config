#!/usr/bin/env bash

# This file is managed in https://github.com/taskcluster/community-tc-config
# (misc/mac/run-generic-worker.sh), and installed on the macOS workers by imagesets/imageset.sh
# on every deployment. Don't change it on a worker, as the next deployment will
# overwrite it: change it in community-tc-config instead.

log() {
  echo "$(date '+%Y/%m/%d %H:%M:%S') $*"
}

log "Deleting files from purged users..."
find /private/var/folders/ -nouser -delete
log "Finished deleting files from purged users."

# ANE daemon should be disabled, but delete just in case
log "Clearing Apple Neural Engine model cache..."
rm -rf /Library/Caches/com.apple.aned
log "Finished clearing ANE cache."

# Spotlight should also be disabled, but delete just in case
log "Clearing Spotlight index..."
rm -rf /System/Volumes/Data/.Spotlight-V100
log "Finished clearing Spotlight index."

# Reset the Background Task Management (BTM) database, see:
#   * https://github.com/taskcluster/community-tc-config/issues/983
BTM_DIR=/var/db/com.apple.backgroundtaskmanagement
BTM_DB="${BTM_DIR}/BackgroundItems-v16.btm"
BTM_MAX_BYTES=2621440   # 2.5 MiB; the crash-loop has been observed around 4 MB
btm_size=0
[ -f "${BTM_DB}" ] && btm_size="$(stat -f%z "${BTM_DB}" 2>/dev/null || echo 0)"
if [ "${btm_size}" -ge "${BTM_MAX_BYTES}" ]; then
  log "BTM database is ${btm_size} bytes (>= ${BTM_MAX_BYTES}) - resetting (issue #983)..."
  rm -f "${BTM_DIR}"/BackgroundItems-v*.btm
  killall -9 backgroundtaskmanagementd 2>/dev/null || true
  log "Finished resetting BTM database."
fi

# Delete the wallpaper images of deleted users, see:
#   * https://github.com/taskcluster/taskcluster/issues/9750
#   * https://github.com/taskcluster/community-tc-config/issues/1088
# macOS keeps an ~8 MB image per user, and never deletes it. With a new user per
# task these reach many GB, and macOS copies them all to the Preboot volume after
# a boot, which stalls other disk writes for up to a second at a time.
WALLPAPERS_DIR=/private/var/db/Wallpapers
log "Deleting wallpaper images of deleted users..."
# list the images before the users, so that a user created meanwhile isn't
# mistaken for a deleted one
wallpapers="$(ls "${WALLPAPERS_DIR}" | grep -E '^[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}$')"
if user_guids="$(set -o pipefail; dscl . -list /Users GeneratedUID | awk '{print $2}')" && [ -n "${user_guids}" ]; then
  orphans="$(echo "${wallpapers}" | grep -vF "${user_guids}")"
  (cd "${WALLPAPERS_DIR}" && xargs rm -rf) <<< "${orphans}"
  log "Deleted the wallpaper images of $(grep -c . <<< "${orphans}") deleted users."
else
  log "Could not list users, so not deleting any wallpaper images."
fi

# setup.sh creates the signing key, once: never create or fix it here
log "Checking /etc/generic-worker and the signing key..."
if ! /usr/local/bin/check-signing-key.sh 2>&1; then
  log "Not starting the worker: /etc/generic-worker or its signing key isn't as expected (see above)"
  exit 1
fi

log "Changing to home directory..."
cd ~
log "Current directory: $(pwd)"

log "Starting worker..."
/usr/local/bin/start-worker /etc/generic-worker/runner.yml
log "Worker started"
