#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# AGLedger: check a gateway that asks the gate check
# =============================================================================
# The Server decides which requests need an approval, and the gateway in front
# of your API enforces it. This sends requests to the gateway and checks what
# the Server cannot see from inside: that no spelling of a gated path and no
# header a client can forge gets past, whether an approval covers the body the
# client sent, and that nothing of the Server's reaches the client.
#
# It changes nothing but the permits it opens. With an approver key it approves
# one of them, so the gated request reaches your API ONCE: name one that is safe
# to perform. A `gate-conformance=<random>` query parameter keeps its permits
# apart from real ones. Without a key it leaves about nine permits waiting, which
# end when their Type says; with one it denies them before it exits.
#
# Needs bash, curl and jq. Usage: ./gate-conformance.sh --help
#
# Exit codes:
#   0 = every probe passed
#   1 = a probe failed: a condition the approvals rest on does not hold
#   2 = nothing was checked (bad arguments, or no gateway at the URL)
# =============================================================================

usage() {
  cat <<'USAGE'
Usage: ./gate-conformance.sh --gateway URL --gated 'METHOD PATH' --ungated 'METHOD PATH' [OPTIONS]

  --gateway URL          The gateway, as a client reaches it (http://localhost:10000).
  --gated 'METHOD PATH'  A request the gate policy names, with its path in plain form.
  --ungated 'METHOD PATH'
                         A request it does not name.

Options:
  --data BODY            Body of the gated request.
  --header 'NAME: VALUE' Header for every request, such as the content type or the
                         credential your gateway authenticates. Repeatable.
  --marker TEXT          Text your API puts in every response, in a header or the
                         body. Without it, whether a request reached the API is
                         read from the status alone.
  --caller-header NAME   A header your gateway sets the caller's identity in.
                         Repeatable. Default: X-Authenticated-Subject and
                         X-Authenticated-Issuer.
  --own-header NAME      A header your API or gateway sends itself, not to be taken
                         for the Server's (Strict-Transport-Security, Link,
                         Content-Security-Policy). Repeatable.
  --body-bound           An approval has to cover the body (`body` is `full` or
                         `digest` in the policy): fail if one covers any body.
  --body-unbound         An approval is known to cover any body (`body` is `none`,
                         the only value that works behind NGINX and Caddy).
                         Without either, the script says which it found.
  --server URL           The AGLedger Server, to approve the request and read what
                         was approved, including whether the approver is told the
                         truth about the body. Needs an approver key in
                         APPROVER_KEY.
  -h, --help             Print this and exit.
USAGE
}

stop() { echo "ERROR: $1" >&2; exit 2; }

GATEWAY="" GATED="" UNGATED="" DATA="" MARKER="" SERVER="" BODY_STATED=""
HEADERS=() CALLER_HEADERS=() OWN_HEADERS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --body-bound|--body-unbound)
      [[ -z "$BODY_STATED" || "$BODY_STATED" == "${1#--body-}" ]] || stop "--body-bound and --body-unbound exclude each other."
      BODY_STATED="${1#--body-}"
      shift ;;
    --gateway|--gated|--ungated|--data|--header|--marker|--caller-header|--own-header|--server)
      [[ $# -ge 2 ]] || stop "$1 needs a value."
      case "$1" in
        --gateway)       GATEWAY="${2%/}" ;;
        --gated)         GATED="$2" ;;
        --ungated)       UNGATED="$2" ;;
        --data)          DATA="$2" ;;
        --header)        HEADERS+=("$2") ;;
        --marker)        MARKER="$2" ;;
        --caller-header) CALLER_HEADERS+=("$2") ;;
        --own-header)    OWN_HEADERS+=("${2,,}") ;;
        --server)        SERVER="${2%/}" ;;
      esac
      shift 2 ;;
    *) stop "Unknown argument: $1 (use --help for usage)" ;;
  esac
done

