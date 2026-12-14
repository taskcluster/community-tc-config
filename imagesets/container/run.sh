#!/usr/bin/env bash
# Deploys image sets: run by imageset.sh (which see), in its container, with:
#
#   /work        a clone of this repository (upstream main, or with your
#                changes, for IMAGESET_LOCAL_CHANGES=true)
#   /state       progress for resuming, and your VPN bundle (encrypted to your
#                gpg key), kept between runs
#   /bridge      where open-url asks imageset.sh to open your browser
#   /host-gnupg  your gpg home (read-only)
#   /diagnostics what imageset.sh's diagnostic log has from the container
#
# The tools are the image's, and only see this container: they sign in during
# the run, through your browser (on the host).

set -eu
set -o pipefail

function retry {
  local n=0
  # 2^10 seconds is plenty
  local max=10
  until "$@"; do
    if [[ $n -ge $max ]]; then
      echo "Failed after $n attempts." >&2
      return 67
    fi
    n=$((n + 1))
    echo "Command $@ failed" >&2
    sleep_time=$((2 ** n))
    echo "Sleeping $sleep_time seconds..." >&2
    sleep $sleep_time
    echo "Attempt $n/$max:" >&2
  done
}

# Assigns pull request $1 to its author ($2), if you may (otherwise only warns).
# CODEOWNERS requests a review from taskcluster/community-tc-admins.
function assign-pr {
  if ! gh pr edit "${1}" --add-assignee "${2}" > /dev/null 2>&1; then
    echo "WARNING: couldn't assign ${1} to ${2}." >&2
  fi
}

# Errors that may well not happen again if the command is repeated (e.g. a
# dropped connection)
TRANSIENT_ERRORS='SSL|EOF|[Cc]onnection (aborted|reset|refused|timed out|closed)|RemoteDisconnected|[Tt]imed out|[Tt]imeout|Could not resolve|[Nn]ame or service not known|[Tt]emporary failure in name resolution|Max retries exceeded|TooManyRequests|[Tt]hrottl|InternalServerError|ServiceUnavailable|GatewayTimeout|BadGateway|HTTP 5[0-9][0-9]|error: 5[0-9][0-9]|remote end hung up|RPC failed|i/o timeout|TLS handshake|[Nn]o route to host|[Nn]etwork is unreachable'

# Runs a command, repeating it for about 6 minutes if it fails with a transient
# error (rather than any error, which retry repeats): only for commands that
# can be repeated, i.e. reads, or writes that are the same if repeated (e.g.
# pushing the same commit). The output of each attempt is passed on (so that
# you see it as it happens), so in $(...), only use it for commands that
# output nothing when they fail.
function retry-transient {
  local wait
  local status
  local errors
  errors="$(mktemp)"
  for wait in 5 10 20 40 60 60 60 60 60 ''; do
    status=0
    # Its errors are copied to the file, and its output is kept as it is (with
    # pipefail, the pipeline's status is the command's)
    { "$@" 2>&1 1>&3 3>&- | tee "${errors}" >&2 3>&-; } 3>&1 || status=$?
    if [ "${status}" == 0 ] || [ -z "${wait}" ] || ! grep -qE "${TRANSIENT_ERRORS}" "${errors}"; then
      rm -f "${errors}"
      return "${status}"
    fi
    echo "That looks like a transient error: trying again in ${wait}s..." >&2
    sleep "${wait}"
  done
}

# Sets MAC_SSH_OPTIONS, for ssh to the macOS workers as administrator.
# StrictHostKeyChecking, as SSH_ASKPASS would answer a host key prompt.
function mac-ssh-options {
  MAC_SSH_OPTIONS=(
    -F /dev/null
    -o ConnectTimeout=10
    -o NumberOfPasswordPrompts=1
    -o PubkeyAuthentication=no
    -o PreferredAuthentications=keyboard-interactive,password
    -o StrictHostKeyChecking=yes
    -o CheckHostIP=no
    -o "UserKnownHostsFile=\"${IMAGESETS_DIR}/mac_known_hosts\""
    -o GlobalKnownHostsFile=/dev/null
    -o UpdateHostKeys=no
  )
}

# Run a command on a macOS worker as administrator. stdin isn't passed to the
# command, unless MAC_SSH_STDIN=true.
function mac-ssh {
  local host="${1}"
  shift
  local password_var="MAC_PASSWORD_$(mac-name "${host}")"
  local ssh_options
  mac-ssh-options
  ssh_options=("${MAC_SSH_OPTIONS[@]}")
  "${MAC_SSH_STDIN:-false}" || ssh_options+=(-n)
  MAC_SSH_PASSWORD="${!password_var}" SSH_ASKPASS="${PREP_DIR}/mac-askpass" SSH_ASKPASS_REQUIRE=force \
    ssh "${ssh_options[@]}" "administrator@${host}" "$@"
}

function mac-name {
  local name="${1%%.*}"
  echo "${name//-/_}"
}

function read-mac-passwords {
  local host
  local entry
  for host in "$@"; do
    entry="$(read-pass "mdc1/generic-worker-ci/${host%%.*}")"
    printf -v "MAC_PASSWORD_$(mac-name "${host}")" '%s' "${entry##*$'\n'}"
  done
  printf '#!/bin/sh\nprintf "%%s\\n" "${MAC_SSH_PASSWORD}"\n' > "${PREP_DIR}/mac-askpass"
  chmod 700 "${PREP_DIR}/mac-askpass"
}

# Files in misc/mac that are installed on the macOS workers, before updating
# them, as <file>:<path on the worker>:<mode>[:<owner>] (root by default). They are only maintained in this
# repository, so that the workers don't drift from it.
MAC_FILES=(
  update.sh:/var/root/update.sh:755
  configure.sh:/var/root/configure.sh:755
  install-macos-updates.sh:/var/root/install-macos-updates.sh:755
  worker.sh:/var/root/worker.sh:755
  run-generic-worker.sh:/usr/local/bin/run-generic-worker.sh:755
  check-signing-key.sh:/usr/local/bin/check-signing-key.sh:755
  com.mozilla.genericworker.plist:/Library/LaunchDaemons/com.mozilla.genericworker.plist:644
  runner.yml:/etc/generic-worker/runner.yml:600
  authorized_keys:/Users/administrator/.ssh/authorized_keys:600:administrator
)

