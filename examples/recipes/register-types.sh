#!/usr/bin/env bash
# Registers the contract types of one recipe against YOUR AGLedger Server. Each
# recipe's register.sh runs this.
#
# Usage:
#   register-types.sh <recipe-dir> [--keep-existing]
#
# <recipe-dir> holds types/*.json. --keep-existing skips a type the Org already
# has and leaves it untouched.
#
# Requires: bash, curl and jq; an AGLedger Server you administer, and an admin key that carries
# the schemas:write scope (a platform key is refused: see below). Reads two environment variables:
#   AGLEDGER_API_URL   e.g. https://agledger.internal.example
#   AGLEDGER_API_KEY   an admin key with schemas:write
#
# Behavior: POSTs each type to /v1/schemas in dependency order. On a fresh org
# each lands as a clean v1. Re-running with an unchanged file answers 200 with the
# type's current version and registers nothing (no version slot spent). A type
# whose versions are all DISABLED is skipped, since registering would add an
# ACTIVE version of a type that was retired. Re-running
# with a backward-compatible change registers a NEW version of that type; an incompatible change is rejected by the type's
# compatibility mode and printed as friction (a finding, not a retry). Every
# non-2xx prints the error envelope so you can see exactly what the Server said.
#
# Schema writes are rate-limited to 10/minute per key. A 429 is retried
# automatically after the server-stated wait, up to 5 attempts.
#
# RECIPE_FORCE=1 (DESTRUCTIVE): disable + delete each type before POSTing, so the
# recipe's exact schema lands as a fresh v1 regardless of what the org already has.
# The engine refuses to delete a type that has live records: the script then
# enables the type again if it was ACTIVE, reads its status from the Server and
# prints the refusal and that status. An interrupt (INT, TERM, HUP, QUIT) does the
# same before the script exits. An answer that never arrives is not taken for a
# refusal: the script goes by the status it reads. A status that cannot be read,
# or that is not the one the type had, is printed with the command to run. When
# the output is closed (`| head`), the script finishes the type it is on and
# stops before the next. A type with both ACTIVE and DISABLED versions is left
# untouched. SIGKILL cannot be handled: it can leave a type DISABLED or deleted.
# Use only to reset a scratch org to the recipe's canonical shape, never against
# an org with real data.
set -uo pipefail
missing=""
for tool in curl jq; do command -v "$tool" >/dev/null 2>&1 || missing="$missing $tool"; done
if [[ -n "$missing" ]]; then
  echo "missing:$missing. This script needs bash, curl and jq on the PATH." >&2
  exit 2
fi
HERE="${1:?usage: register-types.sh <recipe-dir> [--keep-existing]}"
KEEP_EXISTING=0
[[ "${2:-}" == "--keep-existing" ]] && KEEP_EXISTING=1
: "${AGLEDGER_API_URL:?set AGLEDGER_API_URL to your Server URL}"
: "${AGLEDGER_API_KEY:?set AGLEDGER_API_KEY to an admin key with schemas:write}"
API="$AGLEDGER_API_URL"; AK="$AGLEDGER_API_KEY"
FORCE="${RECIPE_FORCE:-0}"

# A platform key registers each type for no Org: every Org can read it and no
# admin key can disable, edit or delete it. The recipe's types are meant to be
# ordinary types under your Org, so this takes an admin key and refuses others.
me=$(curl -s --connect-timeout 10 --max-time 60 -w $'\n%{http_code}' "$API/v1/auth/me" -H "Authorization: Bearer $AK")
me_code="${me##*$'\n'}"; me_json="${me%$'\n'*}"
if [[ "$me_code" == "000" ]]; then
  echo "Could not reach $API (GET /v1/auth/me): check AGLEDGER_API_URL."
  exit 1
fi
if [[ "$me_code" != "200" ]]; then
  echo "AGLEDGER_API_KEY was refused by GET /v1/auth/me ($me_code):"
  echo "$me_json" | jq -c '{error,detail,recoveryHint}' 2>/dev/null || echo "$me_json"
  exit 1