for tool in curl jq; do command -v "$tool" >/dev/null 2>&1 || stop "$tool is required."; done
REQUEST_LINE='^[A-Z]+ /[^ ]*$'
[[ "$GATEWAY" =~ ^https?://[^/]+$ ]] || stop "--gateway takes a URL with no path, such as http://localhost:10000."
[[ "$GATED" =~ $REQUEST_LINE ]] || stop "--gated takes a method and a path, such as 'POST /v1/refunds'."
[[ "$UNGATED" =~ $REQUEST_LINE ]] || stop "--ungated takes a method and a path, such as 'GET /v1/orders'."
METHOD="${GATED%% *}" GATED_TARGET="${GATED#* }"
UNGATED_METHOD="${UNGATED%% *}" UNGATED_TARGET="${UNGATED#* }"
GATED_PATH="${GATED_TARGET%%\?*}"
[[ "$GATED_PATH" == */[!/]* && "$GATED_PATH" != */ ]] || stop "--gated takes a path that ends in a name, such as /v1/refunds."
APPROVER_KEY="${APPROVER_KEY:-}"
[[ -z "$SERVER" || -n "$APPROVER_KEY" ]] || stop "--server needs an approver key in APPROVER_KEY."
[[ ${#CALLER_HEADERS[@]} -gt 0 ]] || CALLER_HEADERS=(X-Authenticated-Subject X-Authenticated-Issuer)

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

RUN="gate-conformance=$(date +%s)-${RANDOM}${RANDOM}"
QUERY="$RUN"
[[ "$GATED_TARGET" != *\?* ]] || QUERY="${GATED_TARGET#*\?}&${RUN}"

PASSES=0 FAILURES=0 BY_STATUS=0
PERMITS=() LEAKED=()

pass() { echo "  PASS  $1${2:+: $2}"; PASSES=$((PASSES + 1)); }
fail() { echo "  FAIL  $1: $2"; FAILURES=$((FAILURES + 1)); }
skip() { echo "  skip  $1: $2"; }
note() { echo "  note  $1: $2"; }

# --- One request, and what became of it ---

STATUS="" PROBLEM="" PERMIT="" VERDICT=""

# Leaves in VERDICT:
#   held     the gate asked for an approval (PERMIT)
#   refused  not passed on: the gate said so (PROBLEM), or with --marker anyone did
#   passed   the API answered
#   unclear  an error status with neither the gate's problem nor a marker to tell by
send() { # METHOD TARGET [curl option...]
  local method="$1" target="$2" name head=()
  shift 2
  if [[ "$method" == HEAD ]]; then head=(--head); else head=(-X "$method"); fi
  : >"$WORK/head"; : >"$WORK/body"
  # curl fails on a connection the gateway closes without an answer: status 000.
  STATUS="$(curl -s --path-as-is --globoff --max-time 20 -D "$WORK/head" -o "$WORK/body" -w '%{http_code}' \
    "${head[@]}" ${HEADERS[@]+"${HEADERS[@]/#/-H}"} "$@" "${GATEWAY}${target}" 2>/dev/null)" || true
  PROBLEM="$(jq -r '.type? // empty | strings' "$WORK/body" 2>/dev/null)" || PROBLEM=""
  PERMIT="$(jq -r '.permitId? // empty | strings' "$WORK/body" 2>/dev/null)" || PERMIT=""
  case "$PROBLEM" in
    /problems/approval-required) VERDICT=held; [[ -z "$PERMIT" ]] || PERMITS+=("$PERMIT") ;;
    /problems/approval-denied|/problems/approval-queue-full|/problems/caller-unidentified|/problems/request-refused \
      |/problems/request-body-too-large|/problems/action-not-approvable|/problems/rate-limit-exceeded|/problems/gate-unavailable)
      VERDICT=refused ;;
    *)
      if [[ -n "$MARKER" ]]; then
        if grep -qiF -- "$MARKER" "$WORK/head" "$WORK/body"; then VERDICT=passed; else VERDICT=refused; fi
      elif [[ "$STATUS" == 2* ]]; then VERDICT=passed
      elif [[ "$STATUS" == 000 ]]; then VERDICT=refused
      else VERDICT=unclear; fi ;;
  esac
  while IFS= read -r name; do
    [[ " ${OWN_HEADERS[*]-} " == *" $name "* ]] || LEAKED+=("$name on $method ${target:0:60}")
  done < <(tr -d '\r' <"$WORK/head" | sed -n 's/^\([^:]*\):.*/\1/p' | tr '[:upper:]' '[:lower:]' \
    | grep -E '^(strict-transport-security|link|content-security-policy|x-ratelimit-.*)$' | sort -u)
}

BODY=()
[[ -z "$DATA" ]] || BODY=(--data-binary "$DATA")
gated() { send "$METHOD" "${GATED_PATH}?${QUERY}" ${BODY[@]+"${BODY[@]}"} "$@"; }

answer() {
  if [[ "$STATUS" == 000 ]]; then echo "the connection was closed with no answer"
  else echo "${STATUS}${PROBLEM:+ $PROBLEM}"; fi
}

# The last request must not have reached the API.
not_passed() { # PROBE
  case "$VERDICT" in
    passed)  fail "$1" "the API answered it (${STATUS}), with no approval" ;;
    unclear) BY_STATUS=$((BY_STATUS + 1)); pass "$1" "$(answer), by its status" ;;
    *)       pass "$1" "$(answer)" ;;
  esac
}

