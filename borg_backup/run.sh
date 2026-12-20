#!/usr/bin/env bashio
# shellcheck shell=bash
# Home Assistant backup -> borg repository, with retention and Gatus reporting.
# Never prints the passphrase or the Gatus token: both are only passed via environment / curl stdin config.
set -Eeuo pipefail

OPTIONS=/data/options.json
WORK=/backup/.borg-work
MARKER=/tmp/borg-backup-start
PREFIX="borg-"            # name prefix of the HA backups this app creates (and cleans up)
SSH_DIR=/config/ssh
KEY="${SSH_DIR}/id_ed25519"
KNOWN_HOSTS="${SSH_DIR}/known_hosts"
STEP="start"

# Read one option as text ("" when null). Booleans come back as "true"/"false".
opt() {
    jq -r --arg k "$1" '.[$k] | if . == null then "" else tostring end' "$OPTIONS"
}

GATUS_URL="$(opt gatus_url)"
GATUS_TOKEN="$(opt gatus_token)"

# Push a result to a Gatus external endpoint. $1 = true|false, $2 = error text (no secrets).
# Optional: does nothing when gatus_url is not set; the token is only sent when gatus_token is set.
gatus_push() {
    if [[ -z "$GATUS_URL" ]]; then
        return 0
    fi
    local query="success=$1"
    if [[ -n "${2:-}" ]]; then
        query+="&error=$(jq -rn --arg e "$2" '$e | @uri')"
    fi
    # Token goes in via curl's stdin config, so it never appears on a command line or in an error message.
    local config=""
    if [[ -n "$GATUS_TOKEN" ]]; then
        config="$(printf 'header = "Authorization: Bearer %s"' "$GATUS_TOKEN")"
    fi
    if ! printf '%s\n' "$config" | curl -fsS -m 30 -X POST -K - "${GATUS_URL}?${query}" >/dev/null; then
        bashio::log.warning "Gatus push failed (backup result is not affected)"
    fi
}

on_error() {
    local rc=$?
    trap - ERR
    bashio::log.error "Backup failed during step: ${STEP} (exit ${rc})"
    gatus_push false "HA borg backup failed: ${STEP}"
    exit 1
}

die() {
    STEP="$1"
    on_error
}

cleanup() {
    rm -rf "$WORK" "$MARKER"
}

trap on_error ERR
trap cleanup EXIT

# Supervisor API call. $1 = method, $2 = path, $3 = JSON body (optional). Prints the JSON response.
api() {
    local args=(-sS -X "$1" -H "Authorization: Bearer ${SUPERVISOR_TOKEN}" -H "Content-Type: application/json")
    if [[ -n "${3:-}" ]]; then
        args+=(-d "$3")
    fi
    curl "${args[@]}" "http://supervisor$2"
}

api_ok() {
    [[ "$(jq -r '.result // "error"' <<<"$1")" == "ok" ]]
}

# ---------------------------------------------------------------- supervisor token
STEP="supervisor token"
SUPERVISOR_TOKEN="${SUPERVISOR_TOKEN:-${HASSIO_TOKEN:-}}"
for f in /run/s6/container_environment/SUPERVISOR_TOKEN /var/run/s6/container_environment/SUPERVISOR_TOKEN; do
    if [[ -z "$SUPERVISOR_TOKEN" && -r "$f" ]]; then
        SUPERVISOR_TOKEN="$(cat "$f")"
    fi
done
if [[ -z "$SUPERVISOR_TOKEN" ]]; then
    # Names only, never values.
    NAMES="$(env | cut -d= -f1 | grep -i -E 'token|supervisor|hassio' | tr '\n' ' ' || true)"
    bashio::log.error "No Supervisor token in the environment. Matching variable names: ${NAMES:-none}"
    die "supervisor token missing"
fi

# ---------------------------------------------------------------- options
STEP="read options"
REPOSITORY="$(opt repository)"
PASSPHRASE="$(opt passphrase)"
if [[ -z "$REPOSITORY" ]]; then
    die "option 'repository' is empty"
fi
if [[ -z "$PASSPHRASE" ]]; then
    die "option 'passphrase' is empty (unencrypted repositories are not supported)"
fi

COMPRESSION="$(opt compression)"
COMPRESSION="${COMPRESSION:-auto,zstd}"
if [[ "$(opt debug)" == "true" ]]; then
    BORG_LOG=(--debug)
else
    BORG_LOG=(--info)
fi

export BORG_REPO="$REPOSITORY"
export BORG_PASSPHRASE="$PASSPHRASE"
unset PASSPHRASE
export BORG_BASE_DIR=/config/borg
export BORG_RSH="ssh -i ${KEY} -o UserKnownHostsFile=${KNOWN_HOSTS} -o StrictHostKeyChecking=accept-new \
-o ServerAliveInterval=10 -o ServerAliveCountMax=30"
mkdir -p "$BORG_BASE_DIR"

# ---------------------------------------------------------------- ssh key
STEP="ssh key"
mkdir -p "$SSH_DIR"
chmod 700 "$SSH_DIR"
if [[ ! -f "$KEY" ]]; then
    bashio::log.info "Generating a new ed25519 SSH key"
    ssh-keygen -q -t ed25519 -N '' -C "home-assistant-borg" -f "$KEY"