fi
role=$(echo "$me_json" | jq -r '.role // empty')
if [[ "$role" != "admin" ]]; then
  echo "AGLEDGER_API_KEY is a ${role:-unknown} key. This recipe registers types under your Org, which takes an admin key with schemas:write."
  if [[ "$role" == "platform" ]]; then
    echo "A platform key would register them engine-wide, where no admin key can edit or delete them."
    echo "Mint an admin key with it (the org id is in GET $API/v1/admin/orgs), then re-run with AGLEDGER_API_KEY set to the key it returns:"
    echo "  curl -s -X POST $API/v1/admin/api-keys -H \"Authorization: Bearer \$AGLEDGER_API_KEY\" -H 'Content-Type: application/json' \\"
    echo "    -d '{\"role\":\"admin\",\"ownerType\":\"org\",\"ownerId\":\"<org id>\",\"scopeProfile\":\"admin-standard\"}'"
  fi
  exit 1
fi

# `local` is the label a registration without one takes.
PUBLISHER="${RECIPE_PUBLISHER:-local}"

# Prints one message. Where stdout is closed the message goes to stderr, then to
# the terminal, and OUTPUT_GONE is set.
OUTPUT_GONE=0
say() {
  printf '%s\n' "$1" 2>/dev/null && return
  OUTPUT_GONE=1
  printf '%s\n' "$1" >&2 2>/dev/null && return
  { printf '%s\n' "$1" >/dev/tty; } 2>/dev/null
}
# The error envelope in $1, or $1 as it is when it is not one.
say_error() {
  local line
  line=$(printf '%s' "$1" | jq -c '{error,detail,recoveryHint}' 2>/dev/null) || line="$1"
  [[ -z "$line" ]] || say "$line"
}

# call <method> <path>: sets CODE (000 when no answer came) and BODY.
call() {
  local got
  got=$(curl -s --connect-timeout 10 --max-time 60 -w $'\n%{http_code}' -X "$1" "$API$2" -H "Authorization: Bearer $AK")
  CODE="${got##*$'\n'}"; BODY="${got%$'\n'*}"
  [[ "$CODE" =~ ^[0-9][0-9][0-9]$ ]] || CODE=000
}
# Whether code $1 settles what became of a request. No answer, a 408 and a 5xx
# (a gateway's 504, say) leave open that the Server applies it, or still will.
settles() { [[ "$1" == [234]* && "$1" != "408" ]]; }
# change <what> <method> <path>: a call that changes a type. PENDING names it
# from before it is sent until an answer settles it.
change() {
  PENDING="$1"
  call "$2" "$3"
  if settles "$CODE"; then PENDING=""; fi
}
answered() { if [[ "$1" == "000" ]]; then echo "got no answer"; else echo "was answered $1"; fi; }

# Reads the type's versions under this publisher, the Org's own rows only. Sets
# STATE to ACTIVE, DISABLED, absent or unknown, ACTIVE_N to the count of ACTIVE
# versions and RESTORABLE_N to the DISABLED ones a type-level enable restores.
# A 404 or 422 without the Server's error envelope says nothing about the type.
read_state() {
  local counts total
  STATE=unknown; ACTIVE_N=0; RESTORABLE_N=0
  call GET "/v1/schemas/$1/versions?publisher=$PUBLISHER"
  case "$CODE" in
    200)
      counts=$(printf '%s' "$BODY" | jq -r 'if all(.data[]; has("orgId")) then [.data[] | select(.orgId != null)] | "\(length) \([.[] | select(.status == "ACTIVE")] | length) \([.[] | select(.status == "DISABLED" and .versionDisabled != true)] | length)" else empty end' 2>/dev/null)
      [[ "$counts" =~ ^[0-9]+\ [0-9]+\ [0-9]+$ ]] || return
      total="${counts%% *}"; counts="${counts#* }"
      ACTIVE_N="${counts% *}"; RESTORABLE_N="${counts#* }"
      if [[ "$ACTIVE_N" -gt 0 ]]; then STATE=ACTIVE
      elif [[ "$total" -gt 0 ]]; then STATE=DISABLED
      else STATE=absent; fi
      ;;
    404 | 422)
      if printf '%s' "$BODY" | jq -e '.error | type == "string"' >/dev/null 2>&1; then STATE=absent; fi
      ;;
  esac
}

