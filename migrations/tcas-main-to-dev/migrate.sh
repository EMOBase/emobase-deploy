#!/usr/bin/env bash
#
# Phased migration helper for the Tcas deployment.
# The runbook is README.md in this directory.
#
# This script automates the mechanical steps. It never deletes old volumes and
# stops with an error when a human decision is needed.

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG="${MIGRATION_CONFIG:-$SCRIPT_DIR/migration.env}"
# shellcheck source=../../lib/species-env.sh
source "$SCRIPT_DIR/../../lib/species-env.sh"
DRY_RUN=0
ASSUME_YES=0
FORCE=0
KEEP_NEW=0
APPLY=0
COMMAND=
ES_SNAPSHOT=

usage() {
  cat <<'EOF'
Usage: ./migrate.sh [options] <command>

Commands:
  init            ask for paths and URLs and write migration.env
  check           validate config, paths, commands and portal release
  prepare         write config and clone emobase-infra (requires check first;
                  no data copy, no containers)
  transfer        copy all data while the old site stays live
  verify          check the new stack on NEW_HTTP_PORT and the portal Keycloak
  finish          move the new stack to the old HTTP port, stop the old stack
  rollback        stop the new stack, move it back to NEW_HTTP_PORT, start the old stack
  cleanup         print the post-retention teardown; --apply runs it

Options:
  --config FILE  use FILE instead of migration.env
  --dry-run      print commands without execution
  --yes, -y      do not ask for confirmations
  --force        overwrite migration.env or the new .env if it already exists
  --keep-new     rollback: leave the new stack running on NEW_HTTP_PORT
  --apply        cleanup: after confirmation, stop the old stack and remove
                 its volumes
  -h, --help     show this help
EOF
}

