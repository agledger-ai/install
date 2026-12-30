#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# AGLedger: Upgrade Script
# =============================================================================
# Usage:
#   ./scripts/upgrade.sh 2.0.1
#   ./scripts/upgrade.sh 2.0.1 --skip-backup
# =============================================================================

# --- Shared Helpers ---

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib-compose.sh
source "${SCRIPT_DIR}/lib-compose.sh"

BACKUP_SCRIPT="${SCRIPT_DIR}/backup.sh"

# Set once this run stops the worker for the migration. Everything above that
# point leaves the install exactly as it found it; everything below does not,
# and telling an operator whose migration just failed that "your previous
# version should still be running" is wrong in the one direction that matters:
# the worker is down, so nothing is processing jobs, dispatching webhooks or
# sweeping deadlines, and the message they were given says to do nothing.
#
# The latch answers "did this run stop the worker", which is NOT the same
# question as "is the worker down now", and the trap needs the second one. The
# restart below brings the worker back and the run can still fail after it: the
# container-state gate fails the upgrade when ANY service is down, so a broken
# otel-collector config exits 1 with the worker running and healthy, and a
# Ctrl-C anywhere past the restart does the same. Reported off the latch alone,
# every one of those tells an operator mid-incident that the write path is dead
# on a stack that is serving, which is the one thing this message must never
# say. The latch stays as the gate on whether the question is worth asking at
# all; what is printed comes from worker_state_now.
WORKER_STOPPED=false

# What the worker is doing at the moment the trap fires: `up`, `down` or
# `unknown`.
#
# Observed, not tracked. Clearing the latch at each point the worker comes back
# would fail open the day someone adds an early exit below the restart, and
# would be re-derived wrongly the first time a restart half-succeeds; asking
# Docker cannot go stale.
#
# `up` means here exactly what it means to the restart gate this script already
# runs, because it is the same predicate: a container that exists, is running,
# is not unhealthy, and is not crash-looping between samples (the gate's
# restart-counter check, against the baseline this run took). A second
# definition of "up" living in the trap would drift from the one the upgrade
# enforces, and the trap is read at the moment the two disagreeing is most
# expensive.
#
# Docker being unreachable is its own answer rather than a verdict.
# failed_compose_services reads a `docker ps` it cannot run as "no container was
# created", which is indistinguishable from a worker that never came back, so
# reachability is probed first and an unanswerable daemon reports `unknown`.
# `unknown` is then reported as down-until-proven-otherwise: a false alarm the
# text admits to is recoverable, a missed one is not.
#
# A container inside its healthcheck start_period is `unknown`, not `up`.
# failed_compose_services deliberately lets `(health: starting)` pass, because
# the restart gate only consults it after `up -d --wait` has already waited the
# start_period out. The trap has no such guarantee: it is reached seconds after
# the container was created, which is exactly when a worker that is going to
# fail its own readiness still reads `running`. Calling that `up` would tell an
# operator nothing needs restarting and withhold the command to do it.
worker_state_probe() {
  if ! command -v docker >/dev/null 2>&1 || ! docker ps --quiet >/dev/null 2>&1; then
    printf 'unknown\n'
    return 0
  fi
  local project status
  project="$(compose_project_name)"
  status="$(docker ps -a \
    --filter "label=com.docker.compose.project=${project}" \
    --filter "label=com.docker.compose.service=agledger-worker" \
    --filter "label=com.docker.compose.oneoff=False" \
    --format '{{.Status}}' 2>/dev/null || true)"
  if [[ "$status" == *"(health: starting)"* ]]; then
    printf 'unknown\n'
    return 0
  fi
  if all_compose_services_up agledger-worker; then
    printf 'up\n'
  else
    printf 'down\n'
  fi
}

# The probe is bounded, and out of reach of the terminal (run_bounded). It is
# called from the EXIT trap, which ignores INT, so a `docker ps` against a
# wedged daemon would hang the trap with no recovery text on screen and no way
# to Ctrl-C out of it. A probe that overruns answers `unknown`, which prints the
# down-until-proven-otherwise text.
#
# Asked twice, because a request an interrupted compose already sent is still
# carried out by the daemon: an answer that moves between the two is `unknown`.
WORKER_PROBE_TIMEOUT_SECONDS=5
worker_state_twice() {
  local first second
  first="$(worker_state_probe)"
  [[ "$first" == unknown ]] && { printf 'unknown\n'; return 0; }
  sleep 1
  second="$(worker_state_probe)"
  [[ "$first" == "$second" ]] || second=unknown
  printf '%s\n' "$second"
}
worker_state_now() {
  local out_file answer=""
  out_file="$(mktemp 2>/dev/null)" || { printf 'unknown\n'; return 0; }
  if run_bounded "$WORKER_PROBE_TIMEOUT_SECONDS" worker_state_twice >"$out_file" 2>/dev/null; then
    answer="$(cat "$out_file" 2>/dev/null || true)"
  fi
  rm -f "$out_file"
  printf '%s\n' "${answer:-unknown}"
}

# Until the migration starts, the worker can go back to what it was doing: the
# schema and .env's version are the ones it was running on. So a run that ends
# between the worker stop and the migration starts it again rather than
# reporting it down. These say whether that is possible: the ids of the worker
# containers that were running when this run told them to stop, whether Docker
# answered that none was, and whether the stop has answered.
MIGRATION_STARTED=false
WORKER_RUNNING_IDS=()
WORKER_WAS_DOWN=false
WORKER_STOP_IN_FLIGHT=false

# Every step is done, and only the closing summary is left.
UPGRADE_FINISHED=false

# The temporary file backup.sh writes its archive's name into.
BACKUP_NAME_FILE=""

# Set when the migration refused the database as another release line's (a 1.x
# install whose version this run could not read). No re-run of this tree can
# migrate it, and a `compose up` from this tree starts the new image against
# it, so the only way back is the tree of the release that wrote it. Read by
# the trap ahead of the worker's state: the refusal is the same whether or not
# there was a worker to stop.
FOREIGN_DATABASE=false

foreign_database_hint() {
  # A version is named only when it is 1.x. A known 1.x install never gets
  # here (the version gate refuses it), so the recorded version is usually
  # unknown or 2.x: .env still naming this release line over a 1.x dump a
  # restore brought back, and that tree is not the one that wrote it.
  local cur="${CURRENT_VERSION:-unknown}" wrote="v<version>"
  cur="${cur#v}"
  [[ "${cur%%.*}" == "1" ]] && wrote="v${cur}"
  error "Upgrade stopped: the migration refused this database, because another build migrated it (a 1.x"
  error "release, or a pre-release build of this line; the migration's own text above says which)."
  error "Nothing was migrated, and re-running this script cannot finish it. Bring the install back on"
  error "the tag of the release that wrote the database:"
  error "  git checkout ${wrote}    # compose/.env and backup/ are untracked, so they stay"
  error "  (cd ${COMPOSE_DIR} && docker compose up -d)"
  error "Running docker compose from THIS tree starts ${TARGET_VERSION} against that database instead."
  error "To run ${TARGET_VERSION}, install it on a new, empty database from its own checkout."
}

# Set once .env names the target. From then on `docker compose up -d` starts
# the target, so a run that failed because the target does not boot cannot
# offer it as the way back, and the previous version's images and schema are
# no longer what is on the host.
ENV_REWRITTEN=false

# Past the .env rewrite. A resumed run's CURRENT_VERSION is the target and any
# backup it took is of the migrated schema, so the version to go back to is the
# rollback marker's and the backup is the one the first attempt took.
env_rewritten_hint() {
  local previous backup_hint archive
  archive="$(unfinished_upgrade_backup "$(read_pre_upgrade_marker 2>/dev/null || true)" "$TARGET_VERSION")"
  if [[ "${RESUMING_FAILED_UPGRADE:-false}" == true ]]; then
    previous="$(read_pre_upgrade_marker 2>/dev/null || true)"
    backup_hint="the backup taken before the first attempt at this upgrade (a backup this run took is of the migrated schema)"
  elif [[ "${SKIP_BACKUP:-false}" == true ]]; then
    previous="${CURRENT_VERSION:-}"
    backup_hint="a backup taken before this run (this run took none: --skip-backup)"
  else
    previous="${CURRENT_VERSION:-}"
    backup_hint="the pre-upgrade backup this run took"
  fi
  error "The migrations for ${TARGET_VERSION} are applied and .env names ${TARGET_VERSION}, so the"
  error "previous version is no longer installed. Either fix what is reported above and finish:"
  error "  ./scripts/upgrade.sh ${TARGET_VERSION}          # re-run; applied migrations are skipped"
  if [[ -n "$archive" ]]; then
    error "or go back to ${previous:-the previous version} by restoring the backup taken before this upgrade changed anything:"
    error "  ./scripts/restore.sh ${archive}"
    return 0
  fi
  error "or go back to ${previous:-the previous version} by restoring ${backup_hint}, from $(backup_root):"
  error "  ./scripts/restore.sh $(backup_root)/<backup>.tar.gz"
}