fi
bashio::log.info "Public SSH key (give it access to the borg repository):"
cat "${KEY}.pub"

# ---------------------------------------------------------------- repository
STEP="repository access"
if ! borg info >/dev/null 2>&1; then
    bashio::log.info "Repository not readable, trying borg init (fails safely if it already exists)"
    STEP="borg init"
    borg init --encryption=repokey-blake2
    bashio::log.warning "New repository created. Keep the passphrase safe; the key is stored in the repository."
    STEP="repository access"
    borg info >/dev/null
fi

# ---------------------------------------------------------------- HA backup
STEP="create HA backup"
NAME="${PREFIX}$(date +%Y-%m-%d_%H.%M)"
APPS="$(jq -c '.backup_apps // []' "$OPTIONS")"
FOLDERS="$(jq -c '.backup_folders // []' "$OPTIONS")"
touch "$MARKER"
if [[ "$APPS" == "[]" && "$FOLDERS" == "[]" ]]; then
    bashio::log.info "Creating full HA backup ${NAME}"
    BODY="$(jq -nc --arg n "$NAME" '{name: $n, compressed: false}')"
    RESP="$(api POST /backups/new/full "$BODY")"
else
    bashio::log.info "Creating partial HA backup ${NAME}"
    BODY="$(jq -nc --arg n "$NAME" --argjson a "$APPS" --argjson f "$FOLDERS" \
        '{name: $n, compressed: false, homeassistant: true, addons: $a, folders: $f}')"
    RESP="$(api POST /backups/new/partial "$BODY")"
fi
if ! api_ok "$RESP"; then
    die "create HA backup: $(jq -r '.message // "unknown error"' <<<"$RESP")"
fi
SLUG="$(jq -r '.data.slug' <<<"$RESP")"

STEP="check HA backup"
INFO="$(api GET "/backups/${SLUG}/info")"
if ! api_ok "$INFO"; then
    die "read HA backup info"
fi
if [[ "$(jq -r '.data.protected' <<<"$INFO")" != "false" ]]; then
    die "HA backup is password-protected; borg cannot dedupe it"
fi

# The file name is not the slug on current Supervisor versions: find the new .tar and match its backup.json slug.
TAR=""
while IFS= read -r -d '' f; do
    s="$( { tar -xOf "$f" ./backup.json 2>/dev/null || tar -xOf "$f" backup.json 2>/dev/null; } \
        | jq -r '.slug // empty' 2>/dev/null || true)"
    if [[ "$s" == "$SLUG" ]]; then
        TAR="$f"
    fi
done < <(find /backup -maxdepth 1 -type f -name '*.tar' -newer "$MARKER" -print0)
if [[ -z "$TAR" ]]; then
    die "backup file for ${SLUG} not found in /backup"
fi

# ---------------------------------------------------------------- unpack
STEP="unpack HA backup"
rm -rf "$WORK"
mkdir -p "$WORK/ha"
tar -C "$WORK/ha" -xf "$TAR"
shopt -s nullglob
for inner in "$WORK"/ha/*.tar.gz "$WORK"/ha/*.tar; do
    dir="${inner%.tar.gz}"
    dir="${dir%.tar}"
    mkdir -p "$dir"
    if [[ "$inner" == *.tar.gz ]]; then
        tar -C "$dir" -xzf "$inner"
    else
        tar -C "$dir" -xf "$inner"
    fi
    rm -f "$inner"
done
shopt -u nullglob

# ---------------------------------------------------------------- borg
STEP="borg create"
cd "$WORK"
borg create "${BORG_LOG[@]}" --stats --compression "$COMPRESSION" "::ha-{now:%Y-%m-%dT%H:%M:%S}" ha
cd /

PRUNE=()
for period in daily weekly monthly yearly; do
    value="$(opt "keep_${period}")"
    if [[ -n "$value" && "$value" != "0" ]]; then
        PRUNE+=("--keep-${period}=${value}")
    fi
done
if (( ${#PRUNE[@]} > 0 )); then
    STEP="borg prune"
    borg prune "${BORG_LOG[@]}" --list --stats "${PRUNE[@]}"
    STEP="borg compact"
    borg compact "${BORG_LOG[@]}"
else
    bashio::log.warning "No retention configured: archives are never pruned"
fi

CHECK_DAY="$(opt check_weekday)"
if [[ -n "$CHECK_DAY" && "$CHECK_DAY" != "0" && "$(date +%u)" == "$CHECK_DAY" ]]; then
    STEP="borg check"
    borg check "${BORG_LOG[@]}"
fi

# ---------------------------------------------------------------- HA cleanup (only after success)
STEP="remove HA backups"
LIST="$(api GET /backups)"
if ! api_ok "$LIST"; then
    die "list HA backups"
fi
while IFS= read -r s; do
    if [[ -n "$s" ]]; then
        RESP="$(api DELETE "/backups/${s}")"
        if ! api_ok "$RESP"; then
            die "remove HA backup ${s}"
        fi
    fi
done < <(jq -r --arg p "$PREFIX" '.data.backups[] | select(.name | startswith($p)) | .slug' <<<"$LIST")

STEP="done"
gatus_push true
bashio::log.info "Backup finished"
