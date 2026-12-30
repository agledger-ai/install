#!/usr/bin/env bash
# =============================================================================
# AGLedger: Shared Deployment Helpers
# =============================================================================
# Source this from scripts that need compose commands, logging, or ECR auth.
# Automatically resolves paths relative to this script's location.
# =============================================================================

# DEPLOY_DIR is the checkout root (the directory holding scripts/); REPO_ROOT is
# its PARENT, which is where support bundles and vault dumps land. Backups are
# NOT there: see backup_root below.
DEPLOY_DIR="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_ROOT="$(cd "${DEPLOY_DIR}/.." && pwd)"
COMPOSE_DIR="${DEPLOY_DIR}/compose"

# Where this install's backup archives and its `.pre-upgrade-version` rollback
# marker live. Inside the checkout, because the checkout is what identifies one
# install: there is one `compose/.env` per checkout, and the backups belong to
# the database that .env names.
#
# Not the checkout's parent: the two-stack recipe (`cp -r <this-install>
# ../agledger-2`) puts two checkouts in one parent, and a shared backup
# directory makes `backup.sh --keep` in either delete the other's pre-upgrade
# archive on retention, leaves one `.pre-upgrade-version` naming whichever
# install wrote it last, and gives two installs tarballs with the same name.
#
# BACKUP_DIR overrides it, which is what a mounted backup volume wants. Archive
# names carry the compose project name, so several installs can share one
# BACKUP_DIR without their retention sweeps reaching each other's files.
backup_root() {
  printf '%s' "${BACKUP_DIR:-${DEPLOY_DIR}/backup}"
}

# The rollback marker for THIS install: the file `upgrade.sh` writes naming the
# version to go back to.
#
# Named for the compose project, like the archives beside it, so two installs
# pointed at one BACKUP_DIR cannot overwrite each other's.
pre_upgrade_marker() {
  printf '%s/.pre-upgrade-version-%s' "$(backup_root)" "$(compose_project_name)"
}

# The version this install's marker names, or nothing.
read_pre_upgrade_marker() {
  local marker
  marker="$(pre_upgrade_marker)"
  if [[ -f "$marker" ]]; then
    head -1 "$marker"
  fi
  return 0
}

# The record of the archive the last upgrade took before it changed anything:
# `archive` (a file name in the backup directory), the `from` and `target`
# versions, `state`, which is `in-progress` until that upgrade finishes and
# `finished` after, and `migration`, which is `started` from the moment that
# upgrade first ran its migration and `not-started` before. Beside the rollback marker and named for the project like
# it: the marker says which version to go back to, this which archive does it.
pre_upgrade_backup_record() {
  printf '%s/.pre-upgrade-backup-%s' "$(backup_root)" "$(compose_project_name)"
}

# The value of field $1 (archive, from, target, state, migration) of that record, or nothing.
pre_upgrade_backup_field() {
  local record
  record="$(pre_upgrade_backup_record)"
  [[ -f "$record" ]] || return 0
  sed -n "s/^$1=//p" "$record" | head -1
}

# Usage: write_pre_upgrade_backup_record ARCHIVE FROM TARGET STATE [MIGRATION]
# In one rename, so a reader finds the old record or the new one.
write_pre_upgrade_backup_record() {
  local record
  record="$(pre_upgrade_backup_record)"
  if printf 'archive=%s\nfrom=%s\ntarget=%s\nstate=%s\nmigration=%s\n' "$1" "$2" "$3" "$4" "${5:-not-started}" > "${record}.tmp" \
     && mv -f "${record}.tmp" "$record"; then
    return 0
  fi
  rm -f "${record}.tmp"
  return 1
}

# The path of the recorded archive when it was taken for an upgrade from $1 to
# $2 that started its migration and has not finished, and the file is still
# there, or nothing. An attempt that stopped before its migration left the
# previous version serving and taking writes, so its archive is not the last
# state of that version.
unfinished_upgrade_backup() {
  local archive
  [[ "$(pre_upgrade_backup_field state)" == in-progress ]] || return 0
  [[ "$(pre_upgrade_backup_field migration)" == started ]] || return 0
  [[ "$(pre_upgrade_backup_field from)" == "$1" && "$(pre_upgrade_backup_field target)" == "$2" ]] || return 0
  archive="$(pre_upgrade_backup_field archive)"
  [[ -n "$archive" && -s "$(backup_root)/${archive}" ]] || return 0
  printf '%s/%s' "$(backup_root)" "$archive"
}

# Mark the record finished, whatever upgrade it names. Nothing to do when there
# is none. Returns 1 when the write failed.
finish_pre_upgrade_backup() {
  [[ "$(pre_upgrade_backup_field state)" == in-progress ]] || return 0
  write_pre_upgrade_backup_record "$(pre_upgrade_backup_field archive)" "$(pre_upgrade_backup_field from)" \
    "$(pre_upgrade_backup_field target)" finished "$(pre_upgrade_backup_field migration)"
}

# Record that the upgrade from $1 to $2 is about to run its migration, when the
# record is that upgrade's. Returns 1 when the write failed.
mark_pre_upgrade_migration_started() {
  [[ "$(pre_upgrade_backup_field state)" == in-progress ]] || return 0
  [[ "$(pre_upgrade_backup_field from)" == "$1" && "$(pre_upgrade_backup_field target)" == "$2" ]] || return 0
  [[ "$(pre_upgrade_backup_field migration)" != started ]] || return 0
  write_pre_upgrade_backup_record "$(pre_upgrade_backup_field archive)" "$1" "$2" in-progress started
}

# --- Constants ---

AGLEDGER_IMAGE="${AGLEDGER_IMAGE:-agledger/agledger}"

# Private registry override (set ECR_REGISTRY for internal/air-gap registries)
ECR_REGISTRY="${ECR_REGISTRY:-}"

# --- macOS Compatibility ---

# macOS-compatible sed -i (GNU sed vs BSD sed)
sedi() {
  if [[ "$(uname -s)" == "Darwin" ]]; then
    sed -i '' "$@"
  else
    sed -i "$@"
  fi
}

# Escape a value for the REPLACEMENT half of `sed s|...|...|`.
#
# Three characters are read specially there and every one of them is reachable
# from a real .env value: `&` is the whole match (a DATABASE_URL query string
# carries one), `|` closes the expression, and `\` escapes whatever follows.
# Unescaped, the write does not fail, it writes a DIFFERENT value than the
# caller asked for, which is the worst shape for a config file nothing reads
# back. Backslash first, or it would escape the escapes added after it.
sed_replacement_escape() {
  printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'
}

# Set KEY=VALUE in an env file: replace the line if KEY exists, append if not.
# Usage: upsert_env_var KEY VALUE FILE
#
# The pattern matches the same shapes `get_env_value` reads and `delete_env_var`
# removes, and the replacement keeps whatever prefix it found. `^KEY=` alone
# walked past `export KEY=old` and appended a second, plain assignment below it,
# leaving one file naming two values for one key: after a rollback the first
# line an operator reads names the release they just left.
upsert_env_var() {
  local key="$1" value="$2" file="$3"
  if grep -qE "^[[:space:]]*(export[[:space:]]+)?${key}[[:space:]]*=" "$file"; then
    sedi -E "s|^([[:space:]]*(export[[:space:]]+)?)${key}[[:space:]]*=.*|\1${key}=$(sed_replacement_escape "$value")|" "$file"
  else
    # A file whose last line carries no newline would otherwise get the new
    # assignment glued onto it, corrupting the existing variable and the new
    # one in a single append. `.env` is documented as hand-editable and plenty
    # of tooling writes a final line without a terminator, so this is reachable
    # rather than theoretical. Command substitution strips a trailing newline,
    # so an empty result means the file already ends in one.
    if [[ -s "$file" && -n "$(tail -c 1 "$file")" ]]; then
      echo "" >> "$file"
    fi
    echo "${key}=${value}" >> "$file"
  fi
}

# The copy write_env_release is building, which holds every secret of the
# install. Each script's EXIT trap calls discard_env_release_tmp.
ENV_RELEASE_TMP=""

discard_env_release_tmp() {
  [[ -z "$ENV_RELEASE_TMP" ]] || rm -f "$ENV_RELEASE_TMP"
  ENV_RELEASE_TMP=""
}

# Set AGLEDGER_VERSION and AGLEDGER_IMAGE_PIN in an env file in one rename, so
# the file names the old release or the new one and never a version beside
# another version's pin. An empty PIN removes the pin's lines.
# Usage: write_env_release VERSION PIN FILE
#
# The copy sits beside FILE because a rename is only atomic within one
# filesystem, and takes FILE's mode and owner. Its name is fixed, so what a
# killed run left is replaced by the next one. The lines matched are the ones
# upsert_env_var matches, and the values go to awk through the environment
# because `-v` interprets backslashes. Returns 1, with FILE as it was, when the
# copy could not be made or does not read back.
write_env_release() {
  local version="$1" pin="$2" file="$3"
  ENV_RELEASE_TMP="${file}.release.tmp"
  rm -f "$ENV_RELEASE_TMP"
  if ( umask 077 && : > "$ENV_RELEASE_TMP" ) \
     && cp -p "$file" "$ENV_RELEASE_TMP" \
     && RELEASE_VERSION="$version" RELEASE_PIN="$pin" awk '
          function assign(line, key, value) {
            match(line, /^[ \t]*(export[ \t]+)?/)
            return substr(line, 1, RLENGTH) key "=" value
          }
          /^[ \t]*(export[ \t]+)?AGLEDGER_VERSION[ \t]*=/ {
            print assign($0, "AGLEDGER_VERSION", ENVIRON["RELEASE_VERSION"]); version_seen = 1; next
          }
          /^[ \t]*(export[ \t]+)?AGLEDGER_IMAGE_PIN[ \t]*=/ {
            if (ENVIRON["RELEASE_PIN"] != "") print assign($0, "AGLEDGER_IMAGE_PIN", ENVIRON["RELEASE_PIN"])
            pin_seen = 1; next
          }
          { print }
          END {
            if (!version_seen) print "AGLEDGER_VERSION=" ENVIRON["RELEASE_VERSION"]
            if (!pin_seen && ENVIRON["RELEASE_PIN"] != "") print "AGLEDGER_IMAGE_PIN=" ENVIRON["RELEASE_PIN"]
          }' "$file" > "$ENV_RELEASE_TMP" \
     && [[ "$(get_env_value AGLEDGER_VERSION "$ENV_RELEASE_TMP")" == "$version" ]] \
     && [[ "$(get_env_value AGLEDGER_IMAGE_PIN "$ENV_RELEASE_TMP")" == "$pin" ]] \
     && mv -f "$ENV_RELEASE_TMP" "$file"; then
    ENV_RELEASE_TMP=""
    return 0
  fi
  discard_env_release_tmp
  return 1
}

# Compose project name for this checkout. Compose derives it from the directory
# holding the first -f file, lowercased with anything outside [a-z0-9_-] dropped,
# which comes out as `compose` in every checkout of the install repo. The
# containers, network and volumes it names are therefore shared by every
# checkout on the host, and they outlive both `docker compose down` and deleting
# the checkout. Exporting COMPOSE_PROJECT_NAME (compose reads it natively;
# install.sh persists it into .env) gives a checkout its own set instead.
compose_project_name() {
  if [[ -n "${COMPOSE_PROJECT_NAME:-}" ]]; then
    printf '%s' "${COMPOSE_PROJECT_NAME}"
    return
  fi
  installed_project_name
}

# The project this checkout's .env already describes, ignoring whatever the
# caller exported for this run. Compose reads COMPOSE_PROJECT_NAME out of the
# env file, so a name persisted by an earlier install is authoritative; with no
# name recorded, the stack lives under Compose's own derivation from the
# directory. This is the "what is already installed here" half of the
# comparison that `project_switch_orphans_install` makes.
installed_project_name() {
  local persisted
  persisted="$(get_env_value COMPOSE_PROJECT_NAME "${COMPOSE_DIR}/.env")"
  if [[ -n "$persisted" ]]; then
    printf '%s' "$persisted"
    return
  fi
  basename "${COMPOSE_DIR}" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9_-'
}

# True when .env holds credentials a completed install generated, as opposed to
# a bare copy of .env.example (whose VAULT_SIGNING_KEY is present but empty) or
# a tree that has never finished an install.
env_file_carries_install_state() {
  local env_file="$1"
  [[ -f "$env_file" ]] || return 1
  if [[ -n "$(get_env_value PLATFORM_API_KEY "$env_file")" ]]; then return 0; fi
  if [[ -n "$(get_env_value VAULT_SIGNING_KEY "$env_file")" ]]; then return 0; fi
  if [[ -n "$(get_env_value VAULT_SIGNING_KEY_KMS_ARN "$env_file")" ]]; then return 0; fi
  return 1
}

# True when the named compose project still has something on this host: its
# bundled data volume, or containers (running or stopped).
#
# This is the difference between "installed" and "was installed", and .env
# cannot answer it. `uninstall.sh` without `--purge` does `down -v` and
# deliberately KEEPS .env so a reinstall preserves the signing key, which leaves
# a file that still looks like a completed install describing a stack that no
# longer exists. Nothing is there to orphan, so a project switch is free.
installed_project_has_state() {
  local project="$1"
  if docker volume inspect "${project}_pgdata" &>/dev/null; then return 0; fi
  # An external-database install has no bundled volume, so containers are the
  # only trace. `-a` because a stopped stack is still an install.
  if [[ -n "$(docker ps -aq --filter "label=com.docker.compose.project=${project}" 2>/dev/null)" ]]; then
    return 0
  fi
  return 1
}

# True when this run would point the checkout at a DIFFERENT compose project
# than the one its .env already describes.
#
# There is one .env per checkout and it is the whole state of the install that
# lives there: ports, project name, signing key, platform key, issuer URL.
# Running install.sh in an installed tree under a second project name creates a
# genuinely separate stack (own containers, network and volume) but rewrites
# that single .env to describe the new one, so the first stack keeps serving
# while every later `docker compose`, upgrade.sh and uninstall.sh from that
# directory addresses the second. The first stack is still running and is no
# longer reachable by the tooling that made it.
#
# The second stack comes up wrong as well: an existing .env means secrets are
# not regenerated, so it inherits the first stack's VAULT_SIGNING_KEY (two
# independent chains signed by one identity), and AGLEDGER_EXTERNAL_URL is only
# rewritten on a fresh .env, so it signs records claiming the first stack's
# issuer and port.
#
# So a side-by-side install needs its own directory, which is what install.sh
# now says. Isolating containers is not the hard part; isolating state is.
#
# Gated on the old stack still existing. A directory that was installed and then
# uninstalled has nothing left to orphan, and refusing there would block the
# reinstall-under-a-new-name that `uninstall.sh` invites by keeping .env.
project_switch_orphans_install() {
  local requested="$1" installed
  [[ -n "$requested" ]] || return 1
  env_file_carries_install_state "${COMPOSE_DIR}/.env" || return 1
  installed="$(installed_project_name)"
  [[ "$requested" != "$installed" ]] || return 1
  installed_project_has_state "$installed"
}

# True when a fresh install would write credentials the existing data volume
# will never accept: bundled Postgres, no .env to inherit the old password from,
# and a data directory that is already initialized. Postgres only applies
# POSTGRES_PASSWORD when it initializes an empty data directory, so on a
# surviving volume the generated password authenticates against nothing.
#
# Reads DATABASE_URL from the environment the same way detect_db_mode does, so
# a bundled-PG URL (localhost/postgres host) is classified as bundled rather
# than waved through as external.
stale_pgdata_blocks_install() {
  local external_flag="${1:-false}"
  [[ "$external_flag" == "true" ]] && return 1
  detect_db_mode
  [[ "${USES_BUNDLED_PG}" == "true" ]] || return 1
  [[ -f "${COMPOSE_DIR}/.env" ]] && return 1
  # Only an INITIALIZED data directory holds a password this install cannot
  # reproduce. A volume compose created and never populated (interrupted first
  # bring-up, then the checkout deleted and re-run) blocked the install over a
  # database that does not exist. `unknown` blocks, matching the same
  # both-directions-safe choice `pg_password_action` makes.
  case "$(pgdata_volume_state)" in
    initialized|unknown) return 0 ;;
    *) return 1 ;;
  esac
}

# Volume holding the bundled Postgres data directory for this project.
compose_pgdata_volume() {
  printf '%s_pgdata' "$(compose_project_name)"
}

# True when that volume already exists on this Docker host, i.e. a previous
# install's database is still present even if its containers and its checkout
# are long gone.
pgdata_volume_exists() {
  docker volume inspect "$(compose_pgdata_volume)" &>/dev/null
}

# What the bundled Postgres volume actually holds. Echoes one of:
#
#   absent       no such volume.
#   empty        the volume exists but no database was ever initialized in it.
#   initialized  a real data directory, which pins a password.
#   unknown      the probe could not run, so the caller must assume nothing.
#
# The empty/initialized distinction is load-bearing for credential decisions.
# Compose creates the volume when it creates the container, so an interrupted
# or failed first bring-up (and a bare `docker volume create`) leaves an empty
# one. Only an initialized directory pins a password, because initdb is the
# only time Postgres applies POSTGRES_PASSWORD. `PG_VERSION` is the marker the
# postgres image's own entrypoint checks.
#
# WHERE that marker sits is the whole difficulty. docker-compose.postgres.yml
# mounts the volume at `/var/lib/postgresql`, the parent, because postgres:18
# refuses to initialize on the legacy `/var/lib/postgresql/data` path and
# places its data directory under a major-version subdirectory instead. On the
# bundled database the marker is therefore at `<mount>/18/docker/PG_VERSION`,
# and a probe that tests only `<mount>/PG_VERSION` reads a live database as
# `empty`, which is how a fresh install came to write new credentials onto a
# surviving volume and then die on the raw 28P01 this function exists to
# prevent. Every layout is probed: the mount itself (an external volume
# mounted at the data directory, and every postgres image before 18), and one
# and two levels down (`18/docker` today; the pattern, not the number, is what
# is pinned).
#
# `unknown` is reported rather than folded into either real answer, because
# the two wrong guesses fail in opposite directions and the caller is the only
# one that knows which one it is about to make. It IS reachable: an air-gapped
# host, a registry 429, or a daemon that cannot start the probe.
#
# Runs the agledger image (already resolved, verified and pinned by digest at
# this point) rather than pulling a floating third-party `busybox:latest` into
# an install that goes to lengths elsewhere to run only verified bytes. As
# root, because a PGDATA directory is mode 0700 owned by the postgres uid and
# the image's own non-root uid cannot stat it, which would read as `empty` on
# a live database: the single most dangerous wrong answer here.
#
# The shell it runs is a constant rather than an inline string so the test can
# run the real probe against fabricated layouts. Stubbing the answer is what
# hid the wrong path: every case said INIT, so the one line that decides
# initialized-vs-empty was never executed by anything but a live install.
# PGDATA_PROBE_ROOT exists for that test; inside the container nothing sets it.
#
# shellcheck disable=SC2016  # the container's shell expands these, not this one
AGLEDGER_PGDATA_PROBE='root="${PGDATA_PROBE_ROOT:-/pgdata}"
for marker in "$root"/PG_VERSION "$root"/*/PG_VERSION "$root"/*/*/PG_VERSION; do
  if [ -f "$marker" ]; then echo INIT; exit 0; fi
done
echo EMPTY'

pgdata_volume_state() {
  local volume
  volume="$(compose_pgdata_volume)"
  docker volume inspect "$volume" &>/dev/null || { echo absent; return; }

  local out rc
  out=$(docker run --rm --user 0:0 -v "${volume}:/pgdata:ro" --entrypoint sh \
    "${AGLEDGER_IMAGE_PIN:-${AGLEDGER_IMAGE}:${AGLEDGER_VERSION}}" \
    -c "$AGLEDGER_PGDATA_PROBE" 2>/dev/null)
  rc=$?
  if [[ $rc -ne 0 || -z "$out" ]]; then
    echo unknown
  elif [[ "$out" == *INIT* ]]; then
    echo initialized
  else
    echo empty
  fi
}

# --- preflight --only, across versions ---------------------------------------
#
# `dist/scripts/preflight.js --only=<ids>` runs a named subset of the checks.
# The subset a script asks for is the one this tree knows about, and the image
# it asks is whatever version is being installed or restored, which can be
# older: `--version 2.0.0` from a 2.1.0 tree is a documented, supported install.
#
# preflight refuses an id it does not have, and refuses the WHOLE list rather
# than the part it understands: exit 2, one usage line naming the unknown ids,
# no checks run and no report printed. So a caller has to be able to hear that
# answer and ask again with the ids that image does have, or it fails an
# install on the argument and then describes a database problem that was never
# diagnosed.
#
# These two helpers are the hearing and the re-asking. Exit 2 is the only
# status they interpret; 0 and 1 are pass and fail.

# The ids preflight named as unknown, comma-separated with no spaces, read out
# of its own usage line. Empty when the output carries no such line, which is
# every case except an argument refusal.
preflight_unknown_only_ids() {
  local text="$1" tail
  [[ "$text" == *"unknown --only id(s): "* ]] || return 0
  tail="${text#*unknown --only id(s): }"
  tail="${tail%%.*}"
  printf '%s' "${tail//[[:space:]]/}"
}

# What kind of failure a preflight report holds, so the text printed under it
# names the one that happened: `boot` when a `Boot configuration` check failed
# (a value the Server refuses at config load, which no grant fixes), `issuer`
# when the `Issuer` check failed (an AGLEDGER_EXTERNAL_URL the database does not
# record, which no grant fixes either), `role` when any other check failed
# (privileges, connection, role passwords, topology, pg-boss), the kinds found
# space-separated in that order, and nothing when the report carries no failed
# check at all (preflight crashed before printing one).
#
# A failed check prints as `  ✗ <name>: <detail>`, the mark wrapped in colour
# codes, so the name is read from after the mark and its trailing reset.
preflight_failure_kinds() {
  local line rest boot=false issuer=false role=false kinds=()
  while IFS= read -r line; do
    [[ "$line" == *"✗"* ]] || continue
    rest="${line#*✗}"
    rest="${rest#$'\033'\[0m}"
    rest="${rest# }"
    case "${rest%%:*}" in
      "Boot configuration") boot=true ;;
      "Issuer") issuer=true ;;
      *) role=true ;;
    esac
  done <<< "$1"
  [[ "$boot" == true ]] && kinds+=(boot)
  [[ "$issuer" == true ]] && kinds+=(issuer)
  [[ "$role" == true ]] && kinds+=(role)
  printf '%s' "${kinds[*]-}"
}

# One attempt: runs the gate through the runner function named in $1 over the
# check list in $2, streaming everything preflight printed AND leaving it in
# PREFLIGHT_GATE_OUTPUT. Returns preflight's exit status.
#
# Both, not one or the other. Streamed because the checks open a real
# connection and an unreachable host costs the length of a connect timeout, and
# a step that prints nothing for that long reads as a hang, which is when an
# operator interrupts an install. Captured because the argument refusal below
# has to be read back to be answered.
#
# The runner is a function NAME so a test can drive this without a Docker
# daemon: it takes the check list as its only argument and runs preflight in
# whatever way its own script runs one. stderr is folded into stdout because
# the usage line is on stderr and the report is on stdout, and the answer needs
# both.
preflight_gate_attempt() {
  local runner="$1" list="$2" rc=0 tmp
  PREFLIGHT_GATE_OUTPUT=""
  if ! tmp="$(mktemp 2>/dev/null)"; then
    # No temp file, so streaming and capturing cannot both happen. Capture
    # wins: the caller prints what it holds, and the reduction still works.
    PREFLIGHT_GATE_OUTPUT="$("$runner" "$list" 2>&1)" || rc=$?
    printf '%s\n' "$PREFLIGHT_GATE_OUTPUT"
    return "$rc"
  fi
  set +e
  "$runner" "$list" 2>&1 | tee "$tmp"
  rc=${PIPESTATUS[0]}
  set -e
  PREFLIGHT_GATE_OUTPUT="$(cat "$tmp")"
  rm -f "$tmp"
  return "$rc"
}

