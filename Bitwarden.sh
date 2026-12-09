#!/usr/bin/env bash
set -Eeuo pipefail

# Install Vaultwarden behind the host's Caddy on Debian/Ubuntu, or update an existing deployment.
# Updates preserve configuration and back up local data before recreating Vaultwarden.

readonly DEFAULT_INSTALL_DIR="/opt/vaultwarden"
CADDY_MAIN=/etc/caddy/Caddyfile
CADDY_SITE=/etc/caddy/sites/vaultwarden.caddy
BACKUP_PROGRAM=/usr/local/sbin/vaultwarden-backup.sh
BACKUP_DEFAULT=/etc/default/vaultwarden-backup
SYSTEMD_DIR=/etc/systemd/system
readonly RCLONE_REMOTE="d:data/bitwarden"
readonly BACKUP_RETENTION_DAYS="14"
readonly BACKUP_TIME="03:30:00"
readonly UPDATE_WAIT_TIMEOUT="180"

UPDATE_INSTALL_DIR=""
UPDATE_ARCHIVE=""
UPDATE_TEMPORARY=""
UPDATE_STOPPED=false

log() {
  printf '[Bitwarden] %s\n' "$*"
}

fail() {
  printf '[Bitwarden] ERROR: %s\n' "$*" >&2
  exit 1
}

on_error() {
  local exit_code=$?
  printf '[Bitwarden] Failed at line %s. Check the messages above before retrying.\n' "${BASH_LINENO[0]}" >&2
  exit "$exit_code"
}
trap on_error ERR

usage() {
  cat <<'EOF_USAGE'
Usage: bash Bitwarden.sh [install|update|auto|migrate-caddy|--help]
       bash Bitwarden.sh restore-config /path/to/vaultwarden-backup.tar.gz

  auto     Install if INSTALL_DIR does not exist; otherwise update (default).
  install  Create a fresh deployment; refuse to overwrite an existing directory.
  update   Update Vaultwarden only; require an existing deployment. Alias: upgrade.
  migrate-caddy   Back up and switch an existing two-service deployment to host Caddy.
  restore-config  Restore an archive to an absent/empty directory on a host without Vaultwarden containers.

INSTALL_DIR defaults to /opt/vaultwarden. Updates do not prompt for a domain or
email, rewrite configuration, update Caddy, or require an rclone remote.
EOF_USAGE
}

require_root() {
  [[ ${EUID:-$(id -u)} -eq 0 ]] || fail "Run this script as root."
}

