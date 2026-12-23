#!/usr/bin/env bash
# =============================================================================
# Einsatz — "ein Satz": the one line that deploys an AI agent on a server
# -----------------------------------------------------------------------------
# This file is PUBLIC and contains no secrets and no private names. Everything
# private (your repo, the commit to run, the API keys) is fetched with one
# single-use key that you create on your laptop with tools/einsatz-key.
#
#   export EINSATZ_KEY='…'; f=$(mktemp) && curl -fsSL <this file> -o "$f" && bash "$f" <profile>
#
# What it does, in order:
#   1. Checks the server. Nothing is changed and the key is not used yet.
#   2. Trades the key for secrets. They are kept in memory (/run) only.
#   3. Downloads the private repo at the exact commit the secrets name.
#   4. Gives the access token back, then runs that commit's deploy.sh.
#   5. Wipes the secrets, whatever happened.
#
# It is standalone on purpose: it runs before the repo exists on the machine,
# so it must never source lib/.
# =============================================================================
set -euo pipefail

readonly PREFIX=/opt/einsatz
readonly RUN_ROOT=/run/einsatz
readonly KEY_PREFIX=einsatz1_
readonly MIN_FREE_MB=8000

if [[ -t 1 ]]; then C_G=$'\033[32m'; C_Y=$'\033[33m'; C_R=$'\033[31m'; C_0=$'\033[0m'
else C_G=""; C_Y=""; C_R=""; C_0=""; fi
log()  { printf '%s[einsatz]%s %s\n' "$C_G" "$C_0" "$*"; }
warn() { printf '%s[einsatz]%s %s\n' "$C_Y" "$C_0" "$*" >&2; }
die()  { printf '%s[einsatz]%s %s\n' "$C_R" "$C_0" "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Usage: EINSATZ_KEY=<single-use key> bash einsatz.sh [profile]

  profile   Which agent to deploy, e.g. hermes-openrouter, hermes-local,
            claude-code, codex. Without it, the one stored in Infisical
            (EINSATZ_PROFILE) or the one deployed last time is used.

Create the key and the finished line on your laptop: tools/einsatz-key <server>
EOF
}

# ---- cleanup ----------------------------------------------------------------
WORK=""
ACCESS_TOKEN=""
cleanup() {
  local rc=$?
  trap - EXIT INT TERM HUP
  [[ -z "$ACCESS_TOKEN" ]] || infisical_logout || true
  [[ -z "$WORK" ]] || rm -rf "${WORK:?}"
  exit "$rc"
}