# Run a preflight gate over $2 through the runner named in $1, reducing the
# list once if the image refuses ids it does not have. $3 labels that image in
# the warning (a version, usually).
#
# Answers through three globals, because a bash that ships on macOS has no
# namerefs:
#
#   PREFLIGHT_GATE_OUTPUT     what preflight printed on the run that counted,
#                             already on the operator's screen. Held for
#                             reading, not for re-printing.
#   PREFLIGHT_GATE_RAN        the check list that produced it, empty when the
#                             gate ran nothing.
#   PREFLIGHT_GATE_UNCHECKED  the ids the image does not have, empty on the
#                             ordinary case.
#
# Returns preflight's status. 2 survives only when the list was not reduced,
# and then it means what it says: the arguments were refused and nothing was
# checked.
preflight_gate_run() {
  local runner="$1" list="$2" label="${3:-requested}" rc=0 unknown remaining
  PREFLIGHT_GATE_OUTPUT=""
  PREFLIGHT_GATE_RAN="$list"
  PREFLIGHT_GATE_UNCHECKED=""

  preflight_gate_attempt "$runner" "$list" || rc=$?
  if [[ $rc -ne 2 ]]; then
    return "$rc"
  fi

  unknown="$(preflight_unknown_only_ids "$PREFLIGHT_GATE_OUTPUT")"
  if [[ -z "$unknown" ]]; then
    # Exit 2 for some other reason (`--only` given twice, an empty list). The
    # caller reports it; reducing a list this function cannot read would be
    # guessing, and the line preflight printed already says which shape it was.
    return 2
  fi

  # shellcheck disable=SC2034  # read by the caller that sources this file
  PREFLIGHT_GATE_UNCHECKED="$unknown"
  # Warned here rather than by each caller, so the sentence sits directly under
  # the refusal that provoked it and the two callers cannot drift apart on what
  # it claims. What it must NOT claim is that the conditions are caught later:
  # an image with no check for a condition often has no boot-time refusal for
  # it either, because a check and the refusal it front-runs ship in the same
  # release, so unchecked here can mean unchecked for the life of that install.
  warn "The ${label} image has no preflight check named: ${unknown//,/, }."
  warn "It is older than this tree, which installing an older version is allowed to be. An image with no check"
  warn "for a condition may have no boot-time refusal for it either, so treat those conditions as"
  warn "UNVERIFIED on this run rather than as passed. The version this tree ships checks them."
  remaining="$(drop_csv_ids "$list" "$unknown")"
  if [[ -z "$remaining" ]]; then
    # The image shares no check with this gate. Skipped, not failed: failing
    # the install over a check that release never had would refuse an install
    # of that release from its own tree as well.
    PREFLIGHT_GATE_OUTPUT=""
    PREFLIGHT_GATE_RAN=""
    return 0
  fi

  rc=0
  # shellcheck disable=SC2034  # read by the caller that sources this file
  PREFLIGHT_GATE_RAN="$remaining"
  preflight_gate_attempt "$runner" "$remaining" || rc=$?
  return "$rc"
}

# $1 (comma-separated) minus every id in $2 (comma-separated), order preserved.
# Echoes the empty string when nothing is left, which the caller must handle:
# it means the image shares no check with the gate being asked for.
drop_csv_ids() {
  local list="$1" drop="$2" out="" id
  while IFS= read -r id; do
    if [[ -z "$id" ]]; then continue; fi
    case ",${drop}," in
      *",${id},"*) continue ;;
    esac
    out="${out:+${out},}${id}"
  done <<< "${list//,/$'\n'}"
  printf '%s' "$out"
}

# Read KEY=VALUE from an env file, stripping inline comments (whitespace + '#')
# and surrounding whitespace, matching docker-compose's native parser. Naive
# `cut -d= -f2-` leaves inline comments in place and defeats equality checks
# against values like "true" (.env.example ships trailing comments).
# Returns empty string if the key is absent.
# Usage: VALUE=$(get_env_value KEY FILE)
# Which version an install.sh run should use, and where that came from.
# Echoes "<version>|<source>", source one of: requested, installed, ambiguous,
# latest. An empty version with source `latest` means "go ask Docker Hub".
# Source `ambiguous` carries the recorded (non-concrete) tag as its version
# half; the caller refuses rather than adopting it.
#
# A version, like a registry, names an install for its life and not for one
# process, so a run that passes no --version adopts what the last install
# wrote and re-running the installer is idempotent. Resolving latest here
# instead would make the flagless re-run a version change: it would rewrite
# AGLEDGER_VERSION, re-pin the digest and apply migrations, with no backup taken
# and without the word "upgrade" anywhere in the output. Moving between releases
# is upgrade.sh's job, because upgrade.sh backs up first and writes
# backup/.pre-upgrade-version, the one file that says what to roll back to.
#
# Adopting the recorded version requires it to actually BE a version, for the
# same reason: a non-concrete tag with real install state is not safe to
# resolve either way. Falling through to Docker Hub's latest (the old
# behaviour) silently moves an install pinned to a custom build, an air-gap
# mirror tag, or the .env.example `latest` placeholder never overwritten.
# Adopting it as-is would be just as wrong the other way: it is not
# necessarily a deliberate pin, so treating it as one and skipping resolution
# entirely could leave a first, still-placeholder install stuck on `latest`
# forever. Neither guess is safe, so this is the one case that refuses.
#
# Extracted so the guards can drive every case with no network and no daemon.
install_version_decision() {
  local requested="$1" installed="$2" has_install_state="${3:-false}"
  if [[ -n "$requested" ]]; then
    printf '%s|requested' "$requested"
    return 0
  fi
  # Two things have to be true before a recorded version is adopted, and each
  # covers a case the other does not.
  #
  # `has_install_state` (env_file_carries_install_state: a PLATFORM_API_KEY or
  # VAULT_SIGNING_KEY, which only a completed install writes) separates a real
  # install from a .env that merely exists. install.sh copies .env.example over
  # early and does not write the concrete version until much later, so every
  # fatal in between leaves a file that looks installed and is not.
  #
  # The version also has to BE a version. .env.example ships the placeholder
  # `AGLEDGER_VERSION=latest`, which the documented external-database onramp
  # tells an operator to copy and edit before the first install. Adopting it
  # would pin the install to a floating tag and record it: upgrade.sh then reads
  # `latest` as CURRENT_VERSION and writes it into backup/.pre-upgrade-version,
  # so the one file that says what to roll back to names the image you just
  # upgraded to. A tag that is not a release number falls through to Docker Hub
  # instead, which is what a first install should do.
  if [[ "$has_install_state" == "true" ]]; then
    if is_concrete_version "$installed"; then
      printf '%s|installed' "$installed"
      return 0
    fi
    # Real install state exists, but the recorded tag is not shaped like a
    # release number: a custom build, an air-gap mirror tag, `edge`, or the
    # .env.example `latest` placeholder never overwritten. A plain re-run
    # cannot tell a deliberate pin from that placeholder, so it must not fall
    # through to Docker Hub's latest and move the install with no backup, no
    # rollback marker and no warning. The caller refuses and names both ways
    # forward: re-run with --version to stay, or upgrade.sh to move.
    printf '%s|ambiguous' "$installed"
    return 0
  fi
  printf '|latest'
}

# True for something shaped like a release number (`2.0.1`, `v2.0.1`,
# `2.0.1-rc.1`), false for a floating tag (`latest`, `stable`, `main`, `edge`)
# or an empty value. Deliberately a shape test rather than a deny-list: a tag
# nobody has thought of yet is still not a version to pin an install to.
is_concrete_version() {
  [[ "${1#v}" =~ ^[0-9] ]]
}

get_env_value() {
  local key="$1" file="$2"
  [[ -f "$file" ]] || return 0
  # `|| true` is load-bearing: callers run under `set -euo pipefail`, where a
  # no-match `grep` exits 1 and pipefail propagates it out of the command
  # substitution, killing the script with no message. An absent key is the
  # normal case (every commented-out line in .env.example), so it must return
  # empty and succeed, per the contract above.
  # Match the way docker-compose's dotenv parser matches, because the whole
  # point of this function is to answer what the CONTAINERS will receive.
  # `^KEY=` alone is narrower than compose on four counts, and each gap makes
  # this function confidently report "unset" for a value that is very much set:
  #
  #   export KEY=v     a spelling operators reach for by habit
  #    KEY=v           a leading space, from hand-editing
  #   KEY = v          spaces around the equals
  #   KEY=a\nKEY=b     duplicates, where compose takes the LAST and this took
  #                    the first
  #
  # The last two `sed`s strip an inline comment and then one matched pair of
  # surrounding quotes, both of which compose also strips. Without the quote
  # strip a hand-written `POSTGRES_PASSWORD="s3cret"` reads back WITH the
  # quotes here and without them in every container.
  #
  # Getting this wrong is not a cosmetic mismatch. Callers decide whether to
  # GENERATE a value from it, so a false "unset" overwrites something real:
  # a database password (fails loudly, locally, at connect) or the federation
  # identity peers have stored (fails silently, remotely, and only on their
  # side).
  #
  # The decode itself is `dotenv_decode_value`, shared with `load_env` and with
  # the file `docker run --env-file` is handed, so all three readers of one
  # `.env` resolve a value to the same string.
  local raw
  raw=$(grep -E "^[[:space:]]*(export[[:space:]]+)?${key}[[:space:]]*=" "$file" 2>/dev/null | tail -1 || true)
  [[ -n "$raw" ]] || return 0
  dotenv_decode_value "${raw#*=}"
}

# Decode the text to the right of the `=` in one env-file assignment, printing
# what docker-compose's dotenv parser would hand a container.
#
# Every reader of the env file goes through here, because the obvious
# alternatives disagree on any value carrying more than one query parameter,
# which a `DATABASE_URL` with `connect_timeout` or `application_name` does, and
# which a verified TLS connection to a managed database needs:
#
#   DATABASE_URL=...?sslmode=verify-full&sslrootcert=/ca.pem
#     `source .env` reads this as UNSET, because `&` backgrounds the assignment.
#   DATABASE_URL="...?sslmode=verify-full&sslrootcert=/ca.pem"
#     `docker run --env-file` reads this WITH its quotes, because --env-file is
#     not a dotenv parser: it splits on the first `=` and takes the rest
#     literally.
#
# No single spelling works in both, and neither failure names itself, so the
# file is parsed here instead.
#
# `sslmode=require&uselibpqcompat=true`, which the pg driver's own startup
# warning suggests, has the same two-parameter shape and is deliberately not the
# example: with no `sslrootcert` beside it the driver encrypts without verifying
# the certificate, so `missing_prod_config` reports it and the Server refuses it.
#
# Quoting rules, matching compose: inside quotes the value ends at the closing
# quote and the rest of the line is a comment, so `#` is ordinary text there.
# Unquoted, a comment starts at whitespace + `#`, and surrounding whitespace is
# not part of the value. Internal whitespace IS part of it (`ORG_NAME=Acme Corp`).
dotenv_decode_value() {
  local v="$1" body
  # Whitespace around the `=` (`KEY = v`, from hand-editing) is not the value.
  while [[ "$v" == [[:space:]]* ]]; do v="${v#[[:space:]]}"; done

  if [[ "$v" == '"'* ]]; then
    body="${v#\"}"
    if [[ "$body" == *'"'* ]]; then
      printf '%s' "${body%%\"*}"
      return 0
    fi
  elif [[ "$v" == "'"* ]]; then
    body="${v#\'}"
    if [[ "$body" == *"'"* ]]; then
      printf '%s' "${body%%\'*}"
      return 0
    fi
  fi

  # Unquoted (or an unterminated quote, which compose also treats as literal).
  v=$(printf '%s' "$v" | sed -E 's|[[:space:]]+#.*$||')
  while [[ "$v" == *[[:space:]] ]]; do v="${v%[[:space:]]}"; done
  printf '%s' "$v"
}

# Every assignment SRC makes, decoded, written to DST as bare `KEY=value` --
# no `export`, no quotes, no inline comments, one line each.
#
# This is the only form `docker run --env-file` reads the way compose does.
# Handing it the operator's `.env` verbatim is what made `mint_platform_key`
# pass a quoted URL through with its quotes still attached, so init dialled a
# host named `"postgresql:` and the install ended with no credential.
dotenv_normalize_file() {
  local src="$1" dst="$2" line key
  : > "$dst"
  [[ -f "$src" ]] || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*= ]] || continue
    key="${BASH_REMATCH[2]}"
    printf '%s=%s\n' "$key" "$(dotenv_decode_value "${line#*=}")" >> "$dst"
  done < "$src"
}

# Whether the decoded VALUE of KEY in a .env is a credential, judged by the
# shape of the name and of the value rather than by a list of known keys. A
# list goes stale the day a variable is added, and it did: SIEM_HTTP_HEADERS
# carries whatever header a SIEM wants, an Authorization header included, and
# no list had it. So a value is a credential when:
#
#   - the NAME says so: a fragment such as PASSWORD, SECRET, KEY, TOKEN,
#     HEADER, CREDENTIAL, COOKIE or USERINFO (SIEM_HTTP_HEADERS, OTEL_*_HEADERS and every
#     *_KEY and *_TOKEN fall here);
#   - the VALUE says so: it carries an HTTP auth scheme or a PEM block, under
#     whatever name an operator gave it;
#   - the VALUE looks generated: one unbroken run of 24 or more base64 or hex
#     characters holding both letters and digits. That is the shape of every
#     secret install.sh mints, so a secret added under a name none of the
#     above expects is still caught. A UUID is exempt: it is an identifier
#     (AGLEDGER_INSTANCE_ID), and support needs it.
#
# METRICS_TOKEN_FINGERPRINT is a digest of the token, not the token, and says
# whether Prometheus holds the current one, so it is kept.
env_value_is_secret() {
  local key="$1" value="$2" upper_key lower_value
  [[ "$key" == "METRICS_TOKEN_FINGERPRINT" ]] && return 1
  upper_key="$(printf '%s' "$key" | tr '[:lower:]' '[:upper:]')"
  [[ "$upper_key" =~ (PASSWORD|PASSWD|PASS|PWD|SECRET|KEY|TOKEN|SIGNING|LICENSE|HEADER|CREDENTIAL|COOKIE|PRIVATE|SALT|USERINFO) ]] && return 0
  lower_value="$(printf '%s' "$value" | tr '[:upper:]' '[:lower:]')"
  [[ "$lower_value" =~ (authorization|bearer[[:space:]]|basic[[:space:]]|splunk[[:space:]]|-----begin) ]] && return 0
  if [[ "$value" =~ ^[A-Za-z0-9+/=_-]{24,}$ && "$value" =~ [0-9] && "$value" =~ [A-Za-z] ]] \
    && ! [[ "$value" =~ ^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$ ]]; then
    return 0
  fi
  return 1
}

# VALUE with the credentials a URL can carry masked: the userinfo of every
# `scheme://user:pass@` (DATABASE_URL, HTTPS_PROXY, a SIEM or OTLP endpoint),
# and query parameters whose name reads as a credential (`?token=`,
# `&api_key=`, `&sig=`). Everything else in the URL is what support reads it
# for, so it stays.
redact_url_credentials() {
  printf '%s' "$1" | sed -E \
    -e 's%://[^/[:space:]]*@%://[REDACTED]@%g' \
    -e 's%([?&][A-Za-z_-]*([Tt][Oo][Kk][Ee][Nn]|[Kk][Ee][Yy]|[Ss][Ii][Gg]|[Ss][Ii][Gg][Nn][Aa][Tt][Uu][Rr][Ee]|[Ss][Ee][Cc][Rr][Ee][Tt]|[Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd]|[Aa][Uu][Tt][Hh])=)[^&#[:space:]]*%\1[REDACTED]%g'
}

# FILE (a compose .env) on stdout with every credential masked, for a support
# bundle. Assignments come out decoded, one per line; a commented-out
# assignment is redacted the same way and stays commented, since operators
# park old values there. Other comments and blank lines are dropped: they are
# .env.example's prose, and free text is where a redactor keyed on shapes
# cannot promise anything.
redact_env_file() {
  local file="$1" line prefix key value
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^([[:space:]]*#[[:space:]]*)?(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=(.*)$ ]] || continue
    prefix="${BASH_REMATCH[1]:+# }"
    key="${BASH_REMATCH[3]}"
    value="$(dotenv_decode_value "${BASH_REMATCH[4]}")"
    # Empty is not a credential, and "is it set at all" is often the question.
    if [[ -n "$value" ]] && env_value_is_secret "$key" "$value"; then
      printf '%s%s=[REDACTED]\n' "$prefix" "$key"
    else
      printf '%s%s=%s\n' "$prefix" "$key" "$(redact_url_credentials "$value")"
    fi
  done < "$file"
}

# True when FILE puts CONTENT on the right of `DATABASE_URL=`. The question
# `detect_db_mode` needs is "does this install declare a database", which is
# not the same as "can this reader make a value out of it" -- that difference
# is exactly the case it must refuse to guess through.
#
# Quotes, whitespace and an inline comment are not content, so the deliberate
# `DATABASE_URL=""` an operator writes for "bundled" answers no rather than
# tripping the refusal.
env_file_declares_database_url() {
  local file="${1:-}" raw
  [[ -f "$file" ]] || return 1
  raw=$(grep -E "^[[:space:]]*(export[[:space:]]+)?DATABASE_URL[[:space:]]*=" "$file" 2>/dev/null | tail -1 || true)
  [[ -n "$raw" ]] || return 1
  raw=$(printf '%s' "${raw#*=}" | tr -d "[:space:]\"'" | sed -E 's|#.*$||')
  [[ -n "$raw" ]]
}

# The bundled-Postgres runtime connection string, built from an env file the
# way docker-compose.yml builds the API's, defaults included: agledger_app,
# under AGLEDGER_APP_ROLE_PASSWORD or else POSTGRES_PASSWORD, on POSTGRES_DB.
#
# The defaults are the whole point. `POSTGRES_DB` reaches a fresh `.env` only
# because the installer copies `.env.example`; a `.env` the operator wrote by
# hand may not carry it, and every container still connects because
# docker-compose.yml spells it `${POSTGRES_DB:-agledger}`. Anything run OUTSIDE
# compose (`docker run --env-file`) does not get that substitution, so reading
# the keys raw yields a URL naming no database.
#
# Returns 1 with nothing on stdout when no password is present, which is the
# other way this URL goes silently wrong.
# Usage: URL=$(bundled_database_url FILE)
bundled_database_url() {
  local file="$1" pass db
  db=$(get_env_value POSTGRES_DB "$file")
  pass=$(get_env_value AGLEDGER_APP_ROLE_PASSWORD "$file")
  [[ -n "$pass" ]] || pass=$(get_env_value POSTGRES_PASSWORD "$file")
  [[ -n "$pass" ]] || return 1
  echo "postgresql://agledger_app:${pass}@postgres:5432/${db:-agledger}"
}

# What this run should do about AGLEDGER_APP_ROLE_PASSWORD. Echoes `generate`,
# or nothing when there is nothing to do.
#
# $2 = "true" when this install runs the bundled Postgres. Only there is the
# password this install's to mint: the bundled overlay hands it to the
# migration, which gives agledger_app a login under it on every run, and to the
# API and worker, which connect as agledger_app. An external database's roles
# are its operator's.
#
# Unlike POSTGRES_PASSWORD nothing pins it: the migration sets it again on
# every run, so an absent one can always be generated.
app_role_password_action() {
  local file="$1" bundled="${2:-false}"
  [[ "$bundled" == "true" ]] || return 0
  [[ -z "$(get_env_value AGLEDGER_APP_ROLE_PASSWORD "$file")" ]] || return 0
  echo generate
}

# What value, if any, this run should record for POSTGRES_USER / POSTGRES_DB.
#
# Echoes the value to write, or nothing when the file already carries one and
# the operator's choice must be left alone. Both keys reach a fresh `.env` only
# because the installer copies `.env.example`, so a `.env` written by hand has
# neither and the file misreports the identity of the database compose in fact
# created.
#
# The exported value wins over the default because compose reads the
# environment ahead of `.env`: an operator who exports POSTGRES_USER got a
# database owned by that user, and writing `agledger` over it would make the
# file disagree with what exists.
#
# Usage: VALUE=$(pg_identity_to_record KEY FILE "${!KEY:-}")
pg_identity_to_record() {
  local key="$1" file="$2" exported="${3:-}"
  [[ -n "$(get_env_value "$key" "$file")" ]] && return 0
  echo "${exported:-agledger}"
}

# A random UUID v4, from whatever this host has.
#
# `uuidgen` is not on a minimal container host, `/proc/sys/kernel/random/uuid`
# is Linux-only, and python3 is not guaranteed either. openssl is, because the
# installer already generates every other secret with it.
generate_uuid() {
  if command -v uuidgen >/dev/null 2>&1; then
    uuidgen | tr '[:upper:]' '[:lower:]'
    return 0
  fi
  if [[ -r /proc/sys/kernel/random/uuid ]]; then
    cat /proc/sys/kernel/random/uuid
    return 0
  fi
  # Hand-assembled v4: 16 random bytes with the version and variant nibbles set.
  local hex out
  hex=$(openssl rand -hex 16) || return 1
  out=$(printf '%s-%s-4%s-%s%s-%s' \
    "${hex:0:8}" "${hex:8:4}" "${hex:13:3}" \
    "$(printf '%x' $(( 0x8 + (0x${hex:16:1} % 4) )))" "${hex:17:3}" \
    "${hex:20:12}")
  # An openssl that exits 0 with empty output would assemble the literal
  # `--4-8-` and every arm of this reports success, so the caller has to be
  # told by the exit code, not by the string.
  is_uuid "$out" || return 1
  echo "$out"
}

# True when a string is a UUID, which is the only thing a federation hub-id can
# be: peers store it and the receiver looks this Server up by it.
is_uuid() {
  [[ "${1:-}" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]
}

# Whether this run should mint a federation identity for the Server, per the
# same rule the engine's `localHubId()` applies.
#
# Echoes one of:
#
#   (nothing)   AGLEDGER_INSTANCE_ID already holds a UUID.
#   generate    AGLEDGER_INSTANCE_ID is absent or not a UUID, mint one.
#
# The "already a UUID" case is the important half. Writing a fresh id over a
# Server that already has a usable one would change the identity its peers
# have stored and 401 every message after the next restart. There is no such
# hazard in the other direction: a Server whose id is absent or not a UUID
# cannot have completed a handshake, because the peer's schema declares
# `peerHubId` as `format: uuid` and refuses it.
federation_hub_id_action() {
  local file="$1" instance_id
  instance_id="$(get_env_value AGLEDGER_INSTANCE_ID "$file")"
  is_uuid "$instance_id" && return 0
  echo generate
}

# What this run should do about POSTGRES_PASSWORD. Echoes one of:
#
#   keep      the file carries a password. Never regenerate: Postgres applies
#             POSTGRES_PASSWORD only when initializing an EMPTY data
#             directory, so a fresh one authenticates against nothing (28P01).
#             Also the answer for --external-db, which reads none.
#   generate  no password, and no volume has been initialized with one.
#   refuse    no password, but a data volume exists (or might). Generating
#             would lock the operator out of their own database; the caller
#             prints the three-way remedy instead.
#
# Set means chosen, with one exception: a password this repo publishes is
# readable by anyone and was never chosen by the operator. `.env.example` ships
# the key empty, but the development docker-compose.yml at the repo root
# publishes `agledger`, and a `.env` assembled from it carries that value.
#
# The question here is NOT "is this the placeholder". It is "are we about to
# hand initdb a password anyone can read", which matters only on the path where
# no database exists yet, and it is answered by the fixed list below of values
# this repo publishes.
PUBLISHED_PG_PASSWORDS=('agledger')

pg_password_is_published() {
  local candidate="$1" published
  for published in "${PUBLISHED_PG_PASSWORDS[@]}"; do
    [[ "$candidate" == "$published" ]] && return 0
  done
  return 1
}

pg_password_action() {
  local file="$1" external_flag="${2:-false}" current
  current="$(get_env_value POSTGRES_PASSWORD "$file")"

  # Fast path, and the overwhelmingly common one: a real password, kept without
  # paying for the volume probe below.
  if [[ -n "$current" ]] && ! pg_password_is_published "$current"; then
    echo keep
    return
  fi

  # An external database runs on DATABASE_URL; nothing reads POSTGRES_PASSWORD,
  # so there is nothing to generate.
  if [[ "$external_flag" == "true" ]]; then
    echo keep
    return
  fi

  case "$(pgdata_volume_state)" in
    initialized)
      # The volume pins whatever it was built with. A file naming a password
      # is naming THAT one, published or not, and regenerating would lock the
      # operator out (28P01). A file naming none cannot be reconciled with it
      # at all, so say so rather than guess.
      if [[ -n "$current" ]]; then echo keep; else echo refuse; fi
      ;;
    unknown)
      # Safe in both directions is the only option here: generating might
      # target a live database and lock the operator out; keeping might hand
      # initdb a published password. Refusing costs a message and destroys
      # nothing.
      echo refuse
      ;;
    *)
      # absent or empty: no database exists, so nothing is pinned and a
      # published password is simply replaced.
      echo generate
      ;;
  esac
}

# What this run should do about GRAFANA_ADMIN_PASSWORD. Echoes keep, generate
# or stale, on the same reasoning as pg_password_action above: Grafana writes
# GF_SECURITY_ADMIN_PASSWORD into grafana.db when it creates the admin user and
# ignores it on every later boot, so the volume pins the password exactly the
# way an initialized PGDATA does.
#
#   keep      .env names one. Never regenerate.
#   generate  no password, and no Grafana volume, so the value this run writes
#             is the one the first boot will apply.
#   stale     no password, but a volume exists. Whatever it was initialized
#             with is the live login: a volume first started with the variable
#             empty took Grafana's built-in `admin`.
#             Writing a fresh password here would record a credential that does
#             not work, which is worse than the weak one it replaces.
#
# No `unknown` branch: unlike the Postgres case, guessing wrong destroys
# nothing. Both wrong answers cost a message, so the volume's existence, which
# needs no container to answer, is enough.
grafana_password_action() {
  local file="$1"
  if [[ -n "$(get_env_value GRAFANA_ADMIN_PASSWORD "$file")" ]]; then
    echo keep
    return
  fi
  if docker volume inspect "$(compose_project_name)_grafana-data" &>/dev/null; then
    echo stale
    return
  fi
  echo generate
}