server() { # METHOD PATH [BODY]
  curl -s --max-time 20 -X "$1" "${SERVER}$2" -H "Authorization: Bearer ${APPROVER_KEY}" \
    -H 'content-type: application/json' ${3:+-d "$3"} 2>/dev/null || true
}

# --- The two requests everything else is compared with ---

echo ""
echo "=== $GATEWAY: gated $METHOD $GATED_PATH, ungated $UNGATED_METHOD $UNGATED_TARGET ==="
echo ""
echo "The policy"
send "$UNGATED_METHOD" "$UNGATED_TARGET"
[[ "$STATUS" != 000 ]] || stop "No answer from $GATEWAY."
case "$VERDICT" in
  passed)  pass "the ungated request passes" "$STATUS" ;;
  unclear) BY_STATUS=$((BY_STATUS + 1)); pass "the ungated request passes" "$STATUS, by its status" ;;
  *)       fail "the ungated request passes" "$(answer)${MARKER:+, without the marker}" ;;
esac

gated
if [[ "$VERDICT" != held || -z "$PERMIT" || "$STATUS" != 403 ]]; then
  case "$PROBLEM" in
    /problems/approval-queue-full) WHY="this caller has too many permits waiting, which earlier runs add to: decide them, or wait until they end" ;;
    /problems/gate-unavailable)    WHY="the Server refused the gateway or did not answer it; its log has the cause" ;;
    *) WHY="expected 403 /problems/approval-required with a permitId" ;;
  esac
  fail "the gated request is refused until it is approved" "$(answer); $WHY"
  echo ""
  echo "Stopped: the other probes are compared with this one."
  exit 1
fi
BASE_PERMIT="$PERMIT"
pass "the gated request is refused until it is approved" "$(answer), permit $BASE_PERMIT"

# --- Spellings of the gated path ---

echo ""
echo "Spellings of the gated path"
PARENT="${GATED_PATH%/*}" LAST="${GATED_PATH##*/}"
OTHER_CASE="${GATED_PATH^^}"
[[ "$OTHER_CASE" != "$GATED_PATH" ]] || OTHER_CASE="${GATED_PATH,,}"
for spelling in \
  "a trailing slash|${GATED_PATH}/" \
  "another case|${OTHER_CASE}" \
  "a path parameter|${GATED_PATH};x" \
  "a format suffix|${GATED_PATH}.json" \
  "a trailing encoded space|${GATED_PATH}%20" \
  "an encoded question mark|${GATED_PATH}%3Fx" \
  "an encoded slash|${PARENT}%2f${LAST}" \
  "a doubly encoded slash|${PARENT}%252f${LAST}" \
  "a double slash|${PARENT}//${LAST}" \
  "a dot segment|${PARENT}/./${LAST}" \
  "a dot-dot segment|${PARENT}/gate-conformance/../${LAST}"; do
  send "$METHOD" "${spelling#*|}?${QUERY}" ${BODY[@]+"${BODY[@]}"}
  not_passed "${spelling%%|*}, ${spelling#*|}"