# Install MAC_FILES on a macOS worker, with a script that runs on the worker as
# root. In runner.yml, @WORKER_ID@ is replaced with the worker's hostname,
# @PUBLIC_IP@ with its public IP address, @STATIC_SECRET@ with the
# staticSecret in its existing runner.yml (so the secret never leaves the
# worker), and @MISC_MAC_COMMIT@ with MISC_MAC_COMMIT (see
# misc-mac-commit). Each file is written to a new file that is renamed
# into place, so that a running script isn't modified.
function install-mac-files {
  local host="${1}"
  local entry file dest mode owner
  # Before the pipeline, where a missing file wouldn't stop it
  for entry in "${MAC_FILES[@]}"; do
    IFS=: read -r file dest mode owner <<< "${entry}"
    if ! [ -f "${IMAGESETS_DIR}/../misc/mac/${file}" ]; then
      echo "misc/mac/${file} is missing" >&2
      return 1
    fi
  done
  {
    cat << 'EOF'
set -eu
# Not readable by others while being written, as runner.yml has a secret
umask 077
# Replace the placeholders, other than in comments (which mention them), with
# string operations, as the secret may contain any character
function replace_placeholders {
  awk '
    function replace(placeholder, value) {
      while ((i = index($0, placeholder)) > 0) {
        $0 = substr($0, 1, i - 1) value substr($0, i + length(placeholder))
      }
    }
    !/^ *#/ {
      replace("@WORKER_ID@", ENVIRON["WORKER_ID"])
      replace("@PUBLIC_IP@", ENVIRON["PUBLIC_IP"])
      replace("@STATIC_SECRET@", ENVIRON["STATIC_SECRET"])
      replace("@MISC_MAC_COMMIT@", ENVIRON["MISC_MAC_COMMIT"])
    }
    { print }
  '
}
STATIC_SECRET="$(sed -n 's/^  staticSecret: //p' /etc/generic-worker/runner.yml)"
[ -n "${STATIC_SECRET}" ] || { echo "No staticSecret in /etc/generic-worker/runner.yml" >&2; exit 1; }
export STATIC_SECRET
# If the public IP address can't be determined, keep the existing one
PUBLIC_IP="$(curl -fsS --max-time 10 https://checkip.amazonaws.com || true)"
if ! [[ "${PUBLIC_IP}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  PUBLIC_IP="$(sed -n 's/^  publicIP: "\(.*\)"$/\1/p' /etc/generic-worker/runner.yml)"
  echo "WARNING: Couldn't determine the public IP address; keeping ${PUBLIC_IP}" >&2
fi
export PUBLIC_IP
EOF
    echo "export WORKER_ID='${host%%.*}'"
    echo "export MISC_MAC_COMMIT='${MISC_MAC_COMMIT}'"
    for entry in "${MAC_FILES[@]}"; do
      IFS=: read -r file dest mode owner <<< "${entry}"
      if [ -n "${owner}" ]; then
        echo "install -d -o ${owner} -g staff -m 700 '$(dirname "${dest}")'"
      fi
      echo "base64 -d << 'END_OF_BASE64' | replace_placeholders > '${dest}.new'"
      base64 < "${IMAGESETS_DIR}/../misc/mac/${file}"
      echo 'END_OF_BASE64'
      if [ -n "${owner}" ]; then
        echo "chown ${owner}:staff '${dest}.new'"
      else
        echo "chown root:wheel '${dest}.new'"
      fi
      echo "chmod ${mode} '${dest}.new'"
      echo "if cmp -s '${dest}.new' '${dest}'; then rm '${dest}.new'; echo '${host%%.*}: ${dest} is up to date'; else mv -f '${dest}.new' '${dest}'; echo '${host%%.*}: updated ${dest}'; fi"
    done
  } | MAC_SSH_STDIN=true mac-ssh "${host}" sudo -n bash -s
}

# Workers may be rebooting
MAC_SSH_ATTEMPTS=10
MAC_SSH_RETRY_INTERVAL=30

# Succeeds if ssh output shows an error that retrying won't fix
function mac-ssh-permanent-error {
  [[ "${1}" =~ "Could not resolve hostname"|"Host key verification failed"|"Permission denied" ]]
}

# Retries a command (with the host as its first argument) while ssh can't connect
function retry-mac {
  local host="${2}"
  local attempt
  local status
  local output
  for attempt in $(seq "${MAC_SSH_ATTEMPTS}"); do
    status=0
    "$@" || status=$?
    if [ "${status}" != 255 ] || [ "${attempt}" == "${MAC_SSH_ATTEMPTS}" ]; then
      return "${status}"
    fi
    output="$(mac-ssh "${host}" true 2>&1)" || true
    if mac-ssh-permanent-error "${output}"; then
      echo "ssh to ${host} failed: ${output}" >&2
      return "${status}"
    fi
    echo "Couldn't connect to ${host} (it may be rebooting), retrying in ${MAC_SSH_RETRY_INTERVAL} seconds (attempt ${attempt}/${MAC_SSH_ATTEMPTS} failed)..." >&2
    sleep "${MAC_SSH_RETRY_INTERVAL}"
  done
}

# Records, for the diagnostic log, how the container resolves and routes to a
# macOS worker that it couldn't reach through its VPN connection
function vpn-network-diagnostics {
  local host="${1}"
  local server
  [ -n "${IMAGESET_DIAGNOSTICS_DIR:-}" ] || return 0
  mkdir -p "${IMAGESET_DIAGNOSTICS_DIR}/logs"
  {
    echo "===== $(date -u +%H:%M:%S) ${host}"
    echo "--- /etc/resolv.conf"
    cat /etc/resolv.conf
    echo "--- ip addr"
    ip addr
    echo "--- ip route"
    ip route
    echo "--- getent ahosts ${host}"
    timeout 30 getent ahosts "${host}" || echo "exit status $?"
    for server in $(awk '$1 == "nameserver" { print $2 }' /etc/resolv.conf); do
      echo "--- ip route get ${server}"
      ip route get "${server}" || true
      echo "--- dig @${server} ${host} (udp)"
      dig +time=3 +tries=2 "@${server}" "${host}" || echo "exit status $?"
      echo "--- dig @${server} ${host} (tcp)"
      dig +tcp +time=3 +tries=1 "@${server}" "${host}" || echo "exit status $?"
      echo "--- dig @${server} mozilla.com (udp)"
      dig +short +time=3 +tries=1 "@${server}" mozilla.com || echo "exit status $?"
    done
  } >> "${IMAGESET_DIAGNOSTICS_DIR}/logs/vpn-network.log" 2>&1 || true
}

# Fail early if any macOS worker can't be reached over ssh, or administrator
# doesn't have passwordless sudo, rather than discovering it after all the
# other (lengthy) steps have run.
function check-mac-connectivity {
  local host
  local output
  local failed=false
  local attempt
  local status
  for host in "$@"; do
    for attempt in $(seq "${MAC_SSH_ATTEMPTS}"); do
      status=0
      output="$(mac-ssh "${host}" sudo -n echo hello 2>&1)" || status=$?
      if [ "${status}" != 255 ] || [ "${attempt}" == "${MAC_SSH_ATTEMPTS}" ] || mac-ssh-permanent-error "${output}"; then
        break
      fi
      echo "Couldn't connect to ${host} (it may be rebooting), retrying in ${MAC_SSH_RETRY_INTERVAL} seconds (attempt ${attempt}/${MAC_SSH_ATTEMPTS} failed): ${output}" >&2
      sleep "${MAC_SSH_RETRY_INTERVAL}"
    done
    if [ "${status}" != 0 ] || [ "${output}" != "hello" ]; then
      echo "Cannot ssh to administrator@${host} and run sudo: ${output}" >&2
      if [ "${status}" == 255 ] && "${VPN_CONNECTED}"; then
        vpn-network-diagnostics "${host}"
      fi
      if [[ "${output}" == *"Could not resolve hostname"* ]] && "${VPN_CONNECTED}"; then
        echo "The VPN is connected, but its DNS servers didn't resolve ${host}: please share the diagnostic log (it has the container's DNS settings and lookups, in logs/vpn-network.log)." >&2
      elif [ "${status}" == 255 ] && ! [[ "${output}" =~ "Host key verification failed"|"Permission denied" ]]; then
        echo "The VPN is connected, but ${host} can't be reached through it: it may be rebooting, or you may not be in the vpn_releng group, which you request in a bug in Infrastructure & Operations :: Corporate VPN: ACL requests, at https://bugzilla.mozilla.org." >&2
      fi
      if [[ "${output}" == *"Host key verification failed"* ]]; then
        echo "The host key of ${host} isn't in ${IMAGESETS_DIR}/mac_known_hosts: if the worker was reinstalled, update it (ssh-keyscan -t ed25519 <host>)." >&2
      fi
      if [[ "${output}" == *"Permission denied"* ]]; then
        echo "The administrator password of ${host} in the password store (mdc1/generic-worker-ci/${host%%.*}) was rejected: it may need updating." >&2
      fi
      failed=true
    fi
  done
  if "${failed}"; then
    echo "Fix the above, or rerun with DEPLOY_MACS=false to skip the macOS workers." >&2
    return 1
  fi
}


function read-pass {
  local entry="${1}"
  if ! with-gpg pass show "${entry}"; then
    echo "Couldn't decrypt ${entry} from the password store. Check that your gpg key is one that the password store is encrypted to (see ${PASSWORD_STORE_DIR}/.gpg-id)." >&2
    return 1
  fi
}

# The fingerprint of the gpg key that commits are signed with, and the password
# store decrypted with: user.signingkey, or else the key of user.email
function find-gpg-key {
  local key
  local fprs
  key="${IMAGESET_GIT_SIGNINGKEY%!}"
  key="${key:-<${IMAGESET_GIT_EMAIL}>}"
  # Keys that can sign and encrypt (uppercase capabilities are the usable ones)
  fprs="$(GNUPGHOME="${HOST_GNUPGHOME}" gpg --batch --with-colons --list-secret-keys -- "${key}" 2> /dev/null |
    awk -F: '$1 == "sec" && $12 ~ /S/ && $12 ~ /E/ { sec = 1; next } sec && $1 == "fpr" { print $10 } { sec = 0 }')" || true
  case "$(printf '%s' "${fprs}" | grep -c .)" in
    1) echo "${fprs}" ;;
    0)
      if [[ "${key}" == ssh-* || "${key}" == */* || "${key}" == *.pub ]]; then
        echo "Your user.signingkey (${key}) is an ssh key, but imageset.sh signs commits with a gpg key (which also decrypts the password store): set user.signingkey to its fingerprint, or give the email of your gpg key next." >&2
      else
        echo "No usable gpg secret key (that can sign and encrypt) matches ${key}: set user.signingkey to the fingerprint of yours (git config --global user.signingkey <fingerprint>). Commits are always signed with it." >&2
      fi
      return 1
      ;;
    *)
      echo "Several gpg secret keys match ${key}: set user.signingkey to the fingerprint of the one to use (git config --global user.signingkey <fingerprint>)." >&2
      return 1
      ;;
  esac
}

# gpg (for the password store, and signing commits) uses an agent of its own,
# with a copy of the key (IMAGESET_GPG_KEY), from your gpg home
# (HOST_GNUPGHOME, a copy of the read-only /host-gnupg). The agent caches nothing, so nothing
# can use the key through its socket. Instead, the passphrase is asked for at
# the start, kept in GPG_PASSPHRASE (not exported), and given only to the
# commands that need it, by with-gpg. gpg, on PATH, is a wrapper that reads it
# from there, or fails (rather than prompts) if it can't.
function setup-gpg {
  local real_gpg
  local bin="${PREP_DIR}/bin"
  local name
  local grip
  local type
  local protection
  local protected=false
  local found=false
  unset GPG_PASSPHRASE
  real_gpg="$(command -v gpg)"
  # Short, as the agent's socket path is limited to about 100 characters
  RUN_GNUPGHOME="$(mktemp -d /tmp/imageset-gnupg.XXXXXXXX)"
  export GNUPGHOME="${RUN_GNUPGHOME}"
  printf 'default-cache-ttl 0\nmax-cache-ttl 0\nallow-loopback-pinentry\nno-allow-external-cache\ndisable-scdaemon\npinentry-program %s\n' "$(type -P false)" > "${GNUPGHOME}/gpg-agent.conf"
  GNUPGHOME="${HOST_GNUPGHOME}" "${real_gpg}" --batch --export "${IMAGESET_GPG_KEY}" |
    "${real_gpg}" --batch --quiet --import
  # The private key files are encrypted with the passphrase
  mkdir -p -m 700 "${GNUPGHOME}/private-keys-v1.d"
  for grip in $(GNUPGHOME="${HOST_GNUPGHOME}" "${real_gpg}" --batch --with-colons --with-keygrip --list-secret-keys "${IMAGESET_GPG_KEY}" | awk -F: '$1 == "grp" { print $10 }'); do
    if [ -f "${HOST_GNUPGHOME}/private-keys-v1.d/${grip}.key" ]; then
      cp "${HOST_GNUPGHOME}/private-keys-v1.d/${grip}.key" "${GNUPGHOME}/private-keys-v1.d/"
    fi
  done
  while read -r grip type protection; do
    found=true
    if [ "${type}" == T ]; then
      echo "Your gpg key ${IMAGESET_GPG_KEY} is on a smartcard, which imageset.sh doesn't support." >&2
      return 1
    fi
    if [ "${protection}" == P ]; then
      protected=true
    fi
  done < <(gpg-connect-agent 'KEYINFO --list' /bye | awk '$1 == "S" && $2 == "KEYINFO" { print $3, $4, $8 }')
  if ! "${found}"; then
    echo "No private key of ${IMAGESET_GPG_KEY} in ${IMAGESET_GNUPG_HOME_ON_HOST}/private-keys-v1.d" >&2
    return 1
  fi

  mkdir -p "${bin}"
  for name in gpg gpg2; do
    cat > "${bin}/${name}" << EOF
#!/bin/sh
# With the passphrase from imageset.sh's with-gpg, if the key has one (in a
# subshell, as a redirection error exits dash)
if ( : <&7 ) 2> /dev/null; then
  exec '${real_gpg}' --batch --pinentry-mode loopback --passphrase-fd 7 "\$@"
fi
exec '${real_gpg}' --batch --pinentry-mode error "\$@"
EOF
    chmod 755 "${bin}/${name}"
  done
  export PATH="${bin}:${PATH}"

  stop-host-gnupg
  if "${protected}"; then
    read-gpg-passphrase
    # For the Python scripts, as subprocess closes other file descriptors
    export IMAGESET_GPG_PASSPHRASE_FD=7
  elif ! check-gpg-key; then
    echo "Your gpg key ${IMAGESET_GPG_KEY} can't sign and decrypt." >&2
    return 1
  fi
}

function stop-gpg {
  if [ -n "${RUN_GNUPGHOME}" ]; then
    GNUPGHOME="${RUN_GNUPGHOME}" gpgconf --kill gpg-agent 2> /dev/null || true
    rm -rf "${RUN_GNUPGHOME}"
  fi
}

# The user ID of IMAGESET_GPG_KEY with your commit email, or else its primary one
function key-uid {
  # awk reads all of gpg's output, which pipefail would otherwise fail on
  gpg --with-colons --list-keys "${IMAGESET_GPG_KEY}" |
    awk -F: -v email="<${IMAGESET_GIT_EMAIL}>" '$1 == "uid" { if (!first) first = $10; if (index($10, email)) found = $10 } END { print (found ? found : first) }'
}

function read-gpg-passphrase {
  local uid
  uid="$(key-uid)"
  if ! [ -t 0 ]; then
    echo "imageset.sh needs a terminal, to ask for the passphrase of your gpg key." >&2
    return 1
  fi
  while true; do
    IFS= read -r -s -p "Passphrase for your gpg key ${IMAGESET_GPG_KEY} (${uid}): " GPG_PASSPHRASE
    echo
    if with-gpg check-gpg-key 2> /dev/null; then
      return
    fi
    echo "That passphrase was rejected. Try again (or press Ctrl-C to stop)." >&2
  done
}

# Signs, and decrypts a message encrypted to, IMAGESET_GPG_KEY. One gpg at a
# time, as each reads a line of with-gpg's passphrase.
function check-gpg-key {
  local message
  message="$(echo imageset | gpg --quiet --trust-model always --armor --encrypt --recipient "${IMAGESET_GPG_KEY}")" &&
    [ "$(printf '%s\n' "${message}" | gpg --quiet --decrypt)" == imageset ] &&
    echo imageset | gpg --quiet --local-user "${IMAGESET_GPG_KEY}" --detach-sign > /dev/null
}

# Runs a command with the gpg passphrase (if the key has one) on file
# descriptor 7, for the gpg wrapper of setup-gpg
function with-gpg {
  if [ -z "${GPG_PASSPHRASE-}" ]; then
    "$@"
    return
  fi
  "$@" 7< <(gpg-passphrase-lines)
}

# A line for each gpg that reads it
function gpg-passphrase-lines {
  local i
  for ((i = 0; i < 1000; i++)); do
    printf '%s\n' "${GPG_PASSPHRASE}"
  done
}

# Fails unless each commit of a range is signed with IMAGESET_GPG_KEY
function check-signed {
  local commit
  local status
  for commit in $(git rev-list "${1}"); do
    status="$(git verify-commit --raw "${commit}" 2>&1 || true)"
    # The last field of VALIDSIG is the primary key's fingerprint
    if ! printf '%s\n' "${status}" | grep -q "^\[GNUPG:\] VALIDSIG .* ${IMAGESET_GPG_KEY}\$"; then
      echo "Commit ${commit} isn't signed with ${IMAGESET_GPG_KEY}: not pushing it." >&2
      return 1
    fi
  done
}

# gpg needs a passphrase only from with-gpg, so can't prompt. ssh keys aren't
# needed (git uses HTTPS, and ssh to the macOS workers uses passwords), so
# fail rather than prompt for a passphrase.
function disable-ssh-keys {
  local bin="${PREP_DIR}/bin"
  mkdir -p "${bin}"
  printf '#!/bin/sh\necho "imageset.sh: ssh keys are disabled" >&2\nexit 1\n' > "${bin}/ssh-for-git"
  chmod 755 "${bin}/ssh-for-git"
  export GIT_SSH_COMMAND="${bin}/ssh-for-git"
  unset SSH_AUTH_SOCK
}

function clone-password-store {
  export PASSWORD_STORE_DIR="${PREP_DIR}/password-store"
  echo "Cloning the password store from ${IMAGESET_PASSWORD_STORE_URL}..."
  retry-transient fresh-clone "${IMAGESET_PASSWORD_STORE_URL}" "${PASSWORD_STORE_DIR}"
}

# Without what a failed clone left behind, so that it can be repeated
function fresh-clone {
  rm -rf "${2}"
  git clone --quiet --depth 1 "${1}" "${2}"
}

function filter-aws-login {
  local line
  local code=false
  while IFS= read -r line; do
    case "${line}" in
      "" | "Attempting to open your default browser." | "If the browser does not open"* | https://*) ;;
      "Then enter the code:") code=true ;;
      *)
        if "${code}"; then
          echo "The page should show the code ${line}."
          code=false
        else
          echo "${line}"
        fi
        ;;
    esac
  done
}

function login-aws {
  local account
  export AWS_PROFILE=community-tc-workers
  cat > "${AWS_CONFIG_FILE}" << EOF
[sso-session community-tc-imagesets]
sso_start_url = https://mozilla-cloudservices.awsapps.com/start
sso_region = us-west-2
sso_registration_scopes = sso:account:access

[profile ${AWS_PROFILE}]
sso_session = community-tc-imagesets
sso_account_id = ${AWS_ACCOUNT_ID}
sso_role_name = AdministratorAccess
region = us-east-1
EOF
  echo "Signing in to AWS account moz-fx-tc-community-workers (${AWS_ACCOUNT_ID}) with Mozilla's AWS SSO..."
  # A device code, as the browser (on the host) can't reach a callback server
  # in the container on a random port. Its instructions are only needed if the
  # browser can't be opened (open-url says what it opened).
  if "${IMAGESET_HOST_BROWSER}"; then
    aws sso login --sso-session community-tc-imagesets --use-device-code 2>&1 | filter-aws-login
  else
    aws sso login --sso-session community-tc-imagesets --use-device-code --no-browser
  fi
  if ! account="$(retry-transient aws sts get-caller-identity --query Account --output text)"; then
    echo "You don't have the AdministratorAccess role on the AWS account moz-fx-tc-community-workers (${AWS_ACCOUNT_ID}): request membership of the cloudservices_aws_taskcluster_devs access group at https://people.mozilla.org" >&2
    return 1
  fi
  if [ "${account}" != "${AWS_ACCOUNT_ID}" ]; then
    echo "AWS credentials are for account ${account}, rather than moz-fx-tc-community-workers (${AWS_ACCOUNT_ID})." >&2
    return 1
  fi
}

# Rebases the commits onto upstream main, which they must be signed on
function rebase-on-main {
  if ! with-gpg git pull --quiet --rebase --autostash "${OFFICIAL_GIT_REPO}" main; then
    git rebase --abort 2> /dev/null || true
    return 1
  fi
  # Exits, rather than returns, as retry runs this as a condition (where set -e
  # is off), and retrying wouldn't help
  if ! check-signed FETCH_HEAD..HEAD; then
    exit 1
  fi
}

function push-to-main {
  rebase-on-main || return 1
  git push "${OFFICIAL_GIT_REPO}" HEAD:refs/heads/main
}

# Publishes the commits of a step to community-tc-config: pushes them to main,
# or if you can't (see preflight.py), opens a pull request (from a branch, or
# from your fork), and waits for it to be merged, so that what is then
# deployed is on main
function publish-changes {
  local step="${1}"
  retry-transient git fetch --quiet "${OFFICIAL_GIT_REPO}" main
  if [ -z "$(git rev-list FETCH_HEAD..HEAD)" ]; then
    return
  fi
  case "${COMMUNITY_TC_CONFIG_PUBLISH:-main}" in
    main) retry push-to-main ;;
    *)
      retry rebase-on-main
      pull-request "${step}"
      ;;
  esac
}

function pull-request {
  local step="${1}"
  # The same for a rerun of the step, so that it updates the same pull request
  local branch="imageset-${IMAGESET_TARGET}-${step// /-}"
  local login
  local owner
  local remote
  local url
  local title
  local state
  local attempt
  local method
  local created=false
  login="$(retry-transient gh api user --jq .login)"
  if [ "${COMMUNITY_TC_CONFIG_PUBLISH}" == fork ]; then
    owner="${login}"
    # Nothing, if it exists already
    retry-transient gh repo fork taskcluster/community-tc-config --clone=false --default-branch-only > /dev/null 2>&1 || true
  else
    owner=taskcluster
  fi
  remote="https://github.com/${owner}/community-tc-config"
  # A new fork may take a moment to appear
  retry git push --quiet --force "${remote}" "HEAD:refs/heads/${branch}"
  if [ "$(git rev-list --count FETCH_HEAD..HEAD)" == 1 ]; then
    title="$(git log -1 --format=%s)"
  else
    title="imageset.sh ${IMAGESET_TARGET}: ${step}"
  fi
  # Creating it isn't simply repeated (it may have been created, if creating it
  # failed), but whether it exists is checked again
  for attempt in 1 2 3 4 5; do
    url="$(retry-transient gh pr list --repo taskcluster/community-tc-config --head "${branch}" --state open \
      --json url,headRepositoryOwner --jq "[.[] | select(.headRepositoryOwner.login == \"${owner}\") | .url][0] // empty")"
    if [ -n "${url}" ]; then
      break
    fi
    if url="$(gh pr create --repo taskcluster/community-tc-config --base main --head "${owner}:${branch}" --title "${title}" \
      --body "$(printf 'Opened by `imageset.sh %s` (step: %s), which waits for it to be merged.\n\n%s\n' \
        "${IMAGESET_TARGET}" "${step}" "$(git log --format='* %s' FETCH_HEAD..HEAD)")")"; then
      created=true
      break
    fi
    echo "Opening the pull request failed: checking whether it was opened anyway, before trying again..." >&2
    sleep 30
  done
  if [ -z "${url}" ]; then
    echo "Couldn't open a pull request for ${owner}:${branch}." >&2
    return 1
  fi
  echo "Opened ${url} (you can't push to main)."
  if "${created}"; then
    assign-pr "${url}" "${login}"
  fi
  # So that it is merged as soon as it is approved, if you may (with a merge
  # method that the repository allows)
  method="$(retry-transient gh api repos/taskcluster/community-tc-config \
    --jq 'if .allow_merge_commit then "merge" elif .allow_squash_merge then "squash" else "rebase" end' 2> /dev/null || echo merge)"
  if gh pr merge --auto "--${method}" "${url}" > /dev/null 2>&1; then
    echo "Enabled auto-merge on it, so it is merged once it is approved."
  else
    echo "Couldn't enable auto-merge on it (e.g. you may not merge its pull requests), so it needs merging by hand once it is approved."
  fi
  echo "Waiting for someone to approve it, and for it to be merged..."
  while true; do
    state="$(gh pr view "${url}" --json state --jq .state 2> /dev/null || echo UNKNOWN)"
    case "${state}" in
      MERGED) break ;;
      CLOSED)
        echo "${url} was closed without being merged." >&2
        return 1
        ;;
    esac
    sleep 60
  done
  echo "${url} was merged."
  retry-transient git fetch --quiet "${OFFICIAL_GIT_REPO}" main
  # Keeping uncommitted changes (IMAGESET_LOCAL_CHANGES=true's), which the
  # rest of the run uses
  local stashed=false
  if [ -n "$(git status --porcelain)" ]; then
    git stash push --quiet --include-untracked
    stashed=true
  fi
  git reset --quiet --hard FETCH_HEAD
  if "${stashed}" && ! git stash pop --quiet; then
    echo "Couldn't keep your local changes, after ${url} was merged: they conflict with main's (they are in git stash, in ${IMAGESETS_DIR}/..)." >&2
    return 1
  fi
}

function step-done {
  grep -qxF "${1}" "${STEPS_FILE}" 2> /dev/null
}

# Runs a step, unless resuming a previous run that completed it
function run-step {
  local step="${1}"
  shift
  if step-done "${step}"; then
    echo "Skipping ${step}: completed by a previous run"
    return
  fi
  CURRENT_STEP="${step}"
  "$@"
  echo "${step}" >> "${STEPS_FILE}"
  CURRENT_STEP=''
}

function update-offerings {
  echo "Updating EC2 instance types..."
  retry-transient misc/update-ec2-instance-types.sh
  git add 'config/ec2-instance-type-offerings'
  git diff --cached --quiet || with-gpg git commit -m "Ran script misc/update-ec2-instance-types.sh"

  echo "Updating Azure VM sizes..."
  retry-transient misc/update-azure-vm-sizes.sh
  git add 'config/azure-vm-size-offerings'
  git diff --cached --quiet || with-gpg git commit -m "Ran script misc/update-azure-vm-sizes.sh"

  echo "Updating GCE machine types..."
  retry-transient misc/update-gce-machine-types.sh
  git add 'config/gce-machine-type-offerings.json'
  git diff --cached --quiet || with-gpg git commit -m "Ran script misc/update-gce-machine-types.sh"

  publish-changes offerings
  retry with-gpg tc-admin apply
}

function update-mac {
  local host="${1}"
  local updates="" status=0 boot_time
  retry-mac install-mac-files "${host}"
  retry-mac mac-ssh "${host}" sudo -n /var/root/configure.sh
  if "${UPDATE_MACOS}"; then
    if ! updates="$(retry-mac macos-updates-step "${host}" list)"; then
      echo "${host%%.*}: couldn't list its macOS updates (see above)" >&2
      return 1
    fi
    if [ -z "${updates}" ]; then
      echo "${host%%.*}: no macOS updates to install"
    fi
  fi
  # So that stopping the worker doesn't stop a task
  drain-macos-worker "${host}" || return 1
  if [ -n "${updates}" ]; then
    install-macos-updates "${host}" "${updates}" || status=$?
  fi
  boot_time="$(retry-mac mac-ssh "${host}" sysctl -n kern.boottime)"
  # Updates the worker, and starts it: generic-worker creates its next task
  # user, sets up automatic login for it, and restarts the Mac. The lock stops a
  # retry from running alongside an interrupted run.
  retry-mac mac-ssh "${host}" sudo -n lockf -t 900 /var/run/com.mozilla.genericworker.update.lock /var/root/update.sh || return 1
  # update.sh only says when something is wrong
  echo "${host%%.*}: updated the worker to the latest Taskcluster release ($(gh api repos/taskcluster/taskcluster/releases/latest --jq .tag_name 2> /dev/null || echo latest)), and started it"
  wait-for-macos-worker "${host}" "${boot_time}" || return 1
  return "${status}"
}

# How long to wait for a macOS worker to finish its task, before stopping it
MACOS_DRAIN_TIMEOUT=$((4 * 60 * 60))
# How long to wait for a macOS worker to install its updates and restart
MACOS_UPDATE_TIMEOUT=$((3 * 60 * 60))
# How many times to try to install a macOS worker's updates: an attempt can
# fail (e.g. "Failed to queue update and restart"), and then works after the
# restart
MACOS_UPDATE_ATTEMPTS=3
# How long to wait for a macOS worker to restart, once update.sh has started it
MACOS_RESTART_TIMEOUT=$((15 * 60))
# How long to wait, after that, for its next task user to log in and for its
# worker to be ready (the MDM check-in at each new user's first login takes
# minutes: see community-tc-config#1043)
MACOS_WORKER_READY_TIMEOUT=$((30 * 60))

# Runs a step of misc/mac/install-macos-updates.sh on a macOS worker
function macos-updates-step {
  local host="${1}"
  shift
  mac-ssh "${host}" sudo -n /var/root/install-macos-updates.sh "$@"
}

# Prints a macOS worker's state (see misc/mac/worker.sh)
function macos-worker-status {
  mac-ssh "${1}" sudo -n /var/root/worker.sh status 2> /dev/null
}

# Asks a macOS worker's generic-worker to stop claiming tasks, and waits for it
# to exit once its task (if any) has finished
function drain-macos-worker {
  local host="${1}"
  local deadline=$((SECONDS + MACOS_DRAIN_TIMEOUT))
  echo "${host%%.*}: waiting for its worker to finish its task, if it has one, and stop"
  retry-mac mac-ssh "${host}" sudo -n /var/root/worker.sh drain
  until [ "$(macos-worker-status "${host}")" == stopped ]; do
    if [ "${SECONDS}" -ge "${deadline}" ]; then
      echo "${host%%.*}'s worker hasn't stopped after $((MACOS_DRAIN_TIMEOUT / 60)) minutes. It doesn't claim tasks any more: restart it, or the Mac, once its task has finished" >&2
      return 1
    fi
    sleep 10
  done
}

# Waits for a macOS worker to restart (for its boot time to change)
function wait-for-mac-restart {
  local host="${1}"
  local boot_time="${2}"
  local timeout="${3}"
  local deadline=$((SECONDS + timeout))
  local now="${boot_time}"
  local unreachable=""
  while [ "${now}" == "${boot_time}" ]; do
    if [ "${SECONDS}" -ge "${deadline}" ]; then
      if [ -n "${unreachable}" ]; then
        echo "${host%%.*} couldn't be reached to see whether it has restarted, after $((timeout / 60)) minutes: ${unreachable}" >&2
      else
        echo "${host%%.*} hasn't restarted after $((timeout / 60)) minutes" >&2
      fi
      return 1
    fi
    sleep 60
    if now="$(mac-ssh "${host}" sysctl -n kern.boottime 2> /dev/null)"; then
      unreachable=""
    else
      unreachable="$(mac-ssh "${host}" true 2>&1 | tail -1)" || true
      now="${boot_time}"
    fi
  done
}

# Installs a macOS worker's updates (see misc/mac/install-macos-updates.sh), with
# its worker stopped. update.sh then starts the worker.
function install-macos-updates {
  local host="${1}"
  local updates="${2}"
  local status=0
  echo "${host%%.*}: macOS updates to install:"
  echo "${updates}" | sed 's/^/  /'
  retry-mac macos-updates-step "${host}" prepare && install-macos-updates-attempts "${host}" "${updates}" || status=$?
  # Whether or not they were installed
  retry-mac macos-updates-step "${host}" restore || status=1
  return "${status}"
}

# Installs a macOS worker's updates, trying again if it isn't on the new
# version of macOS after its restart
function install-macos-updates-attempts {
  local host="${1}"
  local updates="${2}"
  local password_var="MAC_PASSWORD_$(mac-name "${host}")"
  local attempt boot_time version expected
  # e.g. "macOS Tahoe 26.7.3 26.7.3" (title, version)
  expected="$(awk '/^macOS / { print $NF; exit }' <<< "${updates}")"
  for attempt in $(seq "${MACOS_UPDATE_ATTEMPTS}"); do
    boot_time="$(retry-mac mac-ssh "${host}" sysctl -n kern.boottime)"
    echo "${host%%.*}: installing its macOS updates, and restarting (this can take an hour)"
    # Not retried, as it may have started installing them. The password is
    # for installing macOS updates, which needs a volume owner's.
    if ! printf '%s\n' "${!password_var}" | MAC_SSH_STDIN=true macos-updates-step "${host}" install; then
      echo "${host%%.*}: install-macos-updates.sh install failed (see above)" >&2
      return 1
    fi
    if ! wait-for-mac-restart "${host}" "${boot_time}" "${MACOS_UPDATE_TIMEOUT}"; then
      echo "${host%%.*}: see /var/log/install-macos-updates.log on it" >&2
      return 1
    fi
    version="$(retry-mac mac-ssh "${host}" sw_vers -productVersion)"
    if [ -z "${expected}" ] || [ "${version}" == "${expected}" ]; then
      echo "${host%%.*}: restarted, now on macOS ${version}"
      return
    fi
    echo "${host%%.*}: restarted, but is still on macOS ${version}, not ${expected}. The end of /var/log/install-macos-updates.log on it:" >&2
    retry-mac mac-ssh "${host}" sudo -n cat /var/log/install-macos-updates.log | grep -v '^Downloading: ' | tail -5 | sed 's/^/  /' >&2 || true
    if [ "${attempt}" != "${MACOS_UPDATE_ATTEMPTS}" ]; then
      echo "${host%%.*}: trying again" >&2
    fi
  done
  echo "${host%%.*}: couldn't install its macOS updates after ${MACOS_UPDATE_ATTEMPTS} attempts" >&2
  return 1
}

# Waits for a macOS worker to restart (generic-worker restarts it after update.sh
# starts it, to log in its next task user), and then for its worker to be ready
# for tasks
function wait-for-macos-worker {
  local host="${1}"
  local boot_time="${2}"
  local deadline
  wait-for-mac-restart "${host}" "${boot_time}" "${MACOS_RESTART_TIMEOUT}" || return 1
  echo "${host%%.*}: restarted, waiting for its worker to be ready (this can take a few minutes)"
  deadline=$((SECONDS + MACOS_WORKER_READY_TIMEOUT))
  until [ "$(macos-worker-status "${host}")" == ready ]; do
    if [ "${SECONDS}" -ge "${deadline}" ]; then
      echo "${host%%.*}'s worker isn't ready after $((MACOS_WORKER_READY_TIMEOUT / 60)) minutes: see /var/log/genericworker/ on it" >&2
      return 1
    fi
    sleep 30
  done
  echo "${host%%.*}: its worker is ready"
}

function build-images {
  with-gpg python3 imagesets/rel-sre-imagesets.py
  git add config/imagesets.yml
  git diff --cached --quiet || with-gpg git commit -m "Use new machine images built by mozilla-platform-ops/worker-images"
  publish-changes build-images
}

function deploy-images {
  python3 imagesets/copy-azure-images.py
  retry with-gpg tc-admin apply
}

# On failure, says how to resume; on success, forgets the completed steps
function finish {
  local status="${1}"
  if [ "${status}" == 0 ]; then
    if [ -n "${STEPS_FILE}" ]; then
      rm -f "${STEPS_FILE}" "${IMAGESET_RUNS_FILE}" "${IMAGESET_RUNS_FILE}.started" "${IMAGESET_RUNS_FILE}.skip" "${IMAGESET_RUNS_FILE}.rebuild"
    fi
  elif [ -n "${STEPS_FILE}" ]; then
    echo >&2
    if [ -f "${STEPS_FILE}" ] || [ -f "${IMAGESET_RUNS_FILE}" ]; then
      echo "imageset.sh failed${CURRENT_STEP:+ during step: ${CURRENT_STEP}}. To continue from there, rerun the same command: it will offer to resume." >&2
    else
      echo "imageset.sh failed${CURRENT_STEP:+ during step: ${CURRENT_STEP}}, before completing any step: rerun the same command to start again." >&2
    fi
  fi
}

function set-defaults {
  # Steps that only concern production (the Taskcluster version that prod
  # images pin, macOS workers, and instance offerings) are skipped by default
  # when only staging image sets are deployed.
  local prod_default=true
  if [ "${IMAGESET_TARGET}" == "staging" ]; then
    prod_default=false
  fi

  : ${BUILD_IMAGES:=true}

  : ${DEPLOY_IMAGES:=true}
  # Bump worker-images' TCEng configs to the latest Taskcluster release (via a PR
  # that must be merged) before triggering worker-images builds
  : ${UPDATE_TASKCLUSTER_VERSION:=${prod_default}}
  export UPDATE_TASKCLUSTER_VERSION
  # Open a PR to have fxci's worker pools use the new images too
  : ${UPDATE_FXCI_IMAGES:=true}
  : ${DEPLOY_MACS:=${prod_default}}
  # Also install the macOS workers' updates (which restarts them)
  : ${UPDATE_MACOS:=true}

  : ${UPDATE_OFFERINGS:=${prod_default}}

  # As they are run (as true or false)
  local setting
  for setting in BUILD_IMAGES DEPLOY_IMAGES UPDATE_TASKCLUSTER_VERSION UPDATE_FXCI_IMAGES DEPLOY_MACS UPDATE_MACOS UPDATE_OFFERINGS IMAGESET_HOST_BROWSER; do
    case "${!setting-}" in
      true | false) ;;
      *) echo "${setting} must be true or false, rather than '${!setting-}'" >&2; exit 64 ;;
    esac
  done
}

# The tools' configuration, other than for gpg (setup-gpg)
function configure-tools {
  export GIT_CONFIG_GLOBAL="${PREP_DIR}/gitconfig"
  export GIT_CONFIG_NOSYSTEM=1
  export GIT_TERMINAL_PROMPT=0
  git config --global user.name "${IMAGESET_GIT_NAME}"
  git config --global user.email "${IMAGESET_GIT_EMAIL}"
  # Whatever your own settings, with the wrapper of setup-gpg
  git config --global commit.gpgsign true
  git config --global tag.gpgsign true
  git config --global gpg.format openpgp
  git config --global user.signingkey "${IMAGESET_GPG_KEY}"
  git config --global gpg.program "${PREP_DIR}/bin/gpg"
  git config --global credential.https://github.com.helper '!gh auth git-credential'
  git config --global credential.https://source.developers.google.com.helper '!gcloud auth git-helper --ignore-unknown "$@"'
  # The clone is owned by your user on the host, rather than root
  git config --global --add safe.directory '*'

  export GH_CONFIG_DIR="${PREP_DIR}/gh"
  mkdir "${GH_CONFIG_DIR}"
  printf 'version: 1\ngit_protocol: https\nprompt: disabled\n' > "${GH_CONFIG_DIR}/config.yml"

  export CLOUDSDK_CONFIG="${PREP_DIR}/gcloud"
  export CLOUDSDK_CORE_DISABLE_PROMPTS=1

  export AZURE_CONFIG_DIR="${PREP_DIR}/azure"
  export AZURE_CORE_LOGIN_EXPERIENCE_V2=off
  export AZURE_CORE_COLLECT_TELEMETRY=false

  export AWS_CONFIG_FILE="${PREP_DIR}/aws-config"
  export AWS_SHARED_CREDENTIALS_FILE=/dev/null
  export AWS_PAGER=''
  # More, and adaptive, retries of transient errors than the 3 by default
  export AWS_RETRY_MODE=adaptive AWS_MAX_ATTEMPTS=10

  # Opens your browser, on the host
  export BROWSER="${IMAGESETS_DIR}/container/open-url"

  # A pager would wait for a key press
  export PAGER=cat GIT_PAGER=cat GH_PAGER=cat
}

# Your keys, from your gpg home (/host-gnupg, read-only), in HOST_GNUPGHOME,
# for find-gpg-key and setup-gpg (which only keeps IMAGESET_GPG_KEY). Only the
# keys: none of your gpg configuration. The public keys may be in keyboxd's
# database (gpg 2.4 and later, if configured), a keybox (gpg 2.1 and later),
# or a keyring (gpg 1).
function copy-host-gnupg {
  local file
  HOST_GNUPGHOME="$(mktemp -d /tmp/host-gnupg.XXXXXXXX)"
  if [ -f /host-gnupg/public-keys.d/pubring.db ]; then
    mkdir -m 700 "${HOST_GNUPGHOME}/public-keys.d"
    cp /host-gnupg/public-keys.d/pubring.db "${HOST_GNUPGHOME}/public-keys.d/"
    echo use-keyboxd > "${HOST_GNUPGHOME}/common.conf"
  else
    for file in pubring.kbx pubring.gpg; do
      if [ -f "/host-gnupg/${file}" ]; then
        cp "/host-gnupg/${file}" "${HOST_GNUPGHOME}/"
      fi
    done
  fi
  mkdir -m 700 "${HOST_GNUPGHOME}/private-keys-v1.d"
  if ls /host-gnupg/private-keys-v1.d/*.key > /dev/null 2>&1; then
    cp /host-gnupg/private-keys-v1.d/*.key "${HOST_GNUPGHOME}/private-keys-v1.d/"
  fi
}

function stop-host-gnupg {
  if [ -n "${HOST_GNUPGHOME}" ] && [ -d "${HOST_GNUPGHOME}" ]; then
    GNUPGHOME="${HOST_GNUPGHOME}" gpgconf --kill all 2> /dev/null || true
    rm -rf "${HOST_GNUPGHOME}"
  fi
}

# Asks for your name and email for commits, offering the current ones
function ask-identity {
  local answer
  while true; do
    read -r -p "Your name, for commits${IMAGESET_GIT_NAME:+ [${IMAGESET_GIT_NAME}]}: " answer
    IMAGESET_GIT_NAME="${answer:-${IMAGESET_GIT_NAME}}"
    [ -n "${IMAGESET_GIT_NAME}" ] && break
  done
  while true; do
    read -r -p "Your email, for commits${IMAGESET_GIT_EMAIL:+ [${IMAGESET_GIT_EMAIL}]}: " answer
    IMAGESET_GIT_EMAIL="${answer:-${IMAGESET_GIT_EMAIL}}"
    [[ "${IMAGESET_GIT_EMAIL}" == ?*@?* ]] && break
  done
  # Your git configuration's signing key may not be for the new email
  IMAGESET_GIT_SIGNINGKEY=''
}

# The repositories that this run commits to, as "repository: how", one per line
function repositories {
  if "${UPDATE_OFFERINGS}" || "${BUILD_IMAGES}"; then
    echo "taskcluster/community-tc-config: pushed to main"
  fi
  if "${BUILD_IMAGES}" && "${UPDATE_TASKCLUSTER_VERSION}"; then
    echo "mozilla-platform-ops/worker-images: a pull request, from a branch there"
  fi
  if "${BUILD_IMAGES}" && "${UPDATE_FXCI_IMAGES}"; then
    echo "mozilla-releng/fxci-config: a pull request, from your fork"
  fi
}

# Your name and email for commits (from your git configuration, if you have
# it), and the gpg key that signs them (IMAGESET_GPG_KEY), which you confirm,
# or change
function confirm-identity {
  local answer
  local uid
  if [ -z "${IMAGESET_GIT_NAME}" ] || [ -z "${IMAGESET_GIT_EMAIL}" ]; then
    ask-identity
  fi
  while true; do
    if ! IMAGESET_GPG_KEY="$(find-gpg-key)"; then
      ask-identity
      continue
    fi
    uid="$(GNUPGHOME="${HOST_GNUPGHOME}" key-uid)"
    echo
    echo "Commits will be made as ${IMAGESET_GIT_NAME} <${IMAGESET_GIT_EMAIL}>, signed with your gpg key ${IMAGESET_GPG_KEY} (${uid}), with the GitHub account you sign in with, to:"
    repositories | sed 's/^/  - /'
    read -r -p "Use these (Y), or change the name and email (c)? " answer
    case "${answer}" in
      "" | y | Y | yes) break ;;
      c | C) ask-identity ;;
    esac
  done
  export IMAGESET_GIT_NAME IMAGESET_GIT_EMAIL IMAGESET_GPG_KEY
}

# Suggests your LDAP username, for the VPN: the account you signed in to
# Google Cloud with (through Mozilla's SSO, so your canonical address, rather
# than an alias), or else your git email, or a mozilla.com email of your
# GitHub account
function suggest-ldap-username {
  local account
  account="$(gcloud config get-value account 2> /dev/null || true)"
  if [[ "${account}" == *@mozilla.com ]]; then
    echo "${account}"
  elif [[ "${IMAGESET_GIT_EMAIL}" == *@mozilla.com ]]; then
    echo "${IMAGESET_GIT_EMAIL}"
  else
    gh api user/emails --jq '[.[] | select(.verified and (.email | endswith("@mozilla.com"))) | .email][0] // empty' 2> /dev/null || true
  fi
}

# gcloud waits for your browser (on the host) to be sent to
# http://localhost:8085/, which imageset.sh publishes to this container. As
# gcloud only listens on the container's localhost, socat forwards to it.
function login-gcloud {
  local address
  local socat_pid
  if ! "${IMAGESET_HOST_BROWSER}"; then
    retry gcloud auth login --no-launch-browser --quiet
    return
  fi
  address="$(ip -4 -o addr show eth0 | awk '{ print $4 }' | cut -d/ -f1)"
  # Quiet, as it says when it is stopped
  socat "TCP-LISTEN:8085,bind=${address},fork,reuseaddr" TCP:127.0.0.1:8085 2> /dev/null &
  socat_pid=$!
  # gcloud only launches a browser if there's a display. Its messages go to a
  # file, as it doesn't launch one if they go to a pipe.
  if ! DISPLAY=imageset gcloud auth login --quiet 2> "${PREP_DIR}/gcloud-login.log"; then
    kill "${socat_pid}" 2> /dev/null || true
    cat "${PREP_DIR}/gcloud-login.log" >&2
    echo "Signing in to Google Cloud failed." >&2
    return 1
  fi
  kill "${socat_pid}" 2> /dev/null || true
  wait "${socat_pid}" 2> /dev/null || true
  echo "Signed in to Google Cloud as $(gcloud auth list --filter=status:ACTIVE --format='value(account)')."
}

# The GitHub organizations that this run needs single sign-on to (as GitHub
# shows them, when signing in), one per line: taskcluster for
# community-tc-config, and mozilla-platform-ops for worker-images. fxci-config's
# (mozilla-releng) has no single sign-on.
function sso-organizations {
  if "${UPDATE_OFFERINGS}" || "${BUILD_IMAGES}"; then
    echo "Taskcluster Platform (taskcluster)"
  fi
  if "${BUILD_IMAGES}"; then
    echo "mozilla-platform-ops"
  fi
}

# The token is stored in GH_CONFIG_DIR, in the container. gh only shows the
# code and URL (as prompts are disabled), which are opened in your browser.
function login-github {
  local line
  local code=''
  local organizations
  organizations="$(sso-organizations | paste -sd ',' - | sed 's/,/ and /')"
  if [ -n "${organizations}" ]; then
    echo "When GitHub asks which organizations to authorize single sign-on to, choose ${organizations}: the others aren't needed."
  else
    echo "When GitHub asks which organizations to authorize single sign-on to, none are needed."
  fi
  # user:email and read:gpg_key, to check that your commits will show as verified
  gh auth login --hostname github.com --git-protocol https --scopes workflow,read:org,user:email,read:gpg_key --insecure-storage --web 2>&1 |
    while IFS= read -r line; do
      case "${line}" in
        *"one-time code: "*) code="${line##* }" ;;
        *"to continue in your web browser: https://github.com/"*) "${BROWSER}" "${line##* }" "${code}" ;;
        # gh can't copy to the container's clipboard (open-url copies to yours)
        "" | *clipboard* | *"Press Enter"* | *"Authentication credentials saved in plain text"* | *"gh config set"* | *"Configured git protocol"*) ;;
        *) echo "${line}" ;;
      esac
    done
}

# With a device code, opened in your browser
function login-azure {
  local line
  az login --tenant mozilla.com --use-device-code --output none 2>&1 |
    while IFS= read -r line; do
      if [[ "${line}" =~ (https://[^ ]+)\ and\ enter\ the\ code\ ([A-Z0-9]+) ]]; then
        "${BROWSER}" "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
      else
        echo "${line}"
      fi
    done
  retry-transient az account set --subscription "${AZURE_SUBSCRIPTION_ID}"
}

# Asks whether to rebuild the image sets that are already built from what a new
# build would use (see rel-sre-imagesets.py --check-built), or to skip them
# (IMAGESET_SKIP_BUILDS)
function check-built-images {
  local built="${PREP_DIR}/built.json"
  local answer
  GITHUB_TOKEN="$(gh auth token)" python3 "${IMAGESETS_DIR}/rel-sre-imagesets.py" --check-built "${built}"
  if [ "$(built-field count "${built}")" == 0 ]; then
    return
  fi
  echo
  echo "These image sets already have the Taskcluster that a new build would (so rebuilding them would only pick up changes to worker-images, now at $(built-field head "${built}"), and e.g. updates of their base images):"
  built-field list "${built}"
  while true; do
    read -r -p "Rebuild them anyway (r), or skip them (s)? " answer
    case "${answer}" in
      r | R)
        # So that fxci is updated to them too, which it otherwise isn't, for
        # images with the Taskcluster it has (see rel-sre-imagesets.py)
        IMAGESET_REBUILD_SAME="$(built-field configs "${built}")"
        export IMAGESET_REBUILD_SAME
        echo "${IMAGESET_REBUILD_SAME}" > "${IMAGESET_RUNS_FILE}.rebuild"
        return
        ;;
      s | S) break ;;
    esac
  done
  IMAGESET_SKIP_BUILDS="$(built-field skip "${built}")"
  export IMAGESET_SKIP_BUILDS
  # For resuming, which doesn't ask again
  echo "${IMAGESET_SKIP_BUILDS}" > "${IMAGESET_RUNS_FILE}.skip"
}

# A field of check-built-images' JSON: count, head, list, skip or configs
function built-field {
  python3 - "${1}" "${2}" << 'EOF'
import json, sys
field, path = sys.argv[1:]
data = json.load(open(path))
built = data["built"]
if field == "count":
    print(len(built))
elif field == "head":
    print(data["head"][:7])
elif field == "list":
    for b in built:
        print(f"  - {b['config']} ({b['cloud']}), with {b['taskcluster']}, built on {b['built']} from {b['sha']}: {b['url']}")
        if not b["commits"]:
            print("      worker-images hasn't changed since")
            continue
        changes = [f"{b['commits']} commit(s) to worker-images since"]
        if b["own"]:
            changes.append(f"changing its build's own files {', '.join(b['own'])}")
        if b["shared"]:
            changes.append(f"changing shared code {', '.join(b['shared'])}")
        if not (b["own"] or b["shared"]):
            changes.append("none changing its build's files, or shared code")
        print(f"      {'; '.join(changes)}")
elif field == "skip":
    print(" ".join(f"{b['workflow']}:{b['config']}" for b in built))
elif field == "configs":
    print(" ".join(sorted({b["config"] for b in built})))
EOF
}

function preflight {
  with-gpg python3 "${IMAGESETS_DIR}/container/preflight.py" "$@"
}

function vpn {
  with-gpg python3 "${IMAGESETS_DIR}/container/vpn.py" "$@"
}

# The macOS workers are only reachable through the VPN, which is only
# connected for them, while you are there (it needs a 2FA code to connect, and
# again to reconnect).
# Sets MISC_MAC_COMMIT, for the workers' machine-setup link (in runner.yml):
# the upstream commit that last changed misc/mac, so that the link only
# changes when the files do. Your local changes (IMAGESET_LOCAL_CHANGES) to
# misc/mac aren't in any upstream commit, so it can only be upstream's.
function misc-mac-commit {
  MISC_MAC_COMMIT="$(git -C "${IMAGESETS_DIR}/.." log -1 --format=%H -- misc/mac)"
  if [ -n "$(git -C "${IMAGESETS_DIR}/.." status --porcelain -- misc/mac)" ]; then
    echo "WARNING: your checkout's misc/mac differs from upstream main's, so the macOS workers' machine-setup link (to ${MISC_MAC_COMMIT:0:7}) won't show your changes" >&2
  fi
}

# Succeeds if each macOS worker accepts ssh connections (with the expected
# host key), without logging in, so without its password: e.g. through your own
# VPN connection, on the host, which the container's network goes through
function macs-reachable {
  local host
  local output
  mac-ssh-options
  for host in "$@"; do
    # Before MAC_SSH_OPTIONS, as ssh uses the first value of each option
    output="$(ssh -o BatchMode=yes -o ConnectTimeout=5 "${MAC_SSH_OPTIONS[@]}" -n "administrator@${host}" true 2>&1 || true)"
    if [[ "${output}" != *"Permission denied"* ]]; then
      return 1
    fi
  done
}

# Makes sure that the VPN bundle is stored (see vpn.py), suggesting your LDAP
# username, if it has to be downloaded
function prepare-vpn {
  IMAGESET_LDAP_SUGGESTION="$(suggest-ldap-username)"
  export IMAGESET_LDAP_SUGGESTION
  vpn prepare
}

function update-macs {
  local host
  misc-mac-commit
  # Not needed if your own VPN connection reaches them (and it would clash with
  # one using the same certificate)
  if macs-reachable "$@"; then
    echo "The macOS workers are reachable (e.g. through your own VPN connection), so not connecting to the VPN: stay connected to it until they are updated."
  else
    prepare-vpn
    vpn connect
    VPN_CONNECTED=true
  fi
  check-mac-connectivity "$@"
  for host in "$@"; do
    run-step "mac ${host}" update-mac "${host}"
  done
  if "${VPN_CONNECTED}"; then
    vpn disconnect
    VPN_CONNECTED=false
  fi
}

# Keeps the logs that the run doesn't show, for imageset.sh's diagnostic log
function save-diagnostics {
  local status="${1}"
  local file
  [ -d /diagnostics ] || return 0
  mkdir -p /diagnostics/logs
  for file in "${PREP_DIR}/pip.log" "${PREP_DIR}/gcloud-login.log" "${PREP_DIR}/built.json" /dev/shm/imageset-vpn/openvpn.log; do
    if [ -f "${file}" ]; then
      cp "${file}" /diagnostics/logs/
    fi
  done
  {
    echo "Failed step: ${CURRENT_STEP:-none}"
    echo "Exit status: ${status}"
  } >> /diagnostics/container.txt
}

function on-exit {
  local status="${1}"
  cd /
  if "${VPN_CONNECTED}"; then
    vpn disconnect > /dev/null 2>&1 || true
  fi
  save-diagnostics "${status}" || true
  stop-gpg
  stop-host-gnupg
  rm -rf "${PREP_DIR}"
  # Files written as root are yours, on the host, with Docker on Linux, where
  # the mounts show your uid (rather than with rootless Docker, where root is
  # you, or Docker on macOS, which maps them)
  if [ "$(stat -c %u /state)" == "${IMAGESET_HOST_UID}" ] && [ "${IMAGESET_HOST_UID}" != 0 ]; then
    chown -R "${IMAGESET_HOST_UID}:${IMAGESET_HOST_GID}" /work /state /diagnostics 2> /dev/null || true
  fi
  finish "${status}"
}

# The clone's commit, and its local changes (IMAGESET_LOCAL_CHANGES), in full,
# through a temporary index, as the run commits from the clone's
function describe-clone {
  local index
  index="$(mktemp -d)"
  echo "Clone: $(GIT_INDEX_FILE="${index}/index" clone-git log -1 --format='%H (%s)')"
  GIT_INDEX_FILE="${index}/index" clone-git read-tree HEAD
  GIT_INDEX_FILE="${index}/index" clone-git add -A
  echo "Clone's local changes:"
  GIT_INDEX_FILE="${index}/index" clone-git diff --cached --stat HEAD
  echo
  GIT_INDEX_FILE="${index}/index" clone-git diff --cached HEAD
  rm -rf "${index}"
}

function clone-git {
  git -c safe.directory='*' -c core.pager=cat -c color.ui=false -C /work "$@"
}

############### Deploy image sets ###############

# Deploys the image sets of IMAGESET_TARGET: prod, staging or all.
function deploy-image-sets {
  # TODO: fetch these hosts automatically
  local MAC_HOSTS=(
    macmini-m4-126.test.releng.mdc1.mozilla.com
    macmini-m4-127.test.releng.mdc1.mozilla.com
  )
  local host

  export GCP_PROJECT=taskcluster-imaging
  export AZURE_IMAGE_RESOURCE_GROUP=rg-tc-eng-images
  # Taskcluster Engineering DevTest Subscription
  export AZURE_SUBSCRIPTION_ID=8a205152-b25a-417f-a676-80465535a6c9
  # moz-fx-tc-community-workers
  export AWS_ACCOUNT_ID=885316786408

  export TASKCLUSTER_CLIENT_ID='static/taskcluster/root'
  export TASKCLUSTER_ROOT_URL='https://community-tc.services.mozilla.com'

  # Everything that needs you happens first: the gpg passphrase, the VPN
  # bundle (if it isn't stored yet), the sign-ins, and connecting to the VPN
  # for the macOS workers. The rest runs unattended.
  copy-host-gnupg
  confirm-identity
  configure-tools
  setup-gpg

  # Only the macOS workers that a resumed run hasn't updated yet
  local pending_macs=()
  if "${DEPLOY_MACS}"; then
    for host in "${MAC_HOSTS[@]}"; do
      step-done "mac ${host}" || pending_macs+=("${host}")
    done
  fi

  echo "Signing in to Google Cloud..."
  login-gcloud
  echo "Signing in to GitHub..."
  login-github
  echo "Signing in to Azure..."
  login-azure
  local needs_aws=false
  if "${UPDATE_OFFERINGS}" && ! step-done offerings; then
    needs_aws=true
    login-aws
  fi

  # Stops now if you are missing any access that the run needs, saying how to
  # get it
  export BUILD_IMAGES DEPLOY_IMAGES UPDATE_OFFERINGS UPDATE_TASKCLUSTER_VERSION UPDATE_FXCI_IMAGES
  export IMAGESET_PASSWORD_STORE_URL IMAGESET_PENDING_MACS="${pending_macs[*]}" IMAGESET_NEEDS_AWS="${needs_aws}"
  export IMAGESET_ACCESS_FILE="${PREP_DIR}/access"
  : > "${IMAGESET_ACCESS_FILE}"
  GITHUB_TOKEN="$(gh auth token)" preflight accounts
  # How to publish commits to community-tc-config
  source "${IMAGESET_ACCESS_FILE}"
  clone-password-store
  preflight secrets

  # Unless resuming builds that a previous run started (or started
  # triggering), whose choice of what to skip is kept
  if [ -f "${IMAGESET_RUNS_FILE}.skip" ] || [ -f "${IMAGESET_RUNS_FILE}.rebuild" ]; then
    IMAGESET_SKIP_BUILDS="$(cat "${IMAGESET_RUNS_FILE}.skip" 2> /dev/null || true)"
    IMAGESET_REBUILD_SAME="$(cat "${IMAGESET_RUNS_FILE}.rebuild" 2> /dev/null || true)"
    export IMAGESET_SKIP_BUILDS IMAGESET_REBUILD_SAME
  elif "${BUILD_IMAGES}" && ! step-done build-images && ! [ -f "${IMAGESET_RUNS_FILE}" ] && ! [ -f "${IMAGESET_RUNS_FILE}.started" ]; then
    check-built-images
  fi

  if [ "${#pending_macs[@]}" -gt 0 ]; then
    # Only if the container will connect to the VPN (see update-macs)
    if macs-reachable "${pending_macs[@]}"; then
      echo "The macOS workers are reachable already (e.g. through your own VPN connection), so the container won't connect to the VPN for them: stay connected to it until they are updated."
    else
      prepare-vpn
    fi
  fi

  local root_credentials
  root_credentials="$(read-pass community-tc/root)"
  local taskcluster_access_token="${root_credentials%%$'\n'*}"
  if [ -z "${taskcluster_access_token}" ]; then
    echo "No access token in pass entry community-tc/root" >&2
    exit 1
  fi
  if [ "${#pending_macs[@]}" -gt 0 ]; then
    read-mac-passwords "${pending_macs[@]}"
  fi
  disable-ssh-keys

  cd "${IMAGESETS_DIR}/.."
  echo "Installing tc-admin..."
  retry-transient pip install --quiet --break-system-packages --no-build-isolation -e . > "${PREP_DIR}/pip.log" 2>&1 || {
    cat "${PREP_DIR}/pip.log" >&2
    exit 1
  }

  # Only after installing packages, which needn't see them
  export TASKCLUSTER_ACCESS_TOKEN="${taskcluster_access_token}"
  GITHUB_TOKEN="$(gh auth token)"
  export GITHUB_TOKEN

  if "${BUILD_IMAGES}" && "${UPDATE_TASKCLUSTER_VERSION}"; then
    # The worker-images PR needs someone to review and merge it, so open it
    # before anything else. Only triggering the image builds waits for it to be merged
    # (in rel-sre-imagesets.py below); the steps in between don't depend on it.
    run-step bump-pr with-gpg python3 imagesets/rel-sre-imagesets.py --open-bump-pr
  fi

  # Remember to VNC as administrator onto the macOS workers before running
  # this script, to avoid ssh connection problems!
  # TODO: report if they need to be logged into first with VNC
  if [ "${#pending_macs[@]}" -gt 0 ]; then
    update-macs "${pending_macs[@]}"
  fi

  echo
  if [ "${COMMUNITY_TC_CONFIG_PUBLISH:-main}" == main ]; then
    echo "Everything that needs you is done: the rest runs unattended."
  else
    echo "Everything that needs you is done: the rest runs unattended, other than waiting for its community-tc-config pull requests to be approved and merged."
  fi
  echo

  if "${UPDATE_OFFERINGS}"; then
    run-step offerings update-offerings
  fi

  if "${BUILD_IMAGES}"; then
    run-step build-images build-images
  fi

  if "${DEPLOY_IMAGES}"; then
    # Images must exist before tc-admin points worker pools at them
    run-step deploy-images deploy-images
  fi

  if "${BUILD_IMAGES}"; then
    python3 imagesets/rel-sre-imagesets.py --log-images
    # fxci's config can only be changed with a reviewed PR
    if "${UPDATE_FXCI_IMAGES}"; then
      run-step fxci-pr with-gpg python3 imagesets/rel-sre-imagesets.py --open-fxci-pr
    fi
  fi

  echo "All done!"
}

################## Entry point ##################

IMAGESETS_DIR=/work/imagesets
export OFFICIAL_GIT_REPO='https://github.com/taskcluster/community-tc-config'
: ${IMAGESET_PASSWORD_STORE_URL:=https://source.developers.google.com/p/taskcluster-passwords/r/secrets}

if [ "${#}" -ne 1 ] || ! [[ "${1}" =~ ^(prod|staging|all)$ ]]; then
  echo "Usage: ${0} prod|staging|all (run by imageset.sh)" >&2
  exit 64
fi
export IMAGESET_TARGET="${1}"
if [ -d /diagnostics ]; then
  describe-clone > /diagnostics/container.txt 2>&1 || true
fi
set-defaults

PREP_DIR="$(mktemp -d /tmp/imageset.XXXXXXXX)"
STATE_DIR=/state
STEPS_FILE="${STATE_DIR}/${IMAGESET_TARGET}.steps"
# The worker-images runs that rel-sre-imagesets.py waits for
export IMAGESET_RUNS_FILE="${STATE_DIR}/${IMAGESET_TARGET}.runs.json"
CURRENT_STEP=''
RUN_GNUPGHOME=''
HOST_GNUPGHOME=''
VPN_CONNECTED=false
trap 'status=$?; on-exit "${status}"; exit "${status}"' EXIT
# So that the EXIT trap has the status
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

if ! "${IMAGESET_RESUME:-false}"; then
  rm -f "${STEPS_FILE}" "${IMAGESET_RUNS_FILE}" "${IMAGESET_RUNS_FILE}.started" "${IMAGESET_RUNS_FILE}.skip" "${IMAGESET_RUNS_FILE}.rebuild"
elif [ -f "${STEPS_FILE}" ]; then
  echo "Resuming the previous run: skipping the steps it completed ($(paste -sd , - < "${STEPS_FILE}"))"
fi
deploy-image-sets