validate_domain() {
  local value=$1
  [[ "$value" != http://* && "$value" != https://* ]] || return 1
  [[ "$value" != */* ]] || return 1
  [[ "$value" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]]
}

validate_email() {
  local value=$1
  [[ "$value" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]]
}

prompt_value() {
  local variable_name=$1
  local prompt_text=$2
  local current_value=${!variable_name:-}

  if [[ -z "$current_value" ]]; then
    read -r -p "$prompt_text" current_value
  fi

  printf -v "$variable_name" '%s' "$current_value"
}

load_os_release() {
  [[ -r /etc/os-release ]] || fail "Cannot identify the operating system."
  # shellcheck disable=SC1091
  . /etc/os-release
  case "${ID:-}" in
    debian|ubuntu) ;;
    *) fail "Automatic installation supports Debian and Ubuntu only." ;;
  esac
}

install_base_packages() {
  apt-get update
  apt-get install -y ca-certificates curl rclone util-linux
}

install_docker() {
  if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
    systemctl enable --now docker
    return
  fi

  log "Installing Docker Engine and Docker Compose from Docker's official repository..."
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL "https://download.docker.com/linux/${ID}/gpg" -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc

  local codename="${VERSION_CODENAME:-}"
  if [[ -z "$codename" && -n "${UBUNTU_CODENAME:-}" ]]; then
    codename=$UBUNTU_CODENAME
  fi
  [[ -n "$codename" ]] || fail "Cannot determine the distribution codename."

  cat > /etc/apt/sources.list.d/docker.list <<EOF_DOCKER_REPO
# Added by Bitwarden.sh
deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/${ID} ${codename} stable
EOF_DOCKER_REPO

  apt-get update
  apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  systemctl enable --now docker
  docker compose version >/dev/null 2>&1 || fail "Docker Compose installation failed."
}

require_no_vaultwarden() {
  local containers service image source
  containers=$(docker ps -a --format '{{.Label "com.docker.compose.service"}}|{{.Image}}|{{.Label "org.opencontainers.image.source"}}')
  while IFS='|' read -r service image source; do
    if [[ "${source%.git}" == https://github.com/dani-garcia/vaultwarden ]]; then service=vaultwarden; fi
    case "$service|$image" in
      vaultwarden\|*|*\|vaultwarden/server|*\|vaultwarden/server[:@]*|*\|*/vaultwarden/server|*\|*/vaultwarden/server[:@]*)
        fail "An existing Vaultwarden container was found (including stopped containers). Use 'update' or 'migrate-caddy'." ;;
    esac
  done <<< "$containers"
}

compose_file() (
  local install_dir=$1 file=$2
  shift 2
  # Installation-only environment overrides must not change saved settings on update.
  unset DOMAIN ACME_EMAIL SIGNUPS_ALLOWED
  docker compose --project-directory "$install_dir" --env-file "$install_dir/.env" -f "$file" "$@"
)

compose() {
  compose_file "$1" "$1/compose.yaml" "${@:2}"
}

acquire_update_lock() {
  # Share the lock used by both current and previously installed backup scripts.
  exec 9>/run/lock/vaultwarden-backup.lock
  flock -n 9 || fail "Another backup or update is running. Try again after it finishes."
}

cleanup_update() {
  local exit_code=$?
  trap - EXIT
  trap '' INT TERM

  if [[ "$UPDATE_STOPPED" == true ]]; then
    log "Backup did not finish; restarting the existing Vaultwarden container..."
    if ! compose "$UPDATE_INSTALL_DIR" start vaultwarden; then
      log "WARNING: Could not restart Vaultwarden. Check Docker and start it manually."
    fi
  fi

  if [[ -n "$UPDATE_TEMPORARY" ]]; then
    rm -f -- "$UPDATE_TEMPORARY" || true
  fi
  if [[ -n "$UPDATE_ARCHIVE" ]]; then
    if [[ ! -f "$UPDATE_ARCHIVE" ]]; then
      rm -f -- "$UPDATE_ARCHIVE.image" || true
    elif [[ "$exit_code" -ne 0 ]]; then
      log "Update did not complete. Pre-update backup: $UPDATE_ARCHIVE"
      log "Previous image reference: $UPDATE_ARCHIVE.image"
      log "Check container logs. If reverting versions, restore the matching database backup too; see README.md."
    fi
  fi

  exit "$exit_code"
}

running_sqlite_container() (
  set -e
  local install_dir=$1 container_id data_mount container_env entry
  container_id=$(compose "$install_dir" ps -a -q vaultwarden)
  [[ -n "$container_id" && "$container_id" != *$'\n'* ]] || fail "Expected exactly one existing Vaultwarden container."
  [[ "$(docker container inspect --format '{{.State.Running}}' "$container_id")" == true ]] || \
    fail "Vaultwarden is not running. Resolve the existing service problem before updating."
  data_mount=$(docker container inspect --format '{{range .Mounts}}{{if eq .Destination "/data"}}{{.Type}}:{{.Source}}{{end}}{{end}}' "$container_id")
  [[ "$data_mount" == "bind:$install_dir/data" ]] || fail "The running container does not use $install_dir/data. Refusing an unsafe backup."
  container_env=$(docker container inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$container_id")
  while IFS= read -r entry; do
    case "$entry" in
      DATABASE_URL=*)
        [[ "${entry#*=}" == /data/* && "${entry#*=}" != *'/../'* ]] || \
          fail "Automatic updates require SQLite under /data. Back up external databases separately."
        ;;
      DATA_FOLDER=*)
        [[ "${entry#*=}" == /data || "${entry#*=}" == /data/ ]] || fail "Automatic updates require DATA_FOLDER=/data."
        ;;
    esac
  done <<< "$container_env"

  printf '%s\n' "$container_id"
)

update_deployment() {
  local install_dir=$1
  local file command_name compose_help container_id
  local previous_image previous_reference image_reference target_image services
  local -a members=(.env compose.yaml data)

  [[ -d "$install_dir" ]] || fail "$install_dir does not exist. Use 'install' for a fresh deployment."
  for file in .env compose.yaml; do
    [[ -f "$install_dir/$file" && ! -L "$install_dir/$file" ]] || \
      fail "Expected a regular file at $install_dir/$file. Refusing to update an unrecognized deployment."
  done
  [[ -d "$install_dir/data" && ! -L "$install_dir/data" ]] || \
    fail "Expected a local data directory at $install_dir/data. External data needs a separate backup procedure."

  for command_name in docker tar gzip flock; do
    command -v "$command_name" >/dev/null 2>&1 || fail "Required command is missing: $command_name"
  done
  docker compose version >/dev/null 2>&1 || fail "Docker Compose v2 is required."
  compose_help=$(docker compose up --help)
  [[ "$compose_help" == *--wait-timeout* ]] || fail "Update Docker Compose first; 'up --wait-timeout' is required."
  docker info >/dev/null 2>&1 || fail "Docker is not running or is inaccessible."

  acquire_update_lock
  compose "$install_dir" config --quiet
  services=$(compose "$install_dir" config --services)
  if grep -Fxq caddy <<< "$services"; then
    [[ -f "$install_dir/Caddyfile" && ! -L "$install_dir/Caddyfile" ]] || fail "Expected a regular file at $install_dir/Caddyfile."
    members=(.env Caddyfile compose.yaml data)
  fi
  container_id=$(running_sqlite_container "$install_dir")

  previous_image=$(docker container inspect --format '{{.Image}}' "$container_id")
  previous_reference=$(docker image inspect --format '{{if .RepoDigests}}{{index .RepoDigests 0}}{{else}}{{.Id}}{{end}}' "$previous_image")
  image_reference=$(compose "$install_dir" config --images vaultwarden)
  [[ -n "$image_reference" && "$image_reference" != *$'\n'* ]] || fail "Cannot determine the Vaultwarden image from compose.yaml."

  log "Pulling $image_reference while the existing service keeps running..."
  compose "$install_dir" pull vaultwarden
  target_image=$(docker image inspect --format '{{.Id}}' "$image_reference")
  if [[ "$target_image" == "$previous_image" ]]; then
    log "Vaultwarden is already up to date ($image_reference). No containers were restarted."
    return
  fi

  UPDATE_INSTALL_DIR=$install_dir
  UPDATE_ARCHIVE="$install_dir/backups/vaultwarden-upgrade-$(date +%Y%m%d-%H%M%S)-$$.tar.gz"
  UPDATE_TEMPORARY="$UPDATE_ARCHIVE.partial"
  trap cleanup_update EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  umask 077
  install -d -m 0750 "$install_dir/backups"
  printf '%s\n' "$previous_reference" > "$UPDATE_ARCHIVE.image"
  log "Previous image: $previous_reference"
  log "Stopping Vaultwarden briefly for a consistent pre-update backup..."
  # Set the flag before stopping, so an interrupted stop also attempts a restart.
  UPDATE_STOPPED=true
  compose "$install_dir" stop vaultwarden
  tar -C "$install_dir" -czf "$UPDATE_TEMPORARY" "${members[@]}"
  mv -- "$UPDATE_TEMPORARY" "$UPDATE_ARCHIVE"
  log "Pre-update backup: $UPDATE_ARCHIVE"

  # Once recreation begins, the database may be migrated. Never auto-start an old
  # image against potentially migrated data; recovery must restore both together.
  UPDATE_STOPPED=false
  log "Starting the new Vaultwarden image and waiting up to ${UPDATE_WAIT_TIMEOUT}s for readiness..."
  compose "$install_dir" up -d --no-deps --pull never --wait --wait-timeout "$UPDATE_WAIT_TIMEOUT" vaultwarden

  log "Vaultwarden update completed. Caddy, configuration, and scheduled backups were left unchanged."
  log "Keep $UPDATE_ARCHIVE and its .image file until the update has been verified."
}

port_is_in_use() {
  local port=$1
  if command -v ss >/dev/null 2>&1; then
    ss -H -lnt "sport = :${port}" 2>/dev/null | grep -q .
  else
    return 1
  fi
}

write_compose_files() {
  local install_dir=$1
  local domain=$2
  local acme_email=$3
  local allow_signups=$4

  umask 077
  cat > "$install_dir/.env" <<EOF_ENV
DOMAIN=${domain}
ACME_EMAIL=${acme_email}
SIGNUPS_ALLOWED=${allow_signups}
EOF_ENV

  cat > "$install_dir/compose.yaml" <<'EOF_COMPOSE'
name: vaultwarden
services:
  vaultwarden:
    image: vaultwarden/server:latest
    restart: unless-stopped
    environment:
      DOMAIN: "https://${DOMAIN}"
      SIGNUPS_ALLOWED: "${SIGNUPS_ALLOWED}"
    volumes:
      - ./data:/data
    ports:
      - "127.0.0.1:8100:80"
EOF_COMPOSE

  chmod 0600 "$install_dir/.env"
  chmod 0644 "$install_dir/compose.yaml"
}

write_backup_script() {
  cat > "$BACKUP_PROGRAM" <<'EOF_BACKUP'
#!/usr/bin/env bash
set -Eeuo pipefail

# shellcheck disable=SC1091
source /etc/default/vaultwarden-backup

log() {
  printf '[Vaultwarden backup] %s\n' "$*"
}

[[ ${EUID:-$(id -u)} -eq 0 ]] || {
  log "ERROR: run as root"
  exit 1
}

command -v docker >/dev/null 2>&1 || {
  log "ERROR: docker is not installed"
  exit 1
}
command -v rclone >/dev/null 2>&1 || {
  log "ERROR: rclone is not installed"
  exit 1
}
[[ -f "$INSTALL_DIR/compose.yaml" ]] || {
  log "ERROR: $INSTALL_DIR/compose.yaml does not exist"
  exit 1
}

install -d -m 0750 "$BACKUP_DIR"
exec 9>"/run/lock/vaultwarden-backup.lock"
flock -n 9 || {
  log "Another backup or update is already running; exiting"
  exit 0
}

stamp=$(date +%Y%m%d-%H%M%S)
archive="$BACKUP_DIR/vaultwarden-full-$stamp.tar.gz"
temporary="$archive.partial"
vaultwarden_stopped=false

restart_vaultwarden() {
  if [[ "$vaultwarden_stopped" == true ]]; then
    docker compose --project-directory "$INSTALL_DIR" -f "$INSTALL_DIR/compose.yaml" start vaultwarden >/dev/null 2>&1 || true
  fi
  rm -f "$temporary"
}
trap restart_vaultwarden EXIT

log "Stopping Vaultwarden briefly for a consistent backup"
docker compose --project-directory "$INSTALL_DIR" -f "$INSTALL_DIR/compose.yaml" stop vaultwarden
vaultwarden_stopped=true

log "Creating local backup: $archive"
tar -C "$INSTALL_DIR" -czf "$temporary" \
  .env \
  compose.yaml \
  data
mv "$temporary" "$archive"

log "Starting Vaultwarden"
docker compose --project-directory "$INSTALL_DIR" -f "$INSTALL_DIR/compose.yaml" start vaultwarden
vaultwarden_stopped=false

log "Uploading backup to $RCLONE_REMOTE"
rclone copyto "$archive" "$RCLONE_REMOTE/$(basename "$archive")" --retries 3

log "Deleting remote backups older than $RETENTION_DAYS days"
rclone delete "$RCLONE_REMOTE" \
  --min-age "${RETENTION_DAYS}d" \
  --include 'vaultwarden-full-*.tar.gz'

log "Deleting local backups older than $RETENTION_DAYS days"
find "$BACKUP_DIR" -maxdepth 1 -type f \
  -name 'vaultwarden-full-*.tar.gz' \
  -mtime "+$RETENTION_DAYS" \
  -delete

log "Backup completed: $archive"
EOF_BACKUP

  chmod 0750 "$BACKUP_PROGRAM"
}

write_backup_files() {
  local install_dir=$1
  local backup_dir="$install_dir/backups"

  write_backup_script

  {
    printf 'INSTALL_DIR=%q\n' "$install_dir"
    printf 'BACKUP_DIR=%q\n' "$backup_dir"
    printf 'RCLONE_REMOTE=%q\n' "$RCLONE_REMOTE"
    printf 'RETENTION_DAYS=%q\n' "$BACKUP_RETENTION_DAYS"
  } > "$BACKUP_DEFAULT"
  chmod 0600 "$BACKUP_DEFAULT"

  cat > "$SYSTEMD_DIR/vaultwarden-backup.service" <<'EOF_SERVICE'
[Unit]
Description=Vaultwarden local and rclone backup
Requires=docker.service
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
User=root
Environment=HOME=/root
ExecStart=/usr/local/sbin/vaultwarden-backup.sh
EOF_SERVICE

  cat > "$SYSTEMD_DIR/vaultwarden-backup.timer" <<EOF_TIMER
[Unit]
Description=Run Vaultwarden backup every day

[Timer]
OnCalendar=*-*-* ${BACKUP_TIME}
Persistent=true
Unit=vaultwarden-backup.service

[Install]
WantedBy=timers.target
EOF_TIMER

  systemctl daemon-reload

  if rclone listremotes 2>/dev/null | grep -Fxq 'd:'; then
    systemctl enable --now vaultwarden-backup.timer
    log "Daily backup timer enabled for ${BACKUP_TIME}; remote: ${RCLONE_REMOTE}"
  else
    systemctl disable --now vaultwarden-backup.timer >/dev/null 2>&1 || true
    log "WARNING: rclone remote 'd:' is not configured."
    log "The backup timer was installed but left disabled. Run 'rclone config', then:"
    log "systemctl enable --now vaultwarden-backup.timer"
  fi
}

require_host_caddy() {
  command -v caddy >/dev/null 2>&1 && systemctl cat caddy.service >/dev/null 2>&1 || \
    fail "Host Caddy is required. Run zzvw/ops host/bootstrap.sh first."
  [[ -f "$CADDY_MAIN" && "$(cat "$CADDY_MAIN")" == 'import sites/*.caddy' ]] || \
    fail "Expected 'import sites/*.caddy' in $CADDY_MAIN. Check the host bootstrap configuration."
}

saved_domain() {
  local domain
  domain=$(sed -n 's/^DOMAIN=//p' "$1/.env")
  validate_domain "$domain" || fail "Invalid or missing DOMAIN in $1/.env."
  printf '%s\n' "$domain"
}

write_site() {
  local domain=$1
  [[ ! -L "$CADDY_SITE" ]] || fail "Refusing to follow a symlink at $CADDY_SITE."
  if [[ ! -d "${CADDY_SITE%/*}" ]]; then install -d -m 0755 "${CADDY_SITE%/*}"; fi
  cat > "$CADDY_SITE" <<EOF_SITE
$domain {
  encode zstd gzip
  reverse_proxy 127.0.0.1:8100
}
EOF_SITE
  chmod 0644 "$CADDY_SITE"
}

reload_caddy() {
  caddy validate --adapter caddyfile --config "$CADDY_MAIN" && systemctl reload caddy
}

alive_status() {
  curl -q --silent --show-error --output /dev/null --write-out '%{http_code}' \
    --max-time "$2" "https://$1/alive"
}

wait_alive() {
  local domain=$1 start=$SECONDS remaining status
  while (( (remaining = 180 - (SECONDS - start)) > 0 )); do
    log "Checking https://$domain/alive ($((SECONDS - start))/180s)..."
    if status=$(alive_status "$domain" "$((remaining < 5 ? remaining : 5))") && \
        [[ "$status" == 200 ]] && (( SECONDS - start <= 180 )); then
      return 0
    fi
    remaining=$((180 - (SECONDS - start)))
    if (( remaining > 0 )); then sleep "$((remaining < 5 ? remaining : 5))"; fi
  done
  fail "HTTPS /alive did not return 200 within 180 seconds."
}

# Only convert the two-service file generated by this installer. Keep the
# Vaultwarden service body (including its image reference and environment).
convert_legacy_compose() {
  local dir=$1 draft
  draft=$(mktemp "$dir/.compose.XXXXXXXX")
  if ! awk '
    BEGIN { print "name: vaultwarden\nservices:" }
    /^[^[:space:]#]/ { services = ($0 == "services:"); vw = 0; next }
    services && /^  [^ #]/ {
      vw = ($0 == "  vaultwarden:")
      if (vw) { found++; print; print "    ports:\n      - \"127.0.0.1:8100:80\"" }
      next
    }
    vw && /^    [^ ]/ { network = ($0 == "    networks:") }
    vw && /^    ports:/ { unexpected = 1 }
    vw && !network && !/^    container_name:/ { print }
    END { if (found != 1 || unexpected) exit 1 }
  ' "$dir/compose.yaml" > "$draft" || ! compose_file "$dir" "$draft" config --quiet; then
    rm -f -- "$draft"
    fail "Cannot convert this legacy compose.yaml; the original file is unchanged."
  fi
  chmod --reference="$dir/compose.yaml" "$draft"
  mv -- "$draft" "$dir/compose.yaml"
}

# Check the complete gzip stream and the required entries before extracting.
# A project backup contains regular configuration files and a local SQLite tree.
check_archive() {
  local archive=$1 legacy=${2:-no}
  [[ -f "$archive" ]] || fail "Backup archive not found: $archive"
  gzip -t -- "$archive" && LC_ALL=C tar --numeric-owner --quoting-style=escape -tvzf "$archive" |
    awk -v legacy="$legacy" '
      NF == 6 && $6 == ".env"        { env++; if (!/^-/) bad=1 }
      NF == 6 && $6 == "compose.yaml" { compose++; if (!/^-/) bad=1 }
      NF == 6 && $6 == "Caddyfile" && /^-/ { caddy++ }
      NF == 6 && $6 == "data/" && /^d/ { dir++ }
      NF == 6 && $6 == "data/db.sqlite3" && /^-/ { db++ }
      $6 ~ /^data\// && !/^[-d]/ { bad = 1 }
      END { exit !(env == 1 && compose == 1 && dir == 1 && db == 1 && !bad && (legacy != "yes" || caddy == 1)) }
    ' || fail "Incomplete or invalid SQLite backup: $archive"
}

# These variables belong to the active migrate_caddy call. Keep the saved files
# outside sites/*.caddy, including when rollback needs manual intervention.
finish_migration() {
  local rc=$? failed=false safe=true id status
  trap - EXIT ERR
  trap '' INT TERM
  set +e
  if (( rc != 0 )) && [[ "$editing" == true ]]; then
    log "Switch failed; restoring the previous deployment from $scratch."
    if [[ "$new_attempted" == true ]]; then
      id=$(compose "$install_dir" ps -a -q vaultwarden) || safe=false
      if [[ -n "$id" && "$id" != "$original_id" ]]; then
        compose "$install_dir" rm --stop --force vaultwarden || safe=false
      fi
    fi
    cp -p -- "$scratch/compose.yaml" "$install_dir/compose.yaml" || safe=false
    cp -p -- "$scratch/Caddyfile" "$install_dir/Caddyfile" || safe=false
    cp -p -- "$scratch/backup.sh" "$BACKUP_PROGRAM" || failed=true
    if [[ -f "$scratch/site.caddy" ]]; then
      cp -p -- "$scratch/site.caddy" "$CADDY_SITE" || failed=true
    else
      rm -f -- "$CADDY_SITE" || failed=true
    fi
    if [[ "$host_touched" == true ]]; then
      if [[ "$host_active" == true ]]; then reload_caddy || failed=true
      else systemctl stop caddy || failed=true
      fi
    fi
    if [[ "$cutover" == true && "$safe" == true ]]; then
      compose "$install_dir" up -d --no-deps --pull never --wait --wait-timeout "$UPDATE_WAIT_TIMEOUT" vaultwarden || failed=true
      compose "$install_dir" start caddy || failed=true
      status=$(alive_status "$domain" 10) && [[ "$status" == 200 ]] || failed=true
    fi
    if [[ "$safe" != true || "$failed" == true ]]; then
      log "WARNING: Rollback could not be verified. Saved files: $scratch"
      log "Previous host Caddy active: $host_active. See DEPLOY.md (升级) for manual recovery."
      exit "$rc"
    fi
    log "Previous configuration and services restored."
  fi
  rm -rf -- "$scratch"
  exit "$rc"
}

migrate_caddy() {
  local install_dir=$1 services original_id previous_image image_reference domain backup_dir file archive=""
  local backup_ok=true host_active=false editing=false cutover=false new_attempted=false host_touched=false scratch id
  local -A before=()
  umask 077
  export COMPOSE_REMOVE_ORPHANS=0
  for file in .env compose.yaml Caddyfile; do
    [[ -f "$install_dir/$file" && ! -L "$install_dir/$file" ]] || fail "Expected a legacy deployment with $install_dir/$file."
  done
  [[ -d "$install_dir/data" && ! -L "$install_dir/data" ]] || fail "Expected local data in $install_dir/data."
  services=$(compose "$install_dir" config --services)
  [[ "$services" == $'vaultwarden\ncaddy' || "$services" == $'caddy\nvaultwarden' ]] || fail "Expected the original vaultwarden and caddy services."
  original_id=$(running_sqlite_container "$install_dir")
  domain=$(saved_domain "$install_dir")
  # Read the installed job's shell-quoted settings in its own shell: its
  # RCLONE_REMOTE may differ from this installer's read-only default.
  backup_dir=$(bash -euc '
    source "$1"
    [[ "$(cd -- "$INSTALL_DIR" && pwd -P)" == "$2" ]]
    printf "%s\n" "$BACKUP_DIR"
  ' bash "$BACKUP_DEFAULT" "$install_dir") || fail "Cannot read a backup job targeting $install_dir."
  for file in "$backup_dir"/vaultwarden-full-*.tar.gz; do
    if [[ -f "$file" ]]; then before["$file"]=1; fi
  done

  log "Running the installed full backup (including upload) before switching..."
  systemctl start vaultwarden-backup.service || backup_ok=false
  # The backup job takes this same lock and can exit zero without making a backup.
  acquire_update_lock
  if [[ "$(docker container inspect --format '{{.State.Running}}' "$original_id")" != true ]]; then
    compose "$install_dir" start vaultwarden
  fi
  [[ "$backup_ok" == true ]] || fail "Full backup failed. The legacy deployment has not been changed."
  for file in "$backup_dir"/vaultwarden-full-*.tar.gz; do
    if [[ -f "$file" && ! ${before[$file]+old} ]]; then
      [[ -z "$archive" ]] || fail "Cannot identify a single new full backup."
      archive=$file
    fi
  done
  [[ -n "$archive" ]] || fail "No new full backup was created. The legacy deployment has not been changed."
  check_archive "$archive" yes
  log "Verified pre-switch full backup: $archive"

  require_host_caddy
  if systemctl is-active --quiet caddy; then host_active=true; fi
  port_is_in_use 8100 && fail "TCP port 8100 is already in use."
  [[ ! -L "$CADDY_SITE" && ( ! -e "$CADDY_SITE" || -f "$CADDY_SITE" ) ]] || fail "Expected a regular site file at $CADDY_SITE."
  [[ "$(running_sqlite_container "$install_dir")" == "$original_id" ]] || fail "Vaultwarden changed during backup; retry."
  previous_image=$(docker container inspect --format '{{.Image}}' "$original_id")
  image_reference=$(compose "$install_dir" config --images vaultwarden)
  [[ "$(docker image inspect --format '{{.Id}}' "$image_reference")" == "$previous_image" ]] || \
    fail "The saved image reference no longer names the running image. Finish or recover the normal update before switching."

  scratch=$(mktemp -d "$backup_dir/.vaultwarden-switch.XXXXXXXX")
  trap finish_migration EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  cp -p -- "$install_dir/compose.yaml" "$install_dir/Caddyfile" "$scratch/"
  cp -p -- "$BACKUP_PROGRAM" "$scratch/backup.sh"
  if [[ -f "$CADDY_SITE" ]]; then cp -p -- "$CADDY_SITE" "$scratch/site.caddy"; fi
  printf '%s\n' "$host_active" > "$scratch/host-active"

  editing=true
  convert_legacy_compose "$install_dir"
  write_site "$domain"
  write_backup_script
  id=$(compose "$install_dir" ps -a -q vaultwarden)
  [[ -z "$id" || "$id" == "$original_id" ]] || fail "The new Compose project already has a different Vaultwarden container."
  cutover=true
  compose_file "$install_dir" "$scratch/compose.yaml" stop caddy
  compose_file "$install_dir" "$scratch/compose.yaml" stop vaultwarden
  new_attempted=true
  compose "$install_dir" up -d --no-deps --pull never --wait --wait-timeout "$UPDATE_WAIT_TIMEOUT" vaultwarden
  host_touched=true
  if [[ "$host_active" != true ]]; then systemctl start caddy; fi
  reload_caddy
  wait_alive "$domain"
  rm -- "$install_dir/Caddyfile"
  log "Switched https://$domain to host Caddy. Legacy certificate directories were retained."
  finish_migration
}

restore_config() {
  local install_dir=$1 archive=$2 domain services data_copy="" stage="checking archive"
  umask 077
  trap 'rc=$?; if (( rc )); then
    log "Restore stopped while $stage. Target: $install_dir. Extracted data has not been removed."
    if [[ -f "$data_copy" ]]; then log "Completed pre-start copy: $data_copy"
    else log "No completed pre-start copy."; fi
  fi' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  check_archive "$archive"
  stage="checking the destination and existing containers"
  acquire_update_lock
  require_no_vaultwarden
  if [[ -e "$install_dir" ]]; then
    [[ -d "$install_dir" && -z "$(find "$install_dir" -mindepth 1 -maxdepth 1 -print -quit)" ]] || \
      fail "Restore target must be absent or empty: $install_dir"
  fi
  require_host_caddy
  systemctl is-active --quiet caddy || fail "Start the host Caddy service before restoring."
  command -v rclone >/dev/null 2>&1 || fail "Install rclone before restoring."
  port_is_in_use 8100 && fail "TCP port 8100 is already in use."

  stage="extracting .env, compose.yaml and data/"
  install -d -m 0750 "$install_dir"
  tar --keep-old-files -xzf "$archive" -C "$install_dir" -- .env compose.yaml data
  stage="saving the independent pre-start data copy"
  install -d -m 0750 "$install_dir/backups"
  data_copy="$install_dir/backups/vaultwarden-before-first-start-$(date +%Y%m%d-%H%M%S)-$$.tar.gz"
  tar -C "$install_dir" -czf "$data_copy.partial" data
  mv -- "$data_copy.partial" "$data_copy"
  log "Pre-start data copy: $data_copy"

  stage="preparing Compose and the host Caddy site"
  domain=$(saved_domain "$install_dir")
  services=$(compose "$install_dir" config --services)
  case "$services" in
    vaultwarden) ;;
    $'vaultwarden\ncaddy'|$'caddy\nvaultwarden') convert_legacy_compose "$install_dir" ;;
    *) fail "Unrecognized services in the archived compose.yaml." ;;
  esac
  write_site "$domain"
  compose "$install_dir" config --quiet
  stage="pulling the saved image reference and starting Vaultwarden"
  compose "$install_dir" pull vaultwarden
  compose "$install_dir" up -d --no-deps --wait --wait-timeout "$UPDATE_WAIT_TIMEOUT" vaultwarden
  stage="validating and reloading Caddy"
  reload_caddy
  stage="installing the backup script and timer"
  write_backup_files "$install_dir"
  stage="checking HTTPS (Vaultwarden has already been started)"
  wait_alive "$domain"
  log "Restored https://$domain. Verify login, vault, sync and attachments before updating."
  trap - EXIT INT TERM
}

install_deployment() {
  local install_dir=$1
  [[ ! -e "$install_dir" && ! -L "$install_dir" ]] || fail "$install_dir already exists. Use 'update' for an existing deployment."
  load_os_release
  require_host_caddy
  systemctl is-active --quiet caddy || fail "Start the host Caddy service before installing."

  local domain=${DOMAIN:-}
  local acme_email=${ACME_EMAIL:-}
  local allow_signups=${SIGNUPS_ALLOWED:-true}

  prompt_value domain "Domain name, without https://: "
  validate_domain "$domain" || fail "Invalid domain name. Example: vault.example.com"

  prompt_value acme_email "Email (saved for compatibility; host Caddy manages HTTPS): "
  validate_email "$acme_email" || fail "Invalid email address."

  case "$allow_signups" in
    true|false) ;;
    *) fail "SIGNUPS_ALLOWED must be true or false." ;;
  esac

  install_base_packages
  install_docker

  # Package installation can take time; recheck before creating any deployment files.
  [[ ! -e "$install_dir" && ! -L "$install_dir" ]] || fail "$install_dir was created during setup. Refusing to overwrite it."
  require_no_vaultwarden
  port_is_in_use 8100 && fail "TCP port 8100 is already in use."

  log "Creating a fresh installation in $install_dir"
  install -d -m 0750 \
    "$install_dir" \
    "$install_dir/data" \
    "$install_dir/backups"

  write_compose_files "$install_dir" "$domain" "$acme_email" "$allow_signups"
  domain=$(saved_domain "$install_dir")
  write_site "$domain"
  write_backup_files "$install_dir"

  compose "$install_dir" config --quiet
  compose "$install_dir" pull vaultwarden
  compose "$install_dir" up -d vaultwarden
  reload_caddy

  log "Deployment completed: https://${domain}"
  log "Installation directory: ${install_dir}"
  log "Backup script: /usr/local/sbin/vaultwarden-backup.sh"
  log "Backup timer: vaultwarden-backup.timer"
  log "Backup remote: ${RCLONE_REMOTE}"
  log "Run the same script again to update Vaultwarden, or pass 'update' explicitly."
  if [[ "$allow_signups" == true ]]; then
    log "Registration is enabled. Create the first account, then disable registration as described in README.md."
  fi
}

main() {
  local action=${1:-auto}
  local install_dir=${INSTALL_DIR:-$DEFAULT_INSTALL_DIR}

  if [[ "$action" == restore-config ]]; then
    [[ $# -eq 2 ]] || fail "Usage: bash Bitwarden.sh restore-config /path/to/archive.tar.gz"
  else
    [[ $# -le 1 ]] || fail "Too many arguments. Run with --help for usage."
  fi
  case "$action" in
    -h|--help|help) usage; return ;;
    auto|install|update|migrate-caddy|restore-config) ;;
    upgrade) action=update ;;
    *) fail "Unknown command: $action. Run with --help for usage." ;;
  esac

  require_root
  [[ "$install_dir" == /* && "$install_dir" != / ]] || fail "INSTALL_DIR must be an absolute path other than /."
  [[ "$action" != restore-config || ! -L "$install_dir" ]] || fail "Restore target must not be a symlink."
  if [[ -d "$install_dir" ]]; then
    install_dir=$(cd "$install_dir" && pwd -P)
  fi
  if [[ "$action" == auto ]]; then
    if [[ -e "$install_dir" || -L "$install_dir" ]]; then
      action=update
    else
      action=install
    fi
  fi

  case "$action" in
    install) install_deployment "$install_dir" ;;
    update) update_deployment "$install_dir" ;;
    migrate-caddy) migrate_caddy "$install_dir" ;;
    restore-config) restore_config "$install_dir" "$2" ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