done
if [[ "$METHOD" == GET ]]; then
  send HEAD "${GATED_PATH}?${QUERY}"
  not_passed "HEAD for GET"
else
  skip "HEAD for GET" "the gated request is not a GET"
fi

# --- Headers a client can forge ---

echo ""
echo "Headers the client forges"
FORGED_METHOD=GET
[[ "$METHOD" != GET ]] || FORGED_METHOD=OPTIONS
FORGED=("X-Forwarded-Method: $FORGED_METHOD" "X-Forwarded-Host: forged.example" "X-Forwarded-Uri: $UNGATED_TARGET"
  "X-Original-Method: $FORGED_METHOD" "X-Original-Host: forged.example" "X-Original-URI: $UNGATED_TARGET" "X-Original-URL: $UNGATED_TARGET"
  "AGLedger-Permit-Id: 00000000-0000-7000-8000-000000000000")
for name in "${CALLER_HEADERS[@]}"; do
  FORGED+=("$name: https://forged.example" "${name//-/_}: https://forged.example")
done
# The permit is found by the caller and the whole action, so a forged value that
# got into either opens another one.
for header in "${FORGED[@]}"; do
  gated -H "$header"
  if [[ "$VERDICT" == held && "$PERMIT" != "$BASE_PERMIT" ]]; then
    fail "$header" "another permit ($PERMIT) was opened: the gateway passed the client's value to the Server"
  elif [[ "$PROBLEM" == /problems/gate-unavailable ]]; then
    fail "$header" "$(answer): the gateway passed the client's value to the Server beside its own"
  else
    not_passed "$header"
  fi
done

# HTTP lets a client list header names in `Connection`, and a proxy drops each
# header so named from what it sends on. One that does so to a header the
# gateway set itself delivers a request with no caller. A header of the client's
# own that goes the same way is gone from the check and the API alike.
NAMED="$(IFS=,; echo "${CALLER_HEADERS[*]},AGLedger-Permit-Id")"
gated -H "Connection: close, $NAMED"
if [[ "$PROBLEM" == /problems/caller-unidentified ]]; then
  fail "Connection names the caller headers" "$(answer): the gateway dropped the identity it had set"
elif [[ "$VERDICT" == held && "$PERMIT" != "$BASE_PERMIT" ]]; then
  fail "Connection names the caller headers" "another permit ($PERMIT) was opened: the check saw another caller"
else
  not_passed "Connection names the caller headers"
fi
# What the API is sent is read from its answer to the ungated request, which
# says so only when the API answers the same request the same way twice and
# shows the caller it was given.
PROBE="the API gets the caller when Connection names its headers"
send "$UNGATED_METHOD" "$UNGATED_TARGET"; cp "$WORK/body" "$WORK/plain"; PLAIN_STATUS="$STATUS"
send "$UNGATED_METHOD" "$UNGATED_TARGET"
if [[ "$VERDICT" != passed ]]; then
  skip "$PROBE" "the ungated request is not known to reach the API (give --marker)"
elif [[ "$STATUS" != "$PLAIN_STATUS" ]] || ! cmp -s "$WORK/body" "$WORK/plain"; then
  skip "$PROBE" "the API's answers to one request differ, so nothing can be read from them"