# Production prerequisites the Server fail-fasts on at config load, checked
# against a finished .env before anything is started.
#
# The Server refusing to boot is correct; what was not is where the operator
# found out. Compose surfaces the refusal as "container is unhealthy", the
# fatal naming the variable lands in the container log, and the keys came up
# one per install run. This reports the whole set at once, on the host,
# before the pull.
#
# Prints one gap per line: a headline, then remedy lines indented four spaces.
# Empty output means nothing is missing. Mirrors the `if (isProd)` block in
# the Server's config loader; the two are kept in step by hand.
#
# Usage: while IFS= read -r gap; do ...; done < <(missing_prod_config FILE)
# Variables this release does not read, as `<name>|<where its job is done
# now>` lines: the same variables the Server names in a WARN at boot.
RETIRED_ENV_LINES='SECRETS_PROVIDER|every secret is read from its own variable or the <NAME>_FILE sibling
SSM_PREFIX|every secret is read from its own variable or the <NAME>_FILE sibling
SSM_PARAMETERS|every secret is read from its own variable or the <NAME>_FILE sibling
VAULT_SECRET_PATH|every secret is read from its own variable or the <NAME>_FILE sibling
AGLEDGER_SUPPORT_BUNDLE_URL|a support bundle is fetched with GET /v1/admin/support-bundle or scripts/support-bundle.sh and sent by the operator
SWAGGER_UI_ENABLED|/docs redirects to the hosted API reference; /openapi.json serves the spec
AGLEDGER_ALLOW_NON_DEFAULT_SIGNING_ALG|every algorithm the vault key can be (ML-DSA-87, ML-DSA-65, ES384) boots without an opt-in; an Ed25519 or ES256 key no longer signs entries and goes in VAULT_SIGNING_KEY_PREVIOUS'

# The retired variables $1 (an env file) sets, one `<name>|<instead>` line each.
retired_env_set() {
  local file="$1" name instead
  while IFS='|' read -r name instead; do
    [[ -n "$name" && -n "$(get_env_value "$name" "$file")" ]] && printf '%s|%s\n' "$name" "$instead"
  done <<<"$RETIRED_ENV_LINES"
  return 0
}

# Whether $1 sets a secret source this release does not read.
retired_secret_source_set() {
  local file="$1" name
  for name in SECRETS_PROVIDER SSM_PREFIX SSM_PARAMETERS VAULT_SECRET_PATH; do
    [[ -n "$(get_env_value "$name" "$file")" ]] && return 0
  done
  return 1
}

missing_prod_config() {
  local file="$1" db_url node_env
  # Every gate below is scoped to production, exactly as the config loader scopes them.
  #
  # Absent counts as production: the image bakes `ENV NODE_ENV=production` and
  # compose does not override it, so a .env that omits the variable still boots
  # a production Server and still hits every fail-fast below. Reading absent as
  # "not production" would make this gate inert on precisely the hand-written
  # .env it exists for, which is the one that omits NODE_ENV.
  node_env="$(get_env_value NODE_ENV "$file")"
  [[ -z "$node_env" || "$node_env" == "production" ]] || return 0

  # Either the key material or the ARN of the KMS key that holds it; both set
  # is refused at boot, and the preflight names that case.
  if [[ -z "$(get_env_value VAULT_SIGNING_KEY "$file")" && -z "$(get_env_value VAULT_SIGNING_KEY_KMS_ARN "$file")" ]]; then
    echo "VAULT_SIGNING_KEY is unset. It signs every chain entry."
    if [[ "${2:-}" == upgrade ]]; then
      echo "    supply the key this install already signs with, as VAULT_SIGNING_KEY:"
      echo "    a newly generated key does not verify anything the current one signed."
    else
      echo "    generate: docker run --rm ${AGLEDGER_IMAGE:-agledger/agledger}:${AGLEDGER_VERSION:-latest} dist/scripts/generate-signing-key.js"
    fi
    echo "    or set VAULT_SIGNING_KEY_KMS_ARN to sign with a key held in AWS KMS."
  fi

  if [[ -z "$(get_env_value AGLEDGER_EXTERNAL_URL "$file")" ]]; then
    echo "AGLEDGER_EXTERNAL_URL is unset. It is the issuer (\`iss\`) signed into every record."
    echo "    set it to where this instance is reachable, e.g. https://agledger.example.com"
    echo "    no public domain? AGLEDGER_EXTERNAL_URL=https://localhost opts into a placeholder issuer."
  fi

  # The strength floor the Server holds its symmetric secrets to in production:
  # at least 32 characters, and never the development fallback published in the
  # repository. An unset API_KEY_SECRET is generated earlier in install.sh, and
  # WEBHOOK_ENCRYPTION_KEY is optional, so only a value that is present is judged.
  local secret_name secret_value
  for secret_name in API_KEY_SECRET WEBHOOK_ENCRYPTION_KEY; do
    secret_value="$(get_env_value "$secret_name" "$file")"
    [[ -n "$secret_value" ]] || continue
    if [[ "$secret_value" == "dev-secret-do-not-use-in-production" ]]; then
      echo "${secret_name} is the development fallback published in the repository, so it protects nothing."
    elif (( ${#secret_value} < 32 )); then
      echo "${secret_name} is ${#secret_value} characters; production requires at least 32."
    else
      continue
    fi
    echo "    generate one with: openssl rand -hex 32"
    echo "    already running on the current value? move it to ${secret_name}_PREVIOUS first (if that is empty) so existing data stays readable."
  done

  # Only meaningful once a DATABASE_URL exists: the bundled path composes one
  # from POSTGRES_* at container start, and the config loader skips the check when the
  # variable is empty for the same reason.
  db_url="$(get_env_value DATABASE_URL "$file")"
  if [[ -n "$db_url" ]] \
    && [[ "$(get_env_value ALLOW_DB_WITHOUT_SSL "$file")" != "true" ]]; then
    db_url_ssl_gap "$db_url"
  fi
}

# The value of query parameter $2 in connection string $1, as written (not
# URL-decoded), or nothing when it is absent. The LAST occurrence, because that
# is the one the pg driver uses. A string with no `?` has no parameters.
db_url_query_param() {
  local db_query=""
  [[ "$1" == *\?* ]] && db_query="${1#*\?}"
  printf '%s' "$db_query" | tr '&' '\n' | sed -n "s/^${2}=//p" | tail -1
}

# Whether the pg driver refuses connection string $1 before it connects:
# uselibpqcompat=true with sslmode=verify-ca and no sslrootcert. libpq (psql,
# pg_dump) takes the CA from PGSSLROOTCERT, so a host step can connect on a
# string the Server image's node steps then refuse.
db_url_driver_refuses() {
  [[ "$(db_url_query_param "$1" uselibpqcompat | tr '[:upper:]' '[:lower:]')" == true ]] \
    && [[ "$(db_url_query_param "$1" sslmode | tr '[:upper:]' '[:lower:]')" == verify-ca ]] \
    && [[ -z "$(db_url_query_param "$1" sslrootcert)" ]]
}

# The Server's production database-TLS rule, said in shell,
# for one connection string. Prints the gap, a headline and remedy lines
# indented four spaces, or nothing when the string declares verified TLS.
# missing_prod_config asks it of compose/.env; restore.sh asks it of the URLs
# it is handed, before it stops or drops anything.
#
# Usage: gap="$(db_url_ssl_gap "$url" [VARIABLE_NAME])"   (the name the text uses, default DATABASE_URL)
db_url_ssl_gap() {
  local db_url="$1" name="${2:-DATABASE_URL}" sslmode libpq_compat sslrootcert
  # The value of sslmode decides, not its presence. `disable` and `allow`
  # permit plaintext, `prefer` falls back to it, and `no-verify` sets
  # rejectUnauthorized: false, so the session is encrypted to whoever
  # answered. The config loader accepts require, verify-ca and verify-full
  # and refuses the rest, so a presence test here passes strings the Server
  # then refuses at boot, after the install has written the .env and pulled
  # the images.
  #
  # This is the Server's own rule said in shell, and the two have to keep
  # answering the same way: the whole point of asking here is to say it before
  # the pull rather than after. There is no portable URL parser in shell, so
  # the query string is read by hand below. Anything the two readers cannot
  # agree on lands on the strict side, because a gap reported here costs an
  # operator a re-run and a gap missed here costs them a container that will
  # not boot.
  #
  # Parsed by hand rather than with a URL reader, because there is no portable
  # one in shell. A DSN with no query string, or one whose password carries a
  # raw `?`, yields no parameters and is reported as unverified. That is the
  # direction to be wrong in, and it is the same answer the config loader
  # gives a connection string it cannot parse.
  # `tail -1`, not `head -1`, and that is load-bearing. A repeated parameter
  # is legal in a query string and the pg driver resolves it to the LAST
  # occurrence, so reading the first makes
  # `?sslmode=require&sslmode=disable` pass a gate the driver then answers
  # with a plaintext connection. Reading the last is what the connection
  # actually does.
  sslmode="$(db_url_query_param "$db_url" sslmode | tr '[:upper:]' '[:lower:]')"
  libpq_compat="$(db_url_query_param "$db_url" uselibpqcompat | tr '[:upper:]' '[:lower:]')"
  sslrootcert="$(db_url_query_param "$db_url" sslrootcert)"

  if [[ -z "$sslmode" ]]; then
    echo "${name} has no sslmode= and ALLOW_DB_WITHOUT_SSL is not true."
    echo "    a managed database wants sslmode=verify-full with sslrootcert=<CA bundle path>,"
    echo "    which is the only mode that checks the certificate names the host you dialled."
    echo "    sslmode=require is the floor. Or set ALLOW_DB_WITHOUT_SSL=true (not recommended)."
  elif [[ "$sslmode" != "require" && "$sslmode" != "verify-ca" && "$sslmode" != "verify-full" ]]; then
    echo "${name} sets sslmode=${sslmode}, which is not a verified TLS connection."
    echo "    disable and allow permit plaintext, prefer falls back to it, and no-verify encrypts"
    echo "    to whoever answered. The Server accepts require, verify-ca and verify-full only."
    echo "    a managed database wants sslmode=verify-full with sslrootcert=<CA bundle path>."
  elif [[ "$libpq_compat" == "true" && "$sslmode" == "require" && -z "$sslrootcert" ]]; then
    echo "${name} combines uselibpqcompat=true with sslmode=require and no sslrootcert."
    echo "    under libpq semantics that encrypts the connection without verifying the certificate."
    echo "    add sslrootcert=<CA bundle path>, raise it to sslmode=verify-full, or drop uselibpqcompat=true."
  elif [[ "$libpq_compat" == "true" && "$sslmode" == "verify-ca" && -z "$sslrootcert" ]]; then
    echo "${name} combines uselibpqcompat=true with sslmode=verify-ca and no sslrootcert."
    echo "    pg-connection-string refuses that combination outright and throws at connect, so the"
    echo "    Server would start and then fail every query."
    echo "    add sslrootcert=<CA bundle path>, raise it to sslmode=verify-full, or drop uselibpqcompat=true."
  fi
}

# Sort `X.Y.Z` versions low to high on stdin, so `| tail -1` is the newest.
#
# Field-wise numeric sort, not `sort -V`: -V is a GNU extension and BSD sort
# (macOS) errors out on it, which would leave version resolution returning
# nothing at all. Both call sites filter to bare numeric triples first, so the
# two orderings are identical, including 1.9.0 < 1.10.0 (which a plain lexical
# sort gets backwards). A prerelease suffix would need -V semantics, so keep
# the `^[0-9]+\.[0-9]+\.[0-9]+$` filter ahead of this.
sort_semver() {
  sort -t. -k1,1n -k2,2n -k3,3n
}

# Read the private key out of `generate-signing-key.js` output.
#
# POSIX sed, not `grep -oP`: PCRE lookbehind is a GNU extension and macOS ships
# BSD grep, which fails the whole pipeline with "invalid option -- P". macOS is
# a supported install platform, so nothing here may depend on GNU-only tools.
# Anchored at line start, because the value is what the generator prints there
# and a mention of the name in the NOTE below it must not match.
parse_signing_key() {
  sed -n 's/^VAULT_SIGNING_KEY=\([^[:space:]][^[:space:]]*\).*/\1/p' | head -1
}

# The algorithm of a base64 PKCS#8 private key, from the OID in its
# AlgorithmIdentifier: Ed25519 06 03 2b 65 70, P-256 06 08 2a 86 48 ce 3d 03
# 01 07, P-384 06 05 2b 81 04 00 22, ML-DSA-65 and ML-DSA-87 06 09 60 86 48 01
# 65 03 04 03 12 and 13. Prints ed25519, es256, es384, ml-dsa-65 or ml-dsa-87;
# prints nothing for an empty value or one that is not a key it knows.
vault_key_algorithm_of() {
  local hex
  [[ -n "$1" ]] || return 0
  hex="$(printf '%s' "$1" | base64 --decode 2>/dev/null | od -An -tx1 | tr -d ' \n' || true)"
  case "$hex" in
    *06032b6570*) echo ed25519 ;;
    *06082a8648ce3d030107*) echo es256 ;;
    *06052b81040022*) echo es384 ;;
    *0609608648016503040312*) echo ml-dsa-65 ;;
    *0609608648016503040313*) echo ml-dsa-87 ;;
  esac
  return 0
}

# Read the pin (sha256:<hex> of the public key's SPKI) out of the same output.
# It is what an auditor holds out of band to verify this install's key
# statements from; printed at install time because this is when the key is
# minted.
parse_signing_key_pin() {
  sed -n 's/^Pin: \(sha256:[0-9a-f]\{64\}\).*/\1/p' | head -1
}

# --- External database: credentials, and a client old enough to refuse ---

# Percent-decode one URI component.
urldecode() {
  local s="${1//+/ }"
  case "$s" in
    *%*) printf '%b' "${s//%/\\x}" ;;
    *)   printf '%s' "$s" ;;
  esac
}

# Decompose a postgres:// URL into the PG* environment variables libpq reads,
# and export them.
#
# No psql/pg_dump/pg_restore call takes the URL as an argument: that puts the
# password in the process's argv, where `ps` and /proc show it to every local
# user on the box. Backups run on a schedule, and the external-database branch
# is the one whose URL holds a real managed-database password, so an argv URL
# re-exposes it on every run.
#
# It also makes `-d` mean what it reads as. `psql URL -d postgres` does not
# connect to the maintenance database on that server: psql takes positionals as
# [dbname [username]], so with -d supplying the dbname the URL is consumed as a
# *username* and host, port and password fall back to libpq defaults. With the
# connection in the environment, `-d postgres` selects that database.
#
# The variable naming the connection a session-holding client takes on an
# external database: DATABASE_URL_MIGRATE, then DATABASE_URL_DIRECT, then
# DATABASE_URL, the precedence the migration takes in docker-compose.yml and
# the chart. pg_dump and pg_restore hold one session for the whole run (a
# snapshot, SET, locks), which a transaction-mode pooler in front of
# DATABASE_URL does not keep; the owner role in DATABASE_URL_MIGRATE also reads
# every schema, pgboss included. Prints the variable's name, not its value, so
# a message can name it without printing the password.
#
# Usage: var="$(session_database_url_var)"; url="${!var}"
session_database_url_var() {
  if [[ -n "${DATABASE_URL_MIGRATE:-}" ]]; then
    echo DATABASE_URL_MIGRATE
  elif [[ -n "${DATABASE_URL_DIRECT:-}" ]]; then
    echo DATABASE_URL_DIRECT
  else
    echo DATABASE_URL
  fi
}

# Usage: pg_env_from_url "$DATABASE_URL"   (exports; call in a subshell to scope)
pg_env_from_url() {
  local url="$1"
  [[ "$url" == postgres://* || "$url" == postgresql://* ]] \
    || { echo "Not a postgres URL: ${url%%://*}://..." >&2; return 1; }

  local rest="${url#*://}" query="" userinfo="" hostport="" db=""
  case "$rest" in *\?*) query="${rest#*\?}"; rest="${rest%%\?*}" ;; esac
  # Split on the LAST @: a password may legally contain ':' but an unencoded
  # '@' is not legal in userinfo, so the last one is the delimiter.
  case "$rest" in *@*) userinfo="${rest%@*}"; rest="${rest##*@}" ;; esac
  hostport="${rest%%/*}"
  case "$rest" in */*) db="${rest#*/}" ;; esac

  local user="${userinfo%%:*}" pass=""
  case "$userinfo" in *:*) pass="${userinfo#*:}" ;; esac

  local host="${hostport%%:*}" port=""
  case "$hostport" in *:*) port="${hostport##*:}" ;; esac

  PGHOST="$(urldecode "${host:-localhost}")"
  export PGHOST
  [[ -n "$port" ]] && export PGPORT="$port"
  if [[ -n "$user" ]]; then PGUSER="$(urldecode "$user")"; export PGUSER; fi
  if [[ -n "$pass" ]]; then PGPASSWORD="$(urldecode "$pass")"; export PGPASSWORD; fi
  if [[ -n "$db" ]]; then PGDATABASE="$(urldecode "$db")"; export PGDATABASE; fi

  # The two query parameters a managed database actually needs. Anything else
  # in the query string is left behind rather than guessed at.
  local param
  for param in sslmode sslrootcert; do
    case "&${query}" in
      *"&${param}="*|*"?${param}="*)
        local value="${query##*"${param}"=}"
        value="${value%%&*}"
        case "$param" in
          sslmode)     PGSSLMODE="$(urldecode "$value")"; export PGSSLMODE ;;
          sslrootcert) PGSSLROOTCERT="$(urldecode "$value")"; export PGSSLROOTCERT ;;
        esac
        ;;
    esac
  done
}

# The CA path the containers receive: an exported NODE_EXTRA_CA_CERTS wins (it
# is what compose substitutes), then compose/.env.
node_extra_ca_certs_value() {
  if [[ -n "${NODE_EXTRA_CA_CERTS:-}" ]]; then
    printf '%s' "$NODE_EXTRA_CA_CERTS"
  else
    get_env_value NODE_EXTRA_CA_CERTS "${COMPOSE_DIR}/.env"
  fi
}