worker_restart_hint() {
  if [[ "$ENV_REWRITTEN" == true ]]; then
    env_rewritten_hint
    return 0
  fi
  error "Finish or abandon the upgrade, then bring it back with either:"
  error "  ./scripts/upgrade.sh ${TARGET_VERSION}          # re-run; applied migrations are skipped"
  error "  (cd ${COMPOSE_DIR} && docker compose up -d)   # restart on the version .env names"
}

cleanup() {
  local exit_code=$?
  # A signal in here would restart the handler, or end it before it has said
  # where things stand.
  trap '' INT TERM HUP PIPE
  set +e
  discard_env_release_tmp
  [[ -z "$BACKUP_NAME_FILE" ]] || rm -f "$BACKUP_NAME_FILE"
  local worker_now=untouched
  if [[ $exit_code -ne 0 && "$UPGRADE_FINISHED" == true ]]; then
    error "The upgrade to ${TARGET_VERSION} had finished; only its closing summary was cut short."
    error "Check: docker compose -f ${COMPOSE_DIR}/docker-compose.yml ps"
  elif [[ $exit_code -ne 0 ]]; then
    echo ""
    if [[ "$FOREIGN_DATABASE" == true ]]; then
      foreign_database_hint
      if [[ "$WORKER_STOPPED" == true ]]; then
        error "The worker was stopped for the migration and is DOWN: no jobs, no webhook deliveries,"
        error "no deadline sweeps until the compose command above brings the install back."
      fi
      error "Check: docker compose -f ${COMPOSE_DIR}/docker-compose.yml ps"
      return 0
    fi
    if [[ "$WORKER_STOPPED" == true ]]; then
      if [[ "$MIGRATION_STARTED" != true && ${#WORKER_RUNNING_IDS[@]} -gt 0 ]]; then
        warn "The worker was told to stop and this run started no migration, so it is starting the worker"
        warn "again. That first waits for the stop to finish: up to ${RESTART_AFTER_STOP_SECONDS} seconds in all."
        worker_now=unconfirmed
        if restart_after_stop "${WORKER_RUNNING_IDS[@]}"; then worker_now=restarted; fi
      elif [[ "$MIGRATION_STARTED" != true && "$WORKER_WAS_DOWN" == true ]]; then
        worker_now=was_down
      elif [[ "$WORKER_STOP_IN_FLIGHT" == true ]]; then
        # A worker that is still stopping reads as running.
        worker_now=unknown
      else
        worker_now="$(worker_state_now)"
      fi
    fi
    case "$worker_now" in
      untouched)
        if [[ "$ENV_REWRITTEN" == true ]]; then
          error "Upgrade failed after the migration (this host has no worker container to stop)."
          env_rewritten_hint
        else
          error "Upgrade failed. Nothing was stopped, so your previous version is still running."
        fi
        ;;
      restarted)
        error "Upgrade stopped before the migration. The worker had been told to stop, and this run has"
        error "started it again: the same container, on the version it was running, and Docker reports it"
        error "running. The ps command below shows it (healthy) once its healthcheck passes. This run"
        error "started no migration and did not touch the API. To upgrade, run it again:"
        error "  ./scripts/upgrade.sh ${TARGET_VERSION}"
        ;;
      unconfirmed)
        error "Upgrade stopped before the migration. The worker had been told to stop, and this run asked"
        error "Docker to start it again and could not confirm that it is running. Treat it as DOWN (no"
        error "jobs, no webhook deliveries, no deadline sweeps) until the ps command below shows it up."
        error "This run started no migration and did not touch the API. Start the worker with:"
        error "  docker restart ${WORKER_RUNNING_IDS[*]}"
        error "or run the upgrade again, which starts it at the end:"
        error "  ./scripts/upgrade.sh ${TARGET_VERSION}"
        ;;
      was_down)
        error "Upgrade stopped before the migration. The worker container was not running when this run"
        error "reached it, and this run has not started it: no jobs, no webhook deliveries and no deadline"
        error "sweeps until it is up. This run started no migration and did not touch the API. A completed"
        error "upgrade starts it:"
        error "  ./scripts/upgrade.sh ${TARGET_VERSION}"
        ;;
      up)
        error "Upgrade failed after the worker was stopped for the migration, and the worker is"
        error "back UP: it is running and healthy, so jobs, webhook deliveries and deadline"
        error "sweeps are being processed. Nothing has to be restarted to get the worker back;"
        error "the ps command below is what answers for the rest of the stack."
        error "The install is not untouched, though: this run got past the worker stop, so it is"
        error "part-upgraded. Fix what is reported above and finish it:"
        error "  ./scripts/upgrade.sh ${TARGET_VERSION}          # re-run; applied migrations are skipped"
        ;;
      unknown)
        error "Upgrade failed AFTER the worker was told to stop for the migration, and this run could"
        error "not establish whether it is up: Docker did not answer, or the worker is still starting"
        error "or stopping. Treat it as DOWN until the ps command below shows it (healthy): while it is"
        error "down there are no jobs, no webhook deliveries and no deadline sweeps."
        worker_restart_hint
        ;;
      *)
        error "Upgrade failed AFTER the worker was stopped for the migration."
        error "The worker is DOWN: no jobs, no webhook deliveries, no deadline sweeps"
        error "until it is back. Whether the API is still serving depends on how far this"
        error "run got; the ps command below answers that."
        worker_restart_hint
        ;;
    esac
    error "Check: docker compose -f ${COMPOSE_DIR}/docker-compose.yml ps"
    error "Logs:  docker compose -f ${COMPOSE_DIR}/docker-compose.yml logs"
  fi
}
trap cleanup EXIT

# INT, TERM and HUP all end the run through `exit`, so the EXIT trap sees a
# non-zero status and prints where the install stands. A dropped SSH session
# is a HUP. PIPE is ignored from here on: the terminal, or the `tee` the run
# was piped into, may be gone, and a failed write must not end the script
# before the EXIT trap has run.
handle_signal() {
  trap '' INT TERM HUP PIPE
  # A write to a terminal or pipe that is gone fails; the EXIT trap still has to run to its end.
  set +e
  echo ""
  warn "Upgrade interrupted ($1)."
  [[ "$UPGRADE_FINISHED" == true ]] \
    || warn "Your services may be in a mixed state. Check: cd ${COMPOSE_DIR} && docker compose ps"
  exit "$2"
}
trap 'handle_signal INT 130' INT
trap 'handle_signal TERM 143' TERM
trap 'handle_signal HUP 129' HUP

# --- Argument Parsing ---

TARGET_VERSION=""
SKIP_BACKUP=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-backup)
      SKIP_BACKUP=true
      shift
      ;;
    --skip-verify)
      export AGLEDGER_SKIP_VERIFY=true
      shift
      ;;
    -h|--help)
      echo "Usage: $0 <TARGET_VERSION> [OPTIONS]"
      echo ""
      echo "Arguments:"
      echo "  TARGET_VERSION       Version to upgrade to (required, e.g., 2.0.1)"
      echo ""
      echo "Options:"
      echo "  --skip-backup        Skip pre-upgrade backup (not recommended)"
      echo "  --skip-verify        Skip image signature verification (dev/local ONLY)"
      echo ""
      echo "Environment:"
      echo "  AGLEDGER_REQUIRE_VERIFY=true   Refuse to upgrade when the image cannot be verified."
      echo "                       Without it an upgrade proceeds unverified (with a warning) on a"
      echo "                       host that has no cosign."
      echo "  AGLEDGER_VERIFY_BUNDLE_DIR     Verify offline, from an unpacked"
      echo "                       agledger-<version>-offline-verification.tar.gz. See air-gap/README.md."
      echo "  -h, --help           Show this help message"
      exit 0
      ;;
    -*)
      fatal "Unknown option: $1 (use --help for usage)"
      ;;
    *)
      if [[ -z "$TARGET_VERSION" ]]; then
        TARGET_VERSION="$1"
      else
        fatal "Unexpected argument: $1"
      fi
      shift
      ;;
  esac
done

if [[ -z "$TARGET_VERSION" ]]; then
  fatal "Target version is required. Usage: $0 <VERSION> [--skip-backup]"
fi

# --- Compose version floor ---
# The compose file this upgrade is about to run declares an inline
# `configs.content`, which Compose below 2.23.1 fails to parse rather than
# ignore. Refuse before anything is stopped: an upgrade that gets as far as
# stopping the worker and then cannot run `compose up` leaves the stack down.
COMPOSE_STATE="$(compose_version_state)"
if [[ "$COMPOSE_STATE" != "ok" ]]; then
  fatal "${COMPOSE_STATE} Nothing has been stopped. Upgrade Compose, then re-run: https://docs.docker.com/compose/install/"