log()  { printf '==> %s\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

run() {
  if (( DRY_RUN )); then
    printf '+'
    printf ' %q' "$@"
    printf '\n'
  else
    "$@"
  fi
}

run_in() {
  local dir=$1
  shift
  if (( DRY_RUN )); then
    printf '+ cd %q &&' "$dir"
    printf ' %q' "$@"
    printf '\n'
  else
    ( cd "$dir" && "$@" )
  fi
}

confirm() {
  if (( DRY_RUN )); then
    log "would ask: $1"
    return 0
  fi
  (( ASSUME_YES )) && return 0
  local answer
  read -r -p "$1 [y/N] " answer
  [[ "$answer" == y || "$answer" == Y || "$answer" == yes ]]
}

ask() {
  local var="$1" label="$2" default="$3" validator="${4:-}" error="${5:-Invalid value}" value
  if [[ -n "${!var:-}" ]]; then
    if [[ -n "$validator" ]] && ! "$validator" "${!var}"; then
      die "$error: ${!var}"
    fi
    return 0
  fi
  if (( ASSUME_YES )); then
    printf -v "$var" '%s' "$default"
    if [[ -n "$validator" ]] && ! "$validator" "$default"; then
      die "$error: $default"
    fi
    return 0
  fi
  [[ -t 0 ]] || die "cannot ask for $label: stdin is not a terminal (use --yes or set $var)"
  while true; do
    if [[ -n "$default" ]]; then
      read -r -e -p "$label [$default]: " value
    else
      read -r -e -p "$label: " value
    fi
    value="${value:-$default}"
    if [[ -z "$validator" ]] || "$validator" "$value"; then
      printf -v "$var" '%s' "$value"
      return 0
    fi
    printf 'ERROR: %s\n' "$error" >&2
  done
}

resolve_path() {
  python3 - "$1" <<'PY'
import os
import sys

print(os.path.abspath(os.path.expanduser(sys.argv[1])))
PY
}

valid_url() {
  [[ "$1" =~ ^https?://[^/]+ ]]
}

valid_port() {
  [[ "$1" =~ ^[0-9]+$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

valid_project() {
  [[ "$1" =~ ^[a-z0-9][a-z0-9_-]*$ ]]
}

valid_es_mode() {
  [[ "$1" == snapshot || "$1" == rebuild ]]
}

valid_image_mode() {
  [[ "$1" == auto || "$1" == copy || "$1" == mount ]]
}

valid_nonempty() {
  [[ -n "$1" ]]
}

valid_old_checkout() {
  [[ -d "$1" && -f "$1/.env" ]]
}

valid_new_workspace() {
  [[ "$1" != "$OLD_SPECIES_DIR" && "$1" != "$OLD_SPECIES_DIR"/* ]]
}

ask_path() {
  local var="$1" label="$2" default="$3" validator="${4:-}" error="${5:-Invalid path}" value
  if [[ -n "${!var:-}" ]]; then
    value=$(resolve_path "${!var}")
  elif (( ASSUME_YES )); then
    value=$(resolve_path "$default")
  else
    [[ -t 0 ]] || die "cannot ask for $label: stdin is not a terminal (use --yes or set $var)"
    while true; do
      if [[ -n "$default" ]]; then
        read -r -e -p "$label [$default]: " value
      else
        read -r -e -p "$label: " value
      fi
      value="${value:-$default}"
      [[ -n "$value" ]] || { printf 'ERROR: %s is required\n' "$label" >&2; continue; }
      value=$(resolve_path "$value")
      if [[ -z "$validator" ]] || "$validator" "$value"; then
        printf -v "$var" '%s' "$value"
        return 0
      fi
      printf 'ERROR: %s\n' "$error" >&2
    done
  fi
  [[ -n "$value" ]] || die "$error: $label is required"
  if [[ -n "$validator" ]] && ! "$validator" "$value"; then
    die "$error: $value"
  fi
  printf -v "$var" '%s' "$value"
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

env_get() {
  local file=$1 key=$2 line value
  [[ -f "$file" ]] || return 1
  line=$(grep -E "^${key}=" "$file" | tail -n1 || true)
  [[ -n "$line" ]] || return 1
  value=${line#*=}
  value=${value%$'\r'}
  value=${value#\"}; value=${value%\"}
  value=${value#\'}; value=${value%\'}
  printf '%s' "$value"
}

set_env() {
  local file=$1 key=$2 value=$3
  if (( DRY_RUN )); then
    log "would set $key in $file"
    return
  fi
  python3 - "$file" "$key" "$value" <<'PY'
import os
import sys
import tempfile

path, key, value = sys.argv[1:4]
lines = []
if os.path.exists(path):
    with open(path, encoding="utf-8") as handle:
        lines = handle.readlines()

out = []
done = False
for line in lines:
    if line.startswith(key + "="):
        if not done:
            out.append(f"{key}={value}\n")
            done = True
        continue
    out.append(line)
if not done:
    out.append(f"{key}={value}\n")

directory = os.path.dirname(path) or "."
fd, tmp = tempfile.mkstemp(dir=directory, prefix=".env-")
try:
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        handle.writelines(out)
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)
except Exception:
    os.unlink(tmp)
    raise
PY
}

old_compose() {
  local args=(-f compose.yml)
  if [[ -f "$OLD_SPECIES_DIR/compose.tcas.yml" ]]; then
    args+=(-f compose.tcas.yml)
  fi
  ( cd "$OLD_SPECIES_DIR" && docker compose "${args[@]}" "$@" )
}

new_compose() {
  ( cd "$NEW_SPECIES_DIR" && docker compose "$@" )
}

infra_compose() {
  ( cd "$INFRA_DIR" && docker compose "$@" )
}

old_compose_run() {
  local args=(-f compose.yml)
  if [[ -f "$OLD_SPECIES_DIR/compose.tcas.yml" ]]; then
    args+=(-f compose.tcas.yml)
  fi
  run_in "$OLD_SPECIES_DIR" docker compose "${args[@]}" "$@"
}

new_compose_run() {
  run_in "$NEW_SPECIES_DIR" docker compose "$@"
}

infra_compose_run() {
  run_in "$INFRA_DIR" docker compose "$@"
}

load_context() {
  [[ -f "$CONFIG" ]] || die "config not found: $CONFIG (copy migration.env.example)"
  # shellcheck disable=SC1090
  source "$CONFIG"

  : "${OLD_SPECIES_DIR:?OLD_SPECIES_DIR is required}"
  : "${NEW_WORKSPACE:?NEW_WORKSPACE is required}"
  : "${TCAS_URL:?TCAS_URL is required}"
  : "${PORTAL_URL:?PORTAL_URL is required}"
  TCAS_URL=$(trim_url "$TCAS_URL")
  PORTAL_URL=$(trim_url "$PORTAL_URL")

  OLD_ENV="$OLD_SPECIES_DIR/.env"
  [[ -f "$OLD_ENV" ]] || die "old .env not found: $OLD_ENV"

  SPECIES_CODE="${SPECIES_CODE:-Tcas}"
  NEW_PROJECT="${NEW_PROJECT:-tcas}"
  NEW_HTTP_PORT="${NEW_HTTP_PORT:-9092}"
  NEW_ES_PORT="${NEW_ES_PORT:-9204}"
  REALM="${KEYCLOAK_REALM:-${REALM:-}}"
  CLIENT_ID="${KEYCLOAK_CLIENT_ID:-${CLIENT_ID:-}}"
  ES_MODE="${ES_MODE:-snapshot}"
  IMAGE_MODE="${IMAGE_MODE:-auto}"
  IMAGE_MOUNT_SOURCE="${IMAGE_MOUNT_SOURCE:-}"
  case "$IMAGE_MODE" in
    auto|copy|mount) ;;
    *) die "IMAGE_MODE must be auto, copy or mount" ;;
  esac
  INFRA_REPO="${INFRA_REPO:-https://github.com/EMOBase/emobase-infra.git}"
  EMOBASE_WEB_IMAGE="${EMOBASE_WEB_IMAGE:-ghcr.io/emobase/emobase-web:dev}"
  OBA_IMAGE="${OBA_IMAGE:-jboss/base-jdk:7}"

  NEW_SPECIES_DIR="${NEW_SPECIES_DIR:-$NEW_WORKSPACE/$SPECIES_CODE}"
  INFRA_DIR="$NEW_WORKSPACE/infra"
  BACKUP_DIR="${BACKUP_DIR:-$NEW_WORKSPACE/backup}"
  KEYCLOAK_PUBLIC_URL="${KEYCLOAK_PUBLIC_URL:-$PORTAL_URL/keycloak}"
  KEYCLOAK_PUBLIC_URL=$(trim_url "$KEYCLOAK_PUBLIC_URL")
  TCAS_HOST=$(python3 - "$TCAS_URL" <<'PY'
import sys
from urllib.parse import urlsplit

print(urlsplit(sys.argv[1]).hostname or "")
PY
)
  [[ -n "$TCAS_HOST" ]] || die "TCAS_URL has no host: $TCAS_URL"
  NEW_DIRECTUS_DB="${NEW_DIRECTUS_DB:-directus_${NEW_PROJECT}}"
  NEW_ES_PREFIX="${NEW_ES_PREFIX:-$NEW_PROJECT}"
  OLD_ES_PORT="${OLD_ES_PORT:-9202}"
  OLD_ES_URL="http://127.0.0.1:$OLD_ES_PORT"
  OLD_ES_PREFIX=$(env_get "$OLD_ENV" EMOBASE_ES_INDEX_PREFIX || true)
  NEW_ES_URL="http://127.0.0.1:$NEW_ES_PORT"

  NEW_INFRA_MYSQL_PASSWORD=""
  OLD_PROJECT=$(env_get "$OLD_ENV" COMPOSE_PROJECT_NAME || true)
  OLD_PROJECT="${OLD_PROJECT:-$(basename "$OLD_SPECIES_DIR" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9_-')}"
  OLD_HTTP_PORT=$(env_get "$OLD_ENV" HTTP_PORT || true)
  OLD_HTTP_PORT="${OLD_HTTP_PORT:-9090}"

  [[ "$NEW_PROJECT" =~ ^[a-z0-9][a-z0-9_-]*$ ]] \
    || die "NEW_PROJECT must be lowercase letters, digits, underscore or hyphen"
  [[ "$NEW_ES_PREFIX" =~ ^[a-z0-9][a-z0-9_-]*$ ]] \
    || die "NEW_ES_PREFIX must be lowercase letters, digits, underscore or hyphen"

  OLD_DIRECTUS_DB="directus"
  OLD_DIRECTUS_VOLUME="${OLD_PROJECT}_directus-data"
  NEW_DIRECTUS_VOLUME="${NEW_PROJECT}_directus-data"

  OLD_MYSQL_PASSWORD=$(env_get "$OLD_ENV" MYSQL_ROOT_PASSWORD || true)
  OLD_DIRECTUS_SECRET=$(env_get "$OLD_ENV" DIRECTUS_SECRET || true)
  OLD_DIRECTUS_ADMIN_EMAIL=$(env_get "$OLD_ENV" DIRECTUS_ADMIN_EMAIL || true)
  OLD_DIRECTUS_ADMIN_PASSWORD=$(env_get "$OLD_ENV" DIRECTUS_ADMIN_PASSWORD || true)
  CLIENT_SECRET="${KEYCLOAK_CLIENT_SECRET:-${CLIENT_SECRET:-}}"
  OLD_SSR_SECRET=$(env_get "$OLD_ENV" SSR_OIDC_SESSION_SECRET || true)
  COCO_USERNAME="${COCO_USERNAME:-}"
  OLD_UID=$(env_get "$OLD_ENV" UID || true)
  OLD_GID=$(env_get "$OLD_ENV" GID || true)

  OLD_PUBLIC_DATA_DIR=$(env_get "$OLD_ENV" PUBLIC_DATA_DIR || true)
  OLD_PRIVATE_DATA_DIR=$(env_get "$OLD_ENV" PRIVATE_DATA_DIR || true)
  OLD_IMAGE_DIR=$(env_get "$OLD_ENV" IMAGE_DIR || true)
  OLD_PUBLIC_DATA_DIR="${OLD_PUBLIC_DATA_DIR:-./data/public}"
  OLD_PRIVATE_DATA_DIR="${OLD_PRIVATE_DATA_DIR:-./data/private}"
  OLD_IMAGE_DIR="${OLD_IMAGE_DIR:-./images}"

  if [[ "$OLD_IMAGE_DIR" == /* ]]; then
    OLD_IMAGE_PATH="$OLD_IMAGE_DIR"
  else
    OLD_IMAGE_PATH="$OLD_SPECIES_DIR/$OLD_IMAGE_DIR"
  fi

  IMAGE_LAYOUT=""
  IMAGE_ACTION=""
  IMAGE_TARGET=""

  if [[ "$OLD_IMAGE_DIR" == /* ]]; then
    IMAGE_LAYOUT="direct"
  elif [[ -L "$OLD_IMAGE_PATH" ]]; then
    IMAGE_LAYOUT="whole-symlink"
  elif [[ -d "$OLD_IMAGE_PATH" ]]; then
    local mount_target=""
    local image_real=""
    image_real=$(readlink -f "$OLD_IMAGE_PATH" 2>/dev/null || true)
    if command -v findmnt >/dev/null 2>&1; then
      mount_target=$(findmnt -T "$OLD_IMAGE_PATH" -no TARGET 2>/dev/null | head -n1 || true)
    fi
    if [[ -n "$mount_target" && -n "$image_real" && "$(readlink -f "$mount_target" 2>/dev/null || printf '%s' "$mount_target")" == "$image_real" ]]; then
      IMAGE_LAYOUT="whole-mount"
    elif find "$OLD_IMAGE_PATH" -maxdepth 1 -type l -print -quit 2>/dev/null | grep -q .; then
      IMAGE_LAYOUT="symlink-farm"
    else
      IMAGE_LAYOUT="real-files"
    fi
  fi

  NEW_IMAGE_DIR="./images"
  case "$IMAGE_LAYOUT" in
    direct)
      IMAGE_TARGET="$OLD_IMAGE_PATH"
      case "$IMAGE_MODE" in
        auto|mount) IMAGE_ACTION="direct" ;;
        copy) IMAGE_ACTION="copy" ;;
      esac
      ;;
    whole-symlink|whole-mount)
      IMAGE_TARGET=$(readlink -f "$OLD_IMAGE_PATH" 2>/dev/null || printf '%s' "$OLD_IMAGE_PATH")
      case "$IMAGE_MODE" in
        auto|mount) IMAGE_ACTION="link" ;;
        copy) IMAGE_ACTION="copy" ;;
      esac
      ;;
    symlink-farm)
      IMAGE_TARGET="$OLD_IMAGE_PATH"
      case "$IMAGE_MODE" in
        auto|mount) IMAGE_ACTION="mount" ;;
        copy) IMAGE_ACTION="copy" ;;
      esac
      ;;
    real-files)
      IMAGE_TARGET="$OLD_IMAGE_PATH"
      case "$IMAGE_MODE" in
        auto|copy) IMAGE_ACTION="copy" ;;
        mount) IMAGE_ACTION="invalid" ;;
      esac
      ;;
    "") IMAGE_ACTION="invalid" ;;
  esac
  if [[ "$IMAGE_ACTION" == "direct" ]]; then
    NEW_IMAGE_DIR="$IMAGE_TARGET"
  fi

  if [[ "$IMAGE_ACTION" == "mount" && -z "$IMAGE_MOUNT_SOURCE" ]]; then
    local image_link image_target
    image_link=$(find "$OLD_IMAGE_PATH" -maxdepth 1 -type l -print -quit 2>/dev/null || true)
    if [[ -n "$image_link" ]]; then
      image_target=$(readlink -f "$image_link" 2>/dev/null || true)
      [[ -n "$image_target" ]] && IMAGE_MOUNT_SOURCE=$(dirname "$image_target")
    fi
  fi

  require_keycloak_values
}

require_keycloak_values() {
  local missing=()
  [[ -n "$REALM" ]] || missing+=("KEYCLOAK_REALM")
  [[ -n "$CLIENT_ID" ]] || missing+=("KEYCLOAK_CLIENT_ID")
  [[ -n "$CLIENT_SECRET" ]] || missing+=("KEYCLOAK_CLIENT_SECRET")
  [[ -n "$COCO_USERNAME" ]] || missing+=("COCO_USERNAME")
  [[ -n "$COCO_PASSWORD" ]] || missing+=("COCO_PASSWORD")
  (( ${#missing[@]} == 0 )) \
    || die "migration.env is missing: ${missing[*]}; configure the realm on the portal host and copy the values (Step 3)"
}

require_old_values() {
  local missing=()
  [[ -n "$OLD_MYSQL_PASSWORD" ]] || missing+=("MYSQL_ROOT_PASSWORD")
  [[ -n "$OLD_DIRECTUS_SECRET" ]] || missing+=("DIRECTUS_SECRET")
  [[ -n "$OLD_DIRECTUS_ADMIN_EMAIL" ]] || missing+=("DIRECTUS_ADMIN_EMAIL")
  [[ -n "$OLD_DIRECTUS_ADMIN_PASSWORD" ]] || missing+=("DIRECTUS_ADMIN_PASSWORD")
  [[ -n "$OLD_SSR_SECRET" ]] || missing+=("SSR_OIDC_SESSION_SECRET")
  (( ${#missing[@]} == 0 )) || die "old .env is missing: ${missing[*]}"
}

port_busy() {
  local port=$1
  if command -v ss >/dev/null 2>&1; then
    ss -ltn 2>/dev/null | awk '{print $4}' | grep -Eq "[:.]${port}$"
  elif command -v lsof >/dev/null 2>&1; then
    lsof -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1
  else
    return 1
  fi
}

path_writable_by() {
  local path=$1 uid=$2 gid=$3 owner group mode bits info
  [[ -e "$path" ]] || return 1

  if command -v findmnt >/dev/null 2>&1; then
    local opts
    opts=$(findmnt -T "$path" -no OPTIONS 2>/dev/null || true)
    case ",$opts," in
      *",ro,"*) return 1 ;;
    esac
  fi

  if info=$(stat -c '%u %g %a' "$path" 2>/dev/null); then
    read -r owner group mode <<< "$info"
  elif info=$(stat -f '%u %g %Lp' "$path" 2>/dev/null); then
    read -r owner group mode <<< "$info"
  else
    return 1
  fi

  (( uid == 0 )) && return 0
  bits=$((8#$mode))
  if (( uid == owner && (bits & 0200) != 0 )); then
    return 0
  fi
  if (( gid == group && (bits & 0020) != 0 )); then
    return 0
  fi
  (( bits & 0002 ))
}

cmd_init() {
  need_cmd python3
  local example="$SCRIPT_DIR/migration.env.example"
  [[ -f "$example" ]] || die "example config not found: $example"

  if [[ -e "$CONFIG" ]]; then
    if (( FORCE || DRY_RUN )); then
      :
    elif (( ASSUME_YES )); then
      die "$CONFIG already exists; use --force to overwrite"
    elif [[ -t 0 ]] && confirm "Overwrite $CONFIG?"; then
      :
    else
      log "keeping existing config: $CONFIG"
      return 0
    fi
  fi

  local cfg_old cfg_ws cfg_backup cfg_tcas cfg_portal cfg_kc
  local cfg_http cfg_es cfg_project cfg_species cfg_realm cfg_client
  local cfg_client_secret cfg_coco_user cfg_coco_pass
  local cfg_es_mode cfg_image_mode cfg_web cfg_oba
  cfg_old=$(env_get "$CONFIG" OLD_SPECIES_DIR || true)
  cfg_ws=$(env_get "$CONFIG" NEW_WORKSPACE || true)
  cfg_backup=$(env_get "$CONFIG" BACKUP_DIR || true)
  cfg_tcas=$(env_get "$CONFIG" TCAS_URL || true)
  cfg_portal=$(env_get "$CONFIG" PORTAL_URL || true)
  cfg_kc=$(env_get "$CONFIG" KEYCLOAK_PUBLIC_URL || true)
  cfg_http=$(env_get "$CONFIG" NEW_HTTP_PORT || true)
  cfg_es=$(env_get "$CONFIG" NEW_ES_PORT || true)
  cfg_project=$(env_get "$CONFIG" NEW_PROJECT || true)
  cfg_species=$(env_get "$CONFIG" SPECIES_CODE || true)
  cfg_realm=$(env_get "$CONFIG" KEYCLOAK_REALM || true)
  [[ -n "$cfg_realm" ]] || cfg_realm=$(env_get "$CONFIG" REALM || true)
  cfg_client=$(env_get "$CONFIG" KEYCLOAK_CLIENT_ID || true)
  [[ -n "$cfg_client" ]] || cfg_client=$(env_get "$CONFIG" CLIENT_ID || true)
  cfg_client_secret=$(env_get "$CONFIG" KEYCLOAK_CLIENT_SECRET || true)
  [[ -n "$cfg_client_secret" ]] || cfg_client_secret=$(env_get "$CONFIG" CLIENT_SECRET || true)
  cfg_coco_user=$(env_get "$CONFIG" COCO_USERNAME || true)
  cfg_coco_pass=$(env_get "$CONFIG" COCO_PASSWORD || true)
  cfg_es_mode=$(env_get "$CONFIG" ES_MODE || true)
  cfg_image_mode=$(env_get "$CONFIG" IMAGE_MODE || true)
  cfg_web=$(env_get "$CONFIG" EMOBASE_WEB_IMAGE || true)
  cfg_oba=$(env_get "$CONFIG" OBA_IMAGE || true)

  local ws_default=${cfg_ws:-$(resolve_path "$SCRIPT_DIR/../../..")}

  ask_path OLD_SPECIES_DIR "Old Tcas checkout" \
    "$cfg_old" valid_old_checkout "Enter a directory containing .env"
  local old_public old_species
  old_public=$(env_get "$OLD_SPECIES_DIR/.env" PUBLIC_SERVER || true)
  if [[ -z "$old_public" ]]; then
    old_public=$(env_get "$OLD_SPECIES_DIR/.env" TCAS_URL || true)
  fi
  old_species=$(env_get "$OLD_SPECIES_DIR/.env" MAIN_SPECIES || true)
  ask_path NEW_WORKSPACE "New workspace" \
    "$ws_default" valid_new_workspace "Must be outside the old checkout"
  ask_path BACKUP_DIR "Backup directory" \
    "${cfg_backup:-$NEW_WORKSPACE/backup}"

  ask TCAS_URL "Final Tcas URL" "${cfg_tcas:-$old_public}" valid_url \
    "Enter an http(s) URL"
  ask PORTAL_URL "Portal URL" "${cfg_portal:-https://emobase.uni-goettingen.de/}" valid_url "Enter an http(s) URL"
  ask KEYCLOAK_PUBLIC_URL "Final Keycloak URL" \
    "${cfg_kc:-${PORTAL_URL%/}/keycloak}" valid_url "Enter an http(s) URL"
  TCAS_URL=$(trim_url "$TCAS_URL")
  KEYCLOAK_PUBLIC_URL=$(trim_url "$KEYCLOAK_PUBLIC_URL")
  PORTAL_URL=$(trim_url "$PORTAL_URL")
  KEYCLOAK_PUBLIC_URL="${KEYCLOAK_PUBLIC_URL:-${PORTAL_URL%/}/keycloak}"
  KEYCLOAK_PUBLIC_URL=$(trim_url "$KEYCLOAK_PUBLIC_URL")

  NEW_HTTP_PORT="${NEW_HTTP_PORT:-${cfg_http:-9092}}"
  NEW_ES_PORT="${NEW_ES_PORT:-${cfg_es:-9204}}"
  NEW_PROJECT="${NEW_PROJECT:-${cfg_project:-tcas}}"
  SPECIES_CODE="${cfg_species:-${old_species:-Tcas}}"
  REALM="${KEYCLOAK_REALM:-${cfg_realm:-}}"
  CLIENT_ID="${KEYCLOAK_CLIENT_ID:-${cfg_client:-}}"
  CLIENT_SECRET="${KEYCLOAK_CLIENT_SECRET:-${CLIENT_SECRET:-${cfg_client_secret:-}}}"
  COCO_USERNAME="${COCO_USERNAME:-${cfg_coco_user:-}}"
  COCO_PASSWORD="${COCO_PASSWORD:-${cfg_coco_pass:-}}"
  ES_MODE="${ES_MODE:-${cfg_es_mode:-snapshot}}"
  IMAGE_MODE="${IMAGE_MODE:-${cfg_image_mode:-auto}}"
  EMOBASE_WEB_IMAGE="${EMOBASE_WEB_IMAGE:-${cfg_web:-ghcr.io/emobase/emobase-web:dev}}"
  OBA_IMAGE="${OBA_IMAGE:-${cfg_oba:-jboss/base-jdk:7}}"

  valid_port "$NEW_HTTP_PORT" || die "invalid NEW_HTTP_PORT: $NEW_HTTP_PORT"
  valid_port "$NEW_ES_PORT" || die "invalid NEW_ES_PORT: $NEW_ES_PORT"
  valid_project "$NEW_PROJECT" || die "invalid NEW_PROJECT: $NEW_PROJECT"
  valid_es_mode "$ES_MODE" || die "invalid ES_MODE: $ES_MODE"
  valid_image_mode "$IMAGE_MODE" || die "invalid IMAGE_MODE: $IMAGE_MODE"
  [[ -n "$SPECIES_CODE" ]] || die "SPECIES_CODE must not be empty"

  if (( DRY_RUN )); then
    log "would write $CONFIG"
    printf 'OLD_SPECIES_DIR=%s\n' "$OLD_SPECIES_DIR"
    printf 'NEW_WORKSPACE=%s\n' "$NEW_WORKSPACE"
    printf 'BACKUP_DIR=%s\n' "$BACKUP_DIR"
    printf 'TCAS_URL=%s\n' "$TCAS_URL"
    printf 'PORTAL_URL=%s\n' "$PORTAL_URL"
    printf 'KEYCLOAK_PUBLIC_URL=%s\n' "$KEYCLOAK_PUBLIC_URL"
    printf 'NEW_HTTP_PORT=%s\n' "$NEW_HTTP_PORT"
    printf 'NEW_ES_PORT=%s\n' "$NEW_ES_PORT"
    printf 'NEW_PROJECT=%s\n' "$NEW_PROJECT"
    printf 'SPECIES_CODE=%s\n' "$SPECIES_CODE"
    printf 'KEYCLOAK_REALM=%s\n' "$REALM"
    printf 'KEYCLOAK_CLIENT_ID=%s\n' "$CLIENT_ID"
    printf 'KEYCLOAK_CLIENT_SECRET=%s\n' "$CLIENT_SECRET"
    printf 'COCO_USERNAME=%s\n' "$COCO_USERNAME"
    printf 'COCO_PASSWORD=%s\n' "$COCO_PASSWORD"
    printf 'ES_MODE=%s\n' "$ES_MODE"
    printf 'IMAGE_MODE=%s\n' "$IMAGE_MODE"
    printf 'EMOBASE_WEB_IMAGE=%s\n' "$EMOBASE_WEB_IMAGE"
    printf 'OBA_IMAGE=%s\n' "$OBA_IMAGE"
    return 0
  fi

  python3 - "$example" "$CONFIG" \
    "OLD_SPECIES_DIR=$OLD_SPECIES_DIR" \
    "NEW_WORKSPACE=$NEW_WORKSPACE" \
    "BACKUP_DIR=$BACKUP_DIR" \
    "TCAS_URL=$TCAS_URL" \
    "PORTAL_URL=$PORTAL_URL" \
    "KEYCLOAK_PUBLIC_URL=$KEYCLOAK_PUBLIC_URL" \
    "NEW_HTTP_PORT=$NEW_HTTP_PORT" \
    "NEW_ES_PORT=$NEW_ES_PORT" \
    "NEW_PROJECT=$NEW_PROJECT" \
    "SPECIES_CODE=$SPECIES_CODE" \
    "KEYCLOAK_REALM=$REALM" \
    "KEYCLOAK_CLIENT_ID=$CLIENT_ID" \
    "KEYCLOAK_CLIENT_SECRET=$CLIENT_SECRET" \
    "COCO_USERNAME=$COCO_USERNAME" \
    "COCO_PASSWORD=$COCO_PASSWORD" \
    "ES_MODE=$ES_MODE" \
    "IMAGE_MODE=$IMAGE_MODE" \
    "EMOBASE_WEB_IMAGE=$EMOBASE_WEB_IMAGE" \
    "OBA_IMAGE=$OBA_IMAGE" <<'PY'
import os
import shlex
import sys
import tempfile

example, config = sys.argv[1], sys.argv[2]
pairs = dict(arg.split("=", 1) for arg in sys.argv[3:])

with open(example, encoding="utf-8") as handle:
    lines = handle.readlines()

out = []
seen = set()
for line in lines:
    stripped = line.lstrip()
    if "=" in line and not stripped.startswith("#"):
        key = line.split("=", 1)[0].strip()
        if key in pairs:
            out.append(f"{key}={shlex.quote(pairs[key])}\n")
            seen.add(key)
            continue
    out.append(line)

for key, value in pairs.items():
    if key not in seen:
        out.append(f"{key}={shlex.quote(value)}\n")

directory = os.path.dirname(config) or "."
fd, tmp = tempfile.mkstemp(dir=directory, prefix=".env-")
try:
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        handle.writelines(out)
    os.chmod(tmp, 0o600)
    os.replace(tmp, config)
except Exception:
    os.unlink(tmp)
    raise
PY

  log "wrote $CONFIG"
  printf 'Other values use defaults or the old config. Edit migration.env to change them.\n'
  printf '\nNext:\n'
  printf '  1. On the portal host:\n'
  printf '     emobase keycloak config-species %q --origin %q\n' "$SPECIES_CODE" "$TCAS_URL"
  printf '  2. Copy the printed KEYCLOAK_* / COCO_* block into %s.\n' "$CONFIG"
  printf '  3. ./migrate.sh check\n'
}

cmd_check() {
  load_context
  log "checking commands"
  local c
  for c in docker git rsync curl tar python3; do need_cmd "$c"; done
  docker compose version >/dev/null

  log "checking paths"
  [[ -d "$OLD_SPECIES_DIR" ]] || die "old checkout not found: $OLD_SPECIES_DIR"
  [[ "$OLD_PROJECT" != "$NEW_PROJECT" ]] || die "old and new project names are both '$OLD_PROJECT'"
  case "$NEW_WORKSPACE" in
    "$OLD_SPECIES_DIR"|"$OLD_SPECIES_DIR"/*) die "NEW_WORKSPACE must be outside OLD_SPECIES_DIR" ;;
  esac
  require_old_values

  log "checking Keycloak"
  curl -fsS "$KEYCLOAK_PUBLIC_URL/realms/$REALM/.well-known/openid-configuration" >/dev/null \
    || die "realm $REALM is not reachable at $KEYCLOAK_PUBLIC_URL; create it on the portal host first"

  log "checking old paths"
  local path_var path resolved
  for path_var in OLD_PUBLIC_DATA_DIR OLD_PRIVATE_DATA_DIR OLD_IMAGE_DIR; do
    path=${!path_var}
    [[ -n "$path" ]] || continue
    if [[ "$path" == /* ]]; then
      resolved="$path"
    else
      resolved="$OLD_SPECIES_DIR/$path"
    fi
    [[ -e "$resolved" ]] || die "old path not found: $path_var=$path"
    [[ -r "$resolved" ]] || die "old path not readable: $path_var=$path"
  done
  case "$OLD_PUBLIC_DATA_DIR" in
    /*) warn "PUBLIC_DATA_DIR is external; it will be reused read-only, not copied: $OLD_PUBLIC_DATA_DIR" ;;
  esac
  case "$ES_MODE" in
    snapshot|rebuild) ;;
    *) die "ES_MODE must be snapshot or rebuild" ;;
  esac

  log "checking image layout"
  printf 'image mode: %s\nimage layout: %s\nimage action: %s\n' \
    "$IMAGE_MODE" "$IMAGE_LAYOUT" "$IMAGE_ACTION"
  local image_uid="${OLD_UID:-1001}"
  local image_gid="${OLD_GID:-1001}"
  case "$IMAGE_LAYOUT" in
    direct)
      [[ -n "$IMAGE_TARGET" && -d "$IMAGE_TARGET" ]] \
        || die "image target not found or not a directory: $IMAGE_TARGET"
      [[ -r "$IMAGE_TARGET" ]] || die "image target not readable: $IMAGE_TARGET"
      if [[ "$IMAGE_ACTION" == "direct" ]]; then
        warn "IMAGE_DIR is absolute; the new stack will use it directly: $IMAGE_TARGET"
        path_writable_by "$IMAGE_TARGET/community-data" "$image_uid" "$image_gid" \
          || die "community-data is not writable by ${image_uid}:${image_gid} at $IMAGE_TARGET/community-data; imageservice requires a writable community-data. Use IMAGE_MODE=copy or make it writable for that user"
      elif [[ "$IMAGE_ACTION" == "copy" ]]; then
        warn "absolute image directory will be copied into ./images"
      fi
      ;;
    whole-symlink|whole-mount)
      [[ -n "$IMAGE_TARGET" && -d "$IMAGE_TARGET" ]] \
        || die "image target not found or not a directory: $IMAGE_TARGET"
      [[ -r "$IMAGE_TARGET" ]] || die "image target not readable: $IMAGE_TARGET"
      if [[ "$IMAGE_ACTION" == "link" ]]; then
        warn "whole image directory will be reused through a symlink: $OLD_IMAGE_PATH -> $IMAGE_TARGET"
        path_writable_by "$IMAGE_TARGET/community-data" "$image_uid" "$image_gid" \
          || die "community-data is not writable by ${image_uid}:${image_gid} at $IMAGE_TARGET/community-data; imageservice requires a writable community-data. Use IMAGE_MODE=copy or make it writable for that user"
      elif [[ "$IMAGE_ACTION" == "copy" ]]; then
        warn "whole image directory will be copied into ./images"
      fi
      ;;
    symlink-farm)
      if [[ "$IMAGE_ACTION" == "copy" ]]; then
        warn "IMAGE_DIR contains symlinks; copy mode will materialize them into ./images"
      elif [[ "$IMAGE_ACTION" == "mount" ]]; then
        [[ -n "$IMAGE_MOUNT_SOURCE" ]] || die \
          "IMAGE_ACTION=mount requires IMAGE_MOUNT_SOURCE (could not derive it from IMAGE_DIR symlinks)"
        [[ -d "$IMAGE_MOUNT_SOURCE" ]] || die "IMAGE_MOUNT_SOURCE not found: $IMAGE_MOUNT_SOURCE"
        [[ -r "$IMAGE_MOUNT_SOURCE" ]] || die "IMAGE_MOUNT_SOURCE not readable: $IMAGE_MOUNT_SOURCE"
        warn "IMAGE_ACTION=mount will bind-mount $IMAGE_MOUNT_SOURCE read-only inside imageservice and phenotypeservice"
        path_writable_by "$OLD_IMAGE_PATH/community-data" "$image_uid" "$image_gid" \
          || die "community-data is not writable by ${image_uid}:${image_gid} at $OLD_IMAGE_PATH/community-data; imageservice requires a writable community-data"
      fi
      ;;
    real-files)
      [[ "$IMAGE_ACTION" == "copy" ]] \
        || die "IMAGE_MODE=mount cannot be used when IMAGE_DIR is a real directory; use IMAGE_MODE=auto or copy"
      warn "IMAGE_DIR is a real directory; it will be copied into ./images"
      ;;
    *)
      die "could not determine image layout for $OLD_IMAGE_PATH"
      ;;
  esac

  log "checking new ports"
  [[ "$NEW_HTTP_PORT" != "$OLD_HTTP_PORT" ]] \
    || die "NEW_HTTP_PORT must differ from the old HTTP_PORT"
  local p
  for p in "$NEW_HTTP_PORT" "$NEW_ES_PORT"; do
    if port_busy "$p"; then die "port $p is already in use"; fi
  done
  if ! port_busy "$OLD_HTTP_PORT"; then
    warn "old site port $OLD_HTTP_PORT is not listening; check HTTP_PORT in $OLD_ENV"
  fi

  if [[ "${SKIP_PORTAL_CHECK:-0}" != "1" ]]; then
    log "checking portal release"
    curl -fsS "$PORTAL_URL/api/genomicsservice/v1/public/versions?status=READY" >/dev/null \
      || die "portal did not return READY versions; publish the Tcas release first"
  fi

  log "checking old volumes and services"
  docker volume inspect "$OLD_DIRECTUS_VOLUME" >/dev/null 2>&1 \
    || die "volume not found: $OLD_DIRECTUS_VOLUME"
  local svc
  for svc in mysql es; do
    old_compose ps --status running --services 2>/dev/null | grep -qx "$svc" \
      || die "old service is not running: $svc"
  done

  if [[ "$ES_MODE" == "snapshot" ]]; then
    log "checking old Elasticsearch and snapshot directory"
    curl -fsS "$OLD_ES_URL/" >/dev/null 2>&1 \
      || warn "old Elasticsearch is not reachable at $OLD_ES_URL; the snapshot step will fail"
    [[ -d "$OLD_SPECIES_DIR/es_bk" ]] \
      || warn "old es_bk not found: $OLD_SPECIES_DIR/es_bk"
  fi

  log "check complete"
  printf 'old project: %s\nold HTTP port: %s\nold public data: %s (reused, not copied)\nimage mode: %s\nimage layout: %s\nimage action: %s\nnew project: %s\nfinal: %s\n' \
    "$OLD_PROJECT" "$OLD_HTTP_PORT" "$OLD_PUBLIC_DATA_DIR" "$IMAGE_MODE" "$IMAGE_LAYOUT" "$IMAGE_ACTION" "$NEW_PROJECT" "$TCAS_URL"
  printf '\n✅ check passed\n'
}

clone_repos() {
  run mkdir -p "$NEW_WORKSPACE"
  if [[ -d "$NEW_SPECIES_DIR/.git" ]]; then
    log "using existing species checkout: $NEW_SPECIES_DIR"
    local branch
    branch=$(git -C "$NEW_SPECIES_DIR" rev-parse --abbrev-ref HEAD 2>/dev/null || true)
    [[ "$branch" == "dev" ]] || warn "species checkout is on '$branch', expected 'dev'"
  elif [[ -e "$NEW_SPECIES_DIR" ]]; then
    die "$NEW_SPECIES_DIR exists but is not a git checkout"
  else
    die "species checkout not found: $NEW_SPECIES_DIR; clone it and run ./migrate.sh init from it (Step 2)"
  fi

  if [[ -d "$INFRA_DIR/.git" ]]; then
    log "using existing infra checkout: $INFRA_DIR"
  elif [[ -e "$INFRA_DIR" ]]; then
    die "$INFRA_DIR exists but is not a git checkout"
  else
    run git clone "$INFRA_REPO" "$INFRA_DIR"
  fi
}

write_infra_env() {
  local env_file="$INFRA_DIR/.env"
  [[ -n "$OLD_MYSQL_PASSWORD" ]] || die "old .env has no MYSQL_ROOT_PASSWORD"

  if (( DRY_RUN )); then
    log "would write $env_file with the old MySQL password"
    NEW_INFRA_MYSQL_PASSWORD="$OLD_MYSQL_PASSWORD"
    return
  fi

  if [[ -f "$env_file" ]]; then
    # The volume was initialized from this file; never change its password.
    log "using existing infra .env: $env_file"
    set_env "$env_file" ELASTICSEARCH_HOST_PORT "$NEW_ES_PORT"
    set_env "$env_file" EMOBASE_INFRA_NETWORK "emobase-infra"
    set_env "$env_file" ELASTICSEARCH_JAVA_OPTS '"-Xms128m -Xmx128m"'
    set_env "$env_file" ELASTICSEARCH_MEM_LIMIT "512m"
  else
    umask 077
    cat > "$env_file" <<EOF
# Written by ./migrate.sh prepare for $TCAS_URL.
# The new infrastructure keeps the old deployment's secrets.

EMOBASE_INFRA_NETWORK=emobase-infra
ELASTICSEARCH_HOST_PORT=$NEW_ES_PORT

MYSQL_ROOT_PASSWORD=$OLD_MYSQL_PASSWORD
ELASTICSEARCH_JAVA_OPTS="-Xms128m -Xmx128m"
ELASTICSEARCH_MEM_LIMIT=512m
EOF
    chmod 600 "$env_file"
    log "wrote $env_file"
  fi

  NEW_INFRA_MYSQL_PASSWORD=$(env_get "$env_file" MYSQL_ROOT_PASSWORD || true)
  [[ -n "$NEW_INFRA_MYSQL_PASSWORD" ]] || die "infra .env has no MYSQL_ROOT_PASSWORD"
}

verify_infra_mysql() {
  (( DRY_RUN )) && return 0
  infra_mysql_exec "SELECT 1" >/dev/null 2>&1 || die \
    "the infra MySQL volume was initialized with a different root password. The new infra has no data yet: cd $INFRA_DIR && docker compose down && docker volume rm emobase-infra_mysql-data"
}

prepare_es_backup_dir() {
  [[ "$ES_MODE" == "snapshot" ]] || return 0
  local dir="$OLD_SPECIES_DIR/es_bk"
  [[ -d "$dir" ]] || die "old es_bk not found: $dir"
  if (( DRY_RUN )); then
    log "would make $dir writable by UID 1000 (the Elasticsearch container)"
    return 0
  fi
  # The Elasticsearch image runs as UID 1000 and writes the snapshot into this
  # bind mount. Fix ownership now, in the quiet phase, instead of failing the
  # snapshot inside the transfer window.
  local cid
  cid=$(old_compose ps -q es 2>/dev/null || true)
  [[ -n "$cid" ]] || die "old Elasticsearch container is not running"
  log "making $dir writable by the Elasticsearch container (1000:0)"
  run docker exec -u 0 "$cid" chown -R 1000:0 /es-bk
}

start_infra() {
  # Start MySQL alone so a volume that does not match infra/.env fails here,
  # instead of surfacing as an unhealthy Keycloak.
  run_in "$INFRA_DIR" docker compose up -d --wait mysql
  verify_infra_mysql
  run_in "$INFRA_DIR" docker compose up -d --wait
}

write_new_env() {
  local env_file="$NEW_SPECIES_DIR/.env"

  if [[ -f "$env_file" && $FORCE -eq 0 ]]; then
    log "using existing new .env: $env_file"
    set_env "$env_file" PUBLIC_SERVER "$TCAS_URL"
    set_env "$env_file" PUBLIC_HOST "$TCAS_HOST"
    set_env "$env_file" KEYCLOAK_PUBLIC_URL "$KEYCLOAK_PUBLIC_URL"
    set_env "$env_file" KEYCLOAK_INTERNAL_URL ""
    return
  fi
  if [[ -f "$env_file" ]]; then
    run cp "$env_file" "$env_file.bak"
  fi

  local overlay="compose.$(printf '%s' "$SPECIES_CODE" | tr '[:upper:]' '[:lower:]').yml"
  local compose_file="compose.yml"
  if [[ -f "$NEW_SPECIES_DIR/$overlay" ]]; then
    compose_file="compose.yml:$overlay"
  fi
  if [[ "$IMAGE_ACTION" == "mount" ]]; then
    compose_file="$compose_file:compose.media.yml"
  fi
  local public_data="${OLD_PUBLIC_DATA_DIR:-./data/public}"
  local private_data="${OLD_PRIVATE_DATA_DIR:-./data/private}"
  local image_dir="${NEW_IMAGE_DIR:-./images}"
  local uid="${OLD_UID:-1001}"
  local gid="${OLD_GID:-1001}"

  if (( DRY_RUN )); then
    log "would write $env_file"
    return
  fi

  # Inputs for lib/species-env.sh. The old deployment's secrets, paths and
  # owner are preserved; the migration only changes identity and URLs.
  MAIN_SPECIES="$SPECIES_CODE"
  EMOBASE_WEB_IMAGE="$EMOBASE_WEB_IMAGE"
  PUBLIC_SERVER="$TCAS_URL"
  PUBLIC_HOST="$TCAS_HOST"
  PORTAL_SERVER="$PORTAL_URL"
  PORTAL_INTERNAL_URL=""
  EMOBASE_INFRA_NETWORK="emobase-infra"
  MYSQL_ROOT_PASSWORD="$NEW_INFRA_MYSQL_PASSWORD"
  DIRECTUS_DB_DATABASE="$NEW_DIRECTUS_DB"
  EMOBASE_ES_INDEX_PREFIX="$NEW_ES_PREFIX"
  KEYCLOAK_PUBLIC_URL="$KEYCLOAK_PUBLIC_URL"
  KEYCLOAK_INTERNAL_URL=""
  KEYCLOAK_REALM="$REALM"
  KEYCLOAK_CLIENT_ID="$CLIENT_ID"
  KEYCLOAK_CLIENT_SECRET="$CLIENT_SECRET"
  COCO_USERNAME="$COCO_USERNAME"
  COCO_PASSWORD="$COCO_PASSWORD"
  DIRECTUS_SECRET="$OLD_DIRECTUS_SECRET"
  DIRECTUS_ADMIN_EMAIL="$OLD_DIRECTUS_ADMIN_EMAIL"
  DIRECTUS_ADMIN_PASSWORD="$OLD_DIRECTUS_ADMIN_PASSWORD"
  SSR_OIDC_SESSION_SECRET="$OLD_SSR_SECRET"
  HTTP_PORT="$NEW_HTTP_PORT"
  COMPOSE_PROJECT_NAME="$NEW_PROJECT"
  COMPOSE_FILE="$compose_file"
  PUBLIC_DATA_DIR="$public_data"
  PRIVATE_DATA_DIR="$private_data"
  IMAGE_DIR="$image_dir"
  SPECIES_UID="$uid"
  SPECIES_GID="$gid"


  local tmp_env
  tmp_env=$(mktemp)
  umask 077
  if ! render_species_env > "$tmp_env"; then
    rm -f "$tmp_env"
    die "could not render $env_file"
  fi
  mv "$tmp_env" "$env_file"
  chmod 600 "$env_file"
  log "wrote $env_file"
}

write_media_override() {
  [[ "$IMAGE_ACTION" == "mount" ]] || return 0
  [[ -n "$IMAGE_MOUNT_SOURCE" ]] || die \
    "IMAGE_ACTION=mount requires IMAGE_MOUNT_SOURCE"
  local file="$NEW_SPECIES_DIR/compose.media.yml"
  if (( DRY_RUN )); then
    log "would write $file with $IMAGE_MOUNT_SOURCE mounted read-only"
    return
  fi
  cat > "$file" <<EOF
services:
  imageservice:
    volumes:
      - ${IMAGE_MOUNT_SOURCE}:${IMAGE_MOUNT_SOURCE}:ro

  phenotypeservice:
    volumes:
      - ${IMAGE_MOUNT_SOURCE}:${IMAGE_MOUNT_SOURCE}:ro
EOF
  log "wrote $file"
}

copy_images() {
  local delete_flag=""
  [[ "${1:-}" == "delete" ]] && delete_flag="--delete"
  local dest="$NEW_SPECIES_DIR/images"

  case "$IMAGE_ACTION" in
    link)
      [[ -n "$IMAGE_TARGET" && -d "$IMAGE_TARGET" ]] \
        || die "image link target not found: $IMAGE_TARGET"
      if [[ -L "$dest" ]]; then
        run rm -f "$dest"
      elif [[ -e "$dest" ]]; then
        die "$dest exists and is not a symlink; refusing to replace it"
      fi
      run ln -s "$IMAGE_TARGET" "$dest"
      ;;
    mount)
      run mkdir -p "$dest"
      run rsync -a $delete_flag "$OLD_IMAGE_PATH/" "$dest/"
      ;;
    direct)
      # IMAGE_DIR is an absolute path and is used directly; nothing is copied.
      ;;
    copy)
      [[ -n "$IMAGE_TARGET" && -d "$IMAGE_TARGET" ]] \
        || die "image copy target not found: $IMAGE_TARGET"
      run mkdir -p "$dest"
      run rsync -a $delete_flag --copy-links "$IMAGE_TARGET/" "$dest/"
      ;;
    *)
      die "unknown image action: $IMAGE_ACTION"
      ;;
  esac
}

copy_files() {
  local delete_flag=""
  [[ "${1:-}" == "delete" ]] && delete_flag="--delete"
  local dir src
  copy_images "${1:-}"
  for dir in data oba; do
    src="$OLD_SPECIES_DIR/$dir"
    [[ -d "$src" ]] || continue
    case "$src" in
      "$OLD_SPECIES_DIR"/*) ;;
      *) die "refusing to copy outside the old checkout: $src" ;;
    esac
    run mkdir -p "$NEW_SPECIES_DIR/$dir"
    run rsync -a $delete_flag "$src/" "$NEW_SPECIES_DIR/$dir/"
  done
}

delete_new_es_indices() {
  (( DRY_RUN )) && { log "would delete ${NEW_ES_PREFIX}-* indices from port $NEW_ES_PORT"; return; }
  local names idx
  names=$(curl -fsS "http://127.0.0.1:$NEW_ES_PORT/_cat/indices?h=index" 2>/dev/null || true)
  [[ -n "$names" ]] || return 0
  while IFS= read -r idx; do
    [[ "$idx" == "${NEW_ES_PREFIX}-"* ]] || continue
    curl -fsS -X DELETE "http://127.0.0.1:$NEW_ES_PORT/$idx" >/dev/null \
      || warn "could not delete index $idx"
  done <<< "$names"
}

take_es_snapshot() {
  ES_SNAPSHOT="migration-$(date +%Y%m%d%H%M%S)"
  log "taking Elasticsearch snapshot $ES_SNAPSHOT on the old cluster"
  run curl -fsS -X PUT "$OLD_ES_URL/_snapshot/ibb" \
    -H 'Content-Type: application/json' \
    -d '{"type":"fs","settings":{"location":"/es-bk","compress":true}}'
  run curl -fsS -X PUT "$OLD_ES_URL/_snapshot/ibb/$ES_SNAPSHOT?wait_for_completion=true" \
    -H 'Content-Type: application/json' \
    -d '{"indices":"*","include_global_state":true}'
}

copy_es_backup() {
  [[ -d "$OLD_SPECIES_DIR/es_bk" ]] || die "old es_bk not found: $OLD_SPECIES_DIR/es_bk"
  run mkdir -p "$INFRA_DIR/es_bk"
  run rsync -a "$OLD_SPECIES_DIR/es_bk/" "$INFRA_DIR/es_bk/"
}

restore_es_snapshot() {
  [[ -n "$ES_SNAPSHOT" ]] || die "no Elasticsearch snapshot name is set"
  log "registering the snapshot repository on the new Elasticsearch"
  # The repository may be registered from an earlier attempt. Drop it first so
  # Elasticsearch re-reads the es_bk directory copied by this run.
  run curl -fsS -X DELETE "$NEW_ES_URL/_snapshot/ibb" >/dev/null 2>&1 || true
  run curl -fsS -X PUT "$NEW_ES_URL/_snapshot/ibb" \
    -H 'Content-Type: application/json' \
    -d '{"type":"fs","settings":{"location":"/es-bk","compress":true}}'
  run curl -fsS "$NEW_ES_URL/_snapshot/ibb/$ES_SNAPSHOT" >/dev/null \
    || die "snapshot $ES_SNAPSHOT is not visible on the new Elasticsearch after copying es_bk"

  local old_prefix_pattern="" main_patterns goann_patterns main_rename goann_rename body
  if [[ -n "$OLD_ES_PREFIX" ]]; then
    old_prefix_pattern="${OLD_ES_PREFIX}-"
    main_rename="^${OLD_ES_PREFIX}-(.+)$"
    goann_rename="^${OLD_ES_PREFIX}-goannotationservice-(annotations-)?(.+)$"
  else
    main_rename="(.+)"
    goann_rename="^goannotationservice-(annotations-)?(.+)$"
  fi
  main_patterns="${old_prefix_pattern}imageservice-*,${old_prefix_pattern}phenotypeservice-*,${old_prefix_pattern}ontologyservice-*,${old_prefix_pattern}publicationservice-*"
  goann_patterns="${old_prefix_pattern}goannotationservice-*"

  log "restoring $ES_SNAPSHOT as ${NEW_ES_PREFIX}-*"
  body=$(printf '{"indices":"%s","ignore_unavailable":true,"include_global_state":false,"include_aliases":false,"rename_pattern":"%s","rename_replacement":"%s-$1"}' \
    "$main_patterns" "$main_rename" "$NEW_ES_PREFIX")
  run curl -fsS -X POST \
    "$NEW_ES_URL/_snapshot/ibb/$ES_SNAPSHOT/_restore?wait_for_completion=true" \
    -H 'Content-Type: application/json' -d "$body"

  log "restoring goannotation indices as ${NEW_ES_PREFIX}-goannotationservice-*"
  body=$(printf '{"indices":"%s","ignore_unavailable":true,"include_global_state":false,"include_aliases":false,"rename_pattern":"%s","rename_replacement":"%s-goannotationservice-$2"}' \
    "$goann_patterns" "$goann_rename" "$NEW_ES_PREFIX")
  run curl -fsS -X POST \
    "$NEW_ES_URL/_snapshot/ibb/$ES_SNAPSHOT/_restore?wait_for_completion=true" \
    -H 'Content-Type: application/json' -d "$body"

  restore_es_aliases
  run curl -fsS "$NEW_ES_URL/_cat/indices?h=index,docs.count,store.size&s=index"
}

restore_es_aliases() {
  local aliases alias index base new_index new_alias
  aliases=$(curl -fsS "$OLD_ES_URL/_cat/aliases?h=alias,index" 2>/dev/null || true)
  [[ -n "$aliases" ]] || return 0

  log "restoring Elasticsearch aliases"
  while read -r alias index; do
    [[ -n "$alias" && -n "$index" ]] || continue
    base=$index
    if [[ -n "$OLD_ES_PREFIX" && "$base" == "$OLD_ES_PREFIX"-* ]]; then
      base=${base#"$OLD_ES_PREFIX"-}
    fi
    case "$base" in
      imageservice-*|phenotypeservice-*|ontologyservice-*|goannotationservice-*|publicationservice-*) ;;
      *) continue ;;
    esac
    case "$base" in
      goannotationservice-annotations-*)
        new_index="${NEW_ES_PREFIX}-goannotationservice-${base#goannotationservice-annotations-}"
        ;;
      *)
        new_index="${NEW_ES_PREFIX}-${base}"
        ;;
    esac
    if [[ -n "$OLD_ES_PREFIX" && "$alias" == "$OLD_ES_PREFIX"-* ]]; then
      new_alias="${NEW_ES_PREFIX}-${alias#"$OLD_ES_PREFIX"-}"
    else
      new_alias="${NEW_ES_PREFIX}-${alias}"
    fi
    run curl -fsS -X POST "$NEW_ES_URL/_aliases" \
      -H 'Content-Type: application/json' \
      -d "{\"actions\":[{\"add\":{\"index\":\"$new_index\",\"alias\":\"$new_alias\"}}]}" >/dev/null \
      || warn "could not restore Elasticsearch alias $new_alias -> $new_index"
  done <<< "$aliases"
}

mirror_volume() {
  docker volume inspect "$OLD_DIRECTUS_VOLUME" >/dev/null 2>&1 \
    || die "volume not found: $OLD_DIRECTUS_VOLUME"
  run docker volume create "$NEW_DIRECTUS_VOLUME" >/dev/null
  run docker run --rm \
    -v "$OLD_DIRECTUS_VOLUME:/from:ro" \
    -v "$NEW_DIRECTUS_VOLUME:/to" \
    alpine sh -c 'rm -rf /to/* /to/.[!.]* /to/..?* 2>/dev/null || true; cp -a /from/. /to/'
}

old_mysql_dump() {
  local db=$1 out=$2
  if (( DRY_RUN )); then
    log "would dump old MySQL database $db to $out"
    return
  fi
  run mkdir -p "$(dirname "$out")"
  old_compose exec -T mysql sh -c \
    "exec mysqldump -uroot -p\"\$MYSQL_ROOT_PASSWORD\" --single-transaction $db" > "$out"
}

infra_mysql_exec() {
  local sql=$1
  if (( DRY_RUN )); then
    log "would run SQL: $sql"
    return
  fi
  infra_compose exec -T mysql sh -c \
    "exec mysql -uroot -p\"\$MYSQL_ROOT_PASSWORD\" -e \"$sql\""
}

infra_mysql_import() {
  local db=$1 file=$2
  if (( DRY_RUN )); then
    log "would import $file into $db"
    return
  fi
  infra_compose exec -T mysql sh -c \
    "exec mysql -uroot -p\"\$MYSQL_ROOT_PASSWORD\" $db" < "$file"
}

import_directus() {
  local dump=$1
  old_mysql_dump "$OLD_DIRECTUS_DB" "$dump"
  infra_mysql_exec "DROP DATABASE IF EXISTS $NEW_DIRECTUS_DB; CREATE DATABASE $NEW_DIRECTUS_DB;"
  infra_mysql_import "$NEW_DIRECTUS_DB" "$dump"
}


setup_directus() {
  run_in "$NEW_SPECIES_DIR" docker compose run --rm setup-directus
}

start_new() {
  run_in "$NEW_SPECIES_DIR" docker compose up -d --wait
}

cmd_prepare() {
  load_context
  # `check` is the mandatory preflight (README Step 4); prepare does not re-run
  # it. Only the config-derived image guard remains, so prepare never writes a
  # nonsense .env when the layout/mode combination is impossible.
  [[ "$IMAGE_ACTION" != "invalid" ]] || die \
    "invalid image layout/action for $OLD_IMAGE_PATH (IMAGE_MODE=$IMAGE_MODE); run ./migrate.sh check for details"
  run mkdir -p "$BACKUP_DIR"
  clone_repos
  prepare_es_backup_dir
  write_infra_env
  write_new_env
  write_media_override
  log "prepare complete"
  cat <<EOF

The new checkouts and configuration are ready. Nothing has been started and no
data has been copied. The old site is still live.

Next:
  1. Install emobase-cli, then: emobase --workspace $NEW_WORKSPACE doctor
  2. Run: ./migrate.sh transfer in the announced window; it starts the new infra
     and copies all data once.

Final URL:       $TCAS_URL
EOF
}

cmd_transfer() {
  load_context
  case "$ES_MODE" in
    snapshot|rebuild) ;;
    *) die "ES_MODE must be snapshot or rebuild" ;;
  esac
  [[ -f "$NEW_SPECIES_DIR/.env" ]] || die "prepare has not run: $NEW_SPECIES_DIR/.env is missing"
  [[ -n "$NEW_INFRA_MYSQL_PASSWORD" ]] || NEW_INFRA_MYSQL_PASSWORD=$(env_get "$INFRA_DIR/.env" MYSQL_ROOT_PASSWORD || true)
  [[ -n "$NEW_INFRA_MYSQL_PASSWORD" ]] || die "infra .env has no MYSQL_ROOT_PASSWORD"

  log "copying final data while the old site stays live"
  old_compose_run up -d --wait mysql es
  log "starting the new infra"
  start_infra
  new_compose_run stop

  import_directus "$BACKUP_DIR/directus-final.sql"

  log "final files and uploads"
  write_media_override
  copy_files delete
  mirror_volume

  setup_directus
  if [[ "$ES_MODE" == "snapshot" ]]; then
    take_es_snapshot
    copy_es_backup
    delete_new_es_indices
    restore_es_snapshot
  else
    delete_new_es_indices
  fi
  start_new
  cat <<EOF

Final data is in the new stack, running on 127.0.0.1:$NEW_HTTP_PORT.
The old stack is still running.

Verify locally:
  ./migrate.sh verify

Then move the new stack to the old port and stop the old stack:
  ./migrate.sh finish
EOF
}

verify_problem() {
  warn "$*"
  verify_failed=1
}

print_verify_result() {
  if (( $1 )); then
    printf '\n❌ Verification failed\n\nDo not run finish. Fix the issues above, then verify again.\n'
  else
    printf '\n✅ Verification passed\n\nNext:\n  ./migrate.sh finish\n'
  fi
}

cmd_verify() {
  load_context
  local verify_failed=0
  log "local checks on the new stack"
  if ! new_compose ps --status running --services 2>/dev/null | grep -qx nginx; then
    verify_problem "the new species stack is not running"
    print_verify_result "$verify_failed"
    return 1
  fi

  local base="http://127.0.0.1:$NEW_HTTP_PORT"

  if ! curl -fsS -H "Host: $TCAS_HOST" -o /dev/null "$base/" 2>/dev/null; then
    verify_problem "new stack is not reachable at $base with Host: $TCAS_HOST"
    print_verify_result "$verify_failed"
    return 1
  fi

  curl -fsS -H "Host: $TCAS_HOST" -o /dev/null \
    "$base/ibb/directus/server/health" 2>/dev/null \
    || verify_problem "Directus health failed at $base/ibb/directus/server/health"

  # Keycloak rejects HEAD with 405, so use GET on the discovery document.
  curl -fsS -o /dev/null \
    "$KEYCLOAK_PUBLIC_URL/realms/$REALM/.well-known/openid-configuration" 2>/dev/null \
    || verify_problem "Keycloak realm $REALM is not reachable at $KEYCLOAK_PUBLIC_URL"

  local users files uploads indices
  local old_users old_files old_uploads
  local old_names new_names expected_names old_total restored extra old_prefix
  users=$(infra_compose exec -T mysql sh -c \
    "exec mysql -uroot -p\"\$MYSQL_ROOT_PASSWORD\" $NEW_DIRECTUS_DB -N -e 'SELECT COUNT(*) FROM directus_users;'" \
    2>/dev/null || true)
  files=$(infra_compose exec -T mysql sh -c \
    "exec mysql -uroot -p\"\$MYSQL_ROOT_PASSWORD\" $NEW_DIRECTUS_DB -N -e 'SELECT COUNT(*) FROM directus_files;'" \
    2>/dev/null || true)
  uploads=$(new_compose exec -T directus sh -c \
    'find /directus/uploads -type f 2>/dev/null | wc -l' 2>/dev/null || true)
  indices=$(curl -fsS "$NEW_ES_URL/_cat/indices?h=index" 2>/dev/null \
    | grep -c -- "^$NEW_ES_PREFIX" || true)

  old_users=$(old_compose exec -T mysql sh -c \
    "exec mysql -uroot -p\"\$MYSQL_ROOT_PASSWORD\" $OLD_DIRECTUS_DB -N -e 'SELECT COUNT(*) FROM directus_users;'" \
    2>/dev/null || true)
  old_files=$(old_compose exec -T mysql sh -c \
    "exec mysql -uroot -p\"\$MYSQL_ROOT_PASSWORD\" $OLD_DIRECTUS_DB -N -e 'SELECT COUNT(*) FROM directus_files;'" \
    2>/dev/null || true)
  old_uploads=$(old_compose exec -T directus sh -c \
    'find /directus/uploads -type f 2>/dev/null | wc -l' 2>/dev/null || true)
  old_prefix=$(env_get "$OLD_ENV" EMOBASE_ES_INDEX_PREFIX || true)
  if [[ -n "$old_prefix" ]]; then
    old_names=$(curl -fsS "$OLD_ES_URL/_cat/indices?h=index" 2>/dev/null \
      | sed -n "s/^${old_prefix}-//p" \
      | grep -E '^(imageservice|phenotypeservice|ontologyservice|goannotationservice|publicationservice)-' || true)
  else
    old_names=$(curl -fsS "$OLD_ES_URL/_cat/indices?h=index" 2>/dev/null \
      | grep -E '^(imageservice|phenotypeservice|ontologyservice|goannotationservice|publicationservice)-' || true)
  fi
  new_names=$(curl -fsS "$NEW_ES_URL/_cat/indices?h=index" 2>/dev/null \
    | sed -n "s/^${NEW_ES_PREFIX}-//p" || true)
  expected_names=""
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    case "$name" in
      goannotationservice-annotations-*)
        expected_names+="goannotationservice-${name#goannotationservice-annotations-}"$'\n'
        ;;
      *)
        expected_names+="$name"$'\n'
        ;;
    esac
  done <<< "$old_names"
  old_total=$(printf '%s\n' "$old_names" | sed '/^$/d' | wc -l | tr -d '[:space:]')
  restored=$(comm -12 \
    <(printf '%s' "$expected_names" | sed '/^$/d' | sort -u) \
    <(printf '%s\n' "$new_names" | sed '/^$/d' | sort -u) \
    | wc -l | tr -d '[:space:]')
  extra=""
  if [[ -n "$indices" && -n "$restored" ]]; then
    extra=$((indices - restored))
  fi
  local es_note=""
  if [[ -n "$extra" && "$extra" != "0" ]]; then
    es_note=" (${restored:-?} restored, $extra created by services)"
  fi

  local old_tables new_tables all_tables table old_count new_count
  local collection_checked=0 collection_problems="" collection_status="all match"
  old_tables=$(old_compose exec -T mysql sh -c \
    "exec mysql -uroot -p\"\$MYSQL_ROOT_PASSWORD\" -N -e \"SELECT table_name FROM information_schema.tables WHERE table_schema='$OLD_DIRECTUS_DB' AND table_type='BASE TABLE' AND LEFT(table_name,9) <> 'directus_' ORDER BY table_name;\"" \
    2>/dev/null || true)
  new_tables=$(infra_compose exec -T mysql sh -c \
    "exec mysql -uroot -p\"\$MYSQL_ROOT_PASSWORD\" -N -e \"SELECT table_name FROM information_schema.tables WHERE table_schema='$NEW_DIRECTUS_DB' AND table_type='BASE TABLE' AND LEFT(table_name,9) <> 'directus_' ORDER BY table_name;\"" \
    2>/dev/null || true)
  all_tables=$(printf '%s\n%s\n' "$old_tables" "$new_tables" | sed '/^$/d' | sort -u)
  while IFS= read -r table; do
    [[ -n "$table" ]] || continue
    old_count=$(old_compose exec -T mysql sh -c \
      "exec mysql -uroot -p\"\$MYSQL_ROOT_PASSWORD\" $OLD_DIRECTUS_DB -N -e 'SELECT COUNT(*) FROM \`$table\`;'" \
      2>/dev/null < /dev/null || true)
    new_count=$(infra_compose exec -T mysql sh -c \
      "exec mysql -uroot -p\"\$MYSQL_ROOT_PASSWORD\" $NEW_DIRECTUS_DB -N -e 'SELECT COUNT(*) FROM \`$table\`;'" \
      2>/dev/null < /dev/null || true)
    old_count=$(printf '%s' "${old_count:-}" | tr -d '[:space:]')
    new_count=$(printf '%s' "${new_count:-}" | tr -d '[:space:]')
    collection_checked=$((collection_checked + 1))
    if [[ -z "$old_count" || -z "$new_count" || "$old_count" != "$new_count" ]]; then
      collection_problems+="  $table: ${new_count:-missing} new / ${old_count:-missing} old"$'\n'
    fi
  done <<< "$all_tables"
  if [[ -n "$collection_problems" ]]; then
    collection_status="differences"
    verify_problem "Directus collection counts differ:"
    printf '%s' "$collection_problems" >&2
  elif (( collection_checked == 0 )); then
    collection_status="could not read"
    verify_problem "could not read Directus collection counts"
  fi

  users=$(printf '%s' "${users:-}" | tr -d '[:space:]')
  files=$(printf '%s' "${files:-}" | tr -d '[:space:]')
  uploads=$(printf '%s' "${uploads:-}" | tr -d '[:space:]')
  old_users=$(printf '%s' "${old_users:-}" | tr -d '[:space:]')
  old_files=$(printf '%s' "${old_files:-}" | tr -d '[:space:]')
  old_uploads=$(printf '%s' "${old_uploads:-}" | tr -d '[:space:]')

  local counts_differ=0
  if [[ -n "$users" && -n "$old_users" && "$users" != "$old_users" ]]; then counts_differ=1; fi
  if [[ -n "$files" && -n "$old_files" && "$files" != "$old_files" ]]; then counts_differ=1; fi
  if [[ -n "$uploads" && -n "$old_uploads" && "$uploads" != "$old_uploads" ]]; then counts_differ=1; fi
  if [[ -n "$old_names" && "$restored" != "$old_total" ]]; then
    counts_differ=1
    verify_problem "only $restored of $old_total old Elasticsearch indices are present in the new stack"
  fi

  if [[ -z "$old_users" || -z "$old_files" || -z "$old_uploads" ]]; then
    verify_problem "could not read all old Directus counts"
  fi
  if [[ -z "$old_names" ]]; then
    verify_problem "could not read old Elasticsearch indices"
  fi
  if (( counts_differ )); then
    verify_problem "counts differ. The old site may have received new data during the copy, or the copy may be incomplete. Check before running finish."
  fi

  cat <<EOF

New stack:      $base (Host: $TCAS_HOST)
Directus:       $base/ibb/directus/server/health
Keycloak:       $KEYCLOAK_PUBLIC_URL/admin/

Directus users: ${users:-?} new / ${old_users:-?} old
Directus files: ${files:-?} new / ${old_files:-?} old
Uploads:        ${uploads:-?} new / ${old_uploads:-?} old
ES indices:     ${indices:-0} new / ${old_total:-?} old${es_note}
Directus collections: ${collection_checked} checked (${collection_status})

The old stack is still running.
EOF

  print_verify_result "$verify_failed"
  if (( verify_failed )); then
    return 1
  fi
  return 0
}

cmd_finish() {
  load_context

  log "stopping the new stack on $NEW_HTTP_PORT"
  new_compose_run stop

  log "moving the new stack to the old port $OLD_HTTP_PORT"
  set_env "$NEW_SPECIES_DIR/.env" HTTP_PORT "$OLD_HTTP_PORT"

  log "stopping the old stack; volumes are kept"
  old_compose_run stop

  log "starting the new stack on $OLD_HTTP_PORT"
  new_compose_run up -d --wait

  if (( ! DRY_RUN )); then
    curl -fsS -o /dev/null "$TCAS_URL" \
      || die "public site failed after the switch; run ./migrate.sh rollback"
    curl -fsS -o /dev/null "$TCAS_URL/ibb/directus/server/health" \
      || warn "Directus failed after the switch"
  fi

  cat <<EOF

The new stack now uses the old port ($OLD_HTTP_PORT).
Old stack stopped; its volumes and $BACKUP_DIR are kept for retention.

Verify the public site and login:
  $TCAS_URL
  $TCAS_URL/ibb/directus
EOF
}

cmd_rollback() {
  load_context

  log "stopping the new stack"
  new_compose_run stop

  log "moving the new stack back to $NEW_HTTP_PORT"
  set_env "$NEW_SPECIES_DIR/.env" HTTP_PORT "$NEW_HTTP_PORT"

  log "starting the old stack on $OLD_HTTP_PORT"
  old_compose_run up -d --wait

  local new_state
  if (( KEEP_NEW )); then
    log "keeping the new stacks running"
    log "starting the new infra stack"
    run_in "$INFRA_DIR" docker compose up -d --wait
    new_compose_run up -d --wait
    new_state="The new species and infra stacks are still running; the new app is on 127.0.0.1:$NEW_HTTP_PORT for local diagnosis."
  else
    log "stopping the new infra stack"
    infra_compose_run stop
    new_state="The new species and infra stacks are stopped; their volumes were kept for a retry."
  fi

  cat <<EOF

$new_state

Old stack is back on $OLD_HTTP_PORT.
Do not run cleanup: the old volumes are the rollback window and still hold the
authoritative data.

Old project: $OLD_PROJECT
EOF
}

cmd_cleanup() {
  load_context
  [[ "$OLD_PROJECT" != "$NEW_PROJECT" ]] \
    || die "old and new project names are both '$OLD_PROJECT'"

  local -a volumes=(
    "${OLD_PROJECT}_mysql-data"
    "${OLD_PROJECT}_es-data"
    "${OLD_PROJECT}_blast-data"
    "${OLD_PROJECT}_jbrowse2-data"
    "$OLD_DIRECTUS_VOLUME"
  )
  local files="-f compose.yml"
  if [[ -f "$OLD_SPECIES_DIR/compose.tcas.yml" ]]; then
    files="$files -f compose.tcas.yml"
  fi

  if (( ! APPLY )) || (( DRY_RUN )); then
    cat <<EOF
Post-retention teardown. Nothing is deleted by this command.

Run it with confirmations:

  ./migrate.sh cleanup --apply

Or run these by hand, in this order:

  cd "$OLD_SPECIES_DIR" && docker compose $files down
  docker volume rm ${volumes[*]}
  # keep $NEW_DIRECTUS_VOLUME, which the new stack uses
  # keep $BACKUP_DIR until the retention period ends

Not removed: $OLD_SPECIES_DIR/data, images/ and oba/. Delete them by hand if
they are local and no longer needed.

Then delete this migration folder.
EOF
    return 0
  fi

  local running
  running=$(new_compose ps -q 2>/dev/null || true)
  [[ -n "$running" ]] \
    || die "the new species stack is not running; verify the new site before cleanup"

  log "old project: $OLD_PROJECT (stop and remove)"
  log "new project: $NEW_PROJECT (kept)"
  printf '\nThis will run, in %s:\n' "$OLD_SPECIES_DIR"
  printf '  docker compose %s down\n' "$files"
  local v
  for v in "${volumes[@]}"; do
    printf '  docker volume rm %s\n' "$v"
  done
  printf '\nKept: %s, %s, and the local data/, images/ and oba/ directories.\n' \
    "$NEW_DIRECTUS_VOLUME" "$BACKUP_DIR"

  local answer
  read -r -p "Type the old project name ($OLD_PROJECT) to continue: " answer \
    || die "cancelled"
  [[ "$answer" == "$OLD_PROJECT" ]] \
    || die "cancelled: expected '$OLD_PROJECT'"

  log "stopping the old stack"
  old_compose_run down

  for v in "${volumes[@]}"; do
    if docker volume inspect "$v" >/dev/null 2>&1; then
      run docker volume rm "$v"
    else
      log "skip $v (missing)"
    fi
  done

  cat <<EOF

The old containers and the listed volumes are removed.
Still kept: $BACKUP_DIR and the local data/, images/ and oba/ directories.
Delete this migration folder when the retention period is over.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --config) CONFIG=$2; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --yes|-y) ASSUME_YES=1; shift ;;
    --force) FORCE=1; shift ;;
    --keep-new) KEEP_NEW=1; shift ;;
  --apply) APPLY=1; shift ;;
    -h|--help) usage; exit 0 ;;
    -*) die "unknown option: $1" ;;
    *) COMMAND=$1; shift ;;
  esac
done

[[ -n "$COMMAND" ]] || { usage; exit 1; }
if (( KEEP_NEW )) && [[ "$COMMAND" != "rollback" ]]; then
  die "--keep-new is only valid with rollback"
fi
if (( APPLY )) && [[ "$COMMAND" != "cleanup" ]]; then
  die "--apply is only valid with cleanup"
fi
if [[ "$COMMAND" == "cleanup" ]] && (( ASSUME_YES )); then
  die "--yes is not valid with cleanup; confirm by typing the old project name"
fi

case "$COMMAND" in
  init) cmd_init ;;
  check) cmd_check ;;
  prepare) cmd_prepare ;;
  transfer) cmd_transfer ;;
  verify) cmd_verify ;;
  rollback) cmd_rollback ;;
  finish) cmd_finish ;;
  cleanup) cmd_cleanup ;;
  *) die "unknown command: $COMMAND (run --help)" ;;
esac
