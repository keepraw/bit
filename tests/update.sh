#!/usr/bin/env bash
set -Eeuo pipefail

# No root privileges, Docker daemon, network, or changes outside a temporary
# directory are needed. Docker, directory permissions, and the system-wide lock
# are mocked; tar is real.
PROJECT_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
SELF="$PROJECT_ROOT/tests/update.sh"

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
  load_os_release() { event os-check; }
  install_base_packages() { event install-packages; }
  install_docker() { event install-docker; }
  CADDY_MAIN="$case_dir/host/Caddyfile"
  CADDY_SITE="$case_dir/host/sites/vaultwarden.caddy"
  BACKUP_PROGRAM="$case_dir/host/backup.sh"
  BACKUP_DEFAULT="$case_dir/host/backup.default"
  SYSTEMD_DIR="$case_dir/host/units"
  mkdir -p "$case_dir/host/sites" "$SYSTEMD_DIR"
  printf 'import sites/*.caddy\n' > "$CADDY_MAIN"
  port_is_in_use() { event "port $1"; [[ "$1" == 8100 && "$scenario" == host-port-busy ]]; }
  caddy() {
    event "caddy $*"
    [[ "$*" == "validate --adapter caddyfile --config $CADDY_MAIN" ]] || return 99
    if [[ "$scenario" == migrate-invalid-site ]] && grep -Fq 127.0.0.1 "$CADDY_SITE"; then return 31; fi
  }
  systemctl() {
    event "systemctl $*"
    case "$*" in
      'cat caddy.service') [[ "$scenario" != *missing-caddy ]] ;;
      'is-active --quiet caddy') [[ -f "$case_dir/host/active" ]] ;;
      'start caddy')
        [[ ! -f "$case_dir/old-caddy-running" && "$scenario" != migrate-host-start-fails ]] || return 32
        touch "$case_dir/host/active" ;;
      'stop caddy') rm -f -- "$case_dir/host/active" ;;
      'reload caddy')
        [[ -f "$case_dir/host/active" ]] || return 33
        if [[ "$scenario" == migrate-reload-fails ]] && grep -Fq 127.0.0.1 "$CADDY_SITE"; then return 33; fi ;;
      'start vaultwarden-backup.service')
        if [[ "$scenario" != migrate-no-fresh ]]; then
          local -a members=(.env compose.yaml data)
          if [[ "$scenario" != migrate-bad-backup ]]; then members+=(Caddyfile); fi
          command tar -C "$INSTALL_DIR" -czf "$INSTALL_DIR/backups/vaultwarden-full-this-run.tar.gz" "${members[@]}"
        fi
        [[ "$scenario" != migrate-upload-fails ]] ;;
      daemon-reload) event install-backup; [[ "$scenario" != restore-timer-fails ]] ;;
      'enable --now vaultwarden-backup.timer'|'disable --now vaultwarden-backup.timer') ;;
      *) return 99 ;;
    esac
  }
  rclone() {
    event "rclone $*"
    case "$1" in
      listremotes) if [[ "$scenario" != restore-no-remote ]]; then printf 'd:\n'; fi ;;
      copyto|delete) ;;
      *) return 99 ;;
    esac
  }
  curl() {
    event "curl $*"
    [[ "${@: -1}" == 'https://vault.example.com/alive' ]] || return 99
    if [[ "$scenario" == migrate-retry && ! -f "$case_dir/retried" ]]; then
      touch "$case_dir/retried"; return 7
    fi
    if [[ "$scenario" == *timeout || "$scenario" == migrate-rollback-fails ]]; then
      if [[ ! -f "$case_dir/old-caddy-running" ]]; then printf 503; return; fi
    fi
    printf 200
  }
  sleep() { event "sleep $1"; SECONDS=$((SECONDS + $1)); }
  chmod() {
    if [[ "$scenario" == migrate-write-fails && "$2" == "$BACKUP_PROGRAM" ]]; then return 34; fi
    command chmod "$@"
  }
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
      ps)
        [[ "$2" == -a ]] || return 99
        case "$scenario" in
          restore-stopped-container) printf 'vaultwarden|custom-image|\n' ;;
          restore-retagged-container) printf '|local-image|https://github.com/dani-garcia/vaultwarden\n' ;;
          restore-standalone-container) printf '|docker.io/vaultwarden/server:latest\n' ;;
        esac ;;
      container)
        case "$4" in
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
          if [[ "$scenario" == fallback-image ]]; then
            printf 'sha256:old\n'
          else
            printf 'vaultwarden/server@sha256:old\n'
          fi
        elif [[ "$scenario" == up-to-date || ( "$scenario" == migrate-* && "$scenario" != migrate-image-changed ) ]]; then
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
            [[ ! -v DOMAIN && ! -v ACME_EMAIL && ! -v SIGNUPS_ALLOWED ]] || return 98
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
              --images) printf 'vaultwarden/server:latest\n' ;;
              --services) printf 'vaultwarden\n'; if [[ "$layout" == old ]]; then printf 'caddy\n'; fi ;;
            esac
            ;;
          ps)
            if [[ -f "$case_dir/new-backend" && "$layout" == new ]]; then printf 'new-id\n'
            elif [[ "$scenario" != no-container ]]; then printf 'container-id\n'; fi
            ;;
          pull) [[ "$scenario" != pull-fails && "$scenario" != restore-pull-fails ]] || return 20 ;;
          rm) [[ "$layout" == new && "$*" == 'rm --stop --force vaultwarden' ]] || return 99
            rm -f -- "$case_dir/new-backend" ;;
          stop)
            if [[ "$2" == caddy ]]; then
              [[ "$layout" == old ]] || return 99
              rm -f -- "$case_dir/old-caddy-running"
              [[ "$scenario" != migrate-stop-fails ]] || return 21
            fi
            : > "$case_dir/stopped"
            if [[ "$2" == vaultwarden ]]; then touch "$case_dir/was-stopped"; fi
            [[ "$scenario" != stop-fails ]] || return 21
            ;;
          start)
            if [[ "$2" == caddy ]]; then
              [[ "$layout" == old && "$scenario" != migrate-rollback-fails ]] || return 24
              touch "$case_dir/old-caddy-running"
            fi
            [[ "$scenario" != restart-fails ]] || return 24
            rm -f -- "$case_dir/stopped"
            ;;
          up)
            rm -f -- "$case_dir/stopped"
            if [[ "$scenario" == migrate-* ]]; then
              if [[ "$layout" == new ]]; then
                [[ -f "$case_dir/was-stopped" && ! -f "$case_dir/old-caddy-running" ]] || return 99
                touch "$case_dir/new-backend"
                if [[ "$scenario" == migrate-interrupted ]]; then kill -TERM "$$"; fi
                [[ "$scenario" != migrate-up-fails ]] || return 23
              fi
            elif [[ "$scenario" == restore-* ]]; then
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
      if [[ "$scenario" == host-daily ]]; then
        printf 'original-data\n' > "$INSTALL_DIR/data/db.sqlite3"
        # Execute the generated job. Substitute only root and the two host paths.
        sed -e 's@source /etc/default/vaultwarden-backup@source "$BACKUP_DEFAULT"@' \
            -e 's@/run/lock/vaultwarden-backup.lock@$case_dir/backup.lock@' \
            -e 's/${EUID:-$(id -u)}/0/' "$BACKUP_PROGRAM" > "$case_dir/run-job.sh"
        export -f docker event rclone flock install
        export case_dir events scenario BACKUP_DEFAULT daily=yes
        bash "$case_dir/run-job.sh"
      elif [[ "$scenario" == host-update ]]; then
        printf 'original-data\n' > "$INSTALL_DIR/data/db.sqlite3"
        cp -- "$INSTALL_DIR/compose.yaml" "$case_dir/original-compose"
        rm -- "$CADDY_SITE"
        main update
      fi
      exit 0 ;;
    migrate-*)
      legacy_files "$INSTALL_DIR"
      printf 'original-data\n' > "$INSTALL_DIR/data/db.sqlite3"
      mkdir -p "$INSTALL_DIR"/{backups,caddy-data,caddy-config} "$case_dir/original"
      touch "$INSTALL_DIR/caddy-data/keep" "$INSTALL_DIR/caddy-config/keep" "$case_dir/old-caddy-running"
      cp -- "$INSTALL_DIR"/{compose.yaml,Caddyfile,.env} "$case_dir/original/"
      printf 'original backup program\n' > "$BACKUP_PROGRAM"
      printf 'INSTALL_DIR=%q\nBACKUP_DIR=%q\nRCLONE_REMOTE=%q\nRETENTION_DAYS=21\n' \
        "$INSTALL_DIR" "$INSTALL_DIR/backups" 'd:my backups/vaultwarden' > "$BACKUP_DEFAULT"
      cp -- "$BACKUP_DEFAULT" "$case_dir/original/backup.default"
      command tar -C "$INSTALL_DIR" -czf "$INSTALL_DIR/backups/vaultwarden-full-previous.tar.gz" .env Caddyfile compose.yaml data
      if [[ "$scenario" == migrate-reload-fails || "$scenario" == migrate-active ]]; then
        printf '# original host site\n' > "$CADDY_SITE"
      else rm -- "$case_dir/host/active"; fi
      export DOMAIN=wrong.example.org
      main migrate-caddy
      exit 0 ;;
    restore-*)
      src="$case_dir/archive source"
      archive="$case_dir/trusted backup.tar.gz"
      legacy_files "$src"
      members=(.env compose.yaml data)
      if [[ "$scenario" == restore-old ]]; then
        sed -i 's|image: vaultwarden/server:latest|image: vaultwarden/server:test-pinned|' "$src/compose.yaml"
        members+=(Caddyfile)
      else
        write_compose_files "$src" vault.example.com admin@example.com false
      fi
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
      main restore-config "$archive"
      exit 0 ;;
  esac

  if [[ "$scenario" != auto-install && "$scenario" != missing-install ]]; then
    mkdir -p "$INSTALL_DIR/data" "$case_dir/original"
    legacy_files "$INSTALL_DIR"
    printf 'original-data\n' > "$INSTALL_DIR/data/db.sqlite3"
    cp -- "$INSTALL_DIR/.env" "$INSTALL_DIR/compose.yaml" "$INSTALL_DIR/Caddyfile" "$case_dir/original/"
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
    invalid-directory) rm -- "$INSTALL_DIR/Caddyfile"; main ;;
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
  for file in .env compose.yaml Caddyfile; do
    cmp -- "$case_dir/original/$file" "$case_dir/install/$file" || die "Configuration changed: $scenario/$file"
  done
}