# The file on THIS host behind a CA path. NODE_EXTRA_CA_CERTS names a path inside
# the containers, so the file is looked for where the containers get it first:
# the host side of a bind mount in the operator's compose override file whose
# target is that path (`./db-ca.pem:/certs/ca.pem:ro`), which the containers
# read whatever a host file at the same path holds. Then, unless $2 is
# `mounted`, where an operator puts it: the path itself (a relative one against
# the current directory, then compose/).
# Prints the absolute host path and returns 0, or returns 1.
ca_host_path() {
  local path="$1" only="${2:-}" cand override line src target
  [[ -n "$path" ]] || return 1
  override="$(compose_override_file)"
  if [[ -n "$override" ]]; then
    while IFS= read -r line; do
      line="${line#"${line%%[![:space:]]*}"}"
      [[ "$line" == -* ]] || continue
      line="${line#-}"
      line="${line#"${line%%[![:space:]]*}"}"
      line="${line%%#*}"
      line="${line%"${line##*[![:space:]]}"}"
      line="${line#[\"\']}"
      line="${line%[\"\']}"
      src="${line%%:*}"
      target="${line#*:}"
      target="${target%%:*}"
      [[ "$target" == "$path" && -n "$src" ]] || continue
      [[ "$src" == /* ]] || src="${COMPOSE_DIR}/${src}"
      if [[ -f "$src" && -r "$src" ]]; then
        printf '%s/%s' "$(cd "$(dirname "$src")" && pwd)" "$(basename "$src")"
        return 0
      fi
    done < "${COMPOSE_DIR}/${override}"
  fi
  [[ "$only" == mounted ]] && return 1
  cand="$path"
  [[ -f "$cand" && -r "$cand" ]] || { [[ "$path" != /* ]] && cand="${COMPOSE_DIR}/${path}"; }
  if [[ -f "$cand" && -r "$cand" ]]; then
    printf '%s/%s' "$(CDPATH='' cd -- "$(dirname -- "$cand")" && pwd)" "$(basename "$cand")"
    return 0
  fi
  return 1
}

# The CA files, among the paths given, that a one-off container restoring into
# a cluster gets mounted at the same path: absolute, a readable file on this
# host, and free of the `:` and `,` a mount specification cannot carry. Prints
# each once, one per line; empty arguments are skipped.
container_ca_mounts() {
  local path seen=" "
  for path in "$@"; do
    [[ -n "$path" && "$path" == /* && "$path" != *[:,]* ]] || continue
    [[ -f "$path" && -r "$path" ]] || continue
    [[ "$seen" == *" ${path} "* ]] && continue
    seen="${seen}${path} "
    printf '%s\n' "$path"
  done
}

# Whether the external database a restore is about to replace holds AGLedger
# data, from the answers restore.sh's host probes gave: $1 is how many
# databases of that name exist (1 or 0), $2 the shape of the one that does
# (agledger, empty or other). Prints agledger or none.
previous_database_external() {
  if [[ "$1" == 1 && "$2" == agledger ]]; then echo agledger; else echo none; fi
}

# The same for the bundled database, from a psql probe of
# `to_regclass('public.records') IS NOT NULL`: $1 its exit code, $2 its output,
# $3 its stderr. Prints agledger, none, or unknown when the probe could not ask.
previous_database_bundled() {
  local rc="$1" out="$2" err="$3"
  if [[ "$rc" == 0 ]]; then
    case "$out" in
      t) echo agledger ;;
      f) echo none ;;
      *) echo unknown ;;
    esac
  elif [[ "$err" == *"database \""*"\" does not exist"* ]]; then
    echo none
  else
    echo unknown
  fi
}

# The cause and the fix for a failed revocation read, from its output in file
# $1: one line per cause it recognises, nothing for one it does not.
revocation_read_failure_hint() {
  local log="$1"
  if grep -qE 'sslrootcert|self[- ]signed|SELF_SIGNED|UNABLE_TO_VERIFY|unable to get (local )?issuer|certificate' "$log" 2>/dev/null; then
    echo "The read runs node in the Server image, which verifies the database's certificate against"
    echo "sslrootcert in the URL, or NODE_EXTRA_CA_CERTS and the CAs the image carries. psql on this host"
    echo "takes the CA from elsewhere, so the host steps passed. Name the CA with sslrootcert=<path> in"
    echo "the URL; restoring into a cluster, a file at that path on this host is mounted into the"
    echo "containers at the same path, or name one the image carries (/etc/ssl/certs/rds-global-bundle.pem)."
  fi
  if grep -q 'ENOENT' "$log" 2>/dev/null; then
    echo "A file the read names is not in its container: a path that exists only on this host. Restoring"
    echo "into a cluster, a CA at an absolute path on this host is mounted at the same path; otherwise"
    echo "name a path the image carries."
  fi
  if grep -qE 'password authentication failed|no pg_hba.conf entry|role "[^"]*" does not exist' "$log" 2>/dev/null; then
    echo "The database refused the role the read connects as: the one in DATABASE_URL_MIGRATE when that is"
    echo "set, else the one in DATABASE_URL (the owner on the bundled database). Check its password and that"
    echo "it may log in."
  fi
}

# The `docker run` arguments that give a throwaway container the CA setting the
# Server containers have: NODE_EXTRA_CA_CERTS at the container path, and, when
# the compose override mounts a file there, a read-only mount of that file. A
# host file at the same path is not mounted, since the Server containers do not
# see one: without an override mount they read the path inside the image (the
# RDS bundle). Prints one argument per line; nothing when no CA is set.
node_ca_docker_args() {
  local path host
  path="$(node_extra_ca_certs_value)"
  [[ -n "$path" ]] || return 0
  printf '%s\n' -e "NODE_EXTRA_CA_CERTS=${path}"
  if [[ "$path" == /* ]] && host="$(ca_host_path "$path" mounted)"; then
    printf '%s\n' --mount "type=bind,source=${host},target=${path},readonly"
  fi
}

# The CA a verified connection needs, resolved the way the Server resolves it.
#
# `pg_env_from_url` carries sslmode and sslrootcert out of the URL, and that is
# all a URL says. The Server verifies a managed database against
# NODE_EXTRA_CA_CERTS (the RDS bundle its image carries, or a CA mounted into
# the container), a path inside the container that a host psql or pg_dump does
# not have, and under sslmode=verify-ca or verify-full libpq refuses to connect
# without a root certificate. So the CA is found here the way the Helm backup
# Job's init container finds it: a path readable on this host is used as it
# is, and otherwise the file is copied out of the Server's image. Exports
# PGSSLROOTCERT. A no-op when the connection does not verify, or when nothing
# names a CA; a refusal when one is named and neither place has it.
#
# Usage: pg_env_root_cert   (after load_env and pg_env_from_url, before the
#                            first pg_client_run or pg_server_major)
pg_env_root_cert() {
  case "${PGSSLMODE:-}" in verify-ca|verify-full) ;; *) return 0 ;; esac
  local path="${PGSSLROOTCERT:-}" source="sslrootcert in the database URL in use"
  # libpq's own name for the OS trust store, not a file; nothing to resolve.
  [[ "$path" == "system" ]] && return 0
  if [[ -z "$path" ]]; then
    # The exported variable first: a Kubernetes host restoring through a
    # forwarded port has no compose/.env.
    path="$(node_extra_ca_certs_value)"
    if [[ -n "${NODE_EXTRA_CA_CERTS:-}" ]]; then
      source="NODE_EXTRA_CA_CERTS in the environment"
    else
      source="NODE_EXTRA_CA_CERTS in compose/.env"
    fi
  fi
  [[ -n "$path" ]] || return 0
  # Absolute, since the container fallback bind-mounts it at this path and
  # docker refuses a relative mount source.
  local host
  if host="$(ca_host_path "$path")"; then
    PGSSLROOTCERT="$host"; export PGSSLROOTCERT
    return 0
  fi
  # A fresh private file, never a name another user could have planted: the
  # connection trusts whatever this file says. Public key material only.
  # Callers remove it in their EXIT trap through pg_root_cert_cleanup.
  local copy image
  copy="$(mktemp "${TMPDIR:-/tmp}/agledger-db-ca.XXXXXX")"
  image="${AGLEDGER_IMAGE_PIN:-${AGLEDGER_IMAGE:-agledger/agledger}:${AGLEDGER_VERSION:-latest}}"
  if command -v docker >/dev/null 2>&1 \
     && docker run --rm --entrypoint cat "$image" "$path" > "$copy" 2>/dev/null \
     && [[ -s "$copy" ]]; then
    PGSSLROOTCERT="$copy"; export PGSSLROOTCERT
    PG_ROOT_CERT_COPY="$copy"
    info "Database CA ${path} (${source}) is not on this host; using the copy in ${image}." >&2
    return 0
  fi
  rm -f "$copy"
  local tried="the current directory ${PWD}"
  [[ "$path" == /* ]] || tried="${tried} and ${COMPOSE_DIR}"
  fatal "DATABASE_URL asks for sslmode=${PGSSLMODE}, and the CA it names, ${path} (${source}), is not readable on this host (looked in ${tried}, and in the bind mounts of the compose override file) and is not in ${image}.
  psql and pg_dump refuse a verified connection with no root certificate. Name the CA file on this host with sslrootcert=<host path> in DATABASE_URL (for a CA mounted into the containers, the host side of that mount), put the file at that path on this host, or name a path the Server image carries (the AWS RDS / Aurora bundle is at /etc/ssl/certs/rds-global-bundle.pem)." >&2
}

# Removes the CA copy pg_env_root_cert took out of the image, if it took one.
PG_ROOT_CERT_COPY=""
pg_root_cert_cleanup() {
  [[ -n "${PG_ROOT_CERT_COPY:-}" ]] && rm -f "$PG_ROOT_CERT_COPY"
  return 0
}

# The `docker run` arguments that hand a container client the verified
# connection: the libpq variables by name, and the CA file mounted at the
# path PGSSLROOTCERT names, since the variable alone points inside a container
# that does not have it. `--mount` rather than `-v`: a path with a colon in it
# is a mount spec `-v` cannot parse. Prints one argument per line.
pg_client_docker_env_args() {
  printf '%s\n' -e PGHOST -e PGPORT -e PGUSER -e PGPASSWORD -e PGDATABASE -e PGSSLMODE
  if [[ -n "${PGSSLROOTCERT:-}" && "${PGSSLROOTCERT}" != "system" && -r "${PGSSLROOTCERT}" ]]; then
    printf '%s\n' -e PGSSLROOTCERT --mount "type=bind,source=${PGSSLROOTCERT},target=${PGSSLROOTCERT},readonly"
  fi
}

# psql used only to ASK the server its version. Unlike pg_dump/pg_restore,
# psql does not refuse a version it does not match, so any recent one answers
# and this needs no host client installed. Same image the bundled database
# uses, so nothing new is pinned.
PG_QUERY_IMAGE="${PG_QUERY_IMAGE:-${PG_CLIENT_IMAGE_REPO:-postgres}:18-alpine}"

# Major version of the server the PG* environment points at, or nothing.
pg_server_major() {
  local num=""
  if command -v psql >/dev/null 2>&1; then
    num="$(psql -tAc 'SHOW server_version_num' 2>/dev/null | tr -d '[:space:]')"
  elif command -v docker >/dev/null 2>&1; then
    local net=()
    case "${PGHOST:-}" in localhost|127.0.0.1|::1|"") net=(--network host) ;; esac
    local env_args=() env_arg
    # Read loop rather than `mapfile`, which bash 3.2 (macOS) does not have.
    while IFS= read -r env_arg; do env_args+=("${env_arg}"); done < <(pg_client_docker_env_args)
    num="$(docker run --rm "${env_args[@]}" \
      ${net[@]+"${net[@]}"} "$PG_QUERY_IMAGE" psql -tAc 'SHOW server_version_num' 2>/dev/null | tr -d '[:space:]')"
  fi
  [[ "$num" =~ ^[0-9]+$ ]] || return 1
  echo $(( num / 10000 ))
}

# Major version of a local client binary (pg_dump, psql, pg_restore).
pg_client_major() {
  local out
  out="$("$1" --version 2>/dev/null)" || return 1
  # "pg_dump (PostgreSQL) 16.14 (Ubuntu 16.14-0ubuntu0.24.04.1)" -> 16.
  # The first number in the line is the version on every packaging of these
  # tools; the distro suffix that follows also carries digits, so take the
  # first match rather than the last.
  [[ "$out" =~ ([0-9]+) ]] || return 1
  echo "${BASH_REMATCH[1]}"
}

# Run a pg client tool against the external database with a version that the
# server will accept.
#
# pg_dump refuses to dump a server newer than itself, and the host client is
# routinely older than the server: this product ships PostgreSQL 18 and is
# validated against Aurora 18, while Ubuntu 24.04 (a platform install.sh
# recognises by name in its own preflight) carries client 16 in the default
# repos. Without this, the default outcome on a supported host is no backup
# at all.
#
# Prefer the host binary when it is new enough. Otherwise run the matching
# client from a container, which needs no new pin because the version comes
# from the server itself. Credentials pass as environment names only, never as
# arguments.
#
# Usage: pg_client_run pg_dump -Fc          (stdout is the tool's stdout)
pg_client_run() {
  local tool="$1"; shift
  local server_major client_major
  server_major="$(pg_server_major || true)"
  client_major="$(command -v "$tool" >/dev/null 2>&1 && pg_client_major "$tool" || true)"

  if [[ -n "$client_major" && ( -z "$server_major" || "$client_major" -ge "$server_major" ) ]]; then
    "$tool" "$@"
    return
  fi

  if [[ -z "$server_major" ]]; then
    fatal "Cannot reach the database to check its version, and no ${tool} is installed. Check DATABASE_URL and network reachability." >&2
  fi

  # Every notice this function emits goes to stderr, without exception. Its
  # stdout is the tool's stdout and callers redirect it into the artifact
  # (`pg_client_run pg_dump -Fc > db.dump`), so a status line written to stdout
  # is not a status line: it is 118 bytes in front of PGDMP, and the dump it
  # prefixes is unreadable by pg_restore while the backup still reports success.
  if [[ -n "$client_major" ]]; then
    info "Host ${tool} is ${client_major}; the server is ${server_major}. Using a matching client from a container." >&2
  else
    info "No ${tool} on this host. Using a PostgreSQL ${server_major} client from a container." >&2
  fi

  command -v docker >/dev/null 2>&1 || fatal >&2 \
    "Need a PostgreSQL ${server_major} ${tool} and this host has $([[ -n "$client_major" ]] && echo "only ${client_major}" || echo "none"), with no docker to fall back on.
  Install matching client tools, e.g. on Debian/Ubuntu:
    sudo install -d /usr/share/postgresql-common/pgdg
    sudo curl -o /usr/share/postgresql-common/pgdg/apt.postgresql.org.asc https://www.postgresql.org/media/keys/ACCC4CF8.asc
    echo \"deb [signed-by=/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc] https://apt.postgresql.org/pub/repos/apt \$(lsb_release -cs)-pgdg main\" | sudo tee /etc/apt/sources.list.d/pgdg.list
    sudo apt-get update && sudo apt-get install -y postgresql-client-${server_major}"

  # A host-local database is not reachable from inside a container's own
  # network namespace, so join the host's. (Linux; on macOS set PGHOST to
  # host.docker.internal instead.)
  local net=()
  case "$PGHOST" in
    localhost|127.0.0.1|::1|"") net=(--network host) ;;
  esac

  local env_args=() env_arg
  # Read loop rather than `mapfile`, which bash 3.2 (macOS) does not have.
  while IFS= read -r env_arg; do env_args+=("${env_arg}"); done < <(pg_client_docker_env_args)
  docker run --rm -i "${env_args[@]}" \
    ${net[@]+"${net[@]}"} "${PG_CLIENT_IMAGE_REPO:-postgres}:${server_major}-alpine" "$tool" "$@"
}

# Is this file a PostgreSQL custom-format archive?
#
# A backup that cannot be read is worth nothing, and the two ways this file has
# been wrong are both silent: a status line written ahead of the archive (the
# dump body is intact and pg_restore refuses the whole file), and a dump that
# produced no bytes at all. Both leave a plausible-looking tarball behind and
# both are only discovered by the restore, which by then has already dropped
# the database.
#
# `PGDMP` is the magic at offset 0 of every custom-format archive, so this needs
# no client, no server and no container, and it names WHICH way the file is
# wrong. Callers pair it with the deeper check they can afford.
#
# Usage: pg_dump_magic_ok /path/to/db.dump
pg_dump_magic_ok() {
  local file="$1"
  [[ -s "$file" ]] || return 1
  [[ "$(head -c 5 "$file" 2>/dev/null)" == "PGDMP" ]]
}

# Which physical database a backup is taken from: the cluster's system
# identifier (written once by initdb) and the database's OID in that cluster,
# as `<sysid>:<oid>`. restore.sh reads it through every database URL an
# install sets and refuses before the drop when two of them answer
# differently. backup.sh records it as database_token in
# backup-metadata, and restore.sh carries revocations across out of a database
# that answers with the same value, or one whose latest restore marker names
# this backup (a restore that completed from it). A database restore.sh created
# is a new database with a new OID, and another host's cluster has its own
# system identifier, so a fresh host, a standby restored from an earlier backup
# and a re-run after a restore that failed before its marker all answer
# differently, although their rows descend from the same install. A physical copy (a storage
# snapshot, a provider point-in-time restore, a clone, a copied data volume)
# keeps both values, so the archive also records next_xid (next_xid_sql), and a
# database whose next transaction id is still before it is a copy taken before
# the backup. The same SQL is in the chart's backup Job and in
# post-restore.js --export-revocations, character for character.
database_token_sql() {
  printf '%s\n' "SELECT (pg_control_system()).system_identifier::text || ':' || oid::text FROM pg_database WHERE datname = current_database()"
}

# The cluster's next transaction id (64-bit, so it carries its epoch and does
# not wrap), taken once the dump has finished. It only moves forward on one
# cluster, so the database the backup was dumped from is at or past it from
# then on, and a physical copy taken before it is still behind. Every server
# reports it, whatever its wal_level.
next_xid_sql() {
  printf '%s\n' "SELECT pg_snapshot_xmax(pg_current_snapshot())::text"
}

# Whether $1 has the shape next_xid_sql answers with: decimal digits with no
# leading zero, since xid8 input reads a leading 0 as octal.
is_next_xid() {
  [[ "${1:-}" =~ ^(0|[1-9][0-9]*)$ ]]
}

# Whether $1 has the shape of the wal_lsn (pg_current_wal_lsn) an archive
# written before next_xid was recorded carries in its place.
is_wal_lsn() {
  [[ "${1:-}" =~ ^[0-9A-F]+/[0-9A-F]+$ ]]
}

# The statement a backup runs once its archive is stored, recording it in
# system_identity where the Server reads it (GET /v1/admin/system-health
# backup, agledger_backup_last_completed_timestamp_seconds). $1 is the
# archive's created_at, $2 its size in bytes, $3 the path that took it
# (compose, helm_cronjob or helm_pre_upgrade). The completion instant is the
# database's clock at the write. It answers `recorded` when the row took it.
# An argument of the wrong shape is written as NULL rather than interpolated.
backup_record_sql() {
  local started="NULL" bytes="NULL" source="${3:-}"
  [[ "${1:-}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] && started="'$1'::timestamptz"
  [[ "${2:-}" =~ ^[0-9]+$ ]] && bytes="$2"
  [[ "${source}" =~ ^(compose|helm_cronjob|helm_pre_upgrade)$ ]] || return 1
  printf '%s\n' "UPDATE system_identity SET last_backup_completed_at = now(), last_backup_started_at = ${started}, last_backup_bytes = ${bytes}, last_backup_source = '${source}' WHERE id = 1 RETURNING 'recorded'"
}

# The psql flags the record write runs with. -q keeps the command tag
# (`UPDATE 1`) off stdout, so stdout holds the RETURNING value alone.
# shellcheck disable=SC2034  # read by backup.sh, which sources this file
BACKUP_RECORD_PSQL_FLAGS=(-q -v ON_ERROR_STOP=1 -At -c)

# Whether $1, the stdout of the record write, says the row took it. Only
# stdout: a notice on stderr is not part of the answer.
backup_record_written() {
  [[ "${1:-}" == "recorded" ]]
}

# Whether $1 has the shape database_token_sql answers with.
is_database_token() {
  [[ "${1:-}" =~ ^[0-9]+:[0-9]+$ ]]
}

# What is in front of the archive, for an operator who has to act on it.
# Prints the first line, truncated; empty when the file is empty.
pg_dump_prefix_hint() {
  head -c 200 "$1" 2>/dev/null | head -1 | tr -d '\0'
}

# --- The audit-chain event trigger ---
#
# The baseline schema installs `agledger_block_audit_drop`, an sql_drop event
# trigger that is layer 2 of the tamper model, the DDL guard: it blocks in-band
# DROP of `audit_vault`, its partitions, the four `org_admin_read*` tables and
# `vault_signing_keys`. CREATE EVENT TRIGGER is superuser-only, and
# a managed database hands you an owner role with CREATEDB and not that, which
# is the default shape on Aurora, RDS, Cloud SQL and Azure Database. So every
# script that rebuilds this schema has to ask the question BEFORE it does
# anything it cannot take back.
#
# One predicate, one verdict, one remedy, shared by install.sh (which asks
# before it installs) and restore.sh (which asks before it drops the database).
# They were separate and only install.sh asked, so a restore discovered it from
# inside pg_restore, with the database already dropped.

# The privilege probe, for the CONNECTED role: superuser, or a member of the
# superuser-equivalent role each managed provider substitutes for it.
#
# A bare boolean EXPRESSION, deliberately: no leading SELECT, no trailing
# semicolon. The two callers need it in different positions, and a fragment is
# the only form that composes into both. restore.sh wraps it in a SELECT of its
# own and feeds that to `psql -tA`, which answers `t`/`f`; install.sh drops it
# into a select list that already opened with `SELECT current_user AS who,` and
# reads the column through node. Shipping the SELECT inside the variable made
# install.sh's query `SELECT current_user AS who, SELECT COALESCE(...)`, which
# is a syntax error, and because the probe's failure is swallowed by `|| true`
# the gate degraded from a refusal to a warning on every external install.
# audit_event_trigger_probe_sql() is the standalone form; use it rather than
# prepending SELECT by hand.
# shellcheck disable=SC2034  # read by install.sh and restore.sh, which source this file
AUDIT_EVENT_TRIGGER_PREDICATE="COALESCE((SELECT rolsuper FROM pg_roles WHERE rolname = current_user), false)
    OR COALESCE((SELECT bool_or(pg_has_role(current_user, oid, 'MEMBER')) FROM pg_roles
                  WHERE rolname IN ('rds_superuser','cloudsqlsuperuser','azure_pg_admin')), false)"

# The standalone statement, for a caller that wants the answer on its own.
audit_event_trigger_probe_sql() {
  printf 'SELECT %s;\n' "${AUDIT_EVENT_TRIGGER_PREDICATE}"
}

# Classify a probe answer. Three verdicts, not two: "answered no" and "could not
# ask" are different, and only the first is worth refusing on. A probe that
# never ran (a connection reset during the failover a restore happens in, a
# role that cannot read pg_roles) must not read as permission granted, and
# must not read as permission denied either. Same reason the DB_PRESENT probe
# in restore.sh keeps its own failure separate from its answer.
#
# Takes the raw probe output, because the two producers spell it differently:
# psql -tA prints `t`/`f`, the node probe prints `PRIV=true`/`PRIV=false`.
#
# Usage: verdict=$(audit_event_trigger_verdict "$probe_output")   # ok|refuse|unknown
audit_event_trigger_verdict() {
  local out="$1"
  # Anchored to line start. Unanchored, a probe that failed while echoing its own query back
  # ("... WHERE PRIV=true ...") would read as a granted privilege, and on
  # restore.sh that answer drops a database.
  # A here-string, NOT `printf ... | grep -q`. Both callers run with
  # `set -o pipefail`, and `grep -q` exits on the first match: once the probe
  # output is bigger than a pipe buffer, printf's next write takes EPIPE, the
  # pipeline reports 141, and a real answer on line 1 reads as no-match. That
  # turns install.sh's `fatal` into a warn-and-continue on exactly the roles the
  # gate exists to stop. Measured: correct up to ~100 KB, wrong 10 times out of
  # 10 at 500 KB.
  if grep -q '^PRIV=true' <<<"$out"; then echo ok; return 0; fi
  if grep -q '^PRIV=false' <<<"$out"; then echo refuse; return 0; fi
  out="$(printf '%s' "$out" | tr -d '[:space:]')"
  case "$out" in
    t|true|TRUE)   echo ok ;;
    f|false|FALSE) echo refuse ;;
    *)             echo unknown ;;
  esac
}

# The remedy, one copy. Printed with no logger prefix so each caller can pipe it
# through its own (install.sh has `error`, restore.sh has `log`).
audit_event_trigger_remedy() {
  local role="${1:-<migrate role>}"
  cat <<REMEDY
The schema installs 'agledger_block_audit_drop', which protects the audit chain, and
CREATE EVENT TRIGGER is superuser-only. Grant by provider:
  Amazon RDS / Aurora   GRANT rds_superuser TO ${role};
  Google Cloud SQL      GRANT cloudsqlsuperuser TO ${role};
  Azure Database        GRANT azure_pg_admin TO ${role};
  Self-managed          ALTER ROLE ${role} SUPERUSER;   (or run migrations as one)
REMEDY
}

# Is the trigger actually on the database? Asked AFTER a restore, because
# pg_restore does not stop on a statement it cannot run: a refused CREATE EVENT
# TRIGGER is reported among its own "errors ignored on restore" and the rows all
# land anyway. That is the one outcome where the data looks complete and a layer
# of the tamper model is missing, and nothing outside pg_restore's stderr said so.
# shellcheck disable=SC2034  # read by install.sh and restore.sh, which source this file
AUDIT_EVENT_TRIGGER_PRESENT_SQL="SELECT count(*) FROM pg_event_trigger WHERE evtname = 'agledger_block_audit_drop';"

# The DDL that puts it back, and the whole repair: the function it calls is an
# ordinary function that a non-superuser restores fine, so only the trigger
# itself is ever the missing half.
# shellcheck disable=SC2034  # read by install.sh and restore.sh, which source this file
AUDIT_EVENT_TRIGGER_DDL="CREATE EVENT TRIGGER agledger_block_audit_drop ON sql_drop
   EXECUTE FUNCTION public.agledger_block_audit_drop();"

# --- Host ports ---

# Resolve the host side of a published port: an exported variable wins, then a
# value an earlier install persisted into .env, then the stock default. Same
# precedence COMPOSE_PROJECT_NAME follows, so a re-run without the variable
# keeps the ports the install actually came up on.
# Usage: PORT=$(resolve_host_port AGLEDGER_HOST_PORT 3001)
resolve_host_port() {
  local key="$1" default="$2" persisted
  if [[ -n "${!key:-}" ]]; then
    printf '%s' "${!key}"
    return
  fi
  persisted="$(get_env_value "$key" "${COMPOSE_DIR}/.env")"
  printf '%s' "${persisted:-$default}"
}

# True when a host port has to be written into the env file for .env to agree
# with the port this run actually published. Compose interpolates these out of
# .env, so a stale value sends the next bare `docker compose up -d` (or
# upgrade.sh, or support-bundle.sh) to a different port than the install serves.
#
# Writing back the DEFAULT matters as much as writing a non-default: moving a
# stack from 3011 back to 3001 leaves a persisted 3011 behind otherwise, and an
# exported value only wins for the run that exports it. The one case that needs
# no write is nothing recorded and the default in force, so a stock install
# keeps the commented-out .env.example lines that document the knob.
# Usage: if host_port_needs_persisting KEY VALUE DEFAULT FILE; then ...
host_port_needs_persisting() {
  local key="$1" value="$2" default="$3" file="$4" existing
  existing=$(get_env_value "$key" "$file")
  [[ "$existing" == "$value" ]] && return 1
  [[ -z "$existing" && "$value" == "$default" ]] && return 1
  return 0
}

# True when the value is a usable TCP port. Rejects 0 (compose reads it as
# "pick any free port", which would publish the API somewhere the summary URL
# does not name) and anything non-numeric.
valid_host_port() {
  [[ "$1" =~ ^[0-9]+$ ]] && (( $1 >= 1 && $1 <= 65535 ))
}

# True when something on this host answers on 127.0.0.1:PORT. Uses bash's own
# /dev/tcp so the installer takes no dependency on lsof/ss/netstat, which are
# absent from plenty of minimal hosts.
#
# Best-effort, and deliberately so. It catches loopback binds and 0.0.0.0 binds
# (which answer on loopback too), which covers the API and Postgres mappings,
# both loopback-only. It does NOT catch a listener bound to a single
# non-loopback address, so a monitoring port held on e.g. 192.168.1.5 still
# reaches the daemon as "port is already allocated". Probing every interface
# would mean parsing `ip`/`ifconfig` output across Linux and macOS for a case
# this check exists only to make friendlier, not to guarantee.
host_port_in_use() {
  local port="$1"
  # A host that drops loopback connections instead of refusing them (WSL2 behind
  # a relay) holds a connect for minutes, so the probe is bounded to 2 seconds
  # where `timeout` exists. Without it (stock macOS) the bare probe is all there
  # is. A timed-out probe exits non-zero, which reads as "nothing answers".
  # The subshell owns the descriptor, so it is closed on return either way.
  if command -v timeout >/dev/null 2>&1; then
    # shellcheck disable=SC2016  # the child bash expands $1, not this one
    timeout 2 bash -c 'exec 3<>"/dev/tcp/127.0.0.1/$1"' _ "$port" 2>/dev/null
  else
    (exec 3<>"/dev/tcp/127.0.0.1/${port}") 2>/dev/null
  fi
}

# True when the port is held by a container of THIS compose project, i.e. by
# the stack we are about to reconcile rather than by a stranger. Re-running the
# installer against a live install is a supported path, so its own published
# ports must never read as a collision.
host_port_held_by_this_project() {
  local port="$1" project mapping hostspec lo hi
  project="$(compose_project_name)"
  # A published mapping renders as `127.0.0.1:3001->3000/tcp`, so the host port
  # is what sits between the last ':' and the '->'.
  #
  # docker COLLAPSES contiguous published ports into a single range entry,
  # `0.0.0.0:4317-4318->4317-4318/tcp`, so an anchored `:PORT->` match sees
  # singly-rendered ports only and misses every port inside a range. The
  # monitoring stack publishes such a range (the collector's OTLP pair, 4317 and
  # 4318), so the range branch below is what keeps a re-run of
  # `install.sh --with-monitoring` from reading its own ports as a collision.
  #
  # Entries with no `->` (an unpublished `8080/tcp`) fall through both branches
  # and match nothing, which is correct: they hold no host port.
  while IFS= read -r mapping; do
    [[ -z "$mapping" ]] && continue
    hostspec="${mapping%%->*}"   # 0.0.0.0:4317-4318   (or [::]:5000)
    hostspec="${hostspec##*:}"   # 4317-4318
    case "$hostspec" in
      *-*)
        lo="${hostspec%%-*}"
        hi="${hostspec##*-}"
        [[ "$lo" =~ ^[0-9]+$ && "$hi" =~ ^[0-9]+$ ]] || continue
        if (( port >= lo && port <= hi )); then return 0; fi
        ;;
      *)
        if [[ "$hostspec" == "$port" ]]; then return 0; fi
        ;;
    esac
  done < <(docker ps --filter "label=com.docker.compose.project=${project}" --format '{{.Ports}}' 2>/dev/null \
             | tr ',' '\n' | tr -d ' ')
  return 1
}

# The profile-gated services. Compose only acts on these when their profile is
# selected, which is what makes them invisible to a bare `up -d`.
MONITORING_SERVICES="otel-collector jaeger prometheus grafana"

# True when this project currently has a monitoring container running, i.e. the
# install was stood up with --with-monitoring whether or not .env says so.
#
# `install.sh` persists COMPOSE_PROFILES=monitoring so later compose
# commands keep the profile, but an install predating that has no such line.
# `upgrade.sh` then ran `up -d` with the profile unselected: compose left the
# monitoring containers running, untouched, on their old image and old port
# bindings, while reporting a successful upgrade. The containers themselves are
# the only honest answer to "is monitoring part of this install", so ask them.
#
# The listing is captured first and matched with a here-string, the way
# `audit_event_trigger_verdict` is and for the same reason: every caller runs
# with `set -o pipefail`, `grep -q` exits on the first match, and once the
# producer's output outgrows a pipe buffer its next write takes EPIPE and the
# pipeline reports failure. Here that reads as "monitoring is not running" on a
# host where it is, which silently skips the profile repair.
monitoring_containers_running() {
  local project services
  project="$(compose_project_name)"
  services="$(docker ps --filter "label=com.docker.compose.project=${project}" \
    --format '{{.Label "com.docker.compose.service"}}' 2>/dev/null || true)"
  [[ -n "$services" ]] || return 1
  grep -qxE "$(printf '%s' "$MONITORING_SERVICES" | tr ' ' '|')" <<< "$services"
}

# Ensure COMPOSE_PROFILES in $1 selects `monitoring`. Echoes `added` when it had
# to write, `present` when it was already there. Same upsert install.sh does, so
# an upgrade repairs the .env rather than special-casing this run.
ensure_monitoring_profile() {
  local file="$1" existing
  existing="$(get_env_value COMPOSE_PROFILES "$file")"
  if [[ ",${existing}," == *",monitoring,"* ]]; then
    echo present
    return
  fi
  upsert_env_var COMPOSE_PROFILES "${existing:+${existing},}monitoring" "$file"
  echo added
}

# --- Metrics scrape token fingerprint ---

# sha256 of stdin, hex, no algorithm prefix and no filename. Same three-way
# fallback as sha256_file below and for the same reason: GNU coreutils ships
# sha256sum, macOS ships shasum, a host with neither has openssl, and no host
# ships all three. Reads stdin so a secret never becomes a temp file or an
# argv entry.
sha256_stdin() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | cut -d' ' -f1
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 | cut -d' ' -f1
  elif command -v openssl >/dev/null 2>&1; then
    openssl dgst -sha256 -r | cut -d' ' -f1
  else
    return 1
  fi
}

# Keep METRICS_TOKEN_FINGERPRINT in $1 equal to a digest of the
# METRICS_AUTH_TOKEN beside it. Writes only on a mismatch, so a reconciled .env
# is left alone and ENV_RECONCILED stays false.
#
# This is what makes a changed token reach the bundled Prometheus. The token is
# projected into that container by a top-level `configs:` entry with inline
# `content:`, and two properties of that mechanism combine badly: the
# interpolated content is no part of the service definition Compose hashes, so
# `up -d` after the token changed prints `Running` and keeps the container; and
# Compose copies the content in at CREATE time, so `restart` does not replace it
# either, and the container carries no `.Mounts` entry for it, which is why
# restart_mounted_config_services cannot cover it the way it covers
# prometheus.yml. Only a recreate replaces the file. An install whose .env
# predated the /metrics gate therefore minted a token, recreated the API and
# worker (they carry `env_file:`), left Prometheus holding the placeholder, and
# reported success over a monitoring stack whose every scrape 401s.
#
# A label carrying this value is part of the service definition, so the mismatch
# moves the hash and Compose's OWN decision recreates prometheus, once. No
# `--force-recreate`: that flag recreates healthy containers on an idempotent
# re-run, which is the churn the install-preflight guard refuses outright.
#
# Unconditional rather than only when the caller minted the token, and that is
# the load-bearing half. An install already in the broken state has the token in
# .env, so nothing mints and a mint-keyed repair never fires; it would stay
# broken forever. Reconciling the fingerprint against whatever the token is now
# is what repairs it, and covers an operator who rotated the token by hand.
#
# The write alone is not the repair: compose applies it on the next `up -d` that
# selects the monitoring profile. install.sh and the upgrading path of upgrade.sh
# always reach one. Two paths write and then exit without one -- upgrade.sh when
# the stack already serves the target version, and `restore.sh --no-start` -- so
# each says so rather than reporting a clean run over a container that still
# holds the old token. prometheus_metrics_token_stale below is how they ask.
#
# The digest, not the token. `docker inspect` and `docker compose config` both
# print labels, and the secret has one place it is written.
sync_metrics_token_fingerprint() {
  local env_file="$1"
  local token current want
  # Same guard reconcile_env_file carries, and for the same reason: upsert_env_var
  # appends to a file it cannot read, so a wrong path here conjures a one-line
  # .env rather than failing.
  [[ -f "$env_file" ]] || return 0
  token="$(get_env_value METRICS_AUTH_TOKEN "$env_file")"
  current="$(get_env_value METRICS_TOKEN_FINGERPRINT "$env_file")"

  # No token: compose falls back to its placeholder content, and the matching
  # fingerprint is the one .env.example ships. Naming it rather than leaving the
  # key absent keeps the two in step, so that later minting the token is still
  # seen as a change.
  if [[ -z "$token" ]]; then
    want="none"
  elif ! want="$(printf '%s' "$token" | sha256_stdin)"; then
    # A host with no digest tool at all. The token still reaches the API and the
    # worker through env_file; only the Prometheus recreate is lost, and saying
    # so beats failing the install over a label.
    warn "Could not fingerprint METRICS_AUTH_TOKEN (no sha256 tool found)."
    warn "If the bundled Prometheus reports the agledger targets down, recreate it:"
    warn "  cd ${COMPOSE_DIR} && docker compose --profile monitoring up -d --force-recreate prometheus"
    return 0
  elif [[ -z "$want" ]]; then
    # A digest tool that exits 0 and prints nothing. Writing the empty string
    # here would latch permanently: compose resolves `${VAR:-none}` to the same
    # `none` it already had, and every later run reads back the same empty value
    # on both sides of the comparison and sees no mismatch to repair.
    warn "METRICS_AUTH_TOKEN fingerprint came back empty; leaving METRICS_TOKEN_FINGERPRINT alone."
    warn "If the bundled Prometheus reports the agledger targets down, recreate it:"
    warn "  cd ${COMPOSE_DIR} && docker compose --profile monitoring up -d --force-recreate prometheus"
    return 0
  else
    # Truncated because this is a change detector, not a commitment: the whole
    # digest buys nothing and a label is printed in a lot of places.
    want="${want:0:16}"
  fi

  [[ "$current" == "$want" ]] && return 0

  upsert_env_var METRICS_TOKEN_FINGERPRINT "$want" "$env_file"
  ENV_RECONCILED=true
  if [[ "$want" == "none" ]]; then
    info "Wrote METRICS_TOKEN_FINGERPRINT=none (no METRICS_AUTH_TOKEN is set)."
  else
    info "Wrote METRICS_TOKEN_FINGERPRINT so the bundled Prometheus picks up the /metrics token."
  fi
}

# True when a prometheus container is running and the metrics-token fingerprint
# it was CREATED with is not the one `.env` names now.
#
# The gap this closes: sync_metrics_token_fingerprint writes to `.env`, and
# compose applies that on the next `up -d`. A run that writes and then exits
# without one leaves the two disagreeing, and because the write latches, the
# NEXT run finds `.env` already correct, reconciles nothing, and would report a
# clean no-op over a Prometheus still 401ing every scrape. Reading the label off
# the running container asks the question that outlives the run that wrote it.
#
# The label, not the token: the container never holds the token, and this is the
# same value compose hashes, so it answers exactly "would `up -d` recreate this".
#
# Requires: build_compose_cmd has run, so COMPOSE is set.
prometheus_metrics_token_stale() {
  local env_file="$1"
  local want cid have
  want="$(get_env_value METRICS_TOKEN_FINGERPRINT "$env_file")"
  # Nothing to compare against: the reconcile did not run or could not digest.
  [[ -n "$want" ]] || return 1
  # `|| true` for the reason the other docker probes here carry one: a non-zero
  # docker must not take the caller down through `pipefail` with its message
  # already sent to /dev/null.
  cid="$(docker ps -q \
    --filter "label=com.docker.compose.project=$(compose_project_name)" \
    --filter "label=com.docker.compose.service=prometheus" \
    --filter "label=com.docker.compose.oneoff=False" 2>/dev/null | head -1 || true)"
  # Not running: whatever `up` creates next is created with the current value.
  [[ -n "$cid" ]] || return 1
  have="$(docker inspect --format \
    '{{index .Config.Labels "com.agledger.metrics-token-fingerprint"}}' \
    "$cid" 2>/dev/null || true)"
  # A container created while .env held no fingerprint reports empty. That IS
  # the stale case: it was created from a definition that could not carry the
  # token.
  [[ "$have" != "$want" ]]
}

# Repair the .env properties an install can be missing regardless of which
# version it is on. Sets ENV_RECONCILED=true when it wrote anything and
# MONITORING_ACTIVE to whether this host is running the monitoring stack.
#
# Shared by upgrade.sh and restore.sh because both start a stack out of a file
# they did not write. None of these gaps is a property of a version gap: a
# missing or stale COMPOSE_FILE line, an absent federation identity, an absent metrics
# scrape token and an unselected monitoring profile are properties of the .env,
# so an install already on the target version needs each repair as much as one
# that is behind, and a DR restore onto a host whose .env lacks them needs
# them before anything comes up rather than after.
#
# All of them are idempotent: each writes only when the value is absent or
# stale, so a re-run on a reconciled .env changes nothing and leaves
# ENV_RECONCILED false.
#
# build_overlay_list reads USES_BUNDLED_PG, so detect_db_mode runs before the
# comparison rather than being assumed; it is idempotent, and callers that run
# it themselves are unaffected.
reconcile_env_file() {
  local env_file="$1"
  # Both are this function's OUTPUT, read by upgrade.sh and restore.sh, which
  # source this file.
  # shellcheck disable=SC2034
  ENV_RECONCILED=false
  # shellcheck disable=SC2034
  MONITORING_ACTIVE=false
  # Repair, never create. upsert_env_var appends to a file it cannot read, so
  # without this a caller pointed at a checkout that was never installed would
  # get a two-line .env conjured out of nothing and every reader downstream
  # would treat it as an install.
  [[ -f "$env_file" ]] || return 0

  # Rewritten when absent OR stale, not absent-only: the list can carry the
  # operator's own override file, so adding or deleting that file changes the
  # correct value. A `.env` still naming the old list sends every manual
  # `docker compose` from compose/ to a different stack than the scripts bring
  # up, or, after a deletion, to a file that is not there. install.sh rewrites
  # this key on every run; upgrade.sh and restore.sh reach the same answer
  # through here.
  local current_compose_file
  current_compose_file="$(get_env_value COMPOSE_FILE "$env_file")"
  detect_db_mode
  ensure_compose_override_file
  build_overlay_list
  if [[ "$current_compose_file" != "$OVERLAY_LIST" ]]; then
    if [[ -z "$current_compose_file" ]]; then
      warn "COMPOSE_FILE not persisted in .env: manual 'docker compose' commands will drop overlays."
      warn "Auto-adding based on current deployment."
    fi
    upsert_env_var COMPOSE_FILE "${OVERLAY_LIST}" "$env_file"
    ENV_RECONCILED=true
    info "Set COMPOSE_FILE=${OVERLAY_LIST}"
  fi

  # --- Federation Identity ---
  # A .env install.sh did not write can carry no AGLEDGER_INSTANCE_ID, and a
  # Server without one has no identity a peer's handshake accepts.
  # `federation_hub_id_action` will not touch a Server that already has a usable
  # id, so this can never move an identity peers have stored: it only fills in
  # the absent case.
  local hub_id_action hub_id_value
  hub_id_action="$(federation_hub_id_action "$env_file")"
  case "$hub_id_action" in
    generate)
      if hub_id_value=$(generate_uuid); then
        upsert_env_var AGLEDGER_INSTANCE_ID "${hub_id_value}" "$env_file"
        ENV_RECONCILED=true
        info "Generated AGLEDGER_INSTANCE_ID (this Server's federation identity; it had none)"
      else
        warn "Could not generate AGLEDGER_INSTANCE_ID. Federation stays unavailable until one is set;"
        warn "GET /federation/v1/admin/instance names the variable and how to generate a value."
      fi
      ;;
  esac

  # --- Metrics scrape token ---
  # A .env with no METRICS_AUTH_TOKEN still sets NODE_ENV=production, so the
  # endpoint answers the API-key chain and
  # a Prometheus that holds no credential simply stops collecting, silently.
  # Never regenerated: a token already in .env is the one the running Prometheus
  # was configured with.
  local metrics_token_value
  if [[ -z "$(get_env_value METRICS_AUTH_TOKEN "$env_file")" ]]; then
    if metrics_token_value=$(openssl rand -hex 24); then
      upsert_env_var METRICS_AUTH_TOKEN "${metrics_token_value}" "$env_file"
      ENV_RECONCILED=true
      info "Generated METRICS_AUTH_TOKEN (bearer token for /metrics; it had none)"
    else
      warn "Could not generate METRICS_AUTH_TOKEN. /metrics answers the API-key chain under"
      warn "NODE_ENV=production, so a scrape holding no credential will report the target down."
    fi
  fi

  # Unconditional, and outside the mint branch above on purpose: an install
  # already holding a token Prometheus never saw mints nothing, so only a
  # reconcile against the current value repairs it.
  sync_metrics_token_fingerprint "$env_file"

  # --- Runtime role password ---
  # A bundled .env can carry none (one written by hand), and then its
  # API and worker fall back to POSTGRES_PASSWORD for agledger_app (see
  # docker-compose.postgres.yml). That already keeps them off the owner role;
  # a password of their own keeps the runtime credential from also being the
  # owner's.
  if [[ "$(app_role_password_action "$env_file" "${USES_BUNDLED_PG:-false}")" == "generate" ]]; then
    local app_role_password
    if app_role_password=$(openssl rand -hex 24); then
      upsert_env_var AGLEDGER_APP_ROLE_PASSWORD "${app_role_password}" "$env_file"
      ENV_RECONCILED=true
      info "Generated AGLEDGER_APP_ROLE_PASSWORD (the API and worker connect as agledger_app under it)"
    else
      warn "Could not generate AGLEDGER_APP_ROLE_PASSWORD. The API and worker keep connecting as"
      warn "agledger_app under POSTGRES_PASSWORD, which then opens both roles."
    fi
  fi

  # --- Monitoring Profile ---
  # Monitoring containers started by hand (`docker compose --profile monitoring
  # up`) run with nothing in .env that selects them. Every later compose
  # command, `up -d` included, then skips the profile:
  # the containers keep running on the OLD image with the OLD port bindings
  # while the run reports success. Repair the .env before anything else reads
  # it, so the profile also sticks for the operator's own later commands.
  if monitoring_containers_running; then
    # shellcheck disable=SC2034  # output; see the declaration above
    MONITORING_ACTIVE=true
    if [[ "$(ensure_monitoring_profile "$env_file")" == "added" ]]; then
      # shellcheck disable=SC2034  # output; see the declaration above
      ENV_RECONCILED=true
      info "Monitoring containers are running but COMPOSE_PROFILES did not select them."
      info "  Added COMPOSE_PROFILES=monitoring to .env so this run includes them."
    fi
  fi
}

# True when the API container answers its own readiness probe.
#
# The question is "is this stack actually serving", and `compose ps` answers
# neither half of it: a container can be up and not serving (an unhealthy one
# reports `running`, a config fail-fast crashloop reports `restarting`), which
# is exactly the state a failed `up -d --wait` leaves behind.
#
# /health/ready, not /health, and the same endpoint the compose healthcheck and
# the image HEALTHCHECK use. `/health` is a static 200 that opens no connection,
# so a container pointed at a database that is down, gone or refusing its
# credentials answers it: an upgrade whose restart failed on exactly that would
# read as "already serving" and be reported as nothing to do. The readiness
# handler runs SELECT 1 and answers 503 when it cannot.
#
# Requires: build_compose_cmd has run, so COMPOSE is set.
api_service_serving() {
  # NODE_OPTIONS cleared: it reaches every node process in the container and
  # this invocation overrides the image argv, so it carries neither
  # `--permission` nor `--allow-fs-read`. An operator who set the SIEM
  # file-sink grant in `.env` rather than on the worker service would fail this
  # probe at pre-execution with ERR_MISSING_OPTION, and a probe that cannot
  # start reads exactly like an API that is not serving.
  "${COMPOSE[@]}" exec -T -e NODE_OPTIONS= agledger-api /nodejs/bin/node -e \
    "fetch('http://localhost:3000/health/ready').then(r=>r.ok?process.exit(0):process.exit(1)).catch(()=>process.exit(1))" \
    >/dev/null 2>&1
}

# One `<container id>|<state>` line per container of service $1 on this host,
# stopped ones included, and nothing when there is none. Returns 1 when Docker
# did not answer.
#
# Requires: docker on PATH.
service_container_states() {
  local rows
  rows="$(docker ps -a \
    --filter "label=com.docker.compose.project=$(compose_project_name)" \
    --filter "label=com.docker.compose.service=$1" \
    --filter "label=com.docker.compose.oneoff=False" \
    --format '{{.ID}}|{{.State}}' 2>/dev/null)" || return 1
  [[ -z "$rows" ]] || printf '%s\n' "$rows"
}

# What keeps a stack whose API answers from being the one env file $1
# describes, as one clause, or nothing when it is that stack: every running
# agledger-api container holds the image the file resolves to, and every
# agledger-worker container on this host is running, on the image the file
# resolves to for the worker (the API's, unless an override gives the worker
# its own). A host with no worker container is not held to the second. No
# answer from Docker is a clause too, except on the worker's image, where a
# reference this host cannot resolve is not grounds to call the stack short.
#
# Image ids are compared, not references: a tag can be repointed, and one image
# can be named by a tag, a digest or its own id. A digest reference names its
# bytes, so the container carrying the same one is enough when the local store
# no longer resolves it. compose lists the images of the service's dependencies
# along with its own, so the container has to hold one of those listed.
#
# Requires: build_compose_cmd has run, so COMPOSE is set.
stack_shortfall() {
  local file="$1" refs ref id rows row cid state image created_from api_seen=false resolved=false matched
  if ! refs="$(AGLEDGER_VERSION="$(get_env_value AGLEDGER_VERSION "$file")" \
               AGLEDGER_IMAGE_PIN="$(get_env_value AGLEDGER_IMAGE_PIN "$file")" \
               "${COMPOSE[@]}" config --images agledger-api 2>/dev/null)" || [[ -z "$refs" ]]; then
    echo "Docker Compose did not say which image .env names for the API"
    return 0
  fi
  if ! rows="$(service_container_states agledger-api)"; then
    echo "Docker did not say which image the API runs"
    return 0
  fi
  while IFS= read -r row; do
    cid="${row%%|*}" state="${row#*|}"
    [[ -n "$cid" && "$state" == running ]] || continue
    api_seen=true matched=false
    image="$(docker inspect --format '{{.Image}}' "$cid" 2>/dev/null || true)"
    created_from="$(docker inspect --format '{{.Config.Image}}' "$cid" 2>/dev/null || true)"
    if [[ -z "$image" ]]; then
      echo "Docker did not say which image the API runs"
      return 0
    fi
    while IFS= read -r ref; do
      [[ -n "$ref" ]] || continue
      id="$(docker image inspect --format '{{.Id}}' "$ref" 2>/dev/null || true)"
      [[ -z "$id" ]] || resolved=true
      if [[ "$id" == "$image" || ( "$ref" == *@sha256:* && "$ref" == "$created_from" ) ]]; then
        matched=true
        break
      fi
    done <<< "$refs"
    if [[ "$matched" != true && "$resolved" != true ]]; then
      echo "the image .env names for the API is not in this host's image store, so the API cannot be shown to run it"
      return 0
    elif [[ "$matched" != true ]]; then
      echo "the API is running ${created_from:-${image}}, which is not the image .env names"
      return 0
    fi
  done <<< "$rows"
  if [[ "$api_seen" != true ]]; then
    echo "Docker lists no running agledger-api container"
    return 0
  fi
  if ! rows="$(service_container_states agledger-worker)"; then
    echo "Docker did not say whether the worker is running"
    return 0
  fi
  while IFS= read -r row; do
    [[ -n "$row" ]] || continue
    if [[ "${row#*|}" != running ]]; then
      echo "the API is serving and the worker is not running (Docker reports its container ${row#*|})"
      return 0
    fi
  done <<< "$rows"
  refs="$(AGLEDGER_VERSION="$(get_env_value AGLEDGER_VERSION "$file")" \
          AGLEDGER_IMAGE_PIN="$(get_env_value AGLEDGER_IMAGE_PIN "$file")" \
          "${COMPOSE[@]}" config --images agledger-worker 2>/dev/null)" || refs=""
  while IFS= read -r row; do
    [[ -n "$row" && -n "$refs" ]] || continue
    image="$(docker inspect --format '{{.Image}}' "${row%%|*}" 2>/dev/null || true)"
    created_from="$(docker inspect --format '{{.Config.Image}}' "${row%%|*}" 2>/dev/null || true)"
    [[ -n "$image" ]] || continue
    matched=false resolved=false
    while IFS= read -r ref; do
      [[ -n "$ref" ]] || continue
      id="$(docker image inspect --format '{{.Id}}' "$ref" 2>/dev/null || true)"
      [[ -z "$id" ]] || resolved=true
      if [[ "$id" == "$image" || ( "$ref" == *@sha256:* && "$ref" == "$created_from" ) ]]; then
        matched=true
        break
      fi
    done <<< "$refs"
    if [[ "$matched" != true && "$resolved" == true ]]; then
      echo "the worker is running ${created_from:-${image}}, which is not the image .env names for it"
      return 0
    fi
  done <<< "$rows"
  return 0
}

# How many log lines a failed start prints, per failing service.
COMPOSE_FAIL_LOG_LINES=40

# Restart counts as they stood before this run started a service, one
# `<container id>|<count>` line each. Empty until
# capture_compose_restart_baseline runs, and empty means the restart check
# makes no judgement.
#
# Keyed by container and not by service, because the two disagree the moment a
# service has more than one container: summing a service's counts and comparing
# the sums reads a scale-down (two replicas at one restart each, converged to
# one) as a count that fell, and anything that falls looks like a container
# this run replaced. Per container there is nothing to infer: an id the
# baseline holds is judged against its own count, and an id it does not hold is
# new and starts at zero.
COMPOSE_RESTART_BASELINE=""

# The services named in $@ that are not up. One `<service>|<status>` line each;
# no output at all means every one of them is running and, where it declares a
# healthcheck, healthy.
#
# This exists because `up -d --wait` cannot answer the question on its own. It
# waits for a healthcheck, so a service that declares none is "ready" the moment
# its container is running, and a container that is crash-looping is running
# between restarts: `--wait` returned 0 over a Prometheus whose config had a
# typo, and the install reported success and handed the operator a URL that
# answered nothing. Docker's own container state is the honest answer, so ask
# for it after the wait rather than trusting the wait alone.
#
# The state alone is still a coin toss, which is how the same install reported
# success over a crash-looping otel-collector: "running between restarts" is a
# real fraction of the time (sampled at 10% on a container that dies on its
# config), and this asks once. The restart counter closes it, read against the
# baseline this run took before the `up`. Docker raises that counter only when
# the restart POLICY starts a container, and zeroes it when a user does
# (`docker start`, `compose restart`, the start half of a recreate), so what a
# delta over this run means is unambiguous: the policy has been picking this
# container up off the floor since the `up`, which is a loop rather than a
# start. The baseline is what keeps an untouched container's history out of it:
# `up -d` over a running container whose configuration has not moved leaves it
# exactly as it found it, so whatever it accumulated before this run is still
# on the counter, and reading the raw number would fail the documented recovery
# of re-running install.sh. A container the same `up` recreates is a new id the
# baseline does not hold, and starts at zero, which is the other half of why
# this is keyed by container.
#
# A service with no container at all is a failure too (an image that would not
# pull leaves nothing behind), which is why this walks the requested names
# rather than listing what the project happens to hold.
#
# Requires: build_compose_cmd has run, so COMPOSE is set.
failed_compose_services() {
  local project svc rows cid state status base now
  project="$(compose_project_name)"
  for svc in "$@"; do
    # `oneoff=False` excludes the containers `docker compose run` creates. They
    # carry the same project and service labels, `docker compose ps` does not
    # list them, and one survives whenever a `run --rm` is killed rather than
    # exiting (a dropped SSH session, the OOM killer). install.sh runs its
    # preflight that way, so without this filter the documented recovery,
    # re-running install.sh, aborts a healthy install on the exit status of a
    # dead container from the interrupted run.
    rows="$(docker ps -a \
      --filter "label=com.docker.compose.project=${project}" \
      --filter "label=com.docker.compose.service=${svc}" \
      --filter "label=com.docker.compose.oneoff=False" \
      --format '{{.ID}}|{{.State}}|{{.Status}}' 2>/dev/null || true)"
    if [[ -z "$rows" ]]; then
      printf '%s|%s\n' "$svc" "no container was created"
      continue
    fi
    while IFS='|' read -r cid state status; do
      [[ -n "$state" ]] || continue
      # `(health: starting)` is not reported: that is a container inside its
      # start_period, which only reaches here when the wait itself failed.
      if [[ "$state" != "running" || "$status" == *"(unhealthy)"* ]]; then
        printf '%s|%s\n' "$svc" "${status:-$state}"
        continue
      fi

      # Running in this one sample, which is also what a crash loop reads
      # whenever the sample lands on the moments the container is up. Its own
      # restart counter against its own baseline is what tells the two apart.
      # No baseline at all means this run never took one, and a caller that
      # took none gets the states alone, which is what it got before.
      [[ -n "${COMPOSE_RESTART_BASELINE}" ]] || continue
      base="$(compose_restart_baseline_for "$cid" || true)"
      # An id the baseline does not hold is a container this run created, and a
      # new container's counter starts at zero.
      [[ -n "$base" ]] || base=0
      now="$(container_restart_count "$cid")"
      if [[ "$now" -gt "$base" ]]; then
        printf '%s|%s\n' "$svc" "${status:-$state}, restarted $((now - base)) time(s) since this run started it: crash-looping, caught between restarts"
      fi
    done <<< "$rows"
  done
}

# Where the restart counter of every container behind the services named in $@
# stands right now: one `<container id>|<count>` line each in
# COMPOSE_RESTART_BASELINE, read back by compose_restart_baseline_for. Call it
# immediately before the `up` that starts those services.
#
# Requires: docker on PATH.
capture_compose_restart_baseline() {
  local svc cid
  COMPOSE_RESTART_BASELINE=""
  for svc in "$@"; do
    while read -r cid; do
      [[ -n "$cid" ]] || continue
      COMPOSE_RESTART_BASELINE="${COMPOSE_RESTART_BASELINE}${cid}|$(container_restart_count "$cid")
"
    done <<< "$(compose_service_container_ids "$svc")"
  done
}

# The baseline recorded for container $1, or nothing when this run recorded
# none for it.
compose_restart_baseline_for() {
  local want="$1" id count
  while IFS='|' read -r id count; do
    [[ "$id" == "$want" ]] || continue
    printf '%s\n' "$count"
    return 0
  done <<< "${COMPOSE_RESTART_BASELINE}"
  return 1
}

# The ids of service $1's containers, one per line, including the ones that are
# down: a container between restarts is not running, and leaving it out is how
# a loop reads as absent. `oneoff=False` for the reason failed_compose_services
# carries it.
#
# Requires: docker on PATH.
compose_service_container_ids() {
  local svc="$1" project
  project="$(compose_project_name)"
  docker ps -a \
    --filter "label=com.docker.compose.project=${project}" \
    --filter "label=com.docker.compose.service=${svc}" \
    --filter "label=com.docker.compose.oneoff=False" \
    --format '{{.ID}}' 2>/dev/null || true
}

# Container $1's restart count, or 0 when it answers something that is not a
# number: no answer is not evidence of a loop.
#
# Requires: docker on PATH.
container_restart_count() {
  local n
  n="$(docker inspect --format '{{.RestartCount}}' "$1" 2>/dev/null || true)"
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  printf '%s\n' "$n"
}

# True when every service named in $@ is up. The predicate half of
# report_failed_compose_services, so a caller can put the question in an `if`
# without printing anything.
all_compose_services_up() {
  [[ -z "$(failed_compose_services "$@")" ]]
}

# Run "$@" for at most $1 seconds, for a signal or EXIT handler. Returns its
# status, or 124 when it was given up on.
#
# In a process group of its own (`set -m`), so a second Ctrl-C at the terminal
# reaches neither it nor the docker client it runs: the docker CLI installs its
# own signal handling, which an ignored signal in this shell does not prevent.
# stdin is /dev/null because a background group that reads the terminal stops.
run_bounded() {
  local limit="$1" pid deadline status=0
  shift
  set -m
  "$@" </dev/null &
  pid=$!
  set +m
  deadline=$(( SECONDS + limit ))
  while kill -0 "$pid" 2>/dev/null; do
    if (( SECONDS >= deadline )); then
      # KILL, because a handler that ignores TERM passes that on to what it runs.
      kill -KILL -- "-${pid}" 2>/dev/null || true
      return 124
    fi
    sleep 0.1
  done
  wait "$pid" 2>/dev/null || status=$?
  return "$status"
}

# True when Docker answers that every container named in $@ is running.
containers_running() {
  local cid
  for cid in "$@"; do
    [[ "$(docker inspect --format '{{.State.Running}}' "$cid" 2>/dev/null || true)" == true ]] || return 1
  done
}

# The ids of the containers behind the services named in $@ that are running,
# one per line. Returns 1 when Docker listed no container for one of the
# services, or could not say whether one it listed is running.
#
# Requires: docker on PATH.
running_service_containers() {
  local svc cid cids="" state
  for svc in "$@"; do
    state="$(compose_service_container_ids "$svc")"
    [[ -n "$state" ]] || return 1
    cids="${cids} ${state}"
  done
  for cid in $cids; do
    state="$(docker inspect --format '{{.State.Running}}' "$cid" 2>/dev/null || true)"
    case "$state" in
      true) printf '%s\n' "$cid" ;;
      false) ;;
      *) return 1 ;;
    esac
  done
}

# Prints `running` when Docker lists a running container of any service in $@,
# `stopped` when it lists none of them. Returns 1 when Docker did not answer.
# One the daemon is still stopping reads as running.
#
# Requires: docker on PATH.
services_standing() {
  local svc project listed
  project="$(compose_project_name)"
  for svc in "$@"; do
    listed="$(docker ps \
      --filter "label=com.docker.compose.project=${project}" \
      --filter "label=com.docker.compose.service=${svc}" \
      --filter "label=com.docker.compose.oneoff=False" \
      --format '{{.ID}}' 2>/dev/null)" || return 1
    [[ -z "$listed" ]] || { printf 'running\n'; return 0; }
  done
  printf 'stopped\n'
}

# Long enough for the 60s stop_grace_period of the api and worker, and a start.
RESTART_AFTER_STOP_SECONDS=150

# Bring the containers in $@ back after a `compose stop` whose outcome is not
# known. True only when Docker answers that they are running afterwards.
#
# `docker restart` and not `docker start`: the daemon carries on with a stop
# after its client is interrupted, for up to the grace period, and the container
# reads as running until it ends. A start in that window does nothing and the
# container then exits. A restart waits for the stop that is under way, so the
# container it leaves is one no earlier request is still going to stop.
restart_after_stop() {
  run_bounded "$RESTART_AFTER_STOP_SECONDS" docker restart "$@" >/dev/null 2>&1 || return 1
  run_bounded 10 containers_running "$@" >/dev/null 2>&1
}

# Report the services from $@ that are not up, then print the last
# COMPOSE_FAIL_LOG_LINES lines of EACH FAILING ONE. Returns 1 when it reported
# something, 0 when everything asked about is up.
#
# Only the failing services' logs, deliberately. Dumping the tail of all five
# put the one line that explained the failure under 160 lines of Grafana
# plugin-install chatter, in a terminal the operator is reading at the moment
# the install broke.
#
# Requires: build_compose_cmd has run, so COMPOSE is set.
report_failed_compose_services() {
  local failures svc status
  failures="$(failed_compose_services "$@")"
  [[ -n "$failures" ]] || return 0

  while IFS='|' read -r svc status; do
    [[ -n "$svc" ]] || continue
    error "  ${svc}: ${status}"
  done <<< "$failures"

  while IFS='|' read -r svc status; do
    [[ -n "$svc" ]] || continue
    echo ""
    error "Last ${COMPOSE_FAIL_LOG_LINES} log lines of ${svc}:"
    "${COMPOSE[@]}" logs --tail "${COMPOSE_FAIL_LOG_LINES}" --no-log-prefix "$svc" 2>&1 | sed 's/^/    /' || true
  done <<< "$failures"

  echo ""
  error "Full logs: cd ${COMPOSE_DIR} && docker compose logs <service>"
  return 1
}

# The monitoring services that read their whole configuration once, at process
# start, from a file bind-mounted out of this checkout.
# `<service>:<file under compose/>`.
MOUNTED_CONFIG_SERVICES=(
  "otel-collector:otel-collector-config.yaml"
  "prometheus:prometheus.yml"
)

# Restart those of them that are already running, so the file on disk is the
# file the process is holding.
#
# Compose will not do it. A mounted file's CONTENT is no part of the service
# definition Compose hashes, so `up -d` after the file changed prints `Running`
# and hands back the SAME container id, with the process still on what it read
# when it started. (A top-level `configs:` entry sourced from a file reaches
# the same stale state, but a restart does NOT clear it: compose copies the
# content in at create time, so only a recreate replaces it. Both were driven
# against Compose 2.40.)
#
# That is how the collector's `agledger_` filter would have reached no existing
# install. The collector is the one monitoring service whose definition the
# release carrying that filter does not change, precisely because it is the one
# that can hold no healthcheck: every other monitoring container is recreated by
# the upgrade and it is not, so the operator upgrades, the collector keeps
# re-exporting the millisecond-bucketed copies, and every p95 panel stays where
# it was.
#
# Unconditional, rather than only when the file changed. Asking whether it
# changed needs either the container's start time, which costs a `date -d` these
# scripts may not use (the deploy tests refuse GNU-only flags, because macOS
# ships BSD userland), or a digest recorded somewhere that then has to be kept
# honest across two stacks and a restore. Neither of these two services holds
# anything worth that: Prometheus keeps its series on a volume and the collector
# holds at most one 5s batch, so a restart on an operator-initiated install or
# upgrade costs a few seconds of telemetry and no data.
#
# Grafana is deliberately absent. It re-reads provisioned dashboards from disk
# on its own interval, so the files that change every release are already
# covered, and it is the one of the three holding a database.
#
# Requires: build_compose_cmd has run, so COMPOSE is set.
restart_mounted_config_services() {
  local project entry svc file cid
  project="$(compose_project_name)"
  for entry in "${MOUNTED_CONFIG_SERVICES[@]}"; do
    svc="${entry%%:*}"
    file="${COMPOSE_DIR}/${entry#*:}"
    [[ -f "$file" ]] || continue
    # `|| true` because a docker that answers non-zero here would otherwise
    # take the whole install
    # down through `pipefail`, with its message already sent to /dev/null.
    # `oneoff=False` for the same reason failed_compose_services carries it.
    cid="$(docker ps -q \
      --filter "label=com.docker.compose.project=${project}" \
      --filter "label=com.docker.compose.service=${svc}" \
      --filter "label=com.docker.compose.oneoff=False" 2>/dev/null | head -1 || true)"
    # Nothing running under that name: whatever `up -d` creates next reads the
    # file as it stands now, so there is nothing to apply.
    [[ -n "$cid" ]] || continue
    info "Restarting ${svc} so it reads the ${entry#*:} in this checkout."
    "${COMPOSE[@]}" restart "$svc" >/dev/null 2>&1 \
      || warn "  ${svc} did not restart. Apply its configuration with: cd ${COMPOSE_DIR} && docker compose restart ${svc}"
  done
}

# True when $1 is a digest ref (`repo@sha256:...`) whose exact bytes this host
# already holds locally.
#
# The point is a registry the host cannot reach. A failed pull is not evidence
# about the image, and on an air-gapped or briefly offline host it is the normal
# case; when the bytes .env already pins are sitting in the local image store,
# a run can go on with them rather than refusing to reconcile anything.
# Deliberately an exact RepoDigest match: a tag that resolves to something local
# is a weaker claim, since a tag can be repointed and nothing verified this one.
#
# Captured and matched with a here-string rather than piped into `grep -q`, for
# the pipefail/EPIPE reason `monitoring_containers_running` above carries: an
# image pulled under several names has a RepoDigests list, and a false "no" here
# turns an offline reconcile into a refusal.
local_image_matches_pin() {
  local pin="$1" digests
  # An image-id pin, written by an install that verified a loaded image from a
  # carried bundle (no registry, so no RepoDigest): the bytes match when the
  # daemon resolves that id to an image whose id it is.
  if [[ "$pin" == sha256:* ]]; then
    [[ "$(docker image inspect --format='{{.Id}}' "$pin" 2>/dev/null || true)" == "$pin" ]]
    return
  fi
  [[ "$pin" == *"@sha256:"* ]] || return 1
  digests="$(docker image inspect --format='{{range .RepoDigests}}{{println .}}{{end}}' "$pin" 2>/dev/null || true)"
  [[ -n "$digests" ]] || return 1
  grep -qxF "$pin" <<< "$digests"
}

# First port at or above $1 that nothing on this host answers on and that is not
# in the space-delimited exclusion list $2.
#
# Exists so the installer never prints a suggested command line carrying a port
# it has just rejected. Walking up from the requested value keeps the suggestion
# recognisable (3011 -> 3012) instead of jumping somewhere arbitrary, and the
# exclusion list stops two variables in the same suggestion landing on one port.
#
# Best-effort in exactly the way host_port_in_use is: a listener bound to a
# single non-loopback address is invisible here, so this narrows the odds of a
# second collision rather than eliminating them. Always exits 0, because under
# `set -euo pipefail` a non-zero return inside `$(...)` kills the caller, and
# every callsite is building an error message where that would be the worse
# failure. With nothing free in the window it returns the port it was given.
next_free_host_port() {
  local port="$1" excluded=" ${2:-} " probed=0
  while (( probed < 200 && port <= 65535 )); do
    if [[ "$excluded" != *" ${port} "* ]] && ! host_port_in_use "$port"; then
      printf '%s' "$port"
      return 0
    fi
    port=$(( port + 1 ))
    probed=$(( probed + 1 ))
  done
  printf '%s' "$1"
}

# Build the "VAR=port VAR=port " prefix for a command line the installer
# suggests. A port that is usable keeps the value the operator asked for; one
# that is not is replaced with the next free port.
#
# Every suggested command line goes through this. Hardcoded literals are what
# made the side-by-side recipe hand back the ports the stack it was installing
# alongside already held, and the collision example repeat the two values it had
# just rejected.
#
# The two scopes ask genuinely different questions, which is why "usable" is
# measured differently in each:
#
#   conflicting  What has to move for THIS run to start? That is the preflight's
#                answer, CONFLICTING_PORTS_LIST, and it deliberately excludes
#                ports held by this run's own compose project: re-running the
#                installer against a live stack must not read its own published
#                ports as a collision. Prints the variables that move, and any
#                other the operator set in the environment, which the line run
#                literally would otherwise drop (.env, not the environment, is
#                what a re-run reads back).
#
#   all          What has to be free for a SECOND stack, in a fresh directory,
#                under a different project name? Every port it publishes, and
#                the preflight's answer does not transfer: a port held by the
#                stack next door was exempt there (same derived project name)
#                and is a hard collision here. So this scope re-probes the host
#                directly rather than trusting the conflict list.
#
# Reads the caller's PORTS_TO_PUBLISH ("VAR=port=label" specs) and
# CONFLICTING_PORTS_LIST (space-delimited, with sentinel spaces).
suggest_port_assignments() {
  local scope="${1:-all}"
  local out="" reserved="" spec port_var rest port suggested
  # Ports staying put reserve their number. A port that is about to move does
  # not: holding it would push its own replacement one higher for no reason.
  for spec in "${PORTS_TO_PUBLISH[@]}"; do
    rest="${spec#*=}"
    port="${rest%%=*}"
    _port_must_move "$port" "$scope" || reserved="${reserved} ${port}"
  done
  for spec in "${PORTS_TO_PUBLISH[@]}"; do
    port_var="${spec%%=*}"
    rest="${spec#*=}"
    port="${rest%%=*}"
    if _port_must_move "$port" "$scope"; then
      suggested="$(next_free_host_port "$port" "$reserved")"
      reserved="${reserved} ${suggested}"
    else
      [[ "$scope" == "conflicting" && -z "${!port_var:-}" ]] && continue
      suggested="$port"
    fi
    out="${out}${port_var}=${suggested} "
  done
  printf '%s' "$out"
}

# Whether a port in a suggested command line has to be renumbered. See the
# scope table above for why the two answers differ.
_port_must_move() {
  local port="$1" scope="$2"
  if [[ "$scope" == "conflicting" ]]; then
    [[ "${CONFLICTING_PORTS_LIST:- }" == *" ${port} "* ]]
  else
    host_port_in_use "$port"
  fi
}

# --- Colors & Logging ---

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
BOLD='\033[1m'
NC='\033[0m'

ts() { date '+%Y-%m-%d %H:%M:%S'; }
info()    { echo -e "$(ts) ${GREEN}[OK]${NC}    $*"; }
warn()    { echo -e "$(ts) ${YELLOW}[WARN]${NC}  $*"; }
error()   { echo -e "$(ts) ${RED}[ERROR]${NC} $*"; }
step()    { echo -e "\n$(ts) ${BLUE}[STEP]${NC}  ${BOLD}$*${NC}"; }
fatal()   { error "$*"; exit 1; }

# --- Supply-chain verification (keyless cosign) ---

# The release pipeline (release.yml) keyless-signs every public image + chart via
# GitHub OIDC -> Fulcio -> public Rekor. These identify a genuine AGLedger
# release signature, and need NO access to the (private) source repo.
#
# `cosign verify` reads the signature from the registry and the Sigstore trust
# root over the network, so a plain verification needs both reachable. An
# enclave that has neither verifies from carried material instead, through
# verify_release_offline below.
AGLEDGER_SIGNER_IDENTITY_REGEXP='^https://github\.com/agledger-ai/agledger-api/\.github/workflows/.+@refs/tags/v.+$'
AGLEDGER_SIGNER_OIDC_ISSUER='https://token.actions.githubusercontent.com'

# Set RESOLVED_DIGEST to the digest $ref carries for THIS repo specifically.
# RepoDigests can hold entries for other repos the same image ID was pulled
# under (mirror/ECR), so taking [0] blindly can yield a foreign digest.
# Accepts only a well-formed sha256; otherwise leaves it empty so callers skip
# pinning rather than write junk. An image built here or loaded from a tarball
# carries no RepoDigests at all, and empty is the right answer for it: compose
# takes the tag fallback and install.sh writes no pin.
resolve_repo_digest() {
  local image="$1" ref="$2"
  RESOLVED_DIGEST=$(docker inspect --format='{{range .RepoDigests}}{{println .}}{{end}}' "$ref" 2>/dev/null \
    | grep "^${image}@" | head -1 | sed 's/.*@//' || true)
  [[ "$RESOLVED_DIGEST" == sha256:* ]] || RESOLVED_DIGEST=""
}

# --- Offline verification (air-gapped enclaves) ---

# sha256 of a file, hex, no algorithm prefix. GNU coreutils ships sha256sum,
# macOS ships shasum, and a host with neither has openssl; no host ships all
# three, so all three are tried.
sha256_file() {
  local f="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$f" | cut -d' ' -f1
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$f" | cut -d' ' -f1
  elif command -v openssl >/dev/null 2>&1; then
    openssl dgst -sha256 -r "$f" | cut -d' ' -f1
  else
    return 1
  fi
}

# Verify a release with no registry and no Rekor reachability, from material
# carried into the enclave. AGLEDGER_VERIFY_BUNDLE_DIR names an unpacked
# agledger-<version>-offline-verification.tar.gz, which every release attaches
# to its GitHub release:
#
#   trusted_root.json             the Sigstore trust root the bundles verify against
#   index.json                    the signed multi-arch index, verbatim registry bytes
#   manifest-linux-<arch>.json    each platform manifest, verbatim registry bytes
#   signature.sigstore.json       the cosign signature over the index digest
#   attestation-*.sigstore.json   the CycloneDX, OpenVEX and malware-scan attestations
#   version                       the release it is for
#
# Two ways in, and the first that answers wins.
#
# A mirror made with `oras cp -r` carries the release's OCI referrers with it,
# either through the referrers API or through the OCI fallback tag, and then
# `cosign verify` against the mirror is the whole check: only the trust root has
# to be carried. `cosign copy` and `docker push` of a `docker load`ed image both
# drop those referrers, and every registry answers "no signatures found".
#
# So the second way carries the bundles themselves. They are DSSE envelopes over
# the index digest, which `cosign verify-blob-attestation --trusted-root` checks
# with nothing reachable at all. sha256(index.json) is the digest they have to
# name, which is what ties the carried index to the signature instead of to a
# number an operator typed.
#
# The bytes this host will run then have to be IN that index. `docker save` and
# `docker load` rebuild the manifest and a push to a mirror rewrites it again,
# so neither the index digest nor the platform manifest digest survives the
# trip. The image config digest does, and the daemon reports it as the image ID,
# so the chain that holds is index -> platform manifest -> config digest ->
# `docker image inspect --format '{{.Id}}'`.
#
# Returns 0 only when something was actually verified, and sets
# SIGNATURE_VERIFIED so callers report the run honestly.
verify_release_offline() {
  local image="$1" ref="$2" dir="$3" version="$4"

  # shellcheck disable=SC2034  # read by install.sh and upgrade.sh
  SIGNATURE_VERIFIED=false
  # shellcheck disable=SC2034  # read by install.sh and upgrade.sh
  UNVERIFIED_REASON="offline verification did not complete"

  if [[ ! -d "$dir" ]]; then
    error "AGLEDGER_VERIFY_BUNDLE_DIR names '${dir}', which is not a directory."
    error "Unpack the release's agledger-<version>-offline-verification.tar.gz and point it there."
    return 1
  fi
  local trusted_root="${dir}/trusted_root.json"
  if [[ ! -f "$trusted_root" ]]; then
    error "${dir} holds no trusted_root.json, and that file is what every check below reads."
    error "It ships in agledger-<version>-offline-verification.tar.gz on the GitHub release."
    return 1
  fi
  if ! command -v cosign >/dev/null 2>&1; then
    error "cosign is not installed, and the carried bundles are what it reads."
    error "Install cosign 3.x: https://docs.sigstore.dev/cosign/system_config/installation/"
    return 1
  fi

  # A bundle is one release's. Everything below would refuse a mismatch anyway,
  # on a config digest the index does not name, and that refusal reads as
  # tampering. This one names the two versions instead.
  if [[ -f "${dir}/version" ]]; then
    local bundle_version
    bundle_version=$(tr -d '[:space:]' < "${dir}/version")
    if [[ -n "$bundle_version" && "$bundle_version" != "$version" ]]; then
      error "${dir} is the offline-verification bundle for ${bundle_version}, and this run installs ${version}."
      error "Download agledger-${version}-offline-verification.tar.gz and unpack that instead."
      # shellcheck disable=SC2034  # read by install.sh and upgrade.sh
      UNVERIFIED_REASON="the carried bundle is for release ${bundle_version}"
      return 1
    fi
  fi

  # Way in 1: the registry still has the referrers.
  if [[ -n "${RESOLVED_DIGEST:-}" ]] \
    && cosign verify --new-bundle-format --trusted-root "$trusted_root" \
         --certificate-identity-regexp "$AGLEDGER_SIGNER_IDENTITY_REGEXP" \
         --certificate-oidc-issuer "$AGLEDGER_SIGNER_OIDC_ISSUER" \
         "${image}@${RESOLVED_DIGEST}" >/dev/null 2>&1; then
    # shellcheck disable=SC2034  # read by install.sh and upgrade.sh
    SIGNATURE_VERIFIED=true
    # shellcheck disable=SC2034  # read by install.sh and upgrade.sh
    UNVERIFIED_REASON=""
    info "Signature verified offline from the registry's own referrers: ${image}@${RESOLVED_DIGEST}"
    return 0
  fi

  # Way in 2: the carried bundles.
  local index_file="${dir}/index.json"
  local signature="${dir}/signature.sigstore.json"
  local missing=()
  [[ -f "$index_file" ]] || missing+=("index.json")
  [[ -f "$signature" ]]  || missing+=("signature.sigstore.json")
  if (( ${#missing[@]} > 0 )); then
    local missing_list="${missing[*]}"
    missing_list="${missing_list// /, }"
    error "This registry serves no release signature for ${image}, and ${dir} is missing ${missing_list}."
    error "Unpack agledger-<version>-offline-verification.tar.gz there, or mirror with 'oras cp -r',"
    error "which carries the signature to the mirror instead."
    return 1
  fi
  if ! command -v jq >/dev/null 2>&1; then
    error "jq is not installed, and the carried index and manifests are JSON this check has to read."
    return 1
  fi

  local index_digest
  if ! index_digest=$(sha256_file "$index_file"); then
    error "No sha256 tool on this host (sha256sum, shasum or openssl). Install one and re-run."
    return 1
  fi

  if ! cosign verify-blob-attestation \
        --bundle "$signature" \
        --trusted-root "$trusted_root" \
        --type "https://sigstore.dev/cosign/sign/v1" \
        --digest "$index_digest" \
        --digestAlg sha256 \
        --certificate-identity-regexp "$AGLEDGER_SIGNER_IDENTITY_REGEXP" \
        --certificate-oidc-issuer "$AGLEDGER_SIGNER_OIDC_ISSUER" >/dev/null 2>&1; then
    error "The carried signature does not verify over the carried index (sha256:${index_digest})."
    error "These are not an AGLedger release's bytes, or one of the two files was altered in transit."
    error "Re-download agledger-<version>-offline-verification.tar.gz. Do not install this image."
    # shellcheck disable=SC2034  # read by install.sh and upgrade.sh
    UNVERIFIED_REASON="the carried signature failed offline verification"
    return 1
  fi
  info "Release signature verified offline: sha256:${index_digest}"

  # Attestations, each checked when the operator carried it. The signature above
  # is the gate; these say what is in the image and what the pipeline's scanners
  # found, and a carried one that does not verify is as much a refusal as a
  # carried signature that does not.
  local pair name predicate_type file
  for pair in "cyclonedx=https://cyclonedx.org/bom" \
              "openvex=https://openvex.dev/ns" \
              "malware-scan=https://agledger.ai/attestations/malware-scan/v1"; do
    name="${pair%%=*}"
    predicate_type="${pair#*=}"
    file="${dir}/attestation-${name}.sigstore.json"
    if [[ ! -f "$file" ]]; then
      # Not optional. The release step that builds this bundle fails unless it
      # collected all four, so an absent one is a bundle that was tampered with
      # or unpacked into the wrong place, never a release that shipped without.
      error "${dir} holds no attestation-${name}.sigstore.json."
      error "Every release bundle carries all three attestations. Re-download and unpack it."
      # shellcheck disable=SC2034  # read by install.sh and upgrade.sh
      UNVERIFIED_REASON="the carried bundle is missing the ${name} attestation"
      return 1
    fi
    if ! cosign verify-blob-attestation \
          --bundle "$file" \
          --trusted-root "$trusted_root" \
          --type "$predicate_type" \
          --digest "$index_digest" \
          --digestAlg sha256 \
          --certificate-identity-regexp "$AGLEDGER_SIGNER_IDENTITY_REGEXP" \
          --certificate-oidc-issuer "$AGLEDGER_SIGNER_OIDC_ISSUER" >/dev/null 2>&1; then
      error "The carried ${name} attestation does not verify over sha256:${index_digest}."
      # shellcheck disable=SC2034  # read by install.sh and upgrade.sh
      UNVERIFIED_REASON="the carried ${name} attestation failed offline verification"
      return 1
    fi
    info "Attestation verified offline: ${name}"
  done

  # cosign checks a signature and a predicate TYPE, never a field inside the
  # predicate, so the scan's own verdict is asserted here or nowhere. Decoded
  # with jq's own @base64d, not `base64 -d`, whose flag is -D on macOS: a
  # decoder that silently produces nothing turns a clean release into a refusal.
  local scan="${dir}/attestation-malware-scan.sigstore.json" scan_result=""
  scan_result=$(jq -r '.dsseEnvelope.payload | @base64d | fromjson | .predicate.result // empty' \
    "$scan" 2>/dev/null || true)
  if [[ "$scan_result" != "no-detections" ]]; then
    error "The malware-scan attestation reports '${scan_result:-nothing readable}', not 'no-detections'."
    # shellcheck disable=SC2034  # read by install.sh and upgrade.sh
    UNVERIFIED_REASON="the malware-scan attestation does not report no-detections"
    return 1
  fi
  info "Malware scan on this release: no-detections."

  # Now tie the bytes in this host's image store to that signed index.
  local image_id
  image_id=$(docker image inspect --format='{{.Id}}' "$ref" 2>/dev/null || true)
  if [[ "$image_id" != sha256:* ]]; then
    error "The signature verified, but ${ref} is not in this host's image store, so nothing"
    error "connects it to the release that was signed. Load the image first, then re-run."
    # shellcheck disable=SC2034  # read by install.sh and upgrade.sh
    UNVERIFIED_REASON="the signed index could not be tied to a local image"
    return 1
  fi

  local manifest manifest_digest config_digest platform matched=""
  local any_manifest=false
  for manifest in "${dir}"/manifest-*.json; do
    [[ -f "$manifest" ]] || continue
    any_manifest=true
    manifest_digest="sha256:$(sha256_file "$manifest")"
    if ! jq -e --arg d "$manifest_digest" \
         'any(.manifests[]?; .digest == $d)' "$index_file" >/dev/null 2>&1; then
      error "${manifest##*/} hashes to ${manifest_digest}, which the signed index does not list."
      error "The carried bundle is inconsistent with itself. Re-download it."
      # shellcheck disable=SC2034  # read by install.sh and upgrade.sh
      UNVERIFIED_REASON="a carried platform manifest is not in the signed index"
      return 1
    fi
    config_digest=$(jq -r '.config.digest // empty' "$manifest" 2>/dev/null || true)
    if [[ "$config_digest" == "$image_id" ]]; then
      platform=$(jq -r --arg d "$manifest_digest" \
        '.manifests[] | select(.digest == $d) | "\(.platform.os)/\(.platform.architecture)"' \
        "$index_file" 2>/dev/null | head -1)
      matched="${platform:-unknown platform}"
      break
    fi
  done

  if [[ "$any_manifest" != "true" ]]; then
    error "${dir} holds no manifest-*.json, so nothing ties ${ref} to the index that was signed."
    error "They ship in agledger-<version>-offline-verification.tar.gz alongside index.json."
    # shellcheck disable=SC2034  # read by install.sh and upgrade.sh
    UNVERIFIED_REASON="no carried platform manifest to chain the local image to"
    return 1
  fi
  if [[ -z "$matched" ]]; then
    error "${ref} in this host's image store has config digest ${image_id}, which no platform"
    error "manifest in the signed release names. These are NOT release bytes: they were rebuilt,"
    error "altered, or they belong to a different version. Refusing to run them."
    # shellcheck disable=SC2034  # read by install.sh and upgrade.sh
    UNVERIFIED_REASON="the local image does not chain to the signed index"
    return 1
  fi

  # shellcheck disable=SC2034  # read by install.sh and upgrade.sh
  SIGNATURE_VERIFIED=true
  # shellcheck disable=SC2034  # read by install.sh and upgrade.sh
  UNVERIFIED_REASON=""
  # The identifier that survived save, load and push, and the one this check
  # just chained to the signed index. On a host with no registry there is no
  # RepoDigest to pin, so install.sh pins this instead; docker resolves a bare
  # image id as an image reference without touching any registry.
  # shellcheck disable=SC2034  # read by install.sh
  RESOLVED_IMAGE_ID="$image_id"
  info "Image chained to the signed index: ${matched} config ${image_id} is in sha256:${index_digest}."
  return 0
}

# Pull + cryptographically verify a Docker Hub image BEFORE anything runs it,
# then expose its digest in the global RESOLVED_DIGEST. The image is executed to
# mint the vault signing key, so an unverified/tampered image is silent RCE +
# key exfiltration; this is the gate that closes that.
#
# Policy (OOTB-first: a default install must still boot):
#   AGLEDGER_REQUIRE_VERIFY=true   -> outranks every skip below: refuse any
#                                     outcome that verifies nothing.
#   AGLEDGER_VERIFY_BUNDLE_DIR set -> verify offline from carried material
#                                     (verify_release_offline), whatever the
#                                     image is named and whether or not any
#                                     registry answers. This is the air-gap
#                                     path, and it is a real verification, so
#                                     it satisfies AGLEDGER_REQUIRE_VERIFY and
#                                     contradicts AGLEDGER_SKIP_VERIFY, which
#                                     is refused rather than ranked.
#   AGLEDGER_SKIP_VERIFY=true      -> skip entirely (dev/local ONLY), warn.
#   custom/private --image         -> skip (not signed by our pipeline), warn.
#   cosign present + verify FAILS   -> abort (fail closed). The RCE gate.
#   cosign present + verify OK      -> proceed.
#   cosign absent                  -> warn loudly + proceed, UNLESS
#                                     AGLEDGER_REQUIRE_VERIFY=true (then abort).
#   pull FAILS + image already in the local image store
#                                  -> proceed unverified for the two outcomes
#                                     above that verify nothing either way
#                                     (skip, custom image), warn; abort
#                                     otherwise, and always under
#                                     AGLEDGER_REQUIRE_VERIFY=true.
# Returns non-zero only when the caller should abort. Sets RESOLVED_DIGEST from
# whatever the daemon holds for the ref (verified or not) so callers can still
# digest-pin; an image built here or loaded from a tarball carries no
# RepoDigest, and then the pin is empty and compose runs the tag.
#
# Five of the six outcomes above return 0 and only one of them verified
# anything, so the return code does not answer "was this image verified".
# SIGNATURE_VERIFIED does, and callers that report on the digest have to read
# it: pinning an unverified digest is right, and calling that digest verified
# on the same run that printed "Proceeding UNVERIFIED" hands a log scraper
# looking for evidence of supply-chain verification a false positive.
verify_image() {
  local image="$1" version="$2"
  local ref="${image}:${version}"
  RESOLVED_DIGEST=""
  # shellcheck disable=SC2034  # read by install.sh
  RESOLVED_IMAGE_ID=""
  # shellcheck disable=SC2034  # read by install.sh and upgrade.sh, which source this file
  SIGNATURE_VERIFIED=false
  # shellcheck disable=SC2034  # read by install.sh and upgrade.sh, which source this file
  UNVERIFIED_REASON="not attempted"

  step "Verifying image signature"

  # The air-gap path. What verifies the image is carried material, not a
  # registry, so a registry this run cannot reach is not a reason to refuse and
  # an image the pipeline never published under its own name is not a reason to
  # skip. The image still has to be here: the check ends at the bytes the
  # daemon holds.
  local bundle_dir="${AGLEDGER_VERIFY_BUNDLE_DIR:-}"
  if [[ -n "$bundle_dir" && "${AGLEDGER_SKIP_VERIFY:-false}" == "true" ]]; then
    # One says check these bytes and the other says check nothing. A stale
    # export of either is common enough that guessing which the operator meant
    # would install under a flag that meant the opposite.
    error "AGLEDGER_VERIFY_BUNDLE_DIR and AGLEDGER_SKIP_VERIFY contradict each other. Unset one."
    return 1
  fi
  if [[ -n "$bundle_dir" ]]; then
    # shellcheck disable=SC2034  # read by install.sh, which reports on it
    IMAGE_PRESENT_LOCALLY=false
    if docker pull "$ref" 2>/dev/null; then
      IMAGE_PRESENT_LOCALLY=true
    elif docker image inspect "$ref" >/dev/null 2>&1; then
      IMAGE_PRESENT_LOCALLY=true
      info "No registry answered for ${ref}; verifying the copy already in this host's image store."
    else
      error "docker pull ${ref} failed and that image is not in this host's image store."
      error "Load it first (docker load < agledger-<version>.tar.gz), then re-run."
      # 2, not 1: the caller reports a signature failure on 1, and an image
      # that never arrived was never verified either way.
      return 2
    fi
    resolve_repo_digest "$image" "$ref"
    verify_release_offline "$image" "$ref" "$bundle_dir" "$version"
    return $?
  fi

  if ! docker pull "$ref"; then
    # A pull failure is only fatal where this run was going to verify something.
    # Where it was not, a copy already in the local image store is the whole of
    # what a successful pull would have produced, and refusing it withholds an
    # install that a reachable registry would have completed just as unverified.
    # restore.sh takes the same position, skipping its own pull for an image
    # `docker image inspect` resolves and naming `docker load` from an air-gap
    # bundle as a way to put one there.
    #
    # So this mirrors the policy below, for the two outcomes that verify nothing
    # either way: AGLEDGER_SKIP_VERIFY, and a custom image the release pipeline
    # never signed. The cosign outcomes are not here, because a keyless check
    # reads the signature from the registry and there is no registry.
    #
    # Without it, an image that exists only locally cannot be installed at all
    # on a first run. install.sh's offline fallback needs a digest pin an earlier
    # install left in .env, so it reaches none of these: an enclave seeded by
    # `docker load` with no internal registry to push to, an internal mirror
    # pulled out of band under its own name, or a customer running an image they
    # built from source.
    # shellcheck disable=SC2034  # read by install.sh, which reports on it
    IMAGE_PRESENT_LOCALLY=false
    if docker image inspect "$ref" >/dev/null 2>&1; then IMAGE_PRESENT_LOCALLY=true; fi

    # AGLEDGER_REQUIRE_VERIFY outranks both fallbacks here, as it outranks the
    # skips on a reachable registry below: the operator asked for a refusal on
    # bytes this run did not verify, and these
    # are exactly those bytes. install.sh's own copy of this check says the same.
    if [[ "$IMAGE_PRESENT_LOCALLY" == "true" && "${AGLEDGER_REQUIRE_VERIFY:-false}" != "true" ]]; then
      local local_reason=""
      if [[ "${AGLEDGER_SKIP_VERIFY:-false}" == "true" ]]; then
        local_reason="AGLEDGER_SKIP_VERIFY=true"
      elif [[ "$image" != "agledger/agledger" ]]; then
        local_reason="custom image, not signed by the AGLedger release pipeline"
      fi
      if [[ -n "$local_reason" ]]; then
        # shellcheck disable=SC2034  # read by install.sh and upgrade.sh
        UNVERIFIED_REASON="${local_reason}; pull failed, used the local image store's copy"
        warn "docker pull ${ref} failed, but ${local_reason}, and that image is already in this"
        warn "host's local image store. Continuing on those bytes."
        warn "NOTHING WAS VERIFIED, and nothing compared them against a registry: they are whatever"
        warn "put them there."
        resolve_repo_digest "$image" "$ref"
        return 0
      fi
    fi

    if [[ "$IMAGE_PRESENT_LOCALLY" == "true" ]]; then
      # Present locally and still refused: a keyless check reads the signature
      # from the registry, so an unreachable registry makes these bytes
      # unverifiable, not absent. Reporting "isn't present" here sends an
      # operator looking for an image `docker image inspect` resolves in front
      # of them.
      error "docker pull ${ref} failed. That image IS in this host's local image store, but a"
      error "keyless signature check reads the signature from the registry, so this run cannot"
      error "verify those bytes."
      error "To verify them without a registry, carry the release's offline-verification bundle and"
      error "set AGLEDGER_VERIFY_BUNDLE_DIR to where you unpacked it. See air-gap/README.md."
      if [[ "${AGLEDGER_REQUIRE_VERIFY:-false}" == "true" ]]; then
        error "AGLEDGER_REQUIRE_VERIFY=true, which is a refusal to run bytes this run did not verify."
      else
        error "For dev/local ONLY, install from them unverified with: --skip-verify"
      fi
    else
      error "docker pull ${ref} failed, cannot verify or run an image that isn't present."
    fi
    local pull_registry="${image%%/*}"
    if [[ "$image" == */* && ( "$pull_registry" == *.* || "$pull_registry" == *:* ) ]]; then
      if [[ "$IMAGE_PRESENT_LOCALLY" != "true" ]]; then
        error "Nothing is wrong with the signature: the image never arrived."
      fi
      error "'${pull_registry}' is a private registry, and the daemon has no credentials for it"
      error "if the output above says 'no basic auth credentials'. Authenticate, then re-run:"
      if [[ "$pull_registry" == *.dkr.ecr.*.amazonaws.com ]]; then
        local pull_region="${pull_registry#*.dkr.ecr.}"
        pull_region="${pull_region%%.amazonaws.com}"
        error "  aws ecr get-login-password --region ${pull_region} | docker login --username AWS --password-stdin ${pull_registry}"
      else
        error "  docker login ${pull_registry}"
      fi
    fi
    # 2, not 1: the caller reports a signature failure on 1, and this is not
    # one. An image that never downloaded was never verified either way.
    return 2
  fi
  resolve_repo_digest "$image" "$ref"

  # A stale AGLEDGER_SKIP_VERIFY in the environment must not turn the flag
  # production hosts are told to set into one that means nothing.
  if [[ "${AGLEDGER_SKIP_VERIFY:-false}" == "true" && "${AGLEDGER_REQUIRE_VERIFY:-false}" == "true" ]]; then
    error "AGLEDGER_SKIP_VERIFY=true and AGLEDGER_REQUIRE_VERIFY=true contradict each other. Unset one."
    return 1
  fi
  if [[ "${AGLEDGER_SKIP_VERIFY:-false}" == "true" ]]; then
    UNVERIFIED_REASON="AGLEDGER_SKIP_VERIFY=true"
    warn "AGLEDGER_SKIP_VERIFY=true, skipping image signature verification (dev/local ONLY, never production)."
    return 0
  fi
  if [[ "$image" != "agledger/agledger" ]]; then
    # A mirror made with `oras cp -r` carries the release's OCI referrers, so
    # the same keyless check the official image gets runs against the mirror's
    # own name, over the same index digest. `docker push` of a loaded image and
    # `cosign copy` both drop those referrers, and then the registry answers
    # "no signatures found" and the branch below reports that nothing was
    # verified. AGLEDGER_VERIFY_BUNDLE_DIR is the other way to verify a mirror,
    # and it never reaches this line.
    if command -v cosign &>/dev/null && [[ -n "$RESOLVED_DIGEST" ]] \
      && cosign verify \
           --certificate-identity-regexp "$AGLEDGER_SIGNER_IDENTITY_REGEXP" \
           --certificate-oidc-issuer "$AGLEDGER_SIGNER_OIDC_ISSUER" \
           "${image}@${RESOLVED_DIGEST}" >/dev/null 2>&1; then
      # shellcheck disable=SC2034  # read by install.sh and upgrade.sh
      SIGNATURE_VERIFIED=true
      UNVERIFIED_REASON=""
      info "Image signature verified (keyless, public Rekor) from the mirror's own referrers: ${image}@${RESOLVED_DIGEST}"
      return 0
    fi
    UNVERIFIED_REASON="custom image, not signed by the AGLedger release pipeline"
    if [[ "${AGLEDGER_REQUIRE_VERIFY:-false}" == "true" ]]; then
      error "AGLEDGER_REQUIRE_VERIFY=true, and '${image}' serves no release signature for ${ref}, so this run cannot verify it."
      error "A mirror made by 'docker push' or 'cosign copy' drops the signature; one made with 'oras cp -r' keeps it,"
      error "and this check then passes against the mirror (cosign installed, Rekor reachable). Otherwise carry the"
      error "release's offline-verification bundle in and point AGLEDGER_VERIFY_BUNDLE_DIR at it. See air-gap/README.md."
      return 1
    fi
    warn "Custom image '${image}' serves no release signature (not built by the AGLedger release pipeline, or mirrored"
    warn "without its referrers: 'oras cp -r' keeps them), skipping signature verification."
    return 0
  fi
  if ! command -v cosign &>/dev/null; then
    # shellcheck disable=SC2034  # read by install.sh and upgrade.sh
    UNVERIFIED_REASON="cosign not installed"
    if [[ "${AGLEDGER_REQUIRE_VERIFY:-false}" == "true" ]]; then
      error "cosign not installed and AGLEDGER_REQUIRE_VERIFY=true."
      error "Install cosign 3.x: https://docs.sigstore.dev/cosign/system_config/installation/"
      return 1
    fi
    warn "cosign not installed, cannot cryptographically verify the image before running it."
    warn "Install cosign 3.x to enable supply-chain verification: https://docs.sigstore.dev/cosign/system_config/installation/"
    warn "Proceeding UNVERIFIED. Set AGLEDGER_REQUIRE_VERIFY=true to make this fatal."
    return 0
  fi

  # cosign's own output goes to stderr; we report the result ourselves.
  if cosign verify \
       --certificate-identity-regexp "$AGLEDGER_SIGNER_IDENTITY_REGEXP" \
       --certificate-oidc-issuer "$AGLEDGER_SIGNER_OIDC_ISSUER" \
       "${image}@${RESOLVED_DIGEST}" >/dev/null 2>&1; then
    # shellcheck disable=SC2034  # read by install.sh and upgrade.sh
    SIGNATURE_VERIFIED=true
    info "Image signature verified (keyless, public Rekor): ${image}@${RESOLVED_DIGEST}"
    return 0
  fi

  error "Image signature verification FAILED for ${image}@${RESOLVED_DIGEST}."
  error "This is NOT a genuine AGLedger release (tampered, swapped, or unsigned image)."
  error "Refusing to run it. Override for local/dev ONLY with: AGLEDGER_SKIP_VERIFY=true"
  return 1
}

# Verify a signed Helm OCI chart's keyless signature.
# Same policy as verify_image. The chart ref is the OCI image form
# (registry-1.docker.io/agledger/agledger-chart:<version>).
verify_chart() {
  local chart_ref="$1"   # e.g. registry-1.docker.io/agledger/agledger-chart:2.0.1

  # Reset the same pair verify_image sets. A caller that verified an image and
  # then a chart would otherwise report the chart under the image's verdict,
  # which is the false-verified claim this pair exists to prevent.
  # shellcheck disable=SC2034  # read by scripts that source this file
  SIGNATURE_VERIFIED=false
  # shellcheck disable=SC2034  # read by scripts that source this file
  UNVERIFIED_REASON="not attempted"

  step "Verifying Helm chart signature"

  if [[ "${AGLEDGER_SKIP_VERIFY:-false}" == "true" ]]; then
    # shellcheck disable=SC2034  # read by scripts that source this file
    UNVERIFIED_REASON="AGLEDGER_SKIP_VERIFY=true"
    warn "AGLEDGER_SKIP_VERIFY=true, skipping chart signature verification (dev/local ONLY)."
    return 0
  fi
  if ! command -v cosign &>/dev/null; then
    if [[ "${AGLEDGER_REQUIRE_VERIFY:-false}" == "true" ]]; then
      error "cosign not installed and AGLEDGER_REQUIRE_VERIFY=true. Install cosign 3.x."
      return 1
    fi
    # shellcheck disable=SC2034  # read by scripts that source this file
    UNVERIFIED_REASON="cosign not installed"
    warn "cosign not installed, cannot verify the chart signature before install."
    warn "Install cosign 3.x: https://docs.sigstore.dev/cosign/system_config/installation/"
    warn "Proceeding UNVERIFIED. Set AGLEDGER_REQUIRE_VERIFY=true to make this fatal."
    return 0
  fi

  if cosign verify \
       --certificate-identity-regexp "$AGLEDGER_SIGNER_IDENTITY_REGEXP" \
       --certificate-oidc-issuer "$AGLEDGER_SIGNER_OIDC_ISSUER" \
       "$chart_ref" >/dev/null 2>&1; then
    # shellcheck disable=SC2034  # read by scripts that source this file
    SIGNATURE_VERIFIED=true
    info "Chart signature verified (keyless, public Rekor): ${chart_ref}"
    return 0
  fi

  error "Chart signature verification FAILED for ${chart_ref}."
  error "Refusing to install an unverified chart. Override for dev ONLY with: AGLEDGER_SKIP_VERIFY=true"
  return 1
}

# --- ECR Authentication ---

# Authenticate the docker daemon against the registry the install is pulling
# from.
#
# The registry is the host part of the image reference, so `--image` already
# names it and an operator should not have to know a second variable to make
# that flag work. ECR_REGISTRY stays as an override for the case where the two
# genuinely differ (a pull-through cache, an air-gap mirror).
#
# Only ECR hosts can be logged into unattended, because only ECR mints a
# password from an existing AWS identity. Any other private registry needs a
# `docker login` the operator performs; say so rather than warning about a
# variable that would not have helped.
registry_host_from_image() {
  local first="${1%%/*}"
  [[ "$1" == */* && ( "$first" == *.* || "$first" == *:* || "$first" == "localhost" ) ]] || return 1
  echo "$first"
}

ecr_login() {
  local registry="$ECR_REGISTRY"
  if [[ -z "$registry" ]]; then
    registry="$(registry_host_from_image "$AGLEDGER_IMAGE" || true)"
    [[ -n "$registry" ]] && info "Registry read from the image reference: ${registry} (override with ECR_REGISTRY)"
  fi

  if [[ -z "$registry" ]]; then
    info "Image '${AGLEDGER_IMAGE}' names no registry host, so it resolves on Docker Hub. No login attempted."
    return
  fi

  if [[ "$registry" != *.dkr.ecr.*.amazonaws.com ]]; then
    info "'${registry}' is not an ECR host, so there is no unattended login for it."
    info "If the pull below fails with 'no basic auth credentials', run: docker login ${registry}"
    return
  fi

  if ! command -v aws &>/dev/null; then
    warn "AWS CLI not found, so ECR login was skipped. Either install it, or run this first:"
    warn "  aws ecr get-login-password --region <region> | docker login --username AWS --password-stdin ${registry}"
    return
  fi

  # The region is in the host (<account>.dkr.ecr.<region>.amazonaws.com), so
  # read it there rather than defaulting to one and failing in another.
  local region="${registry#*.dkr.ecr.}"
  region="${region%%.amazonaws.com}"
  [[ -n "$region" ]] || region="${AWS_REGION:-us-west-2}"

  if aws ecr get-login-password --region "$region" 2>/dev/null | docker login --username AWS --password-stdin "$registry" 2>/dev/null; then
    info "Authenticated with ECR (${registry}, region ${region})"
  else
    warn "ECR login failed for ${registry} in ${region}. If using an air-gap bundle, this is expected."
    warn "Otherwise check the caller identity: aws sts get-caller-identity"
  fi
}

# --- Version Resolution ---

resolve_version() {
  # Try .env first (set during install)
  if [[ -f "${COMPOSE_DIR}/.env" ]] && grep -q 'AGLEDGER_VERSION=' "${COMPOSE_DIR}/.env" 2>/dev/null; then
    grep 'AGLEDGER_VERSION=' "${COMPOSE_DIR}/.env" | head -1 | cut -d= -f2- | tr -d '[:space:]'
    return
  fi
  # Fall back to package.json (dev environment only; no Node.js dependency for customers)
  if command -v node &>/dev/null && [[ -f "${REPO_ROOT}/package.json" ]]; then
    node -p "require('${REPO_ROOT}/package.json').version" 2>/dev/null || echo "latest"
    return
  fi
  echo "latest"
}

# Resolve the latest stable version from Docker Hub tags API.
# Prints the semver string (e.g., "0.19.13") to stdout on success.
# Returns non-zero if the network call fails AND no usable cache exists.
# Cache: ${HOME}/.cache/agledger/latest-version, 1 hour TTL, falls back to
# stale cache if the API is unreachable, and warns on stderr with the age.
resolve_latest_version() {
  # This queries the public agledger/agledger Docker Hub repository
  # unconditionally, so it must not be asked to resolve "latest" for any other
  # registry: a private registry's tag list is not Docker Hub's, and a
  # semver it happens to publish under that number may not exist there at
  # all. AGLEDGER_IMAGE is resolved by the time any caller reaches this,
  # whether from an explicit --image or from a persisted one in .env
  # (install.sh applies both before version resolution, precisely so this
  # sees the real registry either way), so read it directly rather than
  # taking a parameter every caller has to remember to pass.
  if [[ "${AGLEDGER_IMAGE:-agledger/agledger}" != "agledger/agledger" ]]; then
    echo "ERROR: no --version given, and the image is ${AGLEDGER_IMAGE}, not Docker Hub's agledger/agledger. Its tag list is not Docker Hub's, so a version cannot be resolved from there. Pass --version <tag>." >&2
    return 1
  fi
  local cache_dir="${HOME}/.cache/agledger"
  local cache_file="${cache_dir}/latest-version"
  local cache_max_age=3600
  local cache_age=""

  if [[ -f "$cache_file" ]]; then
    if [[ "$(uname -s)" == "Darwin" ]]; then
      cache_age=$(( $(date +%s) - $(stat -f %m "$cache_file") ))
    else
      cache_age=$(( $(date +%s) - $(stat -c %Y "$cache_file") ))
    fi
    if [[ $cache_age -lt $cache_max_age ]]; then
      # Validate the cached version still exists on Docker Hub before
      # returning it: a published-then-deleted tag (rare but real: v0.21.1
      # was pulled after release) leaves the cache pointing at a 404. Cheap
      # HEAD; on failure or non-404 fall through to the freshness query.
      local cached
      cached=$(cat "$cache_file")
      if [[ -n "$cached" ]]; then
        local tag_status
        # No -f: we want curl to surface 4xx via the captured %{http_code}
        # rather than exit non-zero (which would clobber the variable with the
        # || fallback). -sS keeps it quiet on success, surfaces real errors.
        tag_status=$(curl -sSL --max-time 5 -o /dev/null -w '%{http_code}' \
          "https://hub.docker.com/v2/repositories/agledger/agledger/tags/${cached}/" 2>/dev/null \
          || echo "000")
        if [[ "$tag_status" == "200" ]]; then
          echo "$cached"
          return 0
        fi
        if [[ "$tag_status" == "404" ]]; then
          echo "WARN: cached latest-version (${cached}) no longer exists on Docker Hub, refreshing." >&2
          rm -f "$cache_file"
        fi
        # Any other status (000 network, 5xx, etc): fall through to refresh,
        # but keep the cache file so the offline-fallback below still works.
      fi
    fi
  fi

  local api_url="https://hub.docker.com/v2/repositories/agledger/agledger/tags?page_size=100"
  local tags_json
  if tags_json=$(curl -fsSL --max-time 10 "$api_url" 2>/dev/null); then
    local latest
    latest=$(echo "$tags_json" \
      | jq -r '.results[].name' 2>/dev/null \
      | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' \
      | sort_semver \
      | tail -1)
    if [[ -n "$latest" ]]; then
      mkdir -p "$cache_dir"
      echo "$latest" > "$cache_file"
      echo "$latest"
      return 0
    fi
  fi

  if [[ -f "$cache_file" ]]; then
    local age_min=$(( ${cache_age:-0} / 60 ))
    # Warn to stderr (keeping stdout clean for the version string). Agents
    # piping this call into a variable still get the version back; they just
    # also see the warning, which is the point.
    echo "WARN: Docker Hub unreachable; using cached latest-version (age: ~${age_min} min). Pin with --version X.Y.Z to be explicit, or check network and retry." >&2
    cat "$cache_file"
    return 0
  fi

  return 1
}

# What the AGLEDGER_IMAGE line in .env should become, given the registry this
# run resolved and the one the file already names. Prints `set`, `delete` or
# `keep`.
#
# A function rather than an inline `if` so it can be driven directly: two of the
# three outcomes are silent no-ops from outside, and the third writes .env, so a
# wrong branch shows up only as a registry that did not move or containers that
# recreate on every run.
image_line_action() {
  local resolved="$1" existing="$2"
  if [[ "$resolved" != "agledger/agledger" ]]; then
    # A private registry has to be recorded, or upgrade.sh falls back to Docker
    # Hub and pulls the next version from the wrong place.
    [[ "$existing" == "$resolved" ]] && { echo keep; return 0; }
    echo set; return 0
  fi
  # This run wants Docker Hub. A line naming another registry has to go, or the
  # next upgrade authenticates to a registry this install has left. A line
  # spelling out `agledger/agledger` names the same thing this run wants: it is
  # redundant, not wrong, and deleting it recorded a Docker-Hub-to-Docker-Hub
  # change on every run, which recreated every container for a no-op re-install.
  if [[ -n "$existing" ]] && [[ "$existing" != "agledger/agledger" ]]; then
    echo delete; return 0
  fi
  echo keep
}

# Delete every line that SETS key from an env file.
#
# The pattern has to match the same shapes `get_env_value` reads, or the two
# disagree and the caller reports a change it did not make: a `.env` carrying
# `export AGLEDGER_IMAGE=...` reads as set, survives a `/^AGLEDGER_IMAGE=/d`
# delete untouched, and the operator is told the install moved registries while
# `upgrade.sh` still authenticates to the old one.
delete_env_var() {
  local key="$1" file="$2"
  [[ -f "$file" ]] || return 0
  sedi -E "/^[[:space:]]*(export[[:space:]]+)?${key}[[:space:]]*=/d" "$file"
}

# --- Values this run resolved, held across a `source .env` ---
#
# Sourcing .env puts the persisted value of every variable it names back into
# the shell, on top of whatever this run already resolved. For anything whose
# precedence chain is flag > .env > default, that inverts the order: the flag
# has already been applied and .env then overwrites it.
#
# It is not only the running value that is lost. install.sh reconciles .env by
# comparing the resolved value against what the file holds, so a clobbered
# variable compares equal to itself, nothing is written, and the run reports
# success having changed nothing.
#
# Two parallel indexed arrays rather than one associative array: macOS ships
# bash 3.2, which has none. `${!name-}` is scalar indirect expansion, which
# 3.2 does have.
RESOLVED_VAR_NAMES=()
RESOLVED_VAR_VALUES=()

snapshot_resolved_var() {
  local name="$1"
  RESOLVED_VAR_NAMES+=("$name")
  RESOLVED_VAR_VALUES+=("${!name-}")
}

restore_resolved_vars() {
  local i
  [[ ${#RESOLVED_VAR_NAMES[@]} -eq 0 ]] && return 0
  for i in "${!RESOLVED_VAR_NAMES[@]}"; do
    printf -v "${RESOLVED_VAR_NAMES[$i]}" '%s' "${RESOLVED_VAR_VALUES[$i]}"
  done
}

# Read FILE's assignments into this shell, decoded the way compose decodes them.
#
# Deliberately not `source`. The shell is a fourth parser with rules of its own,
# and on the one value that matters most it disagreed with every other reader:
# `DATABASE_URL=...?sslmode=require&uselibpqcompat=true` unquoted is two
# commands to the shell, the first backgrounded at the `&`, so DATABASE_URL came
# back UNSET from a file that plainly sets it. Everything downstream then read
# the empty value as "bundled" and operated on the wrong database.
#
# Not sourcing also means an `.env` cannot run commands in the installer's
# shell, which it could before by any of the usual `$(...)` routes.
load_env_file() {
  local file="$1" line key
  [[ -f "$file" ]] || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*= ]] || continue
    key="${BASH_REMATCH[2]}"
    printf -v "$key" '%s' "$(dotenv_decode_value "${line#*=}")"
    # `export KEY=v` is a spelling operators reach for, and `source` honoured
    # it. Compose passes the variable to containers either way; this keeps the
    # host shell's behaviour the same as before, so a child process that used
    # to inherit the value still does.
    if [[ -n "${BASH_REMATCH[1]}" ]]; then export "${key?}"; fi
  done < "$file"
}

# Read the install's .env if present. Sets POSTGRES_USER, POSTGRES_DB,
# DATABASE_URL, etc.
load_env() {
  load_env_file "${COMPOSE_DIR}/.env"
  POSTGRES_USER="${POSTGRES_USER:-agledger}"
  POSTGRES_DB="${POSTGRES_DB:-agledger}"
}

# True when a connection string names the bundled postgres rather than an
# external host. Matches only exact bundled hostnames followed by a port number,
# which avoids false-positives on hosts like postgres-prod.rds.amazonaws.com.
# An empty URL is bundled: that is the default the compose files construct.
database_url_is_bundled() {
  local url="${1:-}"
  [[ -z "$url" ]] && return 0
  echo "$url" | grep -qE '@(postgres|localhost|127\.0\.0\.1):[0-9]'
}

# Which database a script is about to operate on: `bundled` or `external`.
#
# $1 = an explicit answer (`bundled`, `external`, or empty for none)
# $2 = whether DATABASE_URL came from the calling environment rather than .env
# $3 = the URL
#
# Prints the answer and returns 0, or prints nothing and returns 2 when it
# refuses to guess. The one case it refuses: a URL handed in from the
# environment that names localhost. That is what a `kubectl port-forward` looks
# like, and it is also exactly what the bundled container looks like, so the
# heuristic cannot tell a cluster database reached through a tunnel from the
# container beside it. Guessing bundled there sent a restore at a local
# container and reported the cluster restored; the caller passes `--target`.
resolve_db_target() {
  local explicit="${1:-}" from_env="${2:-false}" url="${3:-}"
  case "$explicit" in
    bundled|external) echo "$explicit"; return 0 ;;
    '') ;;
    *) return 2 ;;
  esac
  if [[ "$from_env" == true && -n "$url" ]] && echo "$url" | grep -qE '@(localhost|127\.0\.0\.1):[0-9]'; then
    return 2
  fi
  if database_url_is_bundled "$url"; then echo bundled; else echo external; fi
}

# Detect whether DATABASE_URL points to the bundled postgres or an external host.
# Sets USES_BUNDLED_PG=true (bundled) or USES_BUNDLED_PG=false (external).
# `DB_TARGET` (bundled|external), when a script sets it from a `--target` flag,
# answers outright. `DB_TARGET_REQUIRED=true` makes an environment-supplied
# localhost URL a refusal rather than a bundled classification; restore.sh sets
# it, because it is about to drop whichever database the answer names, while an
# install or a backup against a localhost URL is the ordinary bundled case.
detect_db_mode() {
  local url="${DATABASE_URL:-}"
  local from_env=false
  [[ -n "$url" && "${DB_TARGET_REQUIRED:-false}" == true ]] && from_env=true
  if [[ -z "$url" ]]; then
    url="$(get_env_value DATABASE_URL "${COMPOSE_DIR}/.env")"
    # The file declares a database and no reader here could make a value out of
    # it. The empty-is-bundled default below would then point backup.sh and
    # restore.sh at the bundled container while the install serves an external
    # one: a backup that reports success, exit 0, over a database holding
    # nothing, and a restore that skips the whole external-path apparatus (the
    # pre-drop privilege gate, the runtime-role check, the pgboss ownership
    # repair) because all of it sits behind `USES_BUNDLED_PG == false`.
    # An install that cannot determine its own database mode has no safe
    # default, so this refuses rather than guesses.
    if [[ -z "$url" ]] && env_file_declares_database_url "${COMPOSE_DIR}/.env"; then
      fatal "DATABASE_URL is set in ${COMPOSE_DIR}/.env but could not be read. Refusing to guess the database mode: every operator script would target the bundled container instead. Check the line for a stray quote or a line break."
    fi
  fi
  local target
  if ! target="$(resolve_db_target "${DB_TARGET:-}" "$from_env" "$url")"; then
    fatal "DATABASE_URL was passed in from the environment and names localhost, which is what both a port-forwarded cluster database and the bundled container look like. Refusing to guess which one to drop: pass --target external for a database reached through a tunnel, or --target bundled for the container beside this checkout."
  fi
  if [[ "$target" == bundled ]]; then
    USES_BUNDLED_PG=true
  else
    USES_BUNDLED_PG=false
  fi
}

# Build COMPOSE array with the correct -f flags for the current deployment.
# Uses bash arrays (not word-split strings) per project conventions.
# True when this install runs its containers with the OpenSSL FIPS provider
# active. Recorded in .env by `install.sh --fips` so it survives the process
# that set it: every script that brings containers up has to add the overlay,
# or a later `upgrade.sh` recreates them without OPENSSL_CONF and the host
# silently stops being FIPS. An ES384 key signs fine either way, so nothing
# else would surface the loss.
fips_overlay_enabled() {
  local value="${AGLEDGER_FIPS:-$(get_env_value AGLEDGER_FIPS "${COMPOSE_DIR}/.env")}"
  [[ "$value" == "true" ]]
}

# The operator's own override file, if they wrote one.
#
# Compose applies an override file automatically ONLY when it is discovering the
# compose file itself. Setting COMPOSE_FILE in .env, and passing an explicit
# `-f` list from these scripts, both turn that discovery off, so an override
# file sat beside the stack doing nothing and nothing said so. The compose
# file's own comments tell operators to write one (a worker port mapping), and
# `.env.example` tells them to write one for the SIEM file sink's write grant.
#
# All FOUR names Compose discovers, in ITS precedence order, verified against
# Compose 2.40: with several present it takes the first of
# compose.override.yml, compose.override.yaml, docker-compose.override.yml,
# docker-compose.override.yaml and warns about the rest. Checking only the
# docker-compose pair would silently ignore a file named the way Compose's own
# current documentation names it.
#
# Echoes the basename, or nothing.
compose_override_file() {
  local name
  for name in compose.override.yml compose.override.yaml \
              docker-compose.override.yml docker-compose.override.yaml; do
    if [[ -f "${COMPOSE_DIR}/${name}" ]]; then
      echo "$name"
      return 0
    fi
  done
}

# The body of the override file the scripts create when there is none. Compose
# refuses an empty file, so it carries an empty `services` map.
# shellcheck disable=SC2016  # the backticks are text written into the YAML comment
COMPOSE_OVERRIDE_STUB='# Your changes to the AGLedger stack: extra mounts, port mappings, resource
# limits, environment. COMPOSE_FILE in .env names this file, so a plain
# `docker compose up -d` from this directory applies an edit here. Keep the file
# even when it holds nothing: Compose refuses a COMPOSE_FILE entry that is missing.
services: {}'

# Make sure an override file exists, so COMPOSE_FILE always names one.
#
# COMPOSE_FILE turns Compose's own override discovery off, and it is rewritten
# only when install.sh, upgrade.sh or restore.sh runs. An override written after
# the last of those sat beside the stack while `docker compose up -d` ignored
# it. With a file listed from the start, adding a mount is an edit to a listed
# file, which a plain `up -d` applies. An operator's own file, under any of the
# four names, is never touched.
#
# Two or more of the names at once: Compose's own discovery would take the
# first and warn about the rest, and the pin skips that warning, so it is said
# here, naming the one that applies.
ensure_compose_override_file() {
  local present=() name
  for name in compose.override.yml compose.override.yaml \
              docker-compose.override.yml docker-compose.override.yaml; do
    [[ -f "${COMPOSE_DIR}/${name}" ]] && present+=("$name")
  done
  if [[ ${#present[@]} -eq 0 ]]; then
    # Unwritable compose/ is said, not fatal: the stack runs as it did, and
    # COMPOSE_FILE then names no override, as before this file existed.
    if ! printf '%s\n' "$COMPOSE_OVERRIDE_STUB" 2>/dev/null > "${COMPOSE_DIR}/docker-compose.override.yml"; then
      warn "Could not create ${COMPOSE_DIR}/docker-compose.override.yml. Create it (holding 'services: {}') so COMPOSE_FILE names it and a later edit reaches 'docker compose up -d'."
    fi
    return 0
  fi
  if [[ ${#present[@]} -gt 1 ]]; then
    warn "Found ${present[*]} in ${COMPOSE_DIR}. Only ${present[0]} is applied; merge the others into it and delete them."
  fi
}

# True when the override file is still the one the scripts wrote.
compose_override_is_stub() {
  local file="${COMPOSE_DIR}/$1"
  [[ -f "$file" ]] && [[ "$(cat "$file")" == "$COMPOSE_OVERRIDE_STUB" ]]
}

# Build the colon-separated overlay list for the COMPOSE_FILE .env line, in
# the same order and under the same conditions build_compose_cmd applies its
# -f flags, so a manual `docker compose` from compose/ and the scripts agree.
# Sets OVERLAY_LIST. install.sh and upgrade.sh both call this; per-script
# copies drifted (the rebuild path dropped the FIPS overlay, so a --fips
# install whose COMPOSE_FILE line was removed by hand got it rebuilt without
# the overlay while .env still said AGLEDGER_FIPS=true).
build_overlay_list() {
  OVERLAY_LIST="docker-compose.yml"
  if [[ "${USES_BUNDLED_PG}" == "true" ]] && [[ -f "${COMPOSE_DIR}/docker-compose.postgres.yml" ]]; then
    OVERLAY_LIST="${OVERLAY_LIST}:docker-compose.postgres.yml"
  fi
  if [[ -f "${COMPOSE_DIR}/docker-compose.prod.yml" ]]; then
    OVERLAY_LIST="${OVERLAY_LIST}:docker-compose.prod.yml"
  fi
  # Last of the shipped overlays, so its OPENSSL_CONF wins over anything an
  # earlier one sets.
  if fips_overlay_enabled && [[ -f "${COMPOSE_DIR}/docker-compose.fips.yml" ]]; then
    OVERLAY_LIST="${OVERLAY_LIST}:docker-compose.fips.yml"
  fi
  # After every shipped overlay, which is where Compose applies an override file
  # when it discovers one itself. An operator editing this file is editing it to
  # win.
  local override
  override="$(compose_override_file)"
  if [[ -n "$override" ]]; then
    OVERLAY_LIST="${OVERLAY_LIST}:${override}"
  fi
}

# The Compose floor this stack's own compose file needs.
#
# docker-compose.yml declares a top-level `configs:` entry with inline
# `content:`, which is how the bundled Prometheus is handed the /metrics bearer
# token out of .env without a second copy of that secret on disk. Compose gained
# inline content in 2.23.1. Older Compose does not ignore the key, it fails to
# parse the file, so this bites `down`, `logs` and `ps` as hard as `up`.
#
# Echoes "ok" or a human reason. The caller decides whether that is fatal, so
# `install.sh` can refuse up front while a day-2 script can warn.
COMPOSE_MIN_VERSION="2.23.1"

compose_version_state() {
  local raw major minor patch
  raw="$(docker compose version --short 2>/dev/null || true)"
  if [[ -z "$raw" ]]; then
    echo "Docker Compose v2 is not installed."
    return 0
  fi
  # Strip a leading v and any suffix a distribution appends
  # (2.40.3+ds1-0ubuntu1~24.04.1, 2.24.0-desktop.1).
  raw="${raw#v}"
  major="${raw%%.*}"; raw="${raw#*.}"
  minor="${raw%%.*}"; raw="${raw#*.}"
  patch="${raw%%[!0-9]*}"
  # A component that is not a number would make the arithmetic below evaluate a
  # variable name under `set -u`. Refuse to guess instead.
  if [[ ! "$major$minor" =~ ^[0-9]+$ ]]; then
    echo "Could not read a version number from \`docker compose version --short\`."
    return 0
  fi
  [[ "$patch" =~ ^[0-9]+$ ]] || patch=0
  if (( major > 2 )) \
     || (( major == 2 && minor > 23 )) \
     || (( major == 2 && minor == 23 && patch >= 1 )); then
    echo "ok"
  else
    echo "Docker Compose ${COMPOSE_MIN_VERSION}+ is required (found ${major}.${minor}.${patch})."
  fi
}

build_compose_cmd() {
  local compose_file="${COMPOSE_DIR}/docker-compose.yml"
  local postgres_file="${COMPOSE_DIR}/docker-compose.postgres.yml"
  local prod_file="${COMPOSE_DIR}/docker-compose.prod.yml"
  local fips_file="${COMPOSE_DIR}/docker-compose.fips.yml"

  if docker compose version &>/dev/null 2>&1; then
    COMPOSE=(docker compose -f "${compose_file}")
  else
    COMPOSE=(docker-compose -f "${compose_file}")
  fi

  if [[ "${USES_BUNDLED_PG}" == "true" ]] && [[ -f "${postgres_file}" ]]; then
    COMPOSE+=(-f "${postgres_file}")
  fi

  if [[ -f "${prod_file}" ]]; then
    COMPOSE+=(-f "${prod_file}")
  fi

  # Last of the shipped overlays, so its OPENSSL_CONF wins over anything an
  # earlier one sets.
  if fips_overlay_enabled && [[ -f "${fips_file}" ]]; then
    COMPOSE+=(-f "${fips_file}")
  fi

  # The operator's override file, after everything shipped. This list and the
  # COMPOSE_FILE line build_overlay_list writes have to name the same files in
  # the same order, or a manual `docker compose` and these scripts deploy
  # different stacks.
  local override
  override="$(compose_override_file)"
  if [[ -n "$override" ]]; then
    COMPOSE+=(-f "${COMPOSE_DIR}/${override}")
  fi
}

# Verify a sibling container can actually reach Postgres on the compose network.
#
# Postgres's own healthcheck (`pg_isready`) runs INSIDE the postgres container,
# so it can pass while sibling-container reachability is broken, most commonly
# when Docker daemon iptables rules for the compose bridge are stale (FORWARD
# chain DROPs traffic between containers on the same bridge). Without this
# check, migrate hangs ~55s on a TCP timeout and the customer sees a confusing
# Node stack trace. With it, we fail fast and point at the canonical recovery.
#
# Bundled-PG only: skipped when DATABASE_URL points off-host (Aurora, RDS,
# managed PG), where the failure modes are different and the recovery is not
# "restart Docker."
#
# Requires: build_compose_cmd has run (so COMPOSE is set), images are pulled.
verify_sibling_reachability() {
  if [[ "${USES_BUNDLED_PG:-true}" != "true" ]]; then
    return 0
  fi
  # The agledger image ships no nc/pg_isready, so node + net is the
  # only reliable TCP-probe primitive shipped in it. Using `compose run` against
  # the agledger-migrate service definition guarantees we hit the same network
  # path migrate itself will use moments later.
  local probe='const net=require("net");const s=net.createConnection({host:"postgres",port:5432,timeout:5000},()=>{s.end();process.exit(0);});s.on("error",e=>{console.error(e.code||e.message);process.exit(1);});s.on("timeout",()=>{console.error("ETIMEDOUT");process.exit(1);});'
  # The compose `-e` goes before the service name; the one after it is node's.
  # agledger-migrate carries no env_file, so .env does not reach it, but an
  # `environment:` entry or an override file does, and a probe that cannot start
  # reads as a database that cannot be reached.
  if "${COMPOSE[@]}" run --rm --no-deps -e NODE_OPTIONS= --entrypoint /nodejs/bin/node agledger-migrate -e "$probe" >/dev/null 2>&1; then
    info "Sibling-container reachability: OK"
    return 0
  fi
  error "Postgres healthcheck passed, but a sibling container cannot reach it on the compose network."
  error "This is almost always Docker daemon iptables state: the FORWARD chain is dropping"
  error "container-to-container traffic on the compose bridge."
  error ""
  error "Recovery (recovers in seconds, no data loss):"
  error "  1. sudo systemctl restart docker"
  # Called from install.sh and upgrade.sh both, so it cannot name one of them.
  error "  2. Re-run this script."
  error ""
  error "If that doesn't help: 'sudo iptables -L FORWARD -n -v' should show DOCKER-FORWARD"
  error "before the default DROP policy. If not, file an issue at https://github.com/agledger-ai/install/issues"
  fatal "Aborting before migrations would hang on a TCP timeout."
}

# Whether an image can run the node argv in this checkout's compose files.
# Install, upgrade and restore pair whichever image they are given with the
# compose files on disk, and those carry `--allow-net`, a flag Node 26 needs
# under `--permission` and Node 24 rejects ("bad option", exit 9). An older
# release's image, reached by `install.sh --version`, `upgrade.sh --version` or
# a restore that returns to the backup's version, would leave migrate and the
# worker unable to start, so the scripts ask the image before anything stops.
# Returns 0 when the argv runs, and also when the image is not in the local
# store (nothing can be asked; the caller's own pull handling reports that).
image_takes_compose_node_argv() {
  local ref="$1"
  docker image inspect "$ref" >/dev/null 2>&1 || return 0
  docker run --rm --pull never --network none --entrypoint /nodejs/bin/node "$ref" \
    --permission '--allow-fs-read=*' --allow-net -e 0 >/dev/null 2>&1
}

# What to say when image_takes_compose_node_argv refuses. $1 is the release
# the run was asked for, $2 the logging function to print with, $3 the other
# way forward, which differs by script.
compose_node_argv_refusal() {
  local version="$1" say="$2" other="$3"
  "$say" "${version} runs an older Node than the compose files in this checkout are written for:"
  "$say" "  they pass --allow-net, which that release's Node refuses, so its migrate and worker"
  "$say" "  containers would not start. Nothing has been stopped or changed. Two ways forward:"
  "$say" "  - run the same command from that release's install files: git checkout v${version}"
  "$say" "    (git checkout main returns here afterwards); or"
  "$say" "  - ${other}"
}