fi

# --- Resolve Current Version ---

step "Checking current version"

ENV_FILE="${COMPOSE_DIR}/.env"
if [[ ! -f "$ENV_FILE" ]]; then
  fatal "No .env file found at ${ENV_FILE}. Is AGLedger installed?"
fi

# Source .env for DATABASE_URL detection
# shellcheck disable=SC1090
source "$ENV_FILE"

# Two sources, and neither is `resolve_version`. That helper answers "which
# version should we install", falling through to the repo's package.json and
# then to "latest". In a source checkout it returns the version being released,
# which is the TARGET; reported as the current version it made the equality
# check below true, and the upgrade exited "Nothing to do" without upgrading
# anything. It also never returns empty, so the docker probe underneath it was
# unreachable.
#
# What is running is either written down (.env, set by install.sh and by this
# script) or readable off the running container. Nothing else is evidence.
CURRENT_VERSION="$(get_env_value AGLEDGER_VERSION "$ENV_FILE")"

# The tag is whatever follows the last colon of the image ref; `${ref##*:}` says
# that directly and, unlike `grep -oP`, works on macOS, whose BSD grep has no -P.
#
# Shape-checked, because install.sh writes AGLEDGER_IMAGE_PIN on every verified
# install and compose prefers it, so the ref this reads is usually
# `agledger/agledger@sha256:<64 hex>`, which has no tag at all. The same `##*:`
# happily returns the digest hex, and a 64-character hash reported as "current
# version" would be printed at the confirmation prompt and written into
# backup/.pre-upgrade-version, the one file that says what to roll back to.
if [[ -z "$CURRENT_VERSION" ]]; then
  RUNNING_IMAGE_REF=$(docker inspect --format '{{.Config.Image}}' \
    "$(docker compose -f "${COMPOSE_DIR}/docker-compose.yml" ps -q agledger-api 2>/dev/null | head -1)" 2>/dev/null || true)
  RUNNING_TAG="${RUNNING_IMAGE_REF##*:}"
  if [[ "$RUNNING_TAG" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]]; then
    CURRENT_VERSION="$RUNNING_TAG"
  fi
fi

# Kept out of the equality check below: "unknown" is never a target version, so
# an upgrade whose starting point cannot be established runs rather than skips.
CURRENT_VERSION="${CURRENT_VERSION:-unknown}"

info "Current version: ${CURRENT_VERSION}"
info "Target version:  ${TARGET_VERSION}"