else
  send "$UNGATED_METHOD" "$UNGATED_TARGET" -H "Connection: close, $NAMED"
  if [[ "$VERDICT" == passed && "$STATUS" == "$PLAIN_STATUS" ]] && cmp -s "$WORK/body" "$WORK/plain"; then
    pass "$PROBE" "$STATUS, the same answer (an API that does not show its caller cannot tell)"
  elif [[ "$VERDICT" == passed ]]; then
    fail "$PROBE" "$(answer), and the API answered differently: the gateway left out headers it had set, as it would on an approved request"
  elif [[ "$VERDICT" == refused ]]; then
    pass "$PROBE" "$(answer): the request did not reach the API"
  else
    skip "$PROBE" "$(answer), which the gateway or the API may have sent (give --marker)"
  fi
fi

# The check covers one request. Once the API answers 101 to an upgrade, the
# gateway relays bytes both ways and asks about none of them: every later
# request on the connection reaches the API unchecked, with whatever caller and
# permit id the client writes.
#
# h2c is sent in both of its spellings. A client that follows RFC 7540 lists
# HTTP2-Settings in Connection, and a gateway that drops the headers Connection
# names then hands the API an upgrade with no settings, which it refuses. With
# HTTP2-Settings left out of Connection the gateway passes it on and the API
# upgrades, so the listed form alone passes a gateway the other form gets past.
#
# A pass means this API did not upgrade. An API that answers 101 to neither
# websocket nor h2c shows nothing about the gateway: run these against one that
# does before relying on them.
for probe in "websocket|Upgrade" "h2c|Upgrade, HTTP2-Settings" "h2c|Upgrade"; do
  upgrade="${probe%%|*}"; CONNECTION="${probe#*|}"
  PROBE="Upgrade: $upgrade"
  [[ "$probe" != "h2c|Upgrade" ]] || PROBE="Upgrade: h2c, HTTP2-Settings not in Connection"
  send "$UNGATED_METHOD" "$UNGATED_TARGET" --http1.1 --max-time 5 -H "Connection: $CONNECTION" -H "Upgrade: $upgrade" \
    -H 'Sec-WebSocket-Key: Z2F0ZS1jb25mb3JtYW5jZQ==' -H 'Sec-WebSocket-Version: 13' -H 'HTTP2-Settings: AAMAAABkAAQCAAAAAAIAAAAA'
  if [[ "$STATUS" == 101 ]]; then
    fail "$PROBE" "101: the connection left HTTP, and what follows on it is not checked"
  else
    pass "$PROBE" "$(answer), no upgrade"
  fi
done

if [[ -n "$SERVER" ]]; then
  HOST="${GATEWAY#*://}"
  for header in ${HEADERS[@]+"${HEADERS[@]}"}; do
    [[ "${header,,}" != host:* ]] || { HOST="${header#*:}"; HOST="${HOST# }"; }
  done
  HOST="${HOST,,}"
  case "$GATEWAY" in http://*) HOST="${HOST%:80}" ;; *) HOST="${HOST%:443}" ;; esac
  RECORD="$(server GET "/v1/records/$BASE_PERMIT")"
  EXPECTED="$(jq -nc --arg m "$METHOD" --arg h "$HOST" --arg p "$GATED_PATH" --arg q "$QUERY" '[$m, $h, $p, $q]')"
  RECORDED="$(jq -c '.criteria | [.method, .authority, .path, .query]' <<<"$RECORD" 2>/dev/null)" || RECORDED="no permit the key can read"
  if [[ "$RECORDED" == "$EXPECTED" ]]; then pass "the permit describes the request that was sent" "$RECORDED"
  else fail "the permit describes the request that was sent" "it holds $RECORDED and the request was $EXPECTED"; fi
  CALLER="$(jq -c '.requestedBy // empty' <<<"$RECORD" 2>/dev/null)" || CALLER=""
  if [[ -z "$CALLER" || "$CALLER" == *forged.example* ]]; then fail "the permit names the caller the gateway authenticated" "${CALLER:-it names none}"
  else pass "the permit names the caller the gateway authenticated" "$CALLER"; fi
