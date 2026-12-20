#!/usr/bin/env bash
set -Eeuo pipefail
umask 022

# No root privileges, Docker daemon, network, or changes outside a temporary
# directory are needed. Docker, directory permissions, and the system-wide lock
# are mocked; tar is real.
PROJECT_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
SELF="$PROJECT_ROOT/tests/update.sh"

printf -v old_ref 'vaultwarden/server@sha256:%064d' 1
printf -v new_ref 'vaultwarden/server@sha256:%064d' 2
export old_ref new_ref

# This is the two-service layout emitted by the previous installer.
legacy_files() {
  local dir=$1
  mkdir -p "$dir/data"
  printf '%s\n' DOMAIN=vault.example.com ACME_EMAIL=admin@example.com SIGNUPS_ALLOWED=false > "$dir/.env"
  printf 'old project Caddyfile\n' > "$dir/Caddyfile"
  cat > "$dir/compose.yaml" <<'EOF_LEGACY'
services:
  vaultwarden:
    image: vaultwarden/server:latest
    container_name: vaultwarden
    restart: unless-stopped
    environment:
      DOMAIN: "https://${DOMAIN}"
      SIGNUPS_ALLOWED: "${SIGNUPS_ALLOWED}"
    volumes:
      - ./data:/data
    networks:
      - vaultwarden

  caddy:
    image: caddy:2
    container_name: vaultwarden-caddy
    restart: unless-stopped
    depends_on:
      - vaultwarden
    environment:
      DOMAIN: "${DOMAIN}"
      ACME_EMAIL: "${ACME_EMAIL}"
    ports:
      - "80:80"
      - "443:443"
      - "443:443/udp"
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
      - ./caddy-data:/data
      - ./caddy-config:/config
    networks:
      - vaultwarden

networks:
  vaultwarden:
EOF_LEGACY
}

if [[ "${1:-}" == --worker ]]; then
  scenario=$2
  case_dir=$(cd -- "$3" && pwd -P)
  export INSTALL_DIR="$case_dir/install"
  events="$case_dir/events"
  : > "$events"
  # shellcheck source=../Bitwarden.sh
  source "$PROJECT_ROOT/Bitwarden.sh"

  event() { printf '%s\n' "$*" >> "$events"; }
  require_root() { event root-check; }
  chown() {
    if [[ $1 == -hR ]]; then
      [[ $scenario == restore-old && $2 == 10810:10810 && $3 == "$INSTALL_DIR/data" ]] || return 99
      event migrate-copy
    else [[ $1 == 10810:10810 && $2 == "$INSTALL_DIR/data" ]]; fi
  }
  stat() {
    if [[ $* == "-c %u:%g $INSTALL_DIR/data" ]]; then echo 10810:10810
    else command stat "$@"; fi
  }
  install_base_packages() { event install-packages; }
  install_docker() { event install-docker; }
  CADDY_MAIN="$case_dir/host/Caddyfile"
  CADDY_SITE="$case_dir/host/sites/vaultwarden.caddy"
  BACKUP_PROGRAM="$case_dir/host/backup.sh"
  BACKUP_DEFAULT="$case_dir/host/backup.default"
  SYSTEMD_DIR="$case_dir/host/units"
  mkdir -p "$case_dir/host/sites" "$SYSTEMD_DIR"
  printf 'import sites/*.caddy\n' > "$CADDY_MAIN"
  ss() { event "port $*"; if [[ $scenario == host-port-busy ]]; then echo LISTEN; fi; }
  caddy() {
    event "caddy $*"
    [[ "$*" == "validate --adapter caddyfile --config $CADDY_MAIN" ]] || return 99
  }
  systemctl() {
    event "systemctl $*"
    case "$*" in
      'is-active --quiet caddy') [[ -f "$case_dir/host/active" && $scenario != *missing-caddy ]] ;;
      'reload caddy')
        [[ -f "$case_dir/host/active" ]] || return 33 ;;
      daemon-reload) event install-backup; [[ "$scenario" != restore-timer-fails ]] ;;
      'enable --now vaultwarden-backup.timer'|'disable --now vaultwarden-backup.timer') ;;
      *) return 99 ;;
    esac
  }
  BACKUP_CONFIG="$case_dir/host/private/rclone.conf"
  mkdir -m 700 "$case_dir/host/private" "$case_dir/bin"
  if [[ "$scenario" != host-no-config ]]; then
    echo '[d]' > "$BACKUP_CONFIG"
    chmod 600 "$BACKUP_CONFIG"
    if [[ "$scenario" == restore-no-remote ]]; then echo '[other]' > "$BACKUP_CONFIG"; fi
  fi
  # A default config or environment remote must never authorize a backup.
  export RCLONE_CONFIG="$case_dir/unrelated.conf" RCLONE_CONFIG_D_TYPE=local
  echo '[d]' > "$RCLONE_CONFIG"
  cat > "$case_dir/bin/rclone" <<'MOCK'