# The type RECIPE_FORCE is replacing, from before its first change until its
# outcome is printed; its status before the run, ACTIVE or DISABLED; and whether
# it is known to have been deleted since.
REPLACING=""; WAS=""; DELETED=0; PENDING=""
# Enables $1 again if it was ACTIVE and has not been deleted, then sets REPORT to
# what the Server says of it. Prints nothing: the type is put back before any write.
put_back() {
  # shellcheck disable=SC2016  # printed for the operator, whose shell expands it
  local schema="$API/v1/schemas/$1" auth='-H "Authorization: Bearer $AGLEDGER_API_KEY"'
  local enable="curl -X PATCH \"$schema/enable?publisher=$PUBLISHER\" $auth"
  local look="curl \"$schema/versions?publisher=$PUBLISHER\" $auth"
  local restore=0 enabled=""
  [[ "$WAS" == "ACTIVE" && "$DELETED" == "0" ]] && restore=1
  if [[ "$restore" == "1" ]]; then
    call PATCH "/v1/schemas/$1/enable?publisher=$PUBLISHER"; enabled="$CODE"
    # An enable that restored a version found the disable already applied.
    [[ "$PENDING" == "disable" && "$enabled" == 2* ]] && PENDING=""
  fi
  read_state "$1"
  # The Server may still be working on a request that has no final answer.
  if [[ -n "$PENDING" && "$STATE" != "unknown" ]]; then
    sleep 2
    read_state "$1"
    if [[ "$restore" == "1" && "$STATE" == "DISABLED" ]]; then
      call PATCH "/v1/schemas/$1/enable?publisher=$PUBLISHER"; enabled="$CODE"
      [[ "$PENDING" == "disable" && "$enabled" == 2* ]] && PENDING=""
      read_state "$1"
    fi
  fi
  case "$STATE" in
    ACTIVE | DISABLED)
      if [[ "$DELETED" == "1" ]]; then
        REPORT="     $1 was $WAS before this run. It was deleted during the run, is registered again and is $STATE."
      else
        REPORT="     $1 was $WAS before this run and is $STATE."
      fi
      if [[ "$WAS" == "ACTIVE" && "$STATE" == "DISABLED" ]]; then
        [[ -n "$enabled" ]] && REPORT+=" The enable $(answered "$enabled")."
        REPORT+=$'\n'"     New records of it are refused until it is enabled:"$'\n'"       $enable"
      fi
      ;;
    absent)
      REPORT="     $1 was $WAS before this run and is not registered in this Org under publisher $PUBLISHER now. Run this script again to register it."
      ;;
    *)
      REPORT="     $1 was $WAS before this run. What it is now could not be found out: the read of its versions $(answered "$CODE")"
      [[ "$CODE" == "200" ]] && REPORT+=" with a body that is not a list of versions"
      REPORT+=". Read them with:"$'\n'"       $look"
      [[ "$restore" == "1" ]] && REPORT+=$'\n'"     If they are DISABLED, enable the type:"$'\n'"       $enable"
      REPORT+=$'\n'"     If there are none, the type is not registered: run this script again."
      ;;
  esac
  # Not said where the status shows the request took effect, or, for a delete,
  # where the type is ACTIVE: the Server refuses that delete.
  case "$PENDING:$STATE" in
    "":* | *:unknown | delete:absent | delete:ACTIVE | registration:ACTIVE | registration:DISABLED) ;;
    *) REPORT+=$'\n'"     The $PENDING has no final answer, so it can still take effect after this. Read the versions again with:"$'\n'"       $look" ;;
  esac
}

# The type is put back before anything is printed: an interrupted
# `register.sh | tee log` takes the reader down too.
# shellcheck disable=SC2329  # called by the trap
interrupted() {
  trap '' INT TERM HUP QUIT PIPE
  if [[ -n "$REPLACING" ]]; then
    put_back "$REPLACING"
    say ""
    say "Interrupted while replacing $REPLACING."
    say "$REPORT"
  fi
  exit 130
}
trap interrupted INT TERM HUP
# With RECIPE_FORCE a write to a closed pipe fails and the script goes on: ended
# there, it would leave a type disabled or deleted. The same goes for Ctrl-\.
if [[ "$FORCE" == "1" ]]; then
  trap '' PIPE
  trap interrupted QUIT
