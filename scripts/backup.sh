#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# AGLedger: Backup Script
# =============================================================================
# Creates a timestamped backup of PostgreSQL (custom format).
# Works with both bundled PostgreSQL and external databases (Aurora, RDS, etc.).
# On an external database it dumps through the first of DATABASE_URL_MIGRATE,
# DATABASE_URL_DIRECT and DATABASE_URL that is set, so a transaction-mode
# pooler in DATABASE_URL is bypassed whenever the direct string is given.
#
# Usage:
#   ./scripts/backup.sh                   # Keep last 7 backups (default)
#   ./scripts/backup.sh --keep 14         # Keep last 14 backups (minimum 1)
#   BACKUP_DIR=/mnt/backups ./scripts/backup.sh  # Custom backup root
#
# Options:
#   --keep <n>   How many backups to retain, 1 or more. Also read from KEEP.
#   -h, --help   Print this and exit.
#
# Archives land in <this-checkout>/backup unless BACKUP_DIR says otherwise, and
# are named for the compose project, so two installs sharing one directory keep
# their own retention.
# =============================================================================

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=lib-compose.sh
source "${SCRIPT_DIR}/lib-compose.sh"

KEEP=${KEEP:-7}
BACKUP_ROOT="$(backup_root)"
TIMESTAMP="$(date -u '+%Y-%m-%d-%H%M%S')"
# BACKUP_PATH is resolved once the compose project is known, below: the staging
# directory carries the project too, or two installs sharing one BACKUP_DIR on
# the same cron minute compute the same timestamp, write db.dump to the same
# path, and each archives whatever the other left there.
BACKUP_PATH=""