# --- 1.x is not upgraded in place ---
#
# Refused here, before the first write: every step below changes the install
# (.env repairs, the backup, the worker stop, a Postgres the new compose file
# recreates), and the migration would refuse the database at the end of them
# anyway. What is running is still 1.x's containers, so the one thing to undo
# is the checkout a later `docker compose` would read: its compose file wires
# the API and worker to log in as agledger_app, which a 1.x database holds with
# a placeholder password.
CURRENT_MAJOR="${CURRENT_VERSION#v}"; CURRENT_MAJOR="${CURRENT_MAJOR%%.*}"
TARGET_MAJOR="${TARGET_VERSION#v}"; TARGET_MAJOR="${TARGET_MAJOR%%.*}"
if [[ "$CURRENT_MAJOR" == "1" && "$TARGET_MAJOR" =~ ^[0-9]+$ ]] && (( 10#$TARGET_MAJOR >= 2 )); then
  error "${TARGET_VERSION} does not upgrade a ${CURRENT_VERSION} install in place: the migration refuses a database"
  error "a 1.x release migrated. Nothing was changed: .env, the database and every container are as they were."
  error "To run ${TARGET_VERSION}, install it on a new, empty database from its own checkout (a new directory,"
  error "so a new compose project and a new data volume), and keep this install for its data."
  error "Before running any docker compose command here, put this checkout back on the v${CURRENT_VERSION#v} tag"
  error "(git checkout v${CURRENT_VERSION#v}). This tree's compose file recreates the containers .env pins with"
  error "${TARGET_VERSION}'s wiring, which logs in as a role the 1.x database does not let in, so they fail to start."
  exit 1
fi

# --- Configuration State Check ---
# Surface known-broken-state conditions before the customer confirms. Don't
# auto-flip security-sensitive values.

step "Checking configuration state"

# Every .env repair here sits above the version-equality exit below on purpose,
# and lives in lib-compose.sh so restore.sh performs the same ones: none of them
# is a property of the version gap. reconcile_env_file sets ENV_RECONCILED and
# MONITORING_ACTIVE; its comment carries the reasoning for each repair.
reconcile_env_file "$ENV_FILE"

# --- Grafana Credential State ---
# The installer generates GRAFANA_ADMIN_PASSWORD on a fresh monitoring install,
# and warns when a Grafana volume already exists with none recorded, because the
# password is applied only when the admin user is created and ignored on every
# later boot. A monitoring profile enabled by hand with the variable empty
# initializes Grafana with its built-in admin/admin, and this is the one place
# an upgrade says so. The generate branch cannot apply here for the same reason
# it does not apply in the installer: the volume already pinned it.
#
# Above the exit for the same reason the reconciles are: the password is stale
# whether or not there is a version to move to, and this is the only path that
# reports it.
if [[ "$MONITORING_ACTIVE" == true ]] \
  && [[ "$(grafana_password_action "$ENV_FILE")" == "stale" ]]; then
  echo ""
  warn "Grafana is running from an existing volume, so its admin password is whatever it was first started with."
  warn "  If it was first started with GRAFANA_ADMIN_PASSWORD empty, that is Grafana's built-in 'admin'. To set a new one:"
  warn "    cd ${COMPOSE_DIR} && docker compose exec grafana grafana cli admin reset-admin-password <new-password>"
  warn "  then record it as GRAFANA_ADMIN_PASSWORD in ${ENV_FILE}."
  warn "  The shipped compose file binds Grafana to loopback; the container currently running keeps"
  warn "  whatever binding it was created with until it is recreated. Check: cd ${COMPOSE_DIR} && docker compose ps grafana"
fi

# --- Already on the target version? ---
#
# Only if the stack is actually running it. This script writes AGLEDGER_VERSION
# before the restart, so .env naming the target does not say the restart
# happened. Ask the API, not `compose ps`: an unhealthy container is still
# `running`. An API that answers can still be the previous release's container,
# or be up beside a worker that was stopped for the migration, which
# stack_shortfall reads. RESUME_REASON is what was found, as one clause.
RESUMING_FAILED_UPGRADE=false
RESUME_REASON=""
if [[ "$CURRENT_VERSION" == "$TARGET_VERSION" ]]; then
  detect_db_mode
  build_compose_cmd
  if ! api_service_serving; then
    RESUME_REASON="the API is not serving"
  else
    RESUME_REASON="$(stack_shortfall "$ENV_FILE")"
  fi
  if [[ -z "$RESUME_REASON" ]]; then
    # A run that ended after the restart leaves the record open.
    if [[ "$(pre_upgrade_backup_field target)" == "$TARGET_VERSION" ]]; then
      finish_pre_upgrade_backup || warn "Could not mark $(pre_upgrade_backup_record) finished."
    fi
    if [[ "$ENV_RECONCILED" == true ]]; then
      warn "Already running version ${TARGET_VERSION}, so nothing is pulled, backed up or restarted."
      warn "The .env repairs above are on disk, but the containers still hold the environment they"
      warn "started with. Recreate the stack to pick them up:"
      warn "  (cd ${COMPOSE_DIR} && docker compose up -d)"
    elif [[ "$MONITORING_ACTIVE" == true ]] && prometheus_metrics_token_stale "$ENV_FILE"; then
      # Not a no-op, and the previous run of this script is how it got here: it
      # reconciled the fingerprint into .env, said to run `up -d`, and exited.
      # The write latched, so this run reconciles nothing and ENV_RECONCILED is
      # false. Without this branch the answer would be "Nothing to do" over a
      # Prometheus whose every scrape 401s.
      warn "Already running version ${TARGET_VERSION}, so nothing is pulled, backed up or restarted."
      warn "The bundled Prometheus is still holding an older /metrics token than .env names, so it"
      warn "is collecting nothing. Recreate the stack to hand it the current one:"
      warn "  (cd ${COMPOSE_DIR} && docker compose up -d)"
    else
      warn "Already running version ${TARGET_VERSION}. Nothing to do."
    fi
    exit 0
  fi
  RESUMING_FAILED_UPGRADE=true
  warn ".env names ${TARGET_VERSION}, but ${RESUME_REASON}."
  warn "So this is a resumed upgrade, not a no-op. Continuing: applied migrations are skipped and the restart is re-attempted."
  warn "The rollback marker is left holding the version the first attempt recorded."
  warn "If the database container is down as well, and the first attempt did not itself skip the"
  warn "backup, that backup is already on disk. This run reuses it when $(backup_root) records it;"
  warn "otherwise re-run with --skip-backup rather than fighting a pg_dump against a stopped Postgres."
fi

# --- Detect Database Mode ---

detect_db_mode

# --- Config Gate ---
#
# `missing_prod_config` names every production prerequisite the Server
# fail-fasts on. install.sh runs it and REFUSES; here it warns, and the
# difference is deliberate.
#
# The function reads .env and nothing else. On a first install that is the whole
# truth. On an upgrade there is a Server already running, which is standing
# evidence the configuration works, and an operator may be supplying these from
# an exported environment or a secrets manager rather than the file. Refusing
# would block a working customer's upgrade over a variable that is in fact set.
#
# Warning still buys the point: if the new image does fail to
# boot, the operator already has the variable name in front of them instead of
# "container is unhealthy". CONFIG_GAPS is re-reported on that failure below.
CONFIG_GAPS=()
while IFS= read -r gap_line; do
  CONFIG_GAPS+=("$gap_line")
done < <(missing_prod_config "$ENV_FILE" upgrade)

if [[ ${#CONFIG_GAPS[@]} -gt 0 ]]; then
  warn "${ENV_FILE} does not set every production prerequisite:"
  for gap in "${CONFIG_GAPS[@]}"; do
    warn "  ${gap}"
  done
  warn "If they reach the container another way (exported env, secrets manager), this is fine."
  warn "If they do not, ${TARGET_VERSION} will refuse to boot and this upgrade will stop at the restart."
fi

# Variables the new release does not read. The Server names each in a WARN at
# boot; named here, before anything changes, an operator whose secrets came
# from one of them learns it while the running stack is still the old one.
RETIRED_SET=()
while IFS= read -r retired_line; do
  [[ -n "$retired_line" ]] && RETIRED_SET+=("$retired_line")
done < <(retired_env_set "$ENV_FILE")
if [[ ${#RETIRED_SET[@]} -gt 0 ]]; then
  warn "${ENV_FILE} sets variables ${TARGET_VERSION} does not read:"
  for retired_line in "${RETIRED_SET[@]}"; do
    warn "  ${retired_line%%|*}: ${retired_line#*|}"
  done
fi

# An Ed25519 or ES256 vault key, the algorithms of earlier releases, is one the
# new release verifies but no longer signs with: as VAULT_SIGNING_KEY it stops
# the Server at boot, after the migration has run. Stopped here, nothing has
# changed. The algorithm is the OID in the key's PKCS#8 DER; a key supplied
# another way (a _FILE, an exported variable) is not read here, and the
# Server's boot message names the same move.
UPGRADE_KEY_ALG="$(vault_key_algorithm_of "$(get_env_value VAULT_SIGNING_KEY "$ENV_FILE")")"
if [[ "$UPGRADE_KEY_ALG" == ed25519 || "$UPGRADE_KEY_ALG" == es256 ]]; then
  if fips_overlay_enabled; then UPGRADE_NEW_ALG=es384; else UPGRADE_NEW_ALG=ml-dsa-87; fi
  error "${ENV_FILE} holds an $([[ "$UPGRADE_KEY_ALG" == ed25519 ]] && echo Ed25519 || echo ES256) VAULT_SIGNING_KEY. ${TARGET_VERSION} verifies such a key but no longer"
  error "signs with it, so it would stop at boot after migrating. Change the key first; entries already written keep"
  error "verifying under the old one:"
  error "  1. docker run --rm ${AGLEDGER_IMAGE}:${TARGET_VERSION} dist/scripts/generate-signing-key.js --algorithm ${UPGRADE_NEW_ALG}"
  error "  2. in ${ENV_FILE}, move the current VAULT_SIGNING_KEY to VAULT_SIGNING_KEY_PREVIOUS (it signs the succession"
  error "     that admits the new key), then set the new VAULT_SIGNING_KEY"
  error "  3. re-run: ./scripts/upgrade.sh ${TARGET_VERSION}"
  error "  4. once every process runs the new key, retire the old one and remove VAULT_SIGNING_KEY_PREVIOUS, as README.md"
  error "     \"Switching an install that already has a chain\" describes"
  fatal "Refusing to upgrade with a vault signing key ${TARGET_VERSION} cannot sign with. Nothing was changed."
fi
# A secret source this release does not read, with no signing key where the
# containers get it from (.env, or VAULT_SIGNING_KEY exported to this script,
# which the production overlay interpolates): the key lived in that source,
# the new release cannot fetch it, and it would boot to a refusal after the
# migration had run. This is the one config gap the upgrade refuses over,
# because the source that would otherwise supply the key is the one retired.
# An override file an operator edited can supply it in ways this script cannot
# read, so with one present the gap is a warning. The stub every kit writes
# supplies nothing, and counting it would turn the refusal into a warning on
# every kit-made install. Stopped here, nothing has changed.
UPGRADE_NODE_ENV="$(get_env_value NODE_ENV "$ENV_FILE")"
if [[ -z "$UPGRADE_NODE_ENV" || "$UPGRADE_NODE_ENV" == production ]] && retired_secret_source_set "$ENV_FILE" \
   && [[ -z "$(get_env_value VAULT_SIGNING_KEY "$ENV_FILE")" && -z "$(get_env_value VAULT_SIGNING_KEY_FILE "$ENV_FILE")" \
         && -z "$(get_env_value VAULT_SIGNING_KEY_KMS_ARN "$ENV_FILE")" && -z "${VAULT_SIGNING_KEY:-}" ]]; then
  UPGRADE_OVERRIDE="$(compose_override_file)"
  if [[ -n "$UPGRADE_OVERRIDE" ]] && ! compose_override_is_stub "$UPGRADE_OVERRIDE"; then
    warn "${ENV_FILE} names a secret source ${TARGET_VERSION} does not read and sets no VAULT_SIGNING_KEY."
    warn "  If ${UPGRADE_OVERRIDE} supplies the signing key, this is fine. If it does not, put the"
    warn "  key this install already signs with in .env as VAULT_SIGNING_KEY before going on: a new key"
    warn "  does not verify anything the current one signed."
  else
    error "${ENV_FILE} names a secret source ${TARGET_VERSION} does not read and sets no VAULT_SIGNING_KEY."
    error "  The signing key this install uses is held in that source. Put the same key in .env as"
    error "  VAULT_SIGNING_KEY (or VAULT_SIGNING_KEY_KMS_ARN for a key held in AWS KMS), together with any"
    error "  other secret that source supplied (API_KEY_SECRET, WEBHOOK_ENCRYPTION_KEY, database"
    error "  passwords), then re-run."
    error "  Do not generate a new key: it does not verify anything the current one signed."
    fatal "Nothing was changed; the running stack is still ${CURRENT_VERSION}."
  fi
fi

# --- Confirmation ---

echo ""
if [[ "$RESUMING_FAILED_UPGRADE" == true ]]; then
  echo -e "${YELLOW}Finish the interrupted upgrade to ${BOLD}${TARGET_VERSION}${NC}${YELLOW}? (.env already names it; ${RESUME_REASON})${NC}"
else
  echo -e "${YELLOW}Upgrade AGLedger from ${BOLD}${CURRENT_VERSION}${NC}${YELLOW} to ${BOLD}${TARGET_VERSION}${NC}${YELLOW}?${NC}"
fi

if [[ -t 0 ]]; then
  read -rp "Continue? (y/N) " CONFIRM
  if [[ ! "$CONFIRM" =~ ^[Yy]$ ]]; then
    echo "Upgrade cancelled."
    exit 0
  fi
else
  info "Non-interactive mode detected. Proceeding with upgrade."
fi

# --- Image Registry ---

if [[ "${AGLEDGER_IMAGE}" != "agledger/agledger" ]]; then
  step "Authenticating with private registry"
  ecr_login
fi

# --- Verify + Pull New Image ---
# Verify the new image's signature BEFORE anything runs it. The digest it
# resolves is what the rest of the upgrade runs and, at the end, what .env
# records.

# Captured, not read from `$?` after a bare call: under `set -e` a non-zero
# return from a function invoked as its own command exits the script at that
# line, so the two tailored messages below never printed and an operator whose
# pull failed for missing registry credentials got only the EXIT trap's generic
# "Upgrade failed".
#
# Exit 2 is a failed pull, not a failed signature.
VERIFY_STATUS=0
verify_image "$AGLEDGER_IMAGE" "$TARGET_VERSION" || VERIFY_STATUS=$?
case $VERIFY_STATUS in
  0) ;;
  2)
    if [[ "$ENV_RECONCILED" == true ]]; then
      fatal "Could not pull ${AGLEDGER_IMAGE}:${TARGET_VERSION}; the output above says why. Nothing was stopped, and the running containers are untouched; the .env repairs above are on disk."
    fi
    fatal "Could not pull ${AGLEDGER_IMAGE}:${TARGET_VERSION}; the output above says why. The running install is untouched."
    ;;
  *) fatal "Image signature verification failed, aborting upgrade before running an unverified image." ;;
esac
if ! image_takes_compose_node_argv "${AGLEDGER_IMAGE}:${TARGET_VERSION}"; then
  compose_node_argv_refusal "${TARGET_VERSION}" error "stay on the release this install runs now."
  exit 1
fi
# The verified digest for the rest of this upgrade, carried in a variable and
# handed to each command that has to run the target image, rather than written
# to .env.
#
# .env is the file a plain `docker compose up` reads, and it is also where
# AGLEDGER_VERSION lives. Writing the new digest there while that version still
# says the old one describes a stack that does not exist: any restart between
# the two, a `--force-recreate` or a rebooted host, starts the new image against
# a database this upgrade has not migrated yet. So the pin and the version move
# together, at the end, once every step that could still abort has passed.
#
# Empty when no digest resolved (verification skipped, or cosign absent). That
# also neutralises a stale pin left in .env by a prior upgrade: compose reads
# `${AGLEDGER_IMAGE_PIN:-...}`, an empty value takes the fallback, and a value
# in the process environment beats the one in .env.
TARGET_IMAGE_PIN=""
if [[ -n "${RESOLVED_DIGEST:-}" ]]; then
  TARGET_IMAGE_PIN="${AGLEDGER_IMAGE}@${RESOLVED_DIGEST}"
fi

# --- Runtime Role Gate ---
#
# Everything past this point talks to the database as the role in DATABASE_URL,
# and on an external database that role can stop being able to serve without
# anything in this install changing: a credential-rotation policy that drops
# and recreates the role brings it back without its `agledger_app` membership,
# because a GRANT does not survive a DROP ROLE.
#
# Nothing downstream says so. pg_dump reports the first table it was refused
# and prints its whole LOCK TABLE statement; `compose up --wait` reports an
# unhealthy container. Neither names the role, the grant, or agledger_app, and
# the preflight run that does is at the end of the script, past both.
#
# So it runs here, twice: once before the backup, where the answer is still
# "nothing has happened yet", and again after migrations, because a migration
# that adds tables grants them to agledger_app and a role holding a one-time
# blanket GRANT rather than membership does not receive them. The queue schema
# waits for the second time when the migration repairs it.
#
# The image is the TARGET version, not the running one: the check ids are the
# ones this tree knows, and the target is the image this tree was written
# against, so it is the one that has them.
# The pull and signature verification above are what make running those bytes
# here safe. How that call is made is on `upgrade_image_preflight` below.
#
# $3 is the preflight check list, defaulting to the runtime role and, unless
# the migration repairs it, the queue schema. `role-passwords` is asked only
# AFTER migrations, never before: the migration run is what closes a
# placeholder role password, so asking ahead of it would refuse an upgrade for
# a condition the upgrade itself repairs. `pgboss` is the same when the
# migration runs with AGLEDGER_APP_ROLE_PASSWORD, which gives agledger_app the
# pgboss schema back; without it nothing repairs the schema, so it is asked
# while nothing has changed yet.
MIGRATE_REPAIRS_QUEUE_SCHEMA=false
if [[ -n "${AGLEDGER_APP_ROLE_PASSWORD:-$(get_env_value AGLEDGER_APP_ROLE_PASSWORD "$ENV_FILE")}" ]]; then
  MIGRATE_REPAIRS_QUEUE_SCHEMA=true
fi
PRE_MIGRATE_ROLE_CHECKS="runtime-role,pgboss"
[[ "$MIGRATE_REPAIRS_QUEUE_SCHEMA" == true ]] && PRE_MIGRATE_ROLE_CHECKS="runtime-role"
runtime_role_gate() {
  local when="$1" recovery="$2" checks="${3:-$PRE_MIGRATE_ROLE_CHECKS}"
  # External database only. On the bundled path the migration provisions the
  # runtime role itself (agledger_app, from AGLEDGER_APP_ROLE_PASSWORD), so
  # there is no operator grant here to catch. It is also the path where this
  # could refuse a good upgrade: its database is a container, `--no-deps` will not start one, and an operator
  # upgrading a stopped stack would be told the role cannot connect.
  if [[ "${USES_BUNDLED_PG}" == "true" ]]; then
    return 0
  fi
  step "Checking runtime role privileges (${when})"
  # Through preflight_gate_run for the reason install.sh uses it: the target
  # image can be OLDER than this tree (`upgrade.sh 2.0.0` from a 2.1.0
  # checkout is how an operator rolls back), and preflight refuses the whole
  # `--only` list over an id that release does not have. Left bare, that exit 2
  # would reach the diagnosis text below and send the operator hunting a role
  # problem no check had looked at.
  local rc=0
  preflight_gate_run upgrade_image_preflight "$checks" "$TARGET_VERSION" || rc=$?
  if [[ -n "$PREFLIGHT_GATE_UNCHECKED" && -z "$PREFLIGHT_GATE_RAN" ]]; then
    warn "No check in this gate exists in that image, so the gate is skipped. The full preflight run"
    warn "at the end of this script still reports on the upgraded stack."
  fi
  if [[ $rc -eq 0 ]]; then
    return 0
  fi
  echo ""
  local line
  if [[ $rc -eq 2 ]]; then
    error "The preflight gate refused its arguments, so no check ran and nothing above is a report on"
    error "your database. The line preflight printed says which refusal it was: an id this script asked"
    error "for that the ${TARGET_VERSION} image does not have and the list could not be reduced to ids"
    error "it does, or a check list this script malformed."
    while IFS= read -r line; do
      error "$line"
    done <<< "$recovery"
    fatal "Run the upgrade from the tree of the version you are upgrading to."
  fi
  error "The role in DATABASE_URL is not ready to serve. The report above is the diagnosis: a"
  error "privilege failure names the role and the exact grant to run; a connection failure names"
  error "what the connection attempt returned, which no grant will fix."
  while IFS= read -r line; do
    error "$line"
  done <<< "$recovery"
  fatal "Fix what the check reported and re-run."
}

# The runner preflight_gate_run drives, so the retry re-runs the same call with
# a reduced list. AGLEDGER_VERSION and AGLEDGER_IMAGE_PIN are passed explicitly
# because .env still names the old version, and may still carry a previous
# upgrade's digest, until the steps below update it.
#
# --no-deps: agledger-api depends on agledger-migrate completing, and the
# migration is a `run --rm` that leaves no container behind, so without it
# compose re-runs the whole migration to satisfy the dependency.
#
# NODE_OPTIONS cleared: it reaches every node process in the container and this
# invocation overrides the image argv, so it carries neither `--permission` nor
# `--allow-fs-read`. An operator who set the SIEM file-sink grant (or an APM
# `--import`) in `.env` rather than on the worker service would fail this call at
# pre-execution with ERR_MISSING_OPTION and nothing named. NODE_EXTRA_CA_CERTS,
# which is how a CA bundle reaches this image, is a different variable.
upgrade_image_preflight() {
  AGLEDGER_VERSION="${TARGET_VERSION}" AGLEDGER_IMAGE_PIN="${TARGET_IMAGE_PIN}" \
    "${COMPOSE[@]}" run --rm --no-deps -e NODE_OPTIONS= \
    --entrypoint /nodejs/bin/node agledger-api \
    dist/scripts/preflight.js --only="$1"
}

build_compose_cmd
# The recovery text has to describe the state this run is actually in. On a
# resumed run every clause of the fresh-run version is false: the migrations
# are applied, and .env names the target (that is how the resume was detected)
# over a stack that is not running it whole. Telling
# an external-DB operator their database is untouched when it has already been
# migrated is how a rollback gets reached for that nothing needs.
if [[ "$RESUMING_FAILED_UPGRADE" == true ]]; then
  runtime_role_gate "before the backup" \
"This is a resumed upgrade, so read the state before acting: the first attempt's migrations for
${TARGET_VERSION} are applied and .env already names it, but ${RESUME_REASON}.
Nothing further has changed on THIS run. The original restart may have failed for the same reason
this check just did."
else
  runtime_role_gate "before the backup" \
"Nothing has changed yet: no backup has been taken, no migration has run, and .env still
names the version you are on, so your install is serving exactly as it was."
fi

# --- Issuer Gate ---
#
# The Server records the AGLEDGER_EXTERNAL_URL its first boot ran with and
# refuses to boot under any other value that is not an announced successor.
# An .env edited before this run would otherwise be found only after the
# worker is stopped and the migration has run, as a generic unhealthy stack.
# Asked here, while nothing has changed, on both database paths: a database
# the check cannot reach (a stopped bundled stack, which `--no-deps` will not
# start) is not a refusal, and the boot check stays the guard for it. An image
# older than the check refuses the id, and is skipped the same way.
issuer_gate() {
  step "Checking AGLEDGER_EXTERNAL_URL against the issuer the database records"
  local out rc=0 line
  out="$(upgrade_image_preflight issuer 2>&1)" || rc=$?
  if [[ $rc -eq 0 ]]; then
    { grep -E 'Issuer:' <<<"$out" || true; } | sed 's/.*Issuer:/Issuer:/' | while IFS= read -r line; do info "$line"; done
    return 0
  fi
  if grep -qE 'Issuer: .*The Server will refuse to boot' <<<"$out"; then
    { grep -E 'Issuer:' <<<"$out" || true; } | sed 's/.*Issuer:/Issuer:/' | while IFS= read -r line; do error "$line"; done
    echo ""
    error "AGLEDGER_EXTERNAL_URL in ${ENV_FILE} is not the issuer this database records, so the upgraded"
    error "Server would refuse to boot. Nothing has changed yet. Either set it back to the recorded value"
    error "(GET /v1/admin/issuer reports it), or announce the change on the running Server with"
    error "POST /v1/admin/issuer/change {\"issuer\": \"<new URL>\"} and re-run this upgrade."
    fatal "Upgrade refused before anything was stopped."
  fi
  warn "The issuer check did not run (the ${TARGET_VERSION} image does not have it, or the database"
  warn "did not answer). The upgraded Server compares AGLEDGER_EXTERNAL_URL at boot and names any mismatch."
}
issuer_gate

# --- Federation Key Gate ---
#
# The Server takes an ML-DSA-87 or ES384 federation signing key and refuses to
# boot with any other, so an install whose key is Ed25519 would be found only
# after the worker is stopped and the migration has run, as a generic unhealthy
# stack. Asked here, while nothing has changed, and only when a key is set: a
# Server that does not federate has nothing to check. Any other failure of the
# check is not a refusal, as for the issuer.
federation_key_gate() {
  local name set_somewhere=false
  for name in AGLEDGER_FEDERATION_SIGNING_KEY AGLEDGER_FEDERATION_SIGNING_KEY_FILE; do
    if [[ -n "${!name:-}" || -n "$(get_env_value "$name" "$ENV_FILE")" ]]; then set_somewhere=true; fi
  done
  [[ "$set_somewhere" == true ]] || return 0
  step "Checking the federation signing key against what ${TARGET_VERSION} takes"
  local out rc=0 line
  out="$(upgrade_image_preflight federation 2>&1)" || rc=$?
  if [[ $rc -eq 0 ]]; then
    return 0
  fi
  if grep -qE 'Federation signing key: .*The Server will refuse to boot' <<<"$out"; then
    { grep -E 'Federation signing key:' <<<"$out" || true; } | sed 's/.*Federation signing key:/Federation signing key:/' | while IFS= read -r line; do error "$line"; done
    echo ""
    error "The federation signing key this install is configured with is not one the upgraded Server takes,"
    error "so it would refuse to boot. This run has stopped and changed nothing. Generate a key with the"
    error "${TARGET_VERSION} image (add --algorithm ES384 on a FIPS install, or to peer with one):"
    error "  docker run --rm --entrypoint /nodejs/bin/node ${AGLEDGER_IMAGE}:${TARGET_VERSION} dist/scripts/generate-federation-keys.js --stdout"
    error "set it as AGLEDGER_FEDERATION_SIGNING_KEY, rename the current line to"
    error "AGLEDGER_FEDERATION_SIGNING_KEY_PREVIOUS so the key history links the two, and re-run this"
    error "upgrade. Every peer then runs the handshake again with the new public key, and upgrades too:"
    error "a Server on an earlier release cannot verify the new key's signatures."
    fatal "Upgrade refused by the federation key check."
  fi
  warn "The federation key check did not run to an answer (the ${TARGET_VERSION} image does not have it, or"
  warn "the database did not answer). The upgraded Server checks the key at boot and names any refusal."
}
federation_key_gate

# The vault keys as the upgraded Server will read them, a _FILE and
# VAULT_SIGNING_KEY_PREVIOUS included, held to the gate its boot applies. The
# check on .env above reads only an inline VAULT_SIGNING_KEY.
vault_key_gate() {
  step "Checking the vault signing keys against what ${TARGET_VERSION} takes"
  local out rc=0 line
  out="$(upgrade_image_preflight vault-key 2>&1)" || rc=$?
  if [[ $rc -eq 0 ]]; then
    return 0
  fi
  if grep -qE 'VAULT_SIGNING_KEY[A-Z_]*: .*The Server will refuse to boot' <<<"$out"; then
    { grep -E 'VAULT_SIGNING_KEY[A-Z_]*: .*The Server will refuse to boot' <<<"$out" || true; } | sed 's/.*\(VAULT_SIGNING_KEY[A-Z_]*:\)/\1/' | while IFS= read -r line; do error "$line"; done
    echo ""
    error "A vault signing key this install is configured with is not one the upgraded Server takes, so it"
    error "would refuse to boot. This run has stopped and changed nothing. README.md \"Switching an install"
    error "that already has a chain\" gives the key change, and its FIPS section the order on a FIPS host."
    fatal "Upgrade refused by the vault key check."
  fi
  warn "The vault key check did not run to an answer (the ${TARGET_VERSION} image does not have it). The"
  warn "upgraded Server checks the keys at boot and names any refusal."
}
vault_key_gate

# --- Pre-Upgrade Backup ---

step "Pre-upgrade backup"

# The version this upgrade started from. A resumed run's CURRENT_VERSION is the
# target, and the first attempt left the real one in the rollback marker.
UPGRADE_FROM="$CURRENT_VERSION"
[[ "$RESUMING_FAILED_UPGRADE" != true ]] || UPGRADE_FROM="$(read_pre_upgrade_marker)"
# An attempt at this same upgrade that ran its migration and did not finish may
# have migrated the database, and a dump taken now would then be of the schema
# the previous release does not run on. The archive that attempt took first is
# the one to go back to, so it is kept as this upgrade's backup. An attempt that
# stopped before its migration changed nothing, so this run takes its own.
REUSED_BACKUP="$(unfinished_upgrade_backup "$UPGRADE_FROM" "$TARGET_VERSION")"

if [[ "$SKIP_BACKUP" == true ]]; then
  warn "Backup skipped (--skip-backup). This is NOT recommended for production."
elif [[ -n "$REUSED_BACKUP" ]]; then
  info "Reusing the backup an unfinished attempt at this upgrade took: ${REUSED_BACKUP}"
  info "No new one is taken, because that attempt started the migration. Anything written"
  info "since that archive is not in it; ./scripts/backup.sh takes a separate backup of the database as it is."
else
  if [[ -x "$BACKUP_SCRIPT" ]]; then
    info "Running backup..."
    BACKUP_NAME_FILE="$(mktemp)"
    if ! BACKUP_ARCHIVE_NAME_FILE="$BACKUP_NAME_FILE" "$BACKUP_SCRIPT"; then
      # The pgboss check waits until after the migration, which repairs the
      # schema; pg_dump reads it first, as DATABASE_URL_DIRECT or DATABASE_URL
      # when DATABASE_URL_MIGRATE is unset, so a role that cannot use it stops
      # here instead, and the refusal above names it.
      if [[ "${USES_BUNDLED_PG}" != "true" && "$MIGRATE_REPAIRS_QUEUE_SCHEMA" == true && -z "${DATABASE_URL_MIGRATE:-}" ]]; then
        error "If pg_dump above was refused on schema pgboss: this upgrade's migration, run with"
        error "AGLEDGER_APP_ROLE_PASSWORD set, gives agledger_app that schema back, but the backup reads it first,"
        error "through $(session_database_url_var). Set DATABASE_URL_MIGRATE to the schema owner's URL, which backup.sh"
        error "then dumps through, and re-run; or re-run with --skip-backup, or grant the role what the refusal names."
      fi
      fatal "Backup failed. Fix the issue or use --skip-backup to proceed without a backup (not recommended)."
    fi
    info "Backup complete"
    # Not recorded on a resumed run: this archive holds the migrated schema.
    if [[ "$RESUMING_FAILED_UPGRADE" != true ]]; then
      BACKUP_NAME="$(cat "$BACKUP_NAME_FILE" 2>/dev/null || true)"
      if [[ -z "$BACKUP_NAME" ]] || ! write_pre_upgrade_backup_record "$BACKUP_NAME" "$UPGRADE_FROM" "$TARGET_VERSION" in-progress; then
        warn "Could not record which archive this upgrade took in $(pre_upgrade_backup_record). A re-run"
        warn "takes another backup, and backup.sh does not exempt this one from --keep."
      fi
    fi
    rm -f "$BACKUP_NAME_FILE"
    BACKUP_NAME_FILE=""
  else
    warn "Backup script not found at ${BACKUP_SCRIPT}."
    warn "Proceeding without backup."
  fi
fi

# Save pre-upgrade version for rollback.
#
# The directory is created rather than required: `--skip-backup` on a host that
# has never run backup.sh has no backup/ yet, and the README says the marker is
# always written. It is the one file that says what to roll back TO, so it is
# not something to skip because the directory it lives in is absent.
#
# Not written on a resumed run: CURRENT_VERSION equals TARGET_VERSION there, so
# writing it would overwrite the real previous version with the one being
# upgraded to and leave nothing to roll back to.
BACKUP_ROOT="$(backup_root)"
if [[ "$RESUMING_FAILED_UPGRADE" == true ]]; then
  # Defaulted here rather than with `|| echo`: the reader prints nothing and
  # SUCCEEDS when no marker exists, so a `||` fallback never fires and the line
  # would end in a blank where the version belongs.
  RESUMED_MARKER="$(read_pre_upgrade_marker)"
  info "Rollback marker left as it is (resumed upgrade): ${RESUMED_MARKER:-none recorded}"
elif [[ -n "$CURRENT_VERSION" ]]; then
  mkdir -p "$BACKUP_ROOT"
  echo "$CURRENT_VERSION" > "$(pre_upgrade_marker)"
fi

# --- Stop Worker ---

step "Stopping worker (prevent job processing during migration)"

build_compose_cmd
# No `|| true` here: it swallows a FAILED stop as readily as an absent one, and
# a worker that refuses to stop goes on consuming jobs while the migration
# rewrites the schema under it. Three answers, not two: there is no worker,
# there is one, or we could not find out. A `2>/dev/null || true` turns the
# third into the first, because `compose ps -aq <name>` exits non-zero and
# writes to stderr for an unknown service, a compose file it cannot parse, a
# daemon it cannot reach and a socket it may not read. Every one of those would
# print "nothing to stop" and migrate against a worker that is running.
WORKER_PS_STATUS=0
WORKER_CONTAINER="$("${COMPOSE[@]}" ps -aq agledger-worker 2>&1)" || WORKER_PS_STATUS=$?
if [[ $WORKER_PS_STATUS -ne 0 ]]; then
  error "compose could not say whether agledger-worker exists. It reported:"
  error "  ${WORKER_CONTAINER}"
  fatal "Refusing to migrate without knowing whether a worker is processing jobs."
fi
if [[ -z "$WORKER_CONTAINER" ]]; then
  info "No worker container on this host; nothing to stop."
else
  # Which of them are running, read before the stop: the EXIT trap starts those
  # again when the run ends before the migration, and no other.
  if WORKER_RUNNING_OUT="$(running_service_containers agledger-worker)"; then
    while IFS= read -r cid; do
      [[ -z "$cid" ]] || WORKER_RUNNING_IDS+=("$cid")
    done <<< "$WORKER_RUNNING_OUT"
    [[ ${#WORKER_RUNNING_IDS[@]} -gt 0 ]] || WORKER_WAS_DOWN=true
  fi
  # Set before the stop: a stop that is interrupted or fails part-way may have
  # taken the worker down, or may still be about to.
  WORKER_STOP_IN_FLIGHT=true
  WORKER_STOPPED=true
  "${COMPOSE[@]}" stop agledger-worker \
    || fatal "Could not stop agledger-worker. Refusing to migrate while it may still be processing jobs. Stop it by hand and re-run: (cd ${COMPOSE_DIR} && docker compose stop agledger-worker)"
  WORKER_STOP_IN_FLIGHT=false
  info "Worker stopped"
fi

# --- Run Migrations ---

step "Running database migrations with new image"

# Postgres's own healthcheck runs inside its container, so it passes while
# sibling-container traffic on the compose bridge is being dropped by stale
# Docker iptables state. install.sh probes for exactly this before its migrate
# and upgrade.sh did not, though it runs the same `compose run agledger-migrate`
# a line later: the customer got a ~55s TCP timeout and a Node stack trace
# instead of the named recovery. The window is if anything wider here, because
# an upgrade happens on a host that has been running (and restarting Docker)
# since the install that did check.
verify_sibling_reachability

# Exit 75 is the one failure worth repeating as it stands: a migration that
# could not take its table locks within MIGRATION_LOCK_TIMEOUT while the API
# kept writing. It rolled back whole, so a later attempt can land in a quieter
# moment. Every other failure repeats until something changes, so it stops here.
MIGRATE_ATTEMPTS=3
MIGRATE_ATTEMPT=1
# A kit that pins a new PostgreSQL image would have `run` recreate the running
# database container before the migration, an outage of its own on top of the
# restart below. With the bundled database already up, the migration runs
# against it as it is, and the container is recreated once, with the API and
# worker, in the restart step.
# Only a container whose healthcheck passes: `--no-deps` also skips the
# migrate service's wait for a healthy database.
MIGRATE_RUN_ARGS=()
if [[ "$USES_BUNDLED_PG" == true ]]; then
  PG_CONTAINER="$("${COMPOSE[@]}" ps --status running -q postgres 2>/dev/null | head -1 || true)"
  if [[ -n "$PG_CONTAINER" && "$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$PG_CONTAINER" 2>/dev/null || true)" == healthy ]]; then
    MIGRATE_RUN_ARGS=(--no-deps)
  fi
fi
# Written before the migration runs: from here a re-run reuses the recorded
# archive, so the record has to say so before the schema can change.
if ! mark_pre_upgrade_migration_started "$UPGRADE_FROM" "$TARGET_VERSION"; then
  fatal "Could not update $(pre_upgrade_backup_record), which a re-run reads to find this upgrade's backup. Nothing was migrated. Make the file writable and re-run."
fi
MIGRATION_STARTED=true
while :; do
  MIGRATE_STATUS=0
  AGLEDGER_VERSION="${TARGET_VERSION}" AGLEDGER_IMAGE_PIN="${TARGET_IMAGE_PIN}" \
    "${COMPOSE[@]}" run --rm ${MIGRATE_RUN_ARGS[@]+"${MIGRATE_RUN_ARGS[@]}"} agledger-migrate || MIGRATE_STATUS=$?
  [[ $MIGRATE_STATUS -eq 0 ]] && break
  if [[ $MIGRATE_STATUS -eq 65 ]]; then
    FOREIGN_DATABASE=true
    exit "$MIGRATE_STATUS"
  fi
  if [[ $MIGRATE_STATUS -ne 75 ]]; then
    exit "$MIGRATE_STATUS"
  fi
  if (( MIGRATE_ATTEMPT >= MIGRATE_ATTEMPTS )); then
    error "A migration could not take its table locks on any of ${MIGRATE_ATTEMPTS} attempts: the API's"
    error "writes held one of its tables every time it asked. That file rolled back; any migration"
    error "applied before it stays applied and is skipped on the next run."
    error "Set MIGRATION_LOCK_TIMEOUT=120s (or longer) in ${ENV_FILE}, or wait for a low-traffic"
    error "window, and re-run: ./scripts/upgrade.sh ${TARGET_VERSION}"
    exit "$MIGRATE_STATUS"
  fi
  MIGRATE_ATTEMPT=$(( MIGRATE_ATTEMPT + 1 ))
  warn "A migration could not take its table locks within MIGRATION_LOCK_TIMEOUT and rolled back"
  warn "(any applied before it stay applied). Retrying in 10s (attempt ${MIGRATE_ATTEMPT} of ${MIGRATE_ATTEMPTS})."
  sleep 10
done
info "Migrations complete"

# Again, because the migration that just ran may have added tables. The schema
# grants those to agledger_app, so a member role receives them and a role
# carrying a one-time blanket GRANT does not. Asking now is the difference
# between naming the tables and watching the restart below report "unhealthy".
runtime_role_gate "after migrations" \
"Read this one carefully, because the upgrade is part-done. The migrations for ${TARGET_VERSION}
are applied, and they are not rolled back by stopping here. The worker is stopped and stays
stopped until the upgrade finishes, so nothing is processing jobs, dispatching webhooks or
sweeping deadlines right now. The API is still serving the previous version against the new
schema. Grant what the report asks for and re-run this script to finish; the migrations it
already applied will be skipped." \
  runtime-role,role-passwords,pgboss

# --- Update Version in .env ---

step "Updating configuration"

# The version and the digest it belongs to, in one rename. With no digest a pin
# from the previous version is dropped, or the restart would run its bytes.
# Everything that had to run the target image before this point was handed it
# directly.
write_env_release "$TARGET_VERSION" "$TARGET_IMAGE_PIN" "$ENV_FILE" \
  || fatal "Could not rewrite ${ENV_FILE}, which is unchanged. The migrations are applied: free the disk or fix the permissions on ${COMPOSE_DIR} and re-run."
ENV_REWRITTEN=true
# Compose reads the environment ahead of the file, so a value the caller
# exported would decide what the restart runs.
export AGLEDGER_VERSION="$TARGET_VERSION" AGLEDGER_IMAGE_PIN="$TARGET_IMAGE_PIN"
info "Updated AGLEDGER_VERSION=${TARGET_VERSION} in .env"

if [[ -n "$TARGET_IMAGE_PIN" ]]; then
  # Verified or not, the digest is what the upgrade runs. Only the run that
  # verified it may say so: on a host without cosign this upgrade already
  # printed "Proceeding UNVERIFIED", and the two lines have to agree.
  if [[ "${SIGNATURE_VERIFIED:-false}" == "true" ]]; then
    info "Pinned upgrade to signature-verified digest: ${RESOLVED_DIGEST}"
  else
    warn "Pinned upgrade to UNVERIFIED digest (${UNVERIFIED_REASON:-not verified}): ${RESOLVED_DIGEST}"
  fi
fi

# --- Restart All Services ---

step "Restarting all services"

# The app containers are recreated below by the new image, but a monitoring
# service whose bind-mounted config file arrived with this upgrade is not: its
# service definition did not change, so `up -d` would leave it running on what
# it read at its last start. Done before the wait, so the wait judges the
# configuration that is on disk.
restart_mounted_config_services

# The services this run has to see come up. `up -d` starts whatever the profile
# selects, and the check after it walks names, so the monitoring four are on the
# list only when this host is running them.
UPGRADE_SERVICES=(agledger-api agledger-worker)
if [[ "$MONITORING_ACTIVE" == true ]]; then
  # shellcheck disable=SC2206  # a space-separated list of service names, no globbing wanted
  UPGRADE_SERVICES+=(${MONITORING_SERVICES})
fi

# --wait fails the upgrade if the new image crashloops at boot (e.g. a
# missing runtime asset). Without it, `up -d` returns as soon as
# the container is created, the preflight loop below logs a soft WARN, and
# the script exits 0, handing the customer a broken upgrade with no
# visible signal anything went wrong.
#
# It is not the whole answer either: `--wait` is satisfied by a container that
# is merely running whenever the service declares no healthcheck, which the
# collector cannot (its image holds one binary and no shell), and a
# crash-looping container is running between restarts. The container states and
# the restart counter are asked for as well, the same pair install.sh asks, or
# an upgrade that leaves the collector dead on a config this release changed
# reports success.
# After restart_mounted_config_services for the reason install.sh gives at its
# own call: a user-initiated start zeroes the counter, so a baseline taken
# ahead of that restart would hide the loop it is meant to catch.
capture_compose_restart_baseline "${UPGRADE_SERVICES[@]}"
if ! "${COMPOSE[@]}" up -d --wait || ! all_compose_services_up "${UPGRADE_SERVICES[@]}"; then
  # A config fail-fast is the likeliest cause and the one the generic message
  # hid: the Server names the variable and exits at import, compose reports
  # "unhealthy", and the operator was sent to read container logs to find out
  # which one. If the gate above found gaps, they are almost certainly it.
  if [[ ${#CONFIG_GAPS[@]} -gt 0 ]]; then
    error "${TARGET_VERSION} did not boot, and ${ENV_FILE} is missing production prerequisites:"
    for gap in "${CONFIG_GAPS[@]}"; do
      error "  ${gap}"
    done
    error "Set them in ${ENV_FILE} and re-run this script."
  fi
  # Which of the two halves failed decides what is worth printing: a container
  # that is restarting, exited, unhealthy or looping is named with its own log
  # tail, and when every one reports up it is the wait that timed out and the
  # reporter has nothing to name.
  report_failed_compose_services "${UPGRADE_SERVICES[@]}" || true
  fatal "Services failed to become healthy after upgrade. Check: cd ${COMPOSE_DIR} && docker compose logs agledger-api"
fi
info "All services restarted"

# --- Preflight Check ---

step "Running preflight checks"

# /health/ready, not /health: the same endpoint the compose healthcheck and the
# image HEALTHCHECK probe. `/health` is a static 200 that opens no connection,
# so it answers on a container whose database is down, gone or refusing its
# credentials, and this loop would then declare an upgrade ready that cannot
# serve a single request. The readiness handler runs SELECT 1.
ELAPSED=0
MAX_WAIT=30
while [[ $ELAPSED -lt $MAX_WAIT ]]; do
  # NODE_OPTIONS cleared for the reason given at the privilege check above;
  # `exec` inherits the running container's environment, which carries .env.
  if "${COMPOSE[@]}" exec -e NODE_OPTIONS= agledger-api /nodejs/bin/node -e \
    "fetch('http://localhost:3000/health/ready').then(r=>r.ok?process.exit(0):process.exit(1)).catch(()=>process.exit(1))" \
    2>/dev/null; then
    break
  fi
  sleep 2
  ELAPSED=$((ELAPSED + 2))
done

if [[ $ELAPSED -ge $MAX_WAIT ]]; then
  warn "API did not become ready within ${MAX_WAIT}s. Continuing with checks..."
fi

# preflight exits 0 when everything passed OR when the worst it found was a
# warning, and 1 only when a check FAILED. A non-zero here is therefore a
# failing check, and is reported as one.
#
# Not fatal: the upgrade is complete and the new version is serving, so stopping
# here would report a failure over a stack that is up. Said plainly instead.
if ! "${COMPOSE[@]}" exec -e NODE_OPTIONS= agledger-api /nodejs/bin/node dist/scripts/preflight.js 2>&1; then
  echo ""
  error "Preflight reported FAILING checks, listed with a ✗ above. These are not warnings:"
  error "each one names something the Server needs and does not have. The upgrade itself"
  error "completed; fix what the report names and re-run this script to re-check."
fi

# --- Version Verification ---

step "Verifying upgrade"

# /health/ready carries the same `version` field, and reading it from there
# makes one answer cover both questions this step has: which version came up,
# and whether it can reach its database. A version read off the static /health
# would report a successful upgrade on a Server that 500s its first request.
HEALTH_RESPONSE=$("${COMPOSE[@]}" exec -e NODE_OPTIONS= agledger-api /nodejs/bin/node -e \
  "fetch('http://localhost:3000/health/ready').then(r=>r.json()).then(d=>console.log(JSON.stringify(d))).catch(e=>console.error(e))" \
  2>/dev/null || echo "{}")

# POSIX sed rather than two chained `grep -oP`: BSD grep (macOS) has no -P, and
# sed prints nothing instead of failing when /health returned {}, so the
# fallback moves into the expansion.
HEALTH_VERSION=$(echo "$HEALTH_RESPONSE" | sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
HEALTH_VERSION="${HEALTH_VERSION:-unknown}"
# A custom or mirrored tag (rc-<sha>, a registry's own naming) names no version,
# so there is nothing to compare the served one against.
if [[ "$HEALTH_VERSION" == "${TARGET_VERSION#v}" ]]; then
  info "/health/ready reports version: ${HEALTH_VERSION}"
elif [[ "$HEALTH_VERSION" != "unknown" ]] && ! is_concrete_version "$TARGET_VERSION"; then
  info "/health/ready reports version ${HEALTH_VERSION}, running image tag ${TARGET_VERSION}"
elif [[ "$HEALTH_VERSION" != "unknown" ]]; then
  warn "/health/ready reports version ${HEALTH_VERSION}, expected ${TARGET_VERSION}"
else
  warn "Could not verify version from /health/ready endpoint"
fi

# --- Summary ---

if [[ "$(pre_upgrade_backup_field target)" == "$TARGET_VERSION" ]]; then
  finish_pre_upgrade_backup || warn "Could not mark $(pre_upgrade_backup_record) finished. Delete it before upgrading to ${TARGET_VERSION} again."
fi
UPGRADE_FINISHED=true
echo ""
echo -e "${GREEN}=============================================================================${NC}"
echo -e "${GREEN}  AGLedger: Upgrade Complete${NC}"
echo -e "${GREEN}=============================================================================${NC}"
echo ""
echo -e "  ${BOLD}Previous version:${NC}  ${CURRENT_VERSION}"
echo -e "  ${BOLD}Current version:${NC}   ${TARGET_VERSION}"
echo ""
echo -e "  ${BOLD}Verify:${NC}"
echo -e "    curl -s http://localhost:$(resolve_host_port AGLEDGER_HOST_PORT 3001)/health/ready | jq ."
echo -e "    docker compose -f ${COMPOSE_DIR}/docker-compose.yml ps"
echo ""
echo -e "  An upgrade adds no Type to an Org that exists. To use a Type this release"
echo -e "  ships, such as a permit Type for a gate policy, register it first:"
echo -e "  README.md, \"Two releases against one schema\"."
echo ""
echo -e "${GREEN}=============================================================================${NC}"