#!/bin/bash
set -eu
testdir=${0%/bin/rclone}
[[ ! -v RCLONE_CONFIG && ! -v RCLONE_CONFIG_D_TYPE &&
   $1 == --config && $2 == "$testdir/host/private/rclone.conf" && $3 == --ask-password=false ]] || exit 99
conf=$2
shift 3
echo "rclone $*" >> "$testdir/events"
case $1 in
  config) [[ $2 == file ]] && echo "$conf" ;;
  listremotes) sed -n 's/^\[\(.*\)\]$/\1:/p' "$conf" ;;
  lsd) [[ $2 == d: && ! -e "$testdir/auth-error" ]] ;;
  copyto) [[ $3 == d:data/bitwarden/vaultwarden-full-*.tar.gz ]] ;;
  delete) [[ $2 == d:data/bitwarden ]] ;;
  *) exit 99 ;;
esac
MOCK
  chmod +x "$case_dir/bin/rclone"
  export PATH="$case_dir/bin:$PATH"
  curl() {
    event "curl $*"
    [[ "${!#}" == 'https://vault.example.com/alive' ]] || return 99
    if [[ "$scenario" == *timeout ]]; then printf 503; return; fi
    printf 200
  }
  sleep() { event "sleep $1"; SECONDS=$((SECONDS + $1)); }
  install() {
    [[ "$1" == -d && "$2" == -m ]] || return 99
    shift 3
    mkdir -p -- "$@"
  }
  flock() { return 0; }
  acquire_update_lock() {
    event lock
    [[ "$scenario" != lock-busy ]] || fail "Another backup or update is running."
  }

  docker() {
    event "docker $*"
    case "$1" in
      info) return 0 ;;
      pull)
        [[ $2 == vaultwarden/server:latest ]] || return 99
        case $scenario in
          pull-fails) echo "Digest: ${new_ref#*@}"; return 20 ;;
          bad-digest) echo "Digest: sha256:bad" ;;
          missing-digest) echo "No digest" ;;
          host-update)
            if [[ ! -f $INSTALL_DIR/compose.yaml ]]; then echo "Digest: ${old_ref#*@}"
            else echo "Digest: ${new_ref#*@}"; fi ;;
          *) echo "Digest: ${new_ref#*@}" ;;
        esac ;;
      ps)
        [[ "$2" == -a ]] || return 99
        case "$scenario" in
          restore-stopped-container) printf 'vaultwarden|custom-image|\n' ;;
          restore-retagged-container) printf '|local-image|https://github.com/dani-garcia/vaultwarden\n' ;;
          restore-standalone-container) printf '|docker.io/vaultwarden/server:latest\n' ;;
        esac ;;
      container)
        case "$4" in
          '{{.Config.User}}')
            if [[ $scenario == root-container ]]; then echo 0:0; else echo 10810:10810; fi ;;
          '{{.State.Running}}')
            if [[ "$scenario" == stopped ]]; then printf 'false\n'; else printf 'true\n'; fi
            ;;
          *'.Mounts'*)
            if [[ "$scenario" == wrong-mount ]]; then
              printf 'bind:/somewhere/else\n'
            else
              printf 'bind:%s/data\n' "$INSTALL_DIR"
            fi
            ;;
          *'.Config.Env'*)
            printf 'DATA_FOLDER=/data\n'
            if [[ "$scenario" == external-database ]]; then
              printf 'DATABASE_URL=postgresql://external/database\n'
            fi
            ;;
          '{{.Image}}') printf 'sha256:old\n' ;;
          *) return 99 ;;
        esac
        ;;
      image)
        if [[ "$4" == *RepoDigests* ]]; then
          echo "other/server@${new_ref#*@}"
          if [[ "$scenario" != fallback-image ]]; then echo "$old_ref"; fi
        elif [[ $5 == "$old_ref" ]]; then
          if [[ $scenario == mismatched-pin ]]; then echo sha256:unexpected; else echo sha256:old; fi
        elif [[ $5 != "$new_ref" ]]; then return 99
        elif [[ "$scenario" == up-to-date || $scenario == already-pinned ]]; then
          printf 'sha256:old\n'
        else
          printf 'sha256:new\n'
        fi
        ;;
      compose)
        shift
        if [[ "$1" == version ]]; then return 0; fi
        if [[ "$1" == up && "${2:-}" == --help ]]; then
          if [[ "$scenario" != old-compose ]]; then printf '%s\n' '--wait-timeout'; fi
          return 0
        fi
        local file="$INSTALL_DIR/compose.yaml" layout=new
        if [[ "$1" == --project-directory ]]; then
          if [[ "$3" == -f && "${daily:-no}" == yes ]]; then file=$4; shift 4
          else
            [[ ! -v DOMAIN && ! -v SIGNUPS_ALLOWED ]] || return 98
            [[ "$3" == --env-file && "$4" == "$INSTALL_DIR/.env" && "$5" == -f ]] || return 98
            file=$6; shift 6
          fi
        fi
        if [[ -f "$file" ]] && grep -Fxq '  caddy:' "$file"; then layout=old; fi
        event "compose $*"
        event "layout:$layout $*"
        case "$1" in
          config)
            [[ "$scenario" != invalid-config ]] || return 10
            case "${2:-}" in
              --format)
                if [[ $layout == old ]]; then
                  echo '{"services":{"vaultwarden":{},"caddy":{}}}'
                elif grep -Fxq '    user: "10810:10810"' "$file"; then
                  printf '{"services":{"vaultwarden":{"user":"10810:10810","image":"%s"}}}\n' "$(awk '/^    image:/ {print $2}' "$file")"
                else echo '{"services":{"vaultwarden":{}}}'; fi ;;
              --images)
                if [[ $scenario == wrong-draft ]]; then echo vaultwarden/server:latest
                else awk '/^    image:/ {print $2}' "$file"; fi ;;
              --services) printf 'vaultwarden\n'; if [[ "$layout" == old ]]; then printf 'caddy\n'; fi ;;
            esac
            ;;
          ps)
            if [[ "$scenario" != no-container ]]; then printf 'container-id\n'; fi
            ;;
          pull) [[ "$scenario" != pull-fails && "$scenario" != restore-pull-fails ]] || return 20 ;;
          stop)
            : > "$case_dir/stopped"
            [[ "$scenario" != stop-fails ]] || return 21
            ;;
          start)
            [[ "$scenario" != restart-fails ]] || return 24
            rm -f -- "$case_dir/stopped"
            ;;
          up)
            rm -f -- "$case_dir/stopped"
            if [[ "$scenario" == restore-* ]]; then
              [[ "$layout" == new ]] || return 99
              [[ "$scenario" != restore-up-fails ]] || return 23
            elif [[ " $* " == *' --no-deps '* ]]; then
              printf 'migrated-data\n' > "$INSTALL_DIR/data/db.sqlite3"
              [[ "$scenario" != unhealthy ]] || return 23
            fi
            ;;
          *) return 99 ;;
        esac
        ;;
      *) return 99 ;;
    esac
  }

  tar() {
    event tar
    if [[ "$scenario" == backup-interrupted ]]; then
      printf 'incomplete' > "$4"
      kill -TERM "$$"
    fi
    if [[ "$scenario" == backup-fails || "$scenario" == restart-fails ]]; then
      printf 'incomplete' > "$4"
      return 22
    fi
    if [[ "$scenario" == restore-extract-fails && "$1" == --keep-old-files ]]; then
      command tar --keep-old-files -xzf "$3" -C "$5" -- .env data/db.sqlite3
      return 22
    fi
    if [[ "$scenario" == restore-copy-fails && "$1" == -C ]]; then
      printf 'incomplete copy' > "$4"
      return 22
    fi
    command tar "$@"
  }

  touch "$case_dir/host/active"
  case "$scenario" in
    host-*)
      export DOMAIN=vault.example.com ACME_EMAIL=admin@example.com SIGNUPS_ALLOWED=false
      main install
      if [[ "$scenario" == host-setup* ]]; then
        echo 'old job' > "$BACKUP_PROGRAM"
        cp "$BACKUP_DEFAULT" "$case_dir/original-default"
        cp "$SYSTEMD_DIR/vaultwarden-backup.timer" "$case_dir/original-timer"
        if [[ "$scenario" == host-setup-bad ]]; then chmod 644 "$BACKUP_CONFIG"; fi
        if [[ "$scenario" == host-setup-denied ]]; then touch "$case_dir/auth-error"; fi
        event setup
        main setup-backup
      elif [[ "$scenario" == host-daily* ]]; then
        if [[ "$scenario" == host-daily-link ]]; then
          rm "$BACKUP_CONFIG"
          ln -s "$RCLONE_CONFIG" "$BACKUP_CONFIG"
        fi
        printf 'original-data\n' > "$INSTALL_DIR/data/db.sqlite3"
        # Execute the generated job. Substitute only root and the two host paths.
        sed -e 's@source /etc/default/vaultwarden-backup@source "$BACKUP_DEFAULT"@' \
            -e 's@/run/lock/vaultwarden-backup.lock@$case_dir/backup.lock@' \
            -e 's/${EUID:-$(id -u)}/0/' "$BACKUP_PROGRAM" > "$case_dir/run-job.sh"
        export -f docker event flock install
        export case_dir events scenario BACKUP_DEFAULT daily=yes
        bash "$case_dir/run-job.sh"
      elif [[ "$scenario" == host-update ]]; then
        printf 'original-data\n' > "$INSTALL_DIR/data/db.sqlite3"
        cp -- "$INSTALL_DIR/compose.yaml" "$case_dir/original-compose"
        rm -- "$CADDY_SITE"
        main update
      fi
      exit 0 ;;
    restore-*)
      src="$case_dir/archive source"
      archive="$case_dir/trusted backup.tar.gz"
      members=(.env compose.yaml data)
      mkdir -p "$src"
      write_compose_files "$src" vault.example.com false "$old_ref"
      case $scenario in
        restore-two-service) legacy_files "$src"; members+=(Caddyfile) ;;
        restore-old*)
          sed -i -e '/^    user:/d; /^      ROCKET_PORT:/d; /^      UMASK:/d; s/8100:8080/8100:80/' "$src/compose.yaml" ;;
        restore-floating*)
          sed -i "s|$old_ref|vaultwarden/server:latest|" "$src/compose.yaml"
          if [[ $scenario == restore-floating-with-digest ]]; then echo "$old_ref" > "$archive.image"; fi ;;
      esac
      mkdir -p "$src/data/attachments" "$src/data/sends"
      for name in db.sqlite3 db.sqlite3-wal db.sqlite3-shm attachments/item sends/item rsa_key.pem; do
        printf 'fixture: %s\n' "$name" > "$src/data/$name"
      done
      case "$scenario" in
        restore-incomplete) members=(compose.yaml data) ;;
        restore-no-db) rm -- "$src/data/db.sqlite3" ;;
        restore-empty|restore-not-empty) mkdir -p "$INSTALL_DIR" ;;
      esac
      if [[ "$scenario" == restore-not-empty ]]; then printf 'keep\n' > "$INSTALL_DIR/.keep"; fi
      command tar -C "$src" -czf "$archive" "${members[@]}"
      if [[ "$scenario" == restore-corrupt ]]; then truncate -s -6 "$archive"; fi
      export DOMAIN=wrong.example.org
      if [[ $scenario == restore-old ]]; then main restore-config "$archive" --migrate-user
      else main restore-config "$archive"; fi
      exit 0 ;;
  esac

  if [[ "$scenario" != auto-install && "$scenario" != missing-install ]]; then
    mkdir -p "$INSTALL_DIR/data" "$case_dir/original"
    if [[ "$scenario" == update-rejects-legacy ]]; then
      legacy_files "$INSTALL_DIR"
    else
      image=vaultwarden/server:latest
      if [[ $scenario == already-pinned ]]; then image=$new_ref; fi
      if [[ $scenario == update || $scenario == mismatched-pin ]]; then image=$old_ref; fi
      if [[ $scenario == custom-image ]]; then image=other/server:latest; fi
      write_compose_files "$INSTALL_DIR" vault.example.com false "$image"
    fi
    printf 'original-data\n' > "$INSTALL_DIR/data/db.sqlite3"
    if [[ $scenario == root-compose ]]; then sed -i '/^    user:/d' "$INSTALL_DIR/compose.yaml"; fi
    cp -- "$INSTALL_DIR/.env" "$INSTALL_DIR/compose.yaml" "$case_dir/original/"
    if [[ "$scenario" == invalid-directory ]]; then rm -- "$INSTALL_DIR/compose.yaml"; fi
    if [[ "$scenario" == invalid-directory || "$scenario" == update-rejects-legacy ]]; then
      command tar --sort=name -C "$INSTALL_DIR" -cf "$case_dir/before-update.tar" .
      trap 'command tar --sort=name -C "$INSTALL_DIR" -cf "$case_dir/after-update.tar" .' EXIT
    fi
  fi
  # Update must not prompt for, validate, or rewrite installation settings.
  export DOMAIN=invalid-domain ACME_EMAIL=invalid-email SIGNUPS_ALLOWED=invalid
  case "$scenario" in
    auto-install)
      export DOMAIN=vault.example.com ACME_EMAIL=admin@example.com SIGNUPS_ALLOWED=false
      main
      ;;
    auto-update) main ;;
    install-existing) main install ;;
    help) main --help ;;
    invalid-command) main typo ;;
    upgrade-alias) main upgrade ;;
    *) main update ;;
  esac
  exit 0