log() { printf '[%s] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$1"; }
die() { log "ERROR: $1"; exit 1; }

# The header block above, with the comment markers taken off: one place to read
# and one place to edit. It runs to the rule that closes the block rather than
# to a line number, so a paragraph added to the header cannot push the options
# out of what --help prints.
usage() {
  awk '/^# ={10,}/ { rules++ }
       NR >= 4     { sub(/^# ?/, ""); print }
       rules == 3  { exit }' "${BASH_SOURCE[0]}"
}

# Parse arguments
while [[ $# -gt 0 ]]; do
  case $1 in
    --keep)
      [[ $# -ge 2 ]] || die "--keep needs a number, e.g. --keep 14"
      KEEP="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "Unknown argument: $1" ;;
  esac
done

# The retention sweep at the bottom is `ls -1t | tail -n +$((KEEP + 1))`, which
# with KEEP=0 starts at line 1: it deletes every tarball in the directory,
# including the one this run just wrote and verified, and then reports a
# successful backup naming a file that no longer exists. An empty or
# non-numeric KEEP is worse still, because the arithmetic evaluates it as a
# variable name and can land anywhere. Retention is not the place to be
# permissive: refuse at parse time, before the dump runs.
if ! [[ "$KEEP" =~ ^[0-9]+$ ]] || [[ "$KEEP" -lt 1 ]]; then
  die "--keep must be a whole number of backups to retain, 1 or more (got '${KEEP}'). This run keeps the backup it takes, so 0 is not a retention policy: to remove backups, delete them from ${BACKUP_ROOT}."
fi

# The archive holds the whole database, so nothing this run writes is readable
# beyond the account running it.
umask 077

load_env
detect_db_mode
build_compose_cmd

# The compose project is this install's identity: containers, network and
# volume all hang off it, and it is what distinguishes two stacks on one host.
# It goes in the archive name so a shared BACKUP_DIR does not let one install's
# retention sweep reach another's files.
BACKUP_PROJECT="$(compose_project_name)"
BACKUP_PATH="${BACKUP_ROOT}/${BACKUP_PROJECT}-${TIMESTAMP}"

TARBALL="${BACKUP_ROOT}/backup-${BACKUP_PROJECT}-${TIMESTAMP}.tar.gz"
# Names the process that owns this run's staging directory and unfinished
# archive, so a later run can tell the leftovers of a killed one from the files
# of one still going. Beside the staging directory rather than in it, because
# the archive is made from that directory whole.
OWNER_FILE="${BACKUP_ROOT}/.${BACKUP_PROJECT}-${TIMESTAMP}.owner"

# Names the running system whose process table a pid belongs to: this boot of
# this kernel, and the PID namespace where there is one. A hostname does not:
# cloned machines and containers share theirs. Prints nothing when the system
# reports no boot id. The first is Linux, the second macOS.
process_table_id() {
  local boot
  boot="$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || sysctl -n kern.bootsessionuuid 2>/dev/null || true)"
  [[ -n "${boot}" ]] || return 0
  printf '%s%s\n' "${boot}" "$(readlink /proc/self/ns/pid 2>/dev/null || true)"
}

# What `ps` says of process $1 here: `backup` (it is a backup.sh), `gone`, or
# `unknown` (another command, or a ps that does not answer about this shell
# either). -ww, because ps otherwise cuts the command at $COLUMNS, which can
# fall before the script's name.
backup_process_state() {
  local command
  if command="$(ps -ww -p "$1" -o command= 2>/dev/null)" && [[ -n "${command}" ]]; then
    if [[ "${command}" == *backup.sh* ]]; then echo backup; else echo unknown; fi
  elif ps -ww -p "$$" -o command= >/dev/null 2>&1; then
    echo gone
  else
    echo unknown
  fi
}

# True when something at or under the paths in $@ was written in the last day.
written_within_a_day() {
  [[ -n "$(find "$@" -mmin -1440 2>/dev/null | head -1 || true)" ]]
}

# Remove what a killed run of this install left: its unpacked dump and its
# unfinished archive, which a trap cannot remove after SIGKILL or a power loss.
# Reads only the names a run in progress uses, so a completed archive
# (`.tar.gz`) is out of its reach, and spells the timestamp out for the reason
# the retention sweep below does. Before the dump, so the space is free for it.
sweep_dead_runs() {
  local digits='[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]'
  local stamp staging partial owner_file owner_pid owner_table this_table owner_state
  this_table="$(process_table_id)"
  while IFS= read -r stamp; do
    [[ -n "${stamp}" ]] || continue
    staging="${BACKUP_ROOT}/${BACKUP_PROJECT}-${stamp}"
    partial="${BACKUP_ROOT}/backup-${BACKUP_PROJECT}-${stamp}.tar.gz.partial"
    owner_file="${BACKUP_ROOT}/.${BACKUP_PROJECT}-${stamp}.owner"
    if [[ -f "${owner_file}" ]]; then
      owner_pid="" owner_table="" owner_state=unknown
      read -r owner_pid owner_table _ < "${owner_file}" 2>/dev/null || true
      # Only a pid of this process table can be asked about here. Any other is
      # of another host sharing this directory, another container, or an
      # earlier boot.
      if [[ -n "${this_table}" && "${owner_table}" == "${this_table}" && "${owner_pid}" =~ ^[0-9]+$ ]]; then
        owner_state="$(backup_process_state "${owner_pid}")"
      fi
      [[ "${owner_state}" != backup ]] || continue
      # A live run writes to one of these the whole time.
      if [[ "${owner_state}" != gone ]] && written_within_a_day "${owner_file}" "${staging}" "${partial}"; then
        continue
      fi
    elif [[ -f "${partial}" ]]; then
      # No owner recorded, and an unfinished archive beside it or alone.
      written_within_a_day "${staging}" "${partial}" && continue
    else
      # A directory alone is also what unpacking an archive here leaves.
      log "NOTE: ${staging} is an unpacked backup that no owner file names a run for, so it is left alone."
      log "      It holds a dump of the whole database. Delete it if you did not unpack it yourself."
      continue
    fi
    if [[ -f "${BACKUP_ROOT}/backup-${BACKUP_PROJECT}-${stamp}.tar.gz" ]]; then
      # The archive was finished, so the directory of its name may be one
      # somebody unpacked it into.
      rm -f "${partial}" "${owner_file}" \
        || log "WARN: could not remove ${partial} or ${owner_file}, left by a run that ended before it cleaned up."
      [[ ! -e "${staging}" ]] \
        || log "NOTE: ${staging} is left alone: its archive is complete, so it may have been unpacked from it. It holds a dump of the whole database."
      continue
    fi
    if rm -rf "${staging}" "${partial}" "${owner_file}"; then
      log "Removed what an unfinished run left behind: ${BACKUP_PROJECT}-${stamp}"
    else
      log "WARN: could not remove all of what an unfinished run left behind (${BACKUP_PROJECT}-${stamp} in ${BACKUP_ROOT}). It can hold a dump of the whole database."
    fi
  done < <(
    cd "${BACKUP_ROOT}" 2>/dev/null || exit 0
    # shellcheck disable=SC2231  # ${digits} is a glob on purpose
    for name in "${BACKUP_PROJECT}"-${digits} ".${BACKUP_PROJECT}"-${digits}.owner "backup-${BACKUP_PROJECT}"-${digits}.tar.gz.partial; do
      [[ -e "${name}" && ! -L "${name}" ]] || continue
      name="${name%.owner}"
      name="${name%.tar.gz.partial}"
      printf '%s\n' "${name: -17}"
    done | sort -u
  )
}

# The staging directory only ever holds the files the tarball is made from, and
# the tarball is the product, so every exit removes the directory (a failed run
# leaves no empty one) along with the CA copy taken out of the image.
on_backup_exit() {
  # A dropped terminal sends more than one HUP. A second signal here would end
  # the script with the files below still on disk.
  trap '' INT TERM HUP PIPE
  set +e
  rm -rf "${BACKUP_PATH}"
  # An archive that was not finished: it never takes the name a restore or the
  # retention sweep reads.
  [[ -n "${TARBALL_PARTIAL:-}" ]] && rm -f "${TARBALL_PARTIAL}"
  rm -f "${CLOCK_ERR_FILE:-}" "${RECORD_ERR_FILE:-}"
  pg_root_cert_cleanup
  # Last, so a run killed inside this handler is still known to be dead.
  rm -f "${OWNER_FILE}"
}
trap on_backup_exit EXIT

# INT, TERM and HUP all end the run through `exit`, so the EXIT trap removes
# this run's files. The archive takes its own name only when it is complete, so
# that name answers whether there is a backup. PIPE is ignored from here on: the
# terminal or the reader of a piped run may be gone, and a failed write must not
# end the script before the EXIT trap has run.
handle_signal() {
  trap '' INT TERM HUP PIPE
  set +e
  if [[ -f "${TARBALL}" ]]; then
    log "Backup interrupted ($1) after its archive was complete: ${TARBALL}"
    log "  The steps after it (recording it in the database, removing archives past --keep) may not have run."
  else
    log "Backup interrupted ($1). No backup was kept."
  fi
  exit "$2"
}
trap 'handle_signal INT 130' INT
trap 'handle_signal TERM 143' TERM
trap 'handle_signal HUP 129' HUP

mkdir -p "${BACKUP_ROOT}"
sweep_dead_runs
# The hostname is for a person reading the file; the sweep compares the first two.
OWNER_TABLE="$(process_table_id)"
printf '%s %s %s\n' "$$" "${OWNER_TABLE:--}" "$(uname -n)" > "${OWNER_FILE}"
mkdir -p "${BACKUP_PATH}"
log "Backup directory: ${BACKUP_PATH}"

# --- PostgreSQL backup ---

log "Backing up PostgreSQL..."

# created_at is read from the database's clock, before the dump starts.
# restore.sh reads it back (backup-metadata) as the instant to export
# revocations from, and the database stamps every revocation with its own
# clock, so a host clock that runs ahead would drop the revocations made in the
# gap, and a stamp taken after the dump would drop those made while it ran.
BACKUP_CLOCK_SQL="SELECT to_char(now() AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"')"

if [[ "${USES_BUNDLED_PG}" == "false" ]]; then
  # The dump holds one session for its whole run, so it takes the first of
  # DATABASE_URL_MIGRATE, DATABASE_URL_DIRECT and DATABASE_URL, never the
  # transaction-mode pooler DATABASE_URL may name; see session_database_url_var.
  DUMP_URL_VAR="$(session_database_url_var)"
  log "Using external ${DUMP_URL_VAR} for pg_dump."
  # Credentials move into the environment, never argv, and the client version
  # is reconciled with the server's before the dump runs.
  pg_env_from_url "${!DUMP_URL_VAR}" || die "${DUMP_URL_VAR} is not a postgres:// URL."
  # A verified connection needs the CA the Server verifies with; see the
  # function for where it is found.
  pg_env_root_cert
  CLOCK_ERR_FILE="$(mktemp)"
  BACKUP_CREATED_AT="$(pg_client_run psql -Atc "${BACKUP_CLOCK_SQL}" 2>"${CLOCK_ERR_FILE}" | tr -d '[:space:]')" || true
  if ! [[ "${BACKUP_CREATED_AT}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
    CLOCK_ERR="$(head -c 600 "${CLOCK_ERR_FILE}" | tr '\n' ' ')"
    rm -f "${CLOCK_ERR_FILE}"
    log "The database did not answer: ${CLOCK_ERR}"
    # The last line is the one a reader or a log alert keys on, so it names a
    # connection that never opened rather than a clock that would not read.
    if grep -qiE 'certificate verify failed|unable to get local issuer|self-signed certificate|does not match host name|root certificate file' <<< "${CLOCK_ERR}"; then
      CA_USED="${PGSSLROOTCERT:-~/.postgresql/root.crt, the libpq default}"
      die "Could not connect to the database: its TLS certificate does not verify against the CA this run used (${CA_USED}, sslmode=${PGSSLMODE:-?}). Name the CA that signed the database's certificate with sslrootcert=<host path> in ${DUMP_URL_VAR:-DATABASE_URL}, or NODE_EXTRA_CA_CERTS. No backup was kept."
    elif [[ -n "${CLOCK_ERR//[[:space:]]/}" ]]; then
      die "The database answered SELECT now() with an error (on the line above), so the backup could not start. No backup was kept."
    fi
    die "Could not read the database's clock (SELECT now()) before the dump, so the backup cannot record when it was taken. No backup was kept."
  fi
  rm -f "${CLOCK_ERR_FILE}"
  pg_client_run pg_dump -Fc > "${BACKUP_PATH}/db.dump"
else
  log "Using compose postgres service."
  BACKUP_CREATED_AT="$("${COMPOSE[@]}" exec -T postgres psql -U "${POSTGRES_USER}" -d "${POSTGRES_DB}" -Atc "${BACKUP_CLOCK_SQL}" 2>/dev/null | tr -d '[:space:]')" || true
  [[ "${BACKUP_CREATED_AT}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] \
    || die "Could not read the database's clock (SELECT now()) before the dump, so the backup cannot record when it was taken. No backup was kept."
  "${COMPOSE[@]}" exec -T postgres pg_dump -U "${POSTGRES_USER}" -Fc "${POSTGRES_DB}" > "${BACKUP_PATH}/db.dump"
fi

# Which database this is, for restore.sh to tell whether the database it later
# replaces is this one carried forward (see database_token_sql). Left empty
# when the server will not answer, which costs that restore its revocation
# replay and nothing else: it lists the credentials to compare instead.
if [[ "${USES_BUNDLED_PG}" == "false" ]]; then
  DATABASE_TOKEN="$(pg_client_run psql -Atc "$(database_token_sql)" 2>/dev/null | tr -d '[:space:]')" || true
else
  DATABASE_TOKEN="$("${COMPOSE[@]}" exec -T postgres psql -U "${POSTGRES_USER}" -d "${POSTGRES_DB}" -Atc "$(database_token_sql)" 2>/dev/null | tr -d '[:space:]')" || true
fi
if ! is_database_token "${DATABASE_TOKEN}"; then
  log "WARN: the database did not report its system identifier and OID, so this archive records no"
  log "      database_token. A restore of it cannot show which database it replaces, and lists the"
  log "      credentials to compare against your own record instead of re-applying revocations."
  DATABASE_TOKEN=""
fi
# Read after the dump has finished, so a physical copy of this database taken
# before then (a snapshot, a point-in-time restore, a clone) is behind it.
if [[ "${USES_BUNDLED_PG}" == "false" ]]; then
  NEXT_XID="$(pg_client_run psql -Atc "$(next_xid_sql)" 2>/dev/null | tr -d '[:space:]')" || true
else
  NEXT_XID="$("${COMPOSE[@]}" exec -T postgres psql -U "${POSTGRES_USER}" -d "${POSTGRES_DB}" -Atc "$(next_xid_sql)" 2>/dev/null | tr -d '[:space:]')" || true
fi
if ! is_next_xid "${NEXT_XID}"; then
  log "WARN: the database did not report its next transaction id, so this archive records no next_xid."
  log "      A restore of it lists the credentials to compare instead of re-applying revocations, so a"
  log "      credential revoked after this backup is live again after that restore until you disable it."
  NEXT_XID=""
fi

# The dump is checked before anything reports success on it. A backup is only
# worth what a restore can read, and both ways this file has been unreadable
# are silent at the point it is written: bytes ahead of the archive, or no
# archive at all. Discovering either at restore time means discovering it after
# restore.sh has already stopped the stack and dropped the database.
if ! pg_dump_magic_ok "${BACKUP_PATH}/db.dump"; then
  PREFIX_HINT="$(pg_dump_prefix_hint "${BACKUP_PATH}/db.dump")"
  rm -rf "${BACKUP_PATH}"
  if [[ -n "${PREFIX_HINT}" ]]; then
    log "The dump does not begin with the PGDMP magic of a PostgreSQL custom-format archive."
    log "It begins with: ${PREFIX_HINT}"
    die "Something wrote to the dump's stdout ahead of pg_dump. No backup was kept."
  fi
  die "pg_dump produced an empty file; check the output above for what it reported. No backup was kept."
fi

DB_SIZE=$(du -sh "${BACKUP_PATH}/db.dump" | cut -f1)
log "PostgreSQL backup complete (${DB_SIZE}), archive header verified."

# --- Vault public key metadata export ---
# Exports public keys only (fingerprints, algorithms, status). Private keys are
# never stored in the database and are NOT included in this export.

log "Exporting vault public key metadata..."
PUBKEY_SQL="COPY (SELECT key_id, public_key, algorithm, status, activated_at, retired_at FROM vault_signing_keys ORDER BY activated_at DESC) TO STDOUT WITH CSV HEADER"

if [[ "${USES_BUNDLED_PG}" == "false" ]]; then
  pg_client_run psql -c "${PUBKEY_SQL}" > "${BACKUP_PATH}/vault-public-keys.csv" 2>/dev/null || log "Vault key metadata export skipped (table may not exist)."
else
  "${COMPOSE[@]}" exec -T postgres psql -U "${POSTGRES_USER}" "${POSTGRES_DB}" -c "${PUBKEY_SQL}" > "${BACKUP_PATH}/vault-public-keys.csv" 2>/dev/null || log "Vault key metadata export skipped (table may not exist)."
fi

if [[ -f "${BACKUP_PATH}/vault-public-keys.csv" && -s "${BACKUP_PATH}/vault-public-keys.csv" ]]; then
  # Same hazard, same check: the first line of this file is COPY's header row.
  # Anything else in front of it means something logged onto the data stream.
  if [[ "$(head -1 "${BACKUP_PATH}/vault-public-keys.csv")" == key_id,* ]]; then
    log "Vault public key metadata exported."
  else
    log "WARN: vault-public-keys.csv does not start with the expected CSV header;"
    log "      its first line is: $(head -1 "${BACKUP_PATH}/vault-public-keys.csv" | head -c 200)"
    log "      Dropping it rather than keeping a corrupt export. The database dump is unaffected."
    rm -f "${BACKUP_PATH}/vault-public-keys.csv"
  fi
fi

# --- Record what this backup came from ---
#
# The version, so a restore can put the install back on it. Without this file a
# rollback restored the data and left the install on the release it was rolling
# back FROM, with that release's migrations re-applied over the older dump, and
# nothing in either run said so.
#
# Read from .env rather than from the running container, because .env is what a
# restart uses, and it is also what upgrade.sh has not yet rewritten when it
# takes its pre-upgrade backup. The pin travels with it so a rollback lands on
# the same bytes, digest and all, instead of re-resolving a tag.
#
# An install that never recorded a version writes the keys empty; restore.sh
# treats that as unknown and says so rather than guessing.
METADATA_FILE="${BACKUP_PATH}/backup-metadata"
{
  echo "# AGLedger backup metadata. Written by backup.sh, read by restore.sh."
  echo "created_at=${BACKUP_CREATED_AT}"
  echo "database_token=${DATABASE_TOKEN}"
  echo "next_xid=${NEXT_XID}"
  echo "compose_project=${BACKUP_PROJECT}"
  echo "agledger_version=$(get_env_value AGLEDGER_VERSION "${COMPOSE_DIR}/.env")"
  echo "agledger_image_pin=$(get_env_value AGLEDGER_IMAGE_PIN "${COMPOSE_DIR}/.env")"
} > "${METADATA_FILE}"
log "Recorded install metadata (version, image pin, project)."

# --- Create tarball ---

log "Creating tarball: ${TARBALL}"
# Written under another name and renamed when complete, so an interrupted run
# or a full disk leaves no truncated archive for the retention sweep to count.
TARBALL_PARTIAL="${TARBALL}.partial"
tar -czf "${TARBALL_PARTIAL}" -C "${BACKUP_ROOT}" "${BACKUP_PROJECT}-${TIMESTAMP}/"
mv "${TARBALL_PARTIAL}" "${TARBALL}"
TARBALL_PARTIAL=""

# upgrade.sh names a file here to be told which archive this run wrote. The
# newest one in the directory can be another run's.
if [[ -n "${BACKUP_ARCHIVE_NAME_FILE:-}" ]]; then
  basename "${TARBALL}" > "${BACKUP_ARCHIVE_NAME_FILE}" || log "WARN: could not write the archive's name to ${BACKUP_ARCHIVE_NAME_FILE}."
fi

TARBALL_SIZE=$(du -sh "${TARBALL}" | cut -f1)

# Remove the uncompressed backup directory
rm -rf "${BACKUP_PATH}"

# --- Record the backup where the Server reads it ---
#
# Only here, once the archive is written: GET /v1/admin/system-health and
# agledger_backup_last_completed_timestamp_seconds read this record, and on the
# bundled PostgreSQL the Server WARNs while it is older than
# BACKUP_MAX_AGE_HOURS. A write that fails does not fail the backup, which is
# complete; it is reported, because until a later write lands the Server keeps
# reporting the backup before this one.
TARBALL_BYTES="$(wc -c < "${TARBALL}" | tr -d '[:space:]')"
RECORD_SQL="$(backup_record_sql "${BACKUP_CREATED_AT}" "${TARBALL_BYTES}" compose)"
RECORD_ERR_FILE="$(mktemp)"
if [[ "${USES_BUNDLED_PG}" == "false" ]]; then
  RECORD_OUT="$(pg_client_run psql "${BACKUP_RECORD_PSQL_FLAGS[@]}" "${RECORD_SQL}" 2>"${RECORD_ERR_FILE}")" || true
else
  RECORD_OUT="$("${COMPOSE[@]}" exec -T postgres psql -U "${POSTGRES_USER}" -d "${POSTGRES_DB}" "${BACKUP_RECORD_PSQL_FLAGS[@]}" "${RECORD_SQL}" 2>"${RECORD_ERR_FILE}")" || true
fi
if backup_record_written "${RECORD_OUT}"; then
  log "Recorded this backup in the database (GET /v1/admin/system-health reports it as backup.lastCompletedAt)."
else
  log "WARN: the backup is complete, but the database did not record it: $(head -c 300 "${RECORD_ERR_FILE}" | tr '\n' ' ')$(head -c 100 <<< "${RECORD_OUT}" | tr '\n' ' ')"
  log "      The Server keeps reporting the previous backup as the last one until a later run records itself."
  log "      A database on a release older than the one that reads this record has no column for it."
fi
rm -f "${RECORD_ERR_FILE}"

# --- Cleanup old backups ---

log "Retaining last ${KEEP} backups for project ${BACKUP_PROJECT}..."
# Scoped to this project's archives. Unscoped, a `--keep` run in one checkout
# would delete the pre-upgrade archive another install had just taken, which is
# the one archive whose loss cannot be noticed until the rollback that needs it.
#
# The timestamp is spelled out digit by digit rather than as `*`, because one
# project name can be a prefix of another: `agledger` and the README's own
# `agledger-2` both sit under `backup-agledger-`, and a trailing `*` in the
# first install's sweep matches every archive of the second. A `-` cannot
# separate them (a compose project name may contain one), but a date can: only
# this project's name is followed immediately by `YYYY-MM-DD-HHMMSS`.
# shellcheck disable=SC2012
#
# `|| true` because the archive is already written by the time this runs. `ls`
# exits 2 on a pattern it cannot match, which `pipefail` carries out of the
# pipeline and `set -e` turns into a failed run: a BACKUP_DIR carrying a glob
# metacharacter would report "Backup failed" to upgrade.sh, and abort the
# upgrade, over a backup that is sitting on disk and complete.
#
# The archive upgrade.sh recorded is kept however old it is: it is the way back
# to the version in the rollback marker. It counts toward KEEP like any other.
PRE_UPGRADE_ARCHIVE="$(BACKUP_DIR="${BACKUP_ROOT}" pre_upgrade_backup_field archive)"
{ ls -1t "${BACKUP_ROOT}/backup-${BACKUP_PROJECT}"-[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9].tar.gz 2>/dev/null || true; } | tail -n +$((KEEP + 1)) | while read -r old; do
  if [[ "$(basename "${old}")" == "${PRE_UPGRADE_ARCHIVE}" ]]; then
    log "Keeping the last upgrade's pre-upgrade backup: $(basename "${old}")"
    continue
  fi
  log "Removing old backup: $(basename "${old}")"
  rm -f "${old}"
done

# --- Summary ---

echo ""
log "========================================="
log "Backup complete"
log "  File: ${TARBALL}"
log "  Size: ${TARBALL_SIZE}"
log "========================================="