for scenario in update auto-update upgrade-alias spaces fallback-image up-to-date pull-fails backup-fails \
  backup-interrupted restart-fails stop-fails unhealthy lock-busy invalid-directory wrong-mount stopped \
  external-database old-compose invalid-config no-container missing-install \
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
    update|auto-update|upgrade-alias|spaces|fallback-image|up-to-date|auto-install|help) expected=0 ;;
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
      same_config
      [[ ${#archives[@]} -eq 1 && ${#image_files[@]} -eq 1 ]] || die "$scenario is missing its backup"
      if [[ "$scenario" == fallback-image ]]; then
        contains "${image_files[0]}" 'sha256:old'
      else
        contains "${image_files[0]}" 'vaultwarden/server@sha256:old'
      fi
      tar -xOzf "${archives[0]}" data/db.sqlite3 > "$case_dir/saved-data"
      contains "$case_dir/saved-data" original-data
      contains "$case_dir/install/data/db.sqlite3" migrated-data
      for file in .env compose.yaml Caddyfile; do
        tar -xOzf "${archives[0]}" "$file" > "$case_dir/saved-config"
        cmp -- "$case_dir/original/$file" "$case_dir/saved-config" || die "Bad backup: $file"
      done
      contains "$events" 'compose pull vaultwarden'
      contains "$events" 'compose stop vaultwarden'
      contains "$events" 'compose up -d --no-deps --pull never --wait --wait-timeout 180 vaultwarden'
      absent "$events" 'compose start'
      order=$(grep -E '^compose (pull|stop|up)|^tar$' "$events")
      [[ "$order" == $'compose pull vaultwarden\ncompose stop vaultwarden\ntar\ncompose up -d --no-deps --pull never --wait --wait-timeout 180 vaultwarden' ]] || die "Unsafe update order"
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
      contains "$events" install-packages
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
      if [[ "$scenario" != invalid-directory && "$scenario" != missing-install ]]; then same_config; fi
      if [[ "$scenario" == up-to-date ]]; then contains "$case_dir/output" 'already up to date'; fi
      ;;
  esac

  if [[ "$scenario" != auto-install ]]; then
    absent "$events" install-packages
    absent "$events" install-docker
    absent "$events" install-backup
    absent "$events" 'compose pull caddy'
    absent "$events" 'image prune'
    absent "$events" rclone
  fi
  case "$scenario" in
    lock-busy|invalid-directory|wrong-mount|stopped|external-database|old-compose|invalid-config|no-container|missing-install|install-existing|invalid-command)
      absent "$events" 'compose pull'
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

for scenario in host-daily host-update host-missing-caddy host-port-busy \
  migrate-success migrate-active migrate-retry migrate-no-fresh migrate-bad-backup migrate-upload-fails migrate-missing-caddy \
  migrate-image-changed migrate-write-fails migrate-stop-fails migrate-up-fails migrate-host-start-fails \
  migrate-invalid-site migrate-reload-fails migrate-interrupted migrate-timeout migrate-rollback-fails \
  restore-old restore-empty restore-no-remote restore-not-empty restore-stopped-container restore-standalone-container restore-retagged-container \
  restore-incomplete restore-no-db restore-corrupt restore-extract-fails restore-copy-fails restore-pull-fails restore-up-fails restore-timer-fails restore-timeout; do
  case_dir="$test_root/$scenario"
  mkdir -p "$case_dir"
  status=0
  bash "$SELF" --worker "$scenario" "$case_dir" > "$case_dir/output" 2>&1 || status=$?
  dir="$case_dir/install"; host="$case_dir/host"; events="$case_dir/events"
  site="$host/sites/vaultwarden.caddy"
  case "$scenario" in
    host-daily|host-update|migrate-success|migrate-active|migrate-retry|restore-old|restore-empty|restore-no-remote) expected=0 ;;
    migrate-write-fails) expected=34 ;;
    migrate-stop-fails) expected=21 ;;
    migrate-up-fails|restore-up-fails) expected=23 ;;
    migrate-interrupted) expected=143 ;;
    migrate-invalid-site) expected=31 ;;
    migrate-host-start-fails) expected=32 ;;
    migrate-reload-fails) expected=33 ;;
    restore-extract-fails|restore-copy-fails) expected=22 ;;
    restore-pull-fails) expected=20 ;;
    *) expected=1 ;;
  esac
  if [[ "$status" != "$expected" ]]; then cat "$case_dir/output" >&2; die "$scenario: status $status, expected $expected"; fi

  if [[ "$status" == 0 ]]; then
    [[ "$(head -n 1 "$dir/compose.yaml")" == 'name: vaultwarden' ]] || die "Missing project name"
    contains "$dir/compose.yaml" '"127.0.0.1:8100:80"'
    contains "$dir/compose.yaml" './data:/data'
    for forbidden in 'container_name:' '  caddy:' 'networks:' '"80:80"' '"443:443'; do absent "$dir/compose.yaml" "$forbidden"; done
    [[ ! -e "$dir/Caddyfile" ]] || die "Left a local Caddyfile"
    if [[ "$scenario" != host-update ]]; then
      diff -u <(printf 'vault.example.com {\n  encode zstd gzip\n  reverse_proxy 127.0.0.1:8100\n}\n') "$site" || die "Bad host site"
    fi
    [[ -f "$host/backup.sh" ]] || die "Missing generated backup job"
    absent "$host/backup.sh" Caddyfile
    if [[ "$scenario" != migrate-* ]]; then
      [[ ! -e "$dir/caddy-data" && ! -e "$dir/caddy-config" ]] || die "Created legacy certificate directories"
      contains "$host/backup.default" 'RCLONE_REMOTE=d:data/bitwarden'
      contains "$host/units/vaultwarden-backup.service" 'ExecStart=/usr/local/sbin/vaultwarden-backup.sh'
      contains "$host/units/vaultwarden-backup.timer" 'OnCalendar=*-*-* 03:30:00'
    fi
  fi

  case "$scenario" in
    host-daily|host-update)
      if [[ "$scenario" == host-daily ]]; then
        files=("$dir"/backups/vaultwarden-full-*.tar.gz)
        contains "$events" 'rclone copyto'
      else
        files=("$dir"/backups/vaultwarden-upgrade-*.tar.gz)
        contains "${files[0]}.image" 'vaultwarden/server@sha256:old'
        cmp -- "$dir/compose.yaml" "$case_dir/original-compose" || die "Update rewrote new Compose"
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
    migrate-*)
      cmp -- "$case_dir/original/.env" "$dir/.env" || die "Migration rewrote .env"
      contains "$dir/data/db.sqlite3" original-data
      [[ -f "$dir/caddy-data/keep" && -f "$dir/caddy-config/keep" ]] || die "Removed old certificate directories"
      absent "$events" 'compose pull'; absent "$events" 'systemctl daemon-reload'
      [[ ! -f "$host/units/vaultwarden-backup.timer" ]] || die "Migration reinstalled timer"
      cmp -- "$case_dir/original/backup.default" "$host/backup.default" || die "Migration rewrote backup defaults"
      if [[ "$status" == 0 ]]; then
        tar -xOzf "$dir/backups/vaultwarden-full-this-run.tar.gz" Caddyfile | cmp -- "$case_dir/original/Caddyfile" - || die "Pre-switch backup missing old Caddyfile"
        [[ -f "$host/active" && ! -e "$case_dir/old-caddy-running" ]] || die "Wrong active proxy after switch"
        ordered_events 'systemctl start vaultwarden-backup.service' 'systemctl cat caddy.service' \
          'layout:old stop caddy' 'layout:old stop vaultwarden' 'layout:new up -d --no-deps --pull never' \
          'caddy validate --adapter caddyfile --config' 'systemctl reload caddy' 'curl '
        if [[ "$scenario" == migrate-retry ]]; then contains "$events" 'sleep 5'; contains "$case_dir/output" '/180s'; fi
        if [[ "$scenario" == migrate-active ]]; then absent "$events" 'systemctl start caddy'; fi
      else
        same_config
        contains "$host/backup.sh" 'original backup program'
        if [[ "$scenario" == migrate-reload-fails ]]; then
          [[ -f "$host/active" && "$(cat "$site")" == '# original host site' ]] || die "Lost previous active Caddy site"
          absent "$events" 'systemctl stop caddy'
        else
          [[ ! -e "$site" && ! -e "$host/active" ]] || die "Did not restore previous host Caddy state"
        fi
        if [[ "$scenario" == migrate-rollback-fails ]]; then
          contains "$case_dir/output" 'Rollback could not be verified'
          saved=("$dir"/backups/.vaultwarden-switch.*/backup.sh)
          [[ ${#saved[@]} == 1 ]] || die "Lost the rollback files"
        else
          [[ -f "$case_dir/old-caddy-running" && ! -e "$case_dir/new-backend" ]] || die "Did not restore old services"
        fi
        case "$scenario" in
          migrate-no-fresh|migrate-bad-backup|migrate-upload-fails) absent "$events" 'systemctl cat caddy.service'; absent "$events" 'compose stop';;
          migrate-missing-caddy) contains "$case_dir/output" 'host/bootstrap.sh'; absent "$events" 'compose stop';;
          migrate-image-changed|migrate-write-fails) absent "$events" 'compose stop';;
          migrate-timeout)
            contains "$case_dir/output" 'within 180 seconds'
            awk '/^sleep / { n++; s+=$2; if ($2<1 || $2>5) bad=1 }
                 END { exit !(n>1 && s<=180 && !bad) }' "$events" || die "Invalid HTTPS retry budget"
            absent "$events" '--insecure'
            ordered_events 'systemctl reload caddy' 'sleep 5' 'layout:new rm --stop --force vaultwarden' \
              'systemctl stop caddy' 'layout:old up -d' 'layout:old start caddy' ;;
        esac
      fi ;;
    restore-*)
      src="$case_dir/archive source"
      if [[ "$status" != 0 ]]; then contains "$case_dir/output" 'Restore stopped while'; fi
      case "$scenario" in
        restore-incomplete|restore-corrupt|restore-no-db|restore-stopped-container|restore-standalone-container|restore-retagged-container|restore-not-empty)
          [[ ! -e "$dir/.env" && ! -e "$dir/data" && ! -e "$site" ]] || die "Changed target on preflight failure"
          absent "$events" 'compose up'
          if [[ "$scenario" == *container ]]; then contains "$case_dir/output" "Use 'update' or 'migrate-caddy'"; fi
          if [[ "$scenario" == restore-not-empty ]]; then contains "$dir/.keep" keep; fi ;;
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
          if [[ "$scenario" == restore-old ]]; then contains "$dir/compose.yaml" 'vaultwarden/server:test-pinned'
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