fi

test_root=$(mktemp -d)
trap 'rm -rf -- "$test_root"' EXIT
passed=0

die() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
contains() { grep -Fq -- "$2" "$1" || die "Expected '$2' in $1"; }
absent() {
  if grep -Fq -- "$2" "$1"; then die "Unexpected '$2' in $1"; fi
}
same_config() {
  local file
  for file in .env compose.yaml; do
    cmp -- "$case_dir/original/$file" "$case_dir/install/$file" || die "Configuration changed: $scenario/$file"
  done
}

for scenario in mismatched-pin already-pinned bad-digest missing-digest wrong-draft custom-image root-container root-compose update auto-update upgrade-alias spaces fallback-image up-to-date pull-fails backup-fails \
  backup-interrupted restart-fails stop-fails unhealthy lock-busy invalid-directory wrong-mount stopped \
  external-database old-compose invalid-config no-container missing-install update-rejects-legacy \
  auto-install install-existing help invalid-command; do
  case_dir="$test_root/$scenario"
  if [[ "$scenario" == spaces ]]; then case_dir="$case_dir with spaces"; fi
  mkdir -p "$case_dir"
  if bash "$SELF" --worker "$scenario" "$case_dir" > "$case_dir/output" 2>&1; then
    status=0
  else
    status=$?
  fi
  case "$scenario" in
    already-pinned|update|auto-update|upgrade-alias|spaces|fallback-image|up-to-date|auto-install|help) expected=0 ;;
    pull-fails) expected=20 ;;
    stop-fails) expected=21 ;;
    backup-fails|restart-fails) expected=22 ;;
    backup-interrupted) expected=143 ;;
    unhealthy) expected=23 ;;
    invalid-config) expected=10 ;;
    *) expected=1 ;;
  esac
  if [[ "$status" -ne "$expected" ]]; then
    cat "$case_dir/output" >&2
    die "$scenario exited $status, expected $expected"
  fi

  events="$case_dir/events"
  shopt -s nullglob
  archives=("$case_dir"/install/backups/*.tar.gz)
  partials=("$case_dir"/install/backups/*.partial)
  image_files=("$case_dir"/install/backups/*.image)
  [[ ${#partials[@]} -eq 0 ]] || die "$scenario left a partial backup"

  case "$scenario" in
    update|auto-update|upgrade-alias|spaces|fallback-image|unhealthy)
      cmp "$case_dir/original/.env" "$case_dir/install/.env"
      sed "s|^    image: .*|    image: $new_ref|" "$case_dir/original/compose.yaml" | cmp - "$case_dir/install/compose.yaml"
      [[ ${#archives[@]} -eq 1 && ${#image_files[@]} -eq 1 ]] || die "$scenario is missing its backup"
      if [[ "$scenario" == fallback-image ]]; then
        contains "${image_files[0]}" 'sha256:old'
      else
        contains "${image_files[0]}" "$old_ref"
      fi
      tar -xOzf "${archives[0]}" data/db.sqlite3 > "$case_dir/saved-data"
      contains "$case_dir/saved-data" original-data
      contains "$case_dir/install/data/db.sqlite3" migrated-data
      for file in .env compose.yaml; do
        tar -xOzf "${archives[0]}" "$file" > "$case_dir/saved-config"
        cmp -- "$case_dir/original/$file" "$case_dir/saved-config" || die "Bad backup: $file"
      done
      contains "$events" 'docker pull vaultwarden/server:latest'
      contains "$events" 'compose stop vaultwarden'
      contains "$events" 'compose up -d --no-deps --pull never --wait --wait-timeout 180 vaultwarden'
      absent "$events" 'compose start'
      order=$(grep -E '^docker pull |^compose (stop|up)|^tar$' "$events")
      [[ "$order" == $'docker pull vaultwarden/server:latest\ncompose stop vaultwarden\ntar\ncompose up -d --no-deps --pull never --wait --wait-timeout 180 vaultwarden' ]] || die "Unsafe update order"
      if [[ "$scenario" == unhealthy ]]; then contains "$case_dir/output" 'Pre-update backup:'; fi
      ;;
    stop-fails|backup-fails|backup-interrupted|restart-fails)
      same_config
      contains "$events" 'compose start vaultwarden'
      absent "$events" 'compose up -d'
      if [[ "$scenario" == restart-fails ]]; then
        contains "$case_dir/output" 'WARNING: Could not restart Vaultwarden'
      else
        [[ ! -e "$case_dir/stopped" ]] || die "$scenario left the original service stopped"
      fi
      [[ ${#archives[@]} -eq 0 && ${#image_files[@]} -eq 0 ]] || die "$scenario kept an incomplete backup"
      contains "$case_dir/install/data/db.sqlite3" original-data
      ;;
    auto-install)
      absent "$events" install-packages
      absent "$events" install-docker
      contains "$case_dir/install/compose.yaml" "$new_ref"
      absent "$case_dir/install/.env" 'ACME_EMAIL'
      contains "$events" 'compose up -d --pull never'
      contains "$events" install-backup
      contains "$case_dir/install/.env" 'SIGNUPS_ALLOWED=false'
      absent "$events" lock
      ;;
    help)
      contains "$case_dir/output" 'Usage:'
      [[ ! -s "$events" ]] || die "Help ran privileged operations"
      ;;
    *)
      [[ ${#archives[@]} -eq 0 ]] || die "$scenario unexpectedly created a backup"
      absent "$events" 'compose stop'
      absent "$events" 'compose up -d'
      if [[ "$scenario" == up-to-date ]]; then
        contains "$case_dir/output" 'already up to date'
        contains "$case_dir/install/compose.yaml" "$new_ref"
        cmp "$case_dir/original/.env" "$case_dir/install/.env"
      elif [[ "$scenario" != invalid-directory && "$scenario" != missing-install ]]; then same_config; fi
      ;;
  esac

  if [[ "$scenario" == invalid-directory || "$scenario" == update-rejects-legacy ]]; then
    if [[ "$scenario" == invalid-directory ]]; then
      contains "$case_dir/output" "/compose.yaml. Refusing to update an unrecognized deployment."
    else
      contains "$case_dir/output" "Expected only Vaultwarden."
    fi
    cmp -- "$case_dir/before-update.tar" "$case_dir/after-update.tar" || die "$scenario changed the deployment directory"
    if [[ $scenario == invalid-directory ]]; then absent "$events" lock; fi
    if grep '^docker ' "$events" | grep -Ev '^docker (info|compose version|compose up --help|compose .* config --format json)$'; then
      die "$scenario ran an unexpected Docker command"
    fi
  fi

  if [[ "$scenario" != auto-install ]]; then
    absent "$events" install-packages
    absent "$events" install-docker
    absent "$events" install-backup
    absent "$events" 'compose pull caddy'
    absent "$events" 'image prune'
    absent "$events" rclone
  fi
  case "$scenario" in
    mismatched-pin|custom-image|root-compose|root-container|lock-busy|invalid-directory|wrong-mount|stopped|external-database|old-compose|invalid-config|no-container|missing-install|install-existing|invalid-command)
      absent "$events" 'compose pull'
      absent "$events" 'docker pull'
      ;;
  esac
  passed=$((passed + 1))
  printf 'PASS: %s\n' "$scenario"
done

ordered_events() {
  local steps
  steps=$(printf '%s\n' "$@")
  awk -v steps="$steps" 'BEGIN { n=split(steps,s,"\n"); i=1 }
    i<=n && index($0,s[i])==1 { i++ } END { exit !(i>n) }' "$events" || die "$scenario: wrong order ($steps)"
}

for scenario in host-daily host-daily-link host-no-config host-setup host-setup-bad host-setup-denied host-update host-missing-caddy host-port-busy \
  restore-floating restore-floating-with-digest restore-two-service restore-old restore-old-no-consent restore-empty restore-no-remote restore-not-empty restore-stopped-container restore-standalone-container restore-retagged-container \
  restore-incomplete restore-no-db restore-corrupt restore-extract-fails restore-copy-fails restore-pull-fails restore-up-fails restore-timer-fails restore-timeout; do
  case_dir="$test_root/$scenario"
  mkdir -p "$case_dir"
  status=0
  bash "$SELF" --worker "$scenario" "$case_dir" > "$case_dir/output" 2>&1 || status=$?
  dir="$case_dir/install"; host="$case_dir/host"; events="$case_dir/events"
  site="$host/sites/vaultwarden.caddy"
  case "$scenario" in
    host-daily|host-setup|host-no-config|host-update|restore-floating-with-digest|restore-old|restore-empty|restore-no-remote) expected=0 ;;
    restore-up-fails) expected=23 ;;
    restore-extract-fails|restore-copy-fails) expected=22 ;;
    restore-pull-fails) expected=20 ;;
    *) expected=1 ;;
  esac
  if [[ "$status" != "$expected" ]]; then cat "$case_dir/output" >&2; die "$scenario: status $status, expected $expected"; fi

  if [[ "$status" == 0 ]]; then
    [[ "$(head -n 1 "$dir/compose.yaml")" == 'name: vaultwarden' ]] || die "Missing project name"
    if [[ $scenario == restore-old ]]; then
      contains "$dir/compose.yaml" '"127.0.0.1:8100:8080"'
      contains "$dir/compose.yaml" 'user: "10810:10810"'
      contains "$dir/compose.yaml" 'ROCKET_PORT: "8080"'
      contains "$events" 'migrate-copy'
    else
      contains "$dir/compose.yaml" '"127.0.0.1:8100:8080"'
      contains "$dir/compose.yaml" 'user: "10810:10810"'
      contains "$dir/compose.yaml" 'max-file: "3"'
    fi
    contains "$dir/compose.yaml" './data:/data'
    for forbidden in 'container_name:' '  caddy:' 'networks:' '"80:80"' '"443:443'; do absent "$dir/compose.yaml" "$forbidden"; done
    [[ ! -e "$dir/Caddyfile" ]] || die "Left a local Caddyfile"
    if [[ "$scenario" != host-update ]]; then
      diff -u <(printf 'vault.example.com {\n  encode zstd gzip\n  reverse_proxy 127.0.0.1:8100\n}\n') "$site" || die "Bad host site"
    fi
    [[ -f "$host/backup.sh" ]] || die "Missing generated backup job"
    absent "$host/backup.sh" Caddyfile
    [[ ! -e "$dir/caddy-data" && ! -e "$dir/caddy-config" ]] || die "Created legacy certificate directories"
    contains "$host/backup.default" 'RCLONE_REMOTE=d:data/bitwarden'
    contains "$host/units/vaultwarden-backup.service" 'ExecStart=/usr/local/sbin/vaultwarden-backup.sh'
    contains "$host/units/vaultwarden-backup.timer" 'OnCalendar=*-*-* 03:30:00'
  fi

  case "$scenario" in
    host-no-config)
      contains "$events" 'systemctl disable --now vaultwarden-backup.timer'
      absent "$events" 'rclone ' ;;
    host-daily-link)
      absent "$events" 'compose stop'
      absent "$events" 'rclone copyto'
      contains "$case_dir/output" 'private backup config' ;;
    host-setup*)
      cmp "$host/backup.default" "$case_dir/original-default"
      cmp "$host/units/vaultwarden-backup.timer" "$case_dir/original-timer"
      sed -n '/^setup$/,$p' "$events" > "$case_dir/setup-events"
      contains "$case_dir/setup-events" lock
      absent "$case_dir/setup-events" systemctl
      absent "$case_dir/setup-events" docker
      if [[ "$scenario" == host-setup ]]; then
        contains "$host/backup.sh" 'backup_rclone copyto'
      else
        contains "$host/backup.sh" 'old job'
      fi ;;
    host-daily|host-update)
      if [[ "$scenario" == host-daily ]]; then
        files=("$dir"/backups/vaultwarden-full-*.tar.gz)
        contains "$events" 'rclone copyto'
        contains "$events" 'rclone delete d:data/bitwarden'
        [[ $(stat -c %a "${files[0]}") == 600 ]] || die "Backup permissions"
      else
        files=("$dir"/backups/vaultwarden-upgrade-*.tar.gz)
        contains "${files[0]}.image" "$old_ref"
        contains "$dir/compose.yaml" "$new_ref"
        tar -xOzf "${files[0]}" compose.yaml | cmp - "$case_dir/original-compose"
        [[ ! -e "$site" ]] || die "Normal update installed a site"
      fi
      [[ ${#files[@]} == 1 ]] || die "Missing new archive"
      listing=$(tar -tzf "${files[0]}")
      [[ "$listing" == $'.env\ncompose.yaml\ndata/\ndata/db.sqlite3' ]] || die "Wrong new archive contents: $listing"
      [[ "$(tar -xOzf "${files[0]}" data/db.sqlite3)" == original-data ]] || die "Wrong backup data"
      ordered_events 'compose up -d' 'caddy validate --adapter caddyfile --config' 'systemctl reload caddy' ;;
    host-missing-caddy|host-port-busy)
      [[ ! -e "$dir" && ! -e "$site" ]] || die "$scenario created deployment files"
      if [[ "$scenario" == host-missing-caddy ]]; then contains "$case_dir/output" 'host/bootstrap.sh'; fi ;;
    restore-*)
      absent "$events" "docker pull vaultwarden/server:latest"
      src="$case_dir/archive source"
      if [[ "$status" != 0 ]]; then contains "$case_dir/output" 'Restore stopped while'; fi
      case "$scenario" in
        restore-incomplete|restore-corrupt|restore-no-db|restore-stopped-container|restore-standalone-container|restore-retagged-container|restore-not-empty)
          [[ ! -e "$dir/.env" && ! -e "$dir/data" && ! -e "$site" ]] || die "Changed target on preflight failure"
          absent "$events" 'compose up -d'
          if [[ "$scenario" == *container ]]; then contains "$case_dir/output" "Use 'update'."; fi
          if [[ "$scenario" == restore-not-empty ]]; then contains "$dir/.keep" keep; fi ;;
        restore-two-service|restore-floating)
          absent "$events" 'compose up -d'
          absent "$events" 'compose pull'
          absent "$events" 'docker pull'
          cmp "$src/compose.yaml" "$dir/compose.yaml"
          diff -r "$src/data" "$dir/data" ;;
        restore-old-no-consent)
          absent "$events" 'compose up -d'
          absent "$events" 'migrate-copy'
          contains "$case_dir/output" 'Expected non-root Compose identity'
          diff -r -- "$src/data" "$dir/data" || die "Changed original data" ;;
        restore-extract-fails|restore-copy-fails)
          cmp -- "$src/data/db.sqlite3" "$dir/data/db.sqlite3" || die "Partial restore removed data"
          contains "$case_dir/output" 'No completed pre-start copy'
          absent "$events" 'compose pull'
          if [[ "$scenario" == restore-copy-fails ]]; then diff -r -- "$src/data" "$dir/data" || die "Failed copy damaged data"; fi ;;
        *)
          cmp -- "$src/.env" "$dir/.env" || die "Changed restored .env"
          diff -r -- "$src/data" "$dir/data" || die "Lost or modified extracted data"
          copies=("$dir"/backups/vaultwarden-before-first-start-*.tar.gz)
          [[ ${#copies[@]} == 1 ]] || die "Missing pre-start copy"
          mkdir "$case_dir/copy"
          tar -xzf "${copies[0]}" -C "$case_dir/copy"
          diff -r -- "$src/data" "$case_dir/copy/data" || die "Incomplete pre-start copy"
          if [[ "$scenario" == restore-old || $scenario == restore-floating-with-digest ]]; then contains "$dir/compose.yaml" "$old_ref"
          else cmp -- "$src/compose.yaml" "$dir/compose.yaml" || die "Rewrote restored modern Compose"; fi
          absent "$events" 'layout:old up'
          if [[ "$status" == 0 ]]; then
            ordered_events 'docker ps -a' 'layout:new pull vaultwarden' 'layout:new up -d' 'systemctl reload caddy' 'install-backup' 'curl '
            if [[ "$scenario" == restore-no-remote ]]; then
              contains "$events" 'systemctl disable --now vaultwarden-backup.timer'
              absent "$events" 'systemctl enable --now vaultwarden-backup.timer'
              contains "$case_dir/output" 'timer was installed but left disabled'
            else contains "$events" 'systemctl enable --now vaultwarden-backup.timer'; fi
          fi ;;
      esac ;;
  esac
  passed=$((passed + 1))
  printf 'PASS: %s\n' "$scenario"
done

printf '\nAll %s tests passed.\n' "$passed"