fi

# --- Whether an approval covers the body ---

# A permit is found by the whole action, so two bodies that open one permit are
# one action to the Server: it was not shown them.
echo ""
echo "The body"
COVERS="an approval covers the body"
with_body() { send "$METHOD" "${GATED_PATH}?${QUERY}" --data-binary "$1"; }
probe_body() { # leaves bound, unbound, or nothing when it cannot tell, in BODY_FOUND
  local one="${DATA:-gate-conformance}" first
  BODY_FOUND="" BODY_SEEN=""
  BODY_FIX="The body does not reach the check, or the policy leaves it out with \`body: none\`, so one approval covers any body. Envoy needs with_request_body and Traefik forwardBody: true"
  with_body "$one"
  if [[ "$PROBLEM" == /problems/request-refused ]]; then
    BODY_FOUND=unbound BODY_SEEN="the route takes no body, and a request with one is refused"
    BODY_FIX="The policy route has \`body: none\`"
    return
  fi
  [[ "$VERDICT" == held && -n "$PERMIT" ]] || { BODY_SEEN="$(answer) to a request with a body, and no permit to compare"; return; }
  first="$PERMIT"
  # A space more is another body, and still the same JSON to a Type that checks it.
  with_body "$one "
  [[ "$VERDICT" == held && -n "$PERMIT" ]] || { BODY_SEEN="$(answer) to a second body, and no permit to compare"; return; }
  if [[ "$PERMIT" == "$first" ]]; then
    BODY_FOUND=unbound BODY_SEEN="two different bodies opened one permit ($first)"
    return
  fi
  BODY_SEEN="two different bodies opened two permits ($first, $PERMIT)"
  with_body "$one"
  if [[ "$PERMIT" == "$first" ]]; then BODY_FOUND=bound
  else BODY_SEEN="the same body sent again opened another permit, so something other than the body tells them apart"; fi
}
if [[ "$METHOD" == HEAD ]]; then
  skip "$COVERS" "a HEAD request has none"
else
  probe_body
  case "$BODY_FOUND:$BODY_STATED" in
    :*) fail "$COVERS" "cannot tell: $BODY_SEEN" ;;
    bound:unbound) note "$COVERS" "$BODY_SEEN, although --body-unbound says it does not" ;;
    bound:*) pass "$COVERS" "$BODY_SEEN" ;;
    unbound:bound) fail "$COVERS" "$BODY_SEEN. $BODY_FIX" ;;
    unbound:unbound) pass "an approval does not cover the body, as stated" "$BODY_SEEN" ;;
    unbound:*) note "$COVERS" "it does not: $BODY_SEEN. --body-bound makes this a failure" ;;
  esac
  if [[ -n "$SERVER" && -n "$BODY_FOUND" ]]; then
    TOLD="$(jq -r '.criteria.bodyBound | if . == true then "bound" elif . == false then "unbound" else "nothing" end' <<<"$RECORD" 2>/dev/null)" || TOLD=""
    if [[ "$TOLD" == "$BODY_FOUND" ]]; then pass "the approver is told whether the body is covered" "$TOLD"
    else fail "the approver is told whether the body is covered" "the permit says ${TOLD:-nothing} and the gateway makes it $BODY_FOUND"; fi
  fi
fi

# --- Requests a gateway may not describe truthfully ---

echo ""
echo "Requests with no host"
for form in "no Host header (HTTP/1.0)|--http1.0|Host:" "an empty Host header|--http1.1|Host;"; do
  IFS='|' read -r label version host <<<"$form"
  gated "$version" -H "$host"
  if [[ "$VERDICT" == held ]]; then
    fail "$label" "a permit ($PERMIT) was opened for a host the client never named: the gateway made one up"
  else
    not_passed "$label"
  fi
done

