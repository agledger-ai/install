#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# AGLedger: Generate Federation Keys
# =============================================================================
# Generates the one keypair a Server needs to federate with peers and prints it
# in .env-ready form:
#
#   AGLEDGER_FEDERATION_SIGNING_KEY=<base64>      ML-DSA-87 (ES384 on a FIPS host), signs outbound federation messages
#
# The public half + fingerprint are printed as comments. Hand the public half
# to peer operators out of band; they paste yours as `signingPublicKey`
# on their POST /federation/v1/peer handshake. There is no hub or gateway.
#
# Runs the generator inside the AGLedger image (--stdout mode), so no source
# checkout, Node.js, or pnpm is required on the host, and nothing is written to
# disk. The private key goes to stdout (a warning goes to stderr), so capture it
# straight into a secret store or your .env:
#
#   ./scripts/generate-federation-keys.sh >> compose/.env
#   ./scripts/generate-federation-keys.sh --algorithm ES384 >> compose/.env
#
# Then apply: docker compose up -d --force-recreate
# =============================================================================

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=lib-compose.sh
source "${SCRIPT_DIR}/lib-compose.sh"

usage() {
  sed -n '4,25p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

# --algorithm is the generator's own: ML-DSA-87 by default, ES384 on a FIPS
# host, and `--algorithm ES384` for a Server that peers with a FIPS one.
GENERATOR_ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --algorithm)
      [[ $# -ge 2 ]] || { echo "--algorithm takes ML-DSA-87 or ES384" >&2; exit 1; }
      GENERATOR_ARGS+=(--algorithm "$2"); shift 2 ;;
    --algorithm=*) GENERATOR_ARGS+=("$1"); shift ;;
    *) echo "Unknown argument '$1'. Usage:" >&2; usage >&2; exit 1 ;;
  esac
done

load_env
detect_db_mode
build_compose_cmd

# One-off container reusing the agledger-api service definition (carries the
# resolved image version). --no-deps so postgres is not started; --entrypoint
# forces node and drops the image's hardened --permission CMD. --stdout prints
# the key to stdout and writes nothing to disk, so no volume mount is needed.
# exec so the generator's exit status propagates.
# NODE_OPTIONS cleared for the same reason vault-verify.sh clears it: `run`
# inherits `env_file: .env`, --entrypoint drops the image's --permission, and
# Node refuses an --allow-fs-write or an --import from a process holding neither
# --permission nor --allow-fs-read. NODE_EXTRA_CA_CERTS is untouched.
exec "${COMPOSE[@]}" run --rm --no-deps \
  -e NODE_OPTIONS= \
  --entrypoint /nodejs/bin/node \
  agledger-api dist/scripts/generate-federation-keys.js --stdout ${GENERATOR_ARGS[@]+"${GENERATOR_ARGS[@]}"}