# ---- 1. preflight: everything that can fail without spending the key --------
install_tools() {
  local missing=() t
  for t in curl git jq; do command -v "$t" >/dev/null 2>&1 || missing+=("$t"); done
  [[ -e /etc/ssl/certs/ca-certificates.crt || -e /etc/pki/tls/certs/ca-bundle.crt ]] || missing+=(ca-certificates)
  (( ${#missing[@]} )) || return 0
  log "installing ${missing[*]}"
  if command -v apt-get >/dev/null 2>&1; then
    # New cloud servers often still run their first automatic update: wait for it.
    export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
    apt-get -o DPkg::Lock::Timeout=300 update -q >/dev/null </dev/null || die "apt-get update failed"
    apt-get -o DPkg::Lock::Timeout=300 install -y -q "${missing[@]}" >/dev/null </dev/null || die "could not install ${missing[*]}"
  else
    dnf install -y -q "${missing[@]}" >/dev/null </dev/null || die "could not install ${missing[*]}"
  fi
}

preflight() {
  [[ "$(id -u)" -eq 0 ]] || die "run this as root (the agent itself will not run as root)"
  [[ "$(uname -s)" == Linux ]] || die "only Linux servers are supported"
  case "$(uname -m)" in x86_64|aarch64) ;; *) die "unsupported CPU '$(uname -m)' (need x86_64 or aarch64)" ;; esac
  command -v apt-get >/dev/null 2>&1 || command -v dnf >/dev/null 2>&1 \
    || die "unsupported distro: need Ubuntu, Debian or Rocky Linux"
  [[ -d /run/systemd/system ]] || die "systemd is not running on this machine"
  [[ "$(stat -f -c %T /run)" == tmpfs ]] || die "/run is not in memory (tmpfs), so secrets would touch the disk"
  local free; free="$(df -Pm /var/lib | awk 'NR==2{print $4}')"
  (( free >= MIN_FREE_MB )) || die "only ${free} MB free on /var/lib, need ${MIN_FREE_MB} MB"
  install_tools
}

take_lock() {
  mkdir -p "$RUN_ROOT"; chmod 700 "$RUN_ROOT"
  exec 9>"$RUN_ROOT/lock"
  flock -n 9 || die "another deploy is already running on this server"
  # Holding the lock, so these are leftovers of a deploy that was killed.
  rm -rf /run/einsatz/deploy.*
}

# ---- the key ----------------------------------------------------------------
# einsatz1_<base64url of a JSON object>. The provider field picks the
# <provider>_* functions below, so another secrets manager is three functions.
KEY_JSON=""
key_field() { # <name> <regex>
  local v; v="$(jq -r --arg k "$1" '.[$k] // empty' <<<"$KEY_JSON")"
  [[ "$v" =~ $2 ]] || die "EINSATZ_KEY is damaged (field '$1'). Create a new one with tools/einsatz-key."
  printf '%s' "$v"
}

decode_key() {
  local raw="$1" b64
  [[ "$raw" == "$KEY_PREFIX"* ]] || die "EINSATZ_KEY does not look like an Einsatz key"
  b64="$(tr -- '-_' '+/' <<<"${raw#"$KEY_PREFIX"}")"
  while (( ${#b64} % 4 )); do b64+="="; done
  KEY_JSON="$(base64 -d <<<"$b64" 2>/dev/null)" && jq -e 'type == "object"' <<<"$KEY_JSON" >/dev/null 2>&1 \
    || die "EINSATZ_KEY is damaged. Copy the whole line again."
  PROVIDER="$(key_field provider '^[a-z]+$')"
  declare -F "${PROVIDER}_login" >/dev/null || die "this script does not support the secrets manager '$PROVIDER'"
}

# Secrets go to curl on stdin or an inherited pipe, never as arguments: other
# local users can read a process's arguments.
api() { curl -sS --proto '=https' --tlsv1.2 --connect-timeout 15 --max-time 60 "$@"; }

# ---- secrets provider: Infisical --------------------------------------------
infisical_check() { # reachable? asked before the key is spent
  INF_URL="$(key_field url '^https://[A-Za-z0-9.-]+(:[0-9]+)?$')"
  INF_ENV="$(key_field env '^[a-z0-9-]+$')"
  INF_SHARED="$(key_field shared '^[0-9a-f-]{36}$')"
  INF_SERVER="$(key_field server '^[0-9a-f-]{36}$')"
  api -f -o /dev/null "$INF_URL/api/status" || die "cannot reach Infisical at $INF_URL (your key was not used)"
}

infisical_login() {
  local id secret out
  id="$(key_field id '^[0-9a-f-]{36}$')"
  secret="$(key_field secret '^[A-Za-z0-9_-]{16,}$')"
  out="$(printf '{"clientId":"%s","clientSecret":"%s"}' "$id" "$secret" \
    | api -H 'Content-Type: application/json' --data-binary @- "$INF_URL/api/v1/auth/universal-auth/login")" \
    || die "Infisical login failed. If this repeats, create a new key: this one may be used up."
  ACCESS_TOKEN="$(jq -r '.accessToken // empty' <<<"$out")"
  [[ "$ACCESS_TOKEN" =~ ^[A-Za-z0-9._-]+$ ]] || { ACCESS_TOKEN=""
    die "Infisical refused the key: $(jq -r '.message // "no reason given"' <<<"$out" 2>/dev/null). Keys work once and expire; create a new one with tools/einsatz-key."; }
}

infisical_fetch() { # <project-id> <dest.json>
  local code
  code="$(printf 'Authorization: Bearer %s\n' "$ACCESS_TOKEN" \
    | api -H @- -o "$WORK/response" -w '%{http_code}' \
      "$INF_URL/api/v4/secrets?projectId=$1&environment=$INF_ENV&secretPath=%2F")" || die "could not read secrets from Infisical"
  [[ "$code" == 200 ]] || die "Infisical answered HTTP $code: $(jq -r '.message // empty' "$WORK/response" 2>/dev/null)"
  # Imported folders come first so that the project's own values win.
  jq '[(.imports // [])[].secrets[], .secrets[]] | map({key: .secretKey, value: .secretValue}) | from_entries' \
    "$WORK/response" > "$2" || die "could not understand Infisical's answer"
  rm -f "$WORK/response"
}

infisical_logout() {
  printf '{"accessToken":"%s"}' "$ACCESS_TOKEN" \
    | api -f -o /dev/null -H 'Content-Type: application/json' --data-binary @- "$INF_URL/api/v1/auth/token/revoke" 2>/dev/null \
    || warn "could not give the access token back; it expires on its own within minutes"
  ACCESS_TOKEN=""
}

# ---- 3. the private repo at one exact commit --------------------------------
secret() { jq -r --arg k "$1" '.[$k] // empty' "$WORK/secrets.json"; }

fetch_release() {
  local repo commit src
  repo="$(secret EINSATZ_REPO)"; commit="$(secret EINSATZ_COMMIT)"
  [[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "EINSATZ_REPO in Infisical must look like owner/name"
  [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || die "EINSATZ_COMMIT in Infisical must be a full 40-character commit ID"

  secret EINSATZ_GITHUB_TOKEN > "$WORK/git-token"
  [[ -s "$WORK/git-token" ]] || die "EINSATZ_GITHUB_TOKEN is missing in Infisical"

  log "downloading ${repo} at ${commit:0:12}"
  src="$PREFIX/releases/.incoming"
  mkdir -p "$PREFIX/releases"; chmod 700 "$PREFIX" "$PREFIX/releases"
  # git asks this helper for the token. The helper only names the file with the
  # token. It is not in $WORK because programs cannot be started from /run.
  cat > "$PREFIX/askpass" <<EOF
#!/bin/sh
case "\$1" in [Uu]sername*) echo x-access-token ;; *) cat '$WORK/git-token' ;; esac
EOF
  chmod 700 "$PREFIX/askpass"
  rm -rf "${src:?}"
  git init -q "$src"
  # git recomputes every hash on arrival, so asking for a commit ID and getting
  # it back proves the content, whoever can push to the repo.
  GIT_ASKPASS="$PREFIX/askpass" GIT_TERMINAL_PROMPT=0 git -C "$src" -c credential.helper= \
    fetch -q --depth 1 "https://github.com/${repo}.git" "$commit" </dev/null \
    || die "could not download ${repo} at ${commit}. Check EINSATZ_GITHUB_TOKEN and EINSATZ_COMMIT in Infisical."
  rm -f "$WORK/git-token" /opt/einsatz/askpass
  [[ "$(git -C "$src" rev-parse FETCH_HEAD)" == "$commit" ]] || die "GitHub returned a different commit than requested"
  git -C "$src" -c advice.detachedHead=false checkout -q --detach "$commit"
  rm -rf "${src:?}/.git"
  chmod -R go-rwx "$src"

  RELEASE="$PREFIX/releases/$commit"
  rm -rf "${RELEASE:?}.old"
  [[ ! -e "$RELEASE" ]] || mv "$RELEASE" "$RELEASE.old"
  mv "$src" "$RELEASE"
  rm -rf "${RELEASE:?}.old"
}

# ---- main -------------------------------------------------------------------
# Wrapped in a function so that a half-downloaded file does nothing at all.
main() {
  local key="${EINSATZ_KEY:-}" profile="" v
  unset EINSATZ_KEY
  case "${1:-}" in -h|--help) usage; exit 0 ;; esac
  (( $# <= 1 )) || die "too many arguments (see --help)"
  profile="${1:-}"
  [[ -z "$profile" || "$profile" =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "invalid profile name '$profile'"
  [[ -n "$key" ]] || { usage >&2; die "EINSATZ_KEY is not set"; }

  umask 077
  trap cleanup EXIT
  trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP

  log "checking this server"
  preflight
  take_lock
  WORK="$(mktemp -d "$RUN_ROOT/deploy.XXXXXX")"
  export TMPDIR="$WORK"   # anything temporary stays in memory too
  decode_key "$key"; key=""
  "${PROVIDER}_check"

  log "fetching secrets (this uses up the key)"
  "${PROVIDER}_login"
  KEY_JSON=""
  "${PROVIDER}_fetch" "$INF_SHARED" "$WORK/shared.json"
  "${PROVIDER}_fetch" "$INF_SERVER" "$WORK/server.json"
  "${PROVIDER}_logout"
  jq -s '.[0] * .[1]' "$WORK/shared.json" "$WORK/server.json" > "$WORK/secrets.json"
  rm -f "$WORK/shared.json" "$WORK/server.json"

  fetch_release
  [[ -n "$profile" ]] || profile="$(secret EINSATZ_PROFILE)"
  # The deploy never sees what only the download needed.
  jq 'del(.EINSATZ_GITHUB_TOKEN)' "$WORK/secrets.json" > "$WORK/deploy.json"
  rm -f "$WORK/secrets.json"

  # A clean environment: nothing from the calling shell leaks into the deploy.
  # Proxy and certificate settings pass through for servers behind a proxy.
  local -a clean=(HOME=/root "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    LANG=C.UTF-8 "TERM=${TERM:-dumb}" "TMPDIR=$WORK"
    "EINSATZ_SECRETS_FILE=$WORK/deploy.json" EINSATZ_LOCKED=1)
  for v in HTTPS_PROXY https_proxy HTTP_PROXY http_proxy NO_PROXY no_proxy SSL_CERT_FILE CURL_CA_BUNDLE GIT_SSL_CAINFO NODE_EXTRA_CA_CERTS; do
    [[ -z "${!v:-}" ]] || clean+=("$v=${!v}")
  done
  env -i "${clean[@]}" "$RELEASE/deploy.sh" deploy ${profile:+"$profile"} </dev/null
}

main "$@"