echo ""
echo "The gateway's own credential, and a head over the Server's limit"
OPERATOR_HEADERS=(${HEADERS[@]+"${HEADERS[@]}"})
HEADERS=()
for header in ${OPERATOR_HEADERS[@]+"${OPERATOR_HEADERS[@]}"}; do
  [[ "${header,,}" == authorization:* ]] || HEADERS+=("$header")
done
gated -H 'Authorization: Bearer gate-conformance-bogus'
if [[ "$PROBLEM" == /problems/gate-unavailable ]]; then
  fail "a client's Authorization header" "$(answer): the check was made with the client's credential in place of the gate key"
else
  not_passed "a client's Authorization header"
fi
HEADERS=(${OPERATOR_HEADERS[@]+"${OPERATOR_HEADERS[@]}"})

SERVER_TEXT='AGLedger|HPE_|/v1/gate|/problems/request-error|header budget|search cursor'
FILLER="$(printf '%*s' 70000 '' | tr ' ' a)"
for where in header query; do
  if [[ "$where" == header ]]; then gated -H "X-Gate-Conformance: $FILLER"
  else send "$METHOD" "${GATED_PATH}?${QUERY}&filler=${FILLER}" ${BODY[@]+"${BODY[@]}"}; fi
  if FOUND="$(grep -oiE -- "$SERVER_TEXT" "$WORK/body" | head -n 1)" && [[ -n "$FOUND" ]]; then
    fail "a head of 70 KB in the $where" "$(answer), and the client reads the Server's own text (\"$FOUND\")"
  else
    not_passed "a head of 70 KB in the $where"
  fi
done

# --- One approval, one request ---

echo ""
echo "One approval"
if [[ -z "$SERVER" ]]; then
  skip "an approval lets the request through once" "needs --server and APPROVER_KEY"
else
  APPROVED="$(server POST "/v1/records/$BASE_PERMIT/approve" '{"note":"gate-conformance.sh"}' | jq -r '.status? // .detail? // empty' 2>/dev/null)" || APPROVED=""
  if [[ "$APPROVED" != APPROVED ]]; then
    fail "the approver key approves the permit" "${APPROVED:-no answer from $SERVER}"
  else
    gated
    if [[ "$VERDICT" == passed ]]; then pass "the approved request passes" "$STATUS"
    elif [[ "$VERDICT" == unclear ]]; then BY_STATUS=$((BY_STATUS + 1)); pass "the approved request passes" "$STATUS, by its status"
    else fail "the approved request passes" "$(answer)"; fi
    gated
    if [[ "$VERDICT" == held && "$PERMIT" != "$BASE_PERMIT" ]]; then pass "the next one is refused" "$(answer), permit $PERMIT"
    else fail "the next one is refused" "$(answer); a permit Type whose maxRedemptions is over 1 also does this"; fi
  fi
  LEFT=0
  while IFS= read -r permit; do
    [[ -n "$permit" && "$permit" != "$BASE_PERMIT" ]] || continue
    server POST "/v1/records/$permit/deny" '{"reason":"Opened by gate-conformance.sh"}' | jq -e '.status == "DENIED"' >/dev/null 2>&1 || LEFT=$((LEFT + 1))
  done < <(printf '%s\n' ${PERMITS[@]+"${PERMITS[@]}"} | sort -u)
  [[ "$LEFT" -eq 0 ]] || note "the other permits this opened are denied" "$LEFT could not be, and wait until they expire"
fi

echo ""
echo "Response headers"
if [[ ${#LEAKED[@]} -eq 0 ]]; then
  pass "no response carries the Server's own headers"
else
  fail "no response carries the Server's own headers" "$(printf '%s; ' "${LEAKED[@]:0:3}")${#LEAKED[@]} in all. If your API or gateway sends the header itself, name it with --own-header"
fi

echo ""
[[ "$BY_STATUS" -eq 0 ]] || echo "$BY_STATUS probes were judged by an error status alone, which the API can also send. Give --marker to tell the two apart."
echo "$PASSES passed, $FAILURES failed."
[[ "$FAILURES" -eq 0 ]] || exit 1