fi
fail=0
for f in "$HERE"/types/*.json; do
  type=$(jq -r .type "$f")
  # The probe names no publisher, so a type the Org already holds under one other
  # publisher is skipped rather than registered a second time under this one.
  if [[ "$KEEP_EXISTING" == "1" ]]; then
    existing=$(curl -s --connect-timeout 10 --max-time 60 -w $'\n%{http_code}' "$API/v1/schemas/$type" -H "Authorization: Bearer $AK")
    if [[ "${existing##*$'\n'}" == "200" && "$FORCE" != "1" ]]; then
      status=$(echo "${existing%$'\n'*}" | jq -r '.status // "unknown"' 2>/dev/null)
      if [[ "$status" == "DISABLED" ]]; then
        echo "SKIP 200  $type  (registered in this Org but DISABLED: re-enable it with PATCH $API/v1/schemas/$type/enable)"
      else
        echo "SKIP 200  $type  (already registered in this Org)"
      fi
      continue
    fi
  fi
  # A POST onto a type whose versions are all DISABLED registers the next
  # version as ACTIVE, which would bring back a type the operator retired.
  # The read takes schemas:read; a key without it registers as a plain run
  # always has.
  if [[ "$FORCE" != "1" ]]; then
    read_state "$type"
    if [[ "$STATE" == "DISABLED" ]]; then
      if [[ "$RESTORABLE_N" -gt 0 ]]; then
        enable="PATCH $API/v1/schemas/$type/enable?publisher=$PUBLISHER"
      else
        enable="each version was disabled by itself, so enable one with PATCH $API/v1/schemas/$type/versions/<version>/enable?publisher=$PUBLISHER"
      fi
      say "SKIP ---  $type  (every version this Org holds is DISABLED, and registering would add an ACTIVE one, so it is left as it is. Enable it: $enable)"
      continue
    fi
  fi
  if [[ "$FORCE" == "1" ]]; then
    if [[ "$OUTPUT_GONE" == "1" ]]; then
      say "The output was closed, so this run stopped before $type."
      exit 141
    fi
    # The versions are read first, so that a refused delete or an interrupt
    # puts back exactly what this run took down. A type the Org does not hold
    # under this publisher has nothing to replace and goes straight to the POST.
    read_state "$type"
    if [[ "$STATE" == "unknown" ]]; then
      say "FRIC $CODE  $type  (RECIPE_FORCE: its versions could not be read, so the type is left as it is)"
      say_error "$BODY"
      fail=1
      continue
    fi
    if [[ "$ACTIVE_N" -gt 0 && "$RESTORABLE_N" -gt 0 ]]; then
      # An enable after a refused delete would also enable the versions that
      # are DISABLED now, so the type could not be put back as it is.
      say "FRIC ---  $type  (RECIPE_FORCE: the type has ACTIVE and DISABLED versions, so it is left as it is. Disable or enable the type as a whole, then run this again.)"
      fail=1
      continue
    fi
    if [[ $((ACTIVE_N + RESTORABLE_N)) -gt 0 ]]; then
      WAS="$STATE"; DELETED=0; PENDING=""; REPLACING="$type"
      stopped=""
      if [[ "$WAS" == "ACTIVE" ]]; then
        change disable PATCH "/v1/schemas/$type/disable?publisher=$PUBLISHER"
        code="$CODE"; json="$BODY"
        if [[ "$code" != 2* ]]; then
          read_state "$type"
          if [[ "$STATE" == "DISABLED" || "$STATE" == "absent" ]]; then
            PENDING=""
          else
            stopped="the disable $(answered "$code"), so this run did not ask for the delete"
          fi
        fi
      fi
      if [[ -z "$stopped" ]]; then
        change delete DELETE "/v1/schemas/$type?publisher=$PUBLISHER"
        code="$CODE"; json="$BODY"
        read_state "$type"
        if [[ "$STATE" == "absent" || ( "$STATE" == "unknown" && "$code" == 2* ) ]]; then
          DELETED=1; PENDING=""
        elif [[ "$STATE" == "unknown" ]]; then
          stopped="the delete $(answered "$code") and the type could not be read after it, so this run does not register it again"
        else
          stopped="the delete $(answered "$code") and the type was still registered after it, so this run does not register it again"
        fi
      fi
      if [[ -n "$stopped" ]]; then
        put_back "$type"
        say "FRIC $code  $type  (RECIPE_FORCE: $stopped)"
        say_error "$json"
        say "$REPORT"
        REPLACING=""
        fail=1
        continue
      fi
    fi
  fi
  attempt=0
  while :; do
    # RECIPE_PUBLISHER registers each type under that publisher label rather
    # than `local`, which is what to set when the same types also arrive by
    # manifest import under a named publisher.
    body=$(jq -c --arg p "${RECIPE_PUBLISHER:-}" 'if $p == "" then . else . + {publisher: $p} end' "$f")
    PENDING=registration
    resp=$(curl -s --connect-timeout 10 --max-time 60 -w $'\n%{http_code}' -X POST "$API/v1/schemas" \
        -H "Authorization: Bearer $AK" -H 'Content-Type: application/json' --data-binary "$body")
    code="${resp##*$'\n'}"; json="${resp%$'\n'*}"
    if settles "$code"; then PENDING=""; fi
    [[ "$code" != "429" ]] && break
    attempt=$((attempt + 1))
    if [[ $attempt -gt 5 ]]; then break; fi
    wait=$(echo "$json" | jq -r '.retryAfterSeconds // 60' 2>/dev/null) || wait=60
    [[ "$wait" =~ ^[0-9]+$ ]] || wait=60
    say "WAIT 429  $type  (rate limited; retrying in ${wait}s, attempt $attempt/5)"
    sleep "$wait"
  done
  if [[ "$code" == 2* ]]; then
    gate=$(jq -r 'if (.completionSchema // {} | length)>0 then (.defaultGateMode // "auto") else "notarize-only" end' "$f")
    say "OK   $code  $type  (lifecycle=$gate, v$(echo "$json" | jq -r .version))"
  else
    [[ -n "$REPLACING" ]] && put_back "$type"
    say "FRIC $code  $type"
    say_error "$json"
    if [[ -n "$REPLACING" ]]; then
      say "$REPORT"
      [[ "$STATE" == "ACTIVE" && "$KEEP_EXISTING" == "0" ]] && say "     The registration $(answered "$code"). Run this script again without RECIPE_FORCE to confirm it: an unchanged type answers 200."
    fi
    fail=1
  fi
  REPLACING=""
done

# Named with the publisher this run registered under: a bare type name is
# refused with a 422 once the Org holds the type under a second publisher.
heading="registered on this Server"
[[ "$KEEP_EXISTING" == "1" ]] && heading="visible"
if [[ "$FORCE" == "1" && "$OUTPUT_GONE" == "1" ]]; then exit 141; fi
say "----- recipe types now $heading under publisher $PUBLISHER -----"
for f in "$HERE"/types/*.json; do
  t=$(jq -r .type "$f")
  r=$(curl -s --connect-timeout 10 --max-time 60 -w $'\n%{http_code}' "$API/v1/schemas/$t?publisher=$PUBLISHER" -H "Authorization: Bearer $AK")
  c="${r##*$'\n'}"; j="${r%$'\n'*}"
  row=""
  if [[ "$c" == "200" ]]; then
    row=$(printf '%s' "$j" | jq -r '"\(.type)\tv\(.version)\t\(.status)\t\(if (.completionSchema.properties|length)>0 then (.defaultGateMode//"auto") else "notarize-only" end)"' 2>/dev/null)
  elif [[ "$c" == "404" || "$c" == "422" ]]; then
    # Only the Server's own envelope says the type is not there.
    row=$(printf '%s' "$j" | jq -r --arg t "$t" --arg c "$c" 'select(.error | type == "string") | "\($t)\tnot registered\t\(.status // $c)\t\(.detail // "")"' 2>/dev/null)
  fi
  say "${row:-$t$'\t'unknown$'\t'$c$'\t'its status could not be read}"
done
exit $fail
