#!/usr/bin/env bash
set -Eeuo pipefail

# No root privileges, Docker daemon, network, or changes outside a temporary
# directory are needed. Docker, directory permissions, and the system-wide lock
# are mocked; tar is real.
PROJECT_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
SELF="$PROJECT_ROOT/tests/update.sh"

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
  write_backup_files() { event install-backup; }
  container_exists() { return 1; }
  port_is_in_use() { return 1; }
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
        elif [[ "$scenario" == up-to-date ]]; then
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
        if [[ "$1" == --project-directory ]]; then
          [[ ! -v DOMAIN && ! -v ACME_EMAIL && ! -v SIGNUPS_ALLOWED ]] || return 98
          [[ "$3" == --env-file && "$4" == "$INSTALL_DIR/.env" && "$5" == -f ]] || return 98
          shift 6
        fi
        event "compose $*"
        case "$1" in
          config)
            [[ "$scenario" != invalid-config ]] || return 10
            if [[ "${2:-}" == --images ]]; then printf 'vaultwarden/server:latest\n'; fi
            ;;
          ps)
            if [[ "$scenario" != no-container ]]; then printf 'container-id\n'; fi
            ;;
          pull) [[ "$scenario" != pull-fails ]] || return 20 ;;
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
            if [[ " $* " == *' --no-deps '* ]]; then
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
    command tar "$@"
  }

  if [[ "$scenario" != auto-install && "$scenario" != missing-install ]]; then
    mkdir -p "$INSTALL_DIR/data" "$case_dir/original"
    write_compose_files "$INSTALL_DIR" vault.example.com admin@example.com false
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

printf '\nAll %s tests passed.\n' "$passed"
