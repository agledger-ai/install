#!/usr/bin/env bash
# AGLedger Helm Quick-Start: generates secrets and installs in one command.
#
# Re-running it against a release that already exists reconciles that release in
# place (`helm upgrade --install`) rather than refusing the name, so fixing a
# value costs a re-run and not an uninstall. On that path it generates no key,
# prompts for nothing, and changes only what the arguments of THIS run name.
#
# Usage:
#   curl -fsSL https://agledger.ai/helm-install.sh | bash
#   curl -fsSL https://agledger.ai/helm-install.sh | bash -s -- --db postgresql://user:pass@host/db
#   curl -fsSL https://agledger.ai/helm-install.sh | bash -s -- --bundled
#   curl -fsSL https://agledger.ai/helm-install.sh | bash -s -- --values my-values.yaml
#
# External-database TLS:
#   The image bundles the AWS RDS / Aurora root CA at /etc/ssl/certs/rds-global-bundle.pem.
#   It is applied by default whenever this run names an external database,
#   whether chosen interactively or passed with --db on the command line.
#     --ca-cert <path>   override the cert path (must exist inside the container)
#     --no-ca-cert       skip the cert (only safe for DBs that don't require TLS)
#   Either flag applies on a reconcile exactly as it does on a first install.
#   Without one, a release that already carries a CA of its own keeps it.
#
# Supply-chain verification:
#   Signatures are checked when cosign is present, and skipped with a warning
#   when it is not. The two levers, in opposite directions:
#     --skip-verify                 skip the check even where cosign exists (dev ONLY)
#     AGLEDGER_REQUIRE_VERIFY=true  refuse to install when it cannot be checked
#   Set AGLEDGER_REQUIRE_VERIFY for production and in CI: it is what makes
#   verification mandatory rather than best-effort.
#
# Air-gapped and mirrored installs:
#   --chart and --image point this script at your own copies, so the guided path
#   works inside an enclave. --chart also takes a local .tgz, which is what
#   `helm pull` produces on the connected side.
#     --chart ./agledger-chart-X.Y.Z.tgz --image registry.internal/agledger --version X.Y.Z
#   --version is the chart version. A mirror that tags the image differently
#   (a tag that is not X.Y.Z) names it with --image-tag, and the chart and the
#   key-generation pod both run that tag.
#   The chart runs three more images with their own values; pass them through:
#     --set postgres.bundled.image=... --set backup.image=... --set tests.image=...
#   Signatures are on Docker Hub and nowhere else, so a mirrored chart or image
#   cannot be checked here. Verify the release on the connected side, or offline
#   from the carried bundle with scripts/verify-release.sh, before mirroring it.
#
set -euo pipefail

# Where the chart and the image come from. Both are overridable so a mirror can
# serve them; both default to Docker Hub, which is the only place the release
# signatures live, so the defaults are also what "verifiable" means below.
#
# AGLEDGER_HELM_IMAGE, not AGLEDGER_IMAGE: that name is the Compose stack's
# image in .env and in install.sh, and a shell that had exported it for a
# Compose install would silently put this script on a mirror it never named.
DEFAULT_CHART="oci://registry-1.docker.io/agledger/agledger-chart"
DEFAULT_IMAGE_REPO="agledger/agledger"
CHART="${AGLEDGER_HELM_CHART:-$DEFAULT_CHART}"
IMAGE_REPO="${AGLEDGER_HELM_IMAGE:-$DEFAULT_IMAGE_REPO}"
# The image tag, when it is not the chart version. Empty means the image runs
# at --version (or at the chart's appVersion when no version is named).
IMAGE_TAG="${AGLEDGER_HELM_IMAGE_TAG:-}"
RELEASE="agledger"
NAMESPACE="default"
DB_URL=""
BUNDLED=false
EXTRA_VALUES=""
# An ARRAY, not a string. Pass-through arguments are advertised (`--set`, `-f`),
# and a string concatenation of them has to be re-split by the shell to become
# argv again: `--set config.orgName=Acme Corp` splits into two arguments, and a
# value carrying a quote or a `$(...)` is re-parsed as shell rather than passed
# on. Every consumer below iterates the array; nothing rebuilds the string.
EXTRA_ARGS=()
VERSION=""
# Whether THIS run's arguments named the version. VERSION is also filled from
# the release's own revisions on a reconcile, and from Docker Hub on a first
# install; only a version the operator named may move a release's image tag.
VERSION_GIVEN=false
CA_CERT=""
EXTERNAL_URL=""
# Bundled in the agledger/agledger image at build time. Covers AWS RDS / Aurora.
DEFAULT_RDS_CA="/etc/ssl/certs/rds-global-bundle.pem"
# The command an operator re-runs this script by, for the two messages that
# print one. Under the advertised `curl ... | bash` entry point there is no
# local file at all ($0 is the shell), so the command IS the pipeline; a run
# from a downloaded copy is re-run by that copy's own path. Printing a bare
# file name would be neither: `helm-install.sh` is not on anyone's PATH, and
# under curl|bash it is not on their disk.
installer_command() {
  case "${1##*/}" in
    bash|-bash|sh|-sh|dash|zsh|ksh) ;;
    *)
      if [[ -f "$1" ]]; then
        case "$1" in
          */*) printf 'bash %s' "$1"; return 0 ;;
          *)   printf 'bash ./%s' "$1"; return 0 ;;
        esac
      fi
      ;;
  esac
  printf 'curl -fsSL https://agledger.ai/helm-install.sh | bash -s --'
}
SELF="$(installer_command "$0")"

info()  { echo "  [*] $*"; }
error() { echo "  [!] $*" >&2; }
EXIT_EXPLAINED=false
fatal() { EXIT_EXPLAINED=true; echo "  [!] $*" >&2; exit 1; }

usage() {
  cat <<'USAGE'
  AGLedger Helm Quick-Start

  Usage:
    helm-install.sh [options]
    curl -fsSL https://agledger.ai/helm-install.sh | bash
    curl -fsSL https://agledger.ai/helm-install.sh | bash -s -- --bundled

  Options:
    --db <url>            External PostgreSQL connection string
    --bundled             Use the chart's bundled PostgreSQL
    --external-url <url>  Public URL this Server is reachable at. Signed into
                          every record as the issuer and recorded at the first
                          boot; changing it takes the issuer change procedure. Required
                          on a first install with no terminal to ask on.
    --namespace <ns>      Kubernetes namespace (default: default)
    --release <name>      Helm release name (default: agledger)
    --values <file>       Extra values file, passed to helm as -f
    --version <X.Y.Z>     Chart/image version. Required to verify signatures
                          when the version cannot be resolved from Docker Hub.
                          Omitted on an existing release, the run stays on the
                          version that release's own revisions name, and on
                          the image tag the release already runs.
    --chart <ref>         Chart to install (default: the Docker Hub OCI chart).
                          Takes an oci:// reference on your own registry, or a
                          local agledger-chart-X.Y.Z.tgz from `helm pull`.
    --image <repo>        Image repository (default: agledger/agledger). Point
                          it at your mirror; pass --version (or --image-tag)
                          too, so the mirror's tag is the one the chart runs.
    --image-tag <tag>     Image tag, apart from the chart version. For a mirror
                          whose tags are not the chart's version. The chart and
                          the key-generation pod both run it. Without it the
                          image runs at --version.
    --marketplace <id>    AWS Marketplace product id
    --ca-cert <path>      Database TLS root CA inside the container
                          (default: /etc/ssl/certs/rds-global-bundle.pem).
                          Applies on a reconcile as it does on a first install.
    --no-ca-cert          Skip the CA cert (only for a DB not requiring TLS).
                          Clears one a release already carries.
    --skip-verify         Skip signature verification (dev ONLY)
    --help, -h            Print this and exit

  Anything else is passed through to `helm upgrade --install` unchanged, so
  `--set key=value` and `-f other-values.yaml` work here. Arguments are kept
  as a list and handed to helm as one, so a value carrying a space or a quote
  reaches it whole.

  Re-running against an existing release reconciles it in place, including a
  release whose first install failed. The values that release already holds
  are carried forward onto the chart's defaults (helm's
  --reset-then-reuse-values); only what this run's arguments name is changed.

  Environment:
    AGLEDGER_REQUIRE_VERIFY=true    refuse to install when signatures cannot
                                    be checked. Set this in production and CI.
    AGLEDGER_SIGNING_ALGORITHM      ml-dsa-87 (default), ml-dsa-65 or es384.
    AGLEDGER_FIPS=true              run every pod under the image's FIPS
                                    provider (fips.enabled). Implies es384.
    AGLEDGER_HELM_CHART             same as --chart.
    AGLEDGER_HELM_IMAGE             same as --image.
    AGLEDGER_HELM_IMAGE_TAG         same as --image-tag.

  Air-gapped: point --chart and --image at your enclave's copies. The release
  signatures are on Docker Hub, so neither can be checked from in there; verify
  on the connected side, or offline against the release's carried bundle with
  scripts/verify-release.sh, before mirroring.

  Verify before running (each release publishes both files):
    R=https://github.com/agledger-ai/install/releases/latest/download
    curl -fsSLO $R/helm-install.sh -O $R/helm-install.sh.sha256
    sha256sum -c helm-install.sh.sha256 && bash helm-install.sh

  Docs: https://agledger.ai/docs
USAGE
}

# The advertised entry point is `curl ... | bash`, where the script's own source
# IS stdin. A bare `read` there consumes the next LINE OF THE SCRIPT as the
# operator's answer, and bash then parses the wreckage: a prompt below would
# swallow its own `case` statement and die on `syntax error near unexpected
# token ')'`, which reads like a truncated download rather than a script that
# cannot prompt.
#
# So prompts go to the controlling terminal, and where there is no terminal
# (CI, cron, a piped run with no tty) we take the default the prompt already
# advertises and say so, instead of asking a question nobody can answer.
# Probe by actually opening /dev/tty for reading: it exists inside containers
# and detached runs where `test -r` passes but open() fails with ENXIO.
TTY_IN=""
if (exec 3</dev/tty) 2>/dev/null; then
  TTY_IN=/dev/tty
elif [[ -t 0 ]]; then
  TTY_IN=/dev/stdin
fi

# A backgrounded run (`curl ... | bash &`) has a controlling terminal it is not
# in the foreground group of, so /dev/tty opens and then reading it raises
# SIGTTIN, whose default action STOPS the process: the install would sit at the
# prompt forever with no output explaining why. Ignoring the signal turns that
# read into a plain EIO failure, which falls through to the default below.
trap '' TTIN 2>/dev/null || true

# ask <varname> <prompt> <default> <flag-to-set-it-non-interactively>
ask() {
  local __var="$1" __prompt="$2" __default="$3" __flag="$4" __reply="" __ok=0
  if [[ -n "$TTY_IN" ]]; then
    # Prompt written separately rather than with `read -p` so the read's own
    # stderr can be dropped: the backgrounded case above surfaces there as a
    # raw "read error: 0: Input/output error" immediately before the line that
    # actually explains what happened.
    printf '%s' "$__prompt" >&2
    if read -r __reply <"$TTY_IN" 2>/dev/null; then __ok=1; fi
  fi
  # A nonzero `read` still assigns what it managed to consume, which is a real
  # answer when the operator ended the line with EOF instead of Enter. Only an
  # empty-handed failure is a fallback, and only that is worth narrating.
  # ASK_DEFAULTED says which happened, for a caller that must not take its
  # default without an answer (the issuer prompt).
  ASK_DEFAULTED=false
  if [[ "$__ok" -eq 0 && -z "$__reply" ]]; then
    ASK_DEFAULTED=true
    info "No terminal for input; using the default (${__default:-empty}). Pass ${__flag} to choose."
  fi
  printf -v "$__var" '%s' "${__reply:-$__default}"
}

while [[ $# -gt 0 ]]; do
  case $1 in
    # Before every probe below, because --help that answers "No Kubernetes
    # cluster available" is a script telling the operator to fix their cluster
    # in order to read what its own flags are.
    --help|-h)      usage; exit 0 ;;
    --db)           DB_URL="$2"; shift 2 ;;
    --external-url) EXTERNAL_URL="$2"; shift 2 ;;
    --bundled)      BUNDLED=true; shift ;;
    --namespace)    NAMESPACE="$2"; shift 2 ;;
    --release)      RELEASE="$2"; shift 2 ;;
    --values)       EXTRA_VALUES="$2"; shift 2 ;;
    --version)      VERSION="$2"; VERSION_GIVEN=true; shift 2 ;;
    --marketplace)  EXTRA_ARGS+=(--set "marketplace.productId=$2"); shift 2 ;;
    --ca-cert)      CA_CERT="$2"; shift 2 ;;
    --no-ca-cert)   CA_CERT="none"; shift ;;
    --chart)        CHART="$2"; shift 2 ;;
    --image)        IMAGE_REPO="$2"; shift 2 ;;
    --image-tag)    IMAGE_TAG="$2"; shift 2 ;;
    --skip-verify)  export AGLEDGER_SKIP_VERIFY=true; shift ;;
    *)              EXTRA_ARGS+=("$1"); shift ;;
  esac
done

# Keyless signature verification. The release pipeline signs
# the chart + image via GitHub OIDC -> Fulcio -> public Rekor. This bootstrap is
# advertised as curl|bash, so it MUST verify before it installs/runs anything.
AGLEDGER_SIGNER_IDENTITY_REGEXP='^https://github\.com/agledger-ai/agledger-api/\.github/workflows/.+@refs/tags/v.+$'
AGLEDGER_SIGNER_OIDC_ISSUER='https://token.actions.githubusercontent.com'

# verify_ref <oci-ref> <human-label>: fail-closed when cosign is present and
# verification fails; warn + proceed when cosign is absent (OOTB-first), unless
# AGLEDGER_REQUIRE_VERIFY=true.
verify_ref() {
  local ref="$1" label="$2"
  if [[ "${AGLEDGER_SKIP_VERIFY:-false}" == "true" ]]; then
    info "AGLEDGER_SKIP_VERIFY=true, skipping ${label} verification (dev/local ONLY)."
    return 0
  fi
  if ! command -v cosign >/dev/null 2>&1; then
    [[ "${AGLEDGER_REQUIRE_VERIFY:-false}" == "true" ]] \
      && fatal "cosign not installed and AGLEDGER_REQUIRE_VERIFY=true. Install cosign 3.x: https://docs.sigstore.dev/cosign/system_config/installation/"
    info "cosign not installed, cannot verify ${label}. Install cosign 3.x for supply-chain verification. Proceeding UNVERIFIED."
    return 0
  fi
  if cosign verify \
       --certificate-identity-regexp "$AGLEDGER_SIGNER_IDENTITY_REGEXP" \
       --certificate-oidc-issuer "$AGLEDGER_SIGNER_OIDC_ISSUER" \
       "$ref" >/dev/null 2>&1; then
    info "Verified ${label} signature (keyless, public Rekor): ${ref}"
    return 0
  fi
  fatal "Signature verification FAILED for ${label} (${ref}). Refusing to proceed. Override for dev ONLY: --skip-verify"
}

# Resolve a public Docker Hub tag -> immutable digest (sha256:...), or empty.
# Lets us verify + run the exact bytes by digest instead of a mutable tag.
resolve_dockerhub_digest() {
  local repo="$1" tag="$2" token
  command -v curl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 || return 0
  token=$(curl -fsSL --max-time 10 \
    "https://auth.docker.io/token?service=registry.docker.io&scope=repository:${repo}:pull" 2>/dev/null \
    | jq -r '.token // empty' 2>/dev/null)
  [[ -n "$token" ]] || return 0
  curl -fsSL --max-time 10 -o /dev/null -D - \
    -H "Authorization: Bearer $token" \
    -H "Accept: application/vnd.oci.image.index.v1+json" \
    -H "Accept: application/vnd.oci.image.manifest.v1+json" \
    -H "Accept: application/vnd.docker.distribution.manifest.list.v2+json" \
    -H "Accept: application/vnd.docker.distribution.manifest.v2+json" \
    "https://registry-1.docker.io/v2/${repo}/manifests/${tag}" 2>/dev/null \
    | awk 'tolower($1)=="docker-content-digest:"{print $2}' | tr -d '\r' || true
}

echo ""
echo "  AGLedger Helm Quick-Start"
echo "  ========================"
echo ""

# Check prerequisites
command -v helm >/dev/null 2>&1 || fatal "helm is required. Install: https://helm.sh/docs/intro/install/"
command -v kubectl >/dev/null 2>&1 || fatal "kubectl is required."
kubectl cluster-info >/dev/null 2>&1 || fatal "No Kubernetes cluster available. Check kubectl config."

# OpenShift admits pods with MustRunAsRange, so the chart's stock uid/gid
# request (65532) is rejected by the default restricted-v2 SCC. Detecting it
# here is the difference between a working install and an admission error
# naming a uid the operator never chose.
#
# Asks the cluster, not the workstation: `oc` on the PATH says nothing about
# which context kubectl is pointed at.
IS_OPENSHIFT=false
if kubectl api-versions 2>/dev/null | grep -q '^security\.openshift\.io/'; then
  IS_OPENSHIFT=true
fi

# Secret values go to helm through files, not the command line: an argument is
# world-readable through `ps` and /proc for the length of the install, and one
# of these is the private key every record on the chain is signed with.
#
# `--set-file` and not a `-f` values file: it keeps the same standing relative
# to an operator's `-f` that `--set` had, so values-file behaviour does not
# change. It does NOT keep the same standing relative to their `--set`, which is
# what `operator_named` above exists to handle. It also sidesteps `--set` value
# parsing, which splits on commas and would silently truncate a database
# password containing one.
#
# Created here rather than at the first write because the release-values
# snapshot below lands in it, and that snapshot can carry a database password.
SECRET_DIR=""

# How far this run got, for the report a stopped run ends with: `before` (helm
# has not been started), `helm`, `applied` (helm returned success and the pods
# are being waited on), `finished` (only the closing summary is left).
RUN_STAGE=before
INTERRUPTED=false
NAMESPACE_CREATED=false
# True while the key-generation pod may exist. Its log holds the key it made.
KEYGEN_POD=false
# True while helm's captured output has not been put on screen.
HELM_OUTPUT_PENDING=false
VAULT_KEY=""
# The release as it stood before helm ran.
PRIOR_REVISION=""
LAST_DEPLOYED_REVISION=""
RELEASE_ON_EXISTING_SECRET=false

# Run "$@" for at most $1 seconds, for a signal or EXIT handler. Returns its
# status, or 124 when it was given up on.
#
# In a process group of its own (`set -m`), so a second Ctrl-C at the terminal
# does not reach it: kubectl and helm install their own signal handling, which
# an ignored signal in this shell does not prevent. stdin is /dev/null because
# a background group that reads the terminal stops, and because under
# `curl | bash` stdin is this script.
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

# What helm records for the release, into RECORD_STATUS and RECORD_REVISION.
# Returns 0 when there is a record, 1 when helm says there is none, and 2 when
# it could not say, with helm's error in RECORD_ERROR. helm exits 1 for a
# missing release and for an unreachable cluster alike, so its message is what
# tells them apart. "$@" is an optional prefix (`run_bounded 10`).
read_release_record() {
  local status_out="${SECRET_DIR}/release-status" rc=0
  RECORD_STATUS="" RECORD_REVISION="" RECORD_ERROR=""
  "$@" helm status "$RELEASE" --namespace "$NAMESPACE" >"$status_out" 2>"${status_out}.err" || rc=$?
  if [[ "$rc" -eq 0 ]]; then
    RECORD_STATUS="$(sed -n 's/^STATUS: *//p' "$status_out" | head -1 || true)"
    RECORD_REVISION="$(sed -n 's/^REVISION: *//p' "$status_out" | head -1 || true)"
    return 0
  fi
  if grep -q 'release: not found' "${status_out}.err" 2>/dev/null; then return 1; fi
  RECORD_ERROR="$(tail -1 "${status_out}.err" 2>/dev/null || true)"
  return 2
}

# The release's own Secret holding VAULT_SIGNING_KEY, by the instance label the
# chart puts on everything it makes. Empty for `secrets.existingSecret`, which
# the operator owns and the chart does not label.
vault_key_secret() {
  kubectl get secret --namespace "$NAMESPACE" -l "app.kubernetes.io/instance=${RELEASE}" \
    -o jsonpath='{range .items[?(@.data.VAULT_SIGNING_KEY)]}{.metadata.name}{"\n"}{end}' 2>/dev/null \
    | head -1 || true
}

# The same, telling a cluster that did not answer (non-zero) from one that
# holds none (zero, and no output).
vault_key_secret_or_fail() {
  kubectl get secret --namespace "$NAMESPACE" -l "app.kubernetes.io/instance=${RELEASE}" \
    -o jsonpath='{range .items[?(@.data.VAULT_SIGNING_KEY)]}{.metadata.name}{"\n"}{end}'
}

# The key generated above is in the release Secret now and nowhere on screen,
# and the summary that prints it is not reached when the run stops short of it.
# $1 names that Secret when the caller has already asked for it.
report_unsaved_vault_key() {
  if [[ -n "$VAULT_KEY" ]]; then
    VAULT_KEY_SECRET="${1:-$(vault_key_secret)}"
    echo "  [!] The vault signing key this run generated is stored in Secret ${VAULT_KEY_SECRET:-<name from: kubectl get secret -n $NAMESPACE -l app.kubernetes.io/instance=$RELEASE>}." >&2
    echo "      Save it before anything else: kubectl get secret ${VAULT_KEY_SECRET:-<name>} -n $NAMESPACE -o jsonpath='{.data.VAULT_SIGNING_KEY}' | base64 --decode" >&2
    echo "      Running this installer again reuses that key and prints it." >&2
    if [[ -n "${VAULT_KEY_PIN:-}" ]]; then
      echo "      Its pin (not secret; give it to anyone who verifies this install offline): ${VAULT_KEY_PIN}" >&2
    fi
  elif [[ -n "${REUSED_VAULT_KEY:-}" && -n "${VAULT_KEY_PIN:-}" ]]; then
    echo "  [!] The vault signing key pin of the key this release already holds (not secret; give it to anyone who verifies this install offline): ${VAULT_KEY_PIN}" >&2
  fi
}

# Where the key this run generated is, on a run that stopped before its summary:
# in the release's Secret, or in none, or the cluster did not say.
report_generated_key() {
  local found="${SECRET_DIR}/key-secret"
  [[ -n "$VAULT_KEY" ]] || return 0
  if ! run_bounded 10 vault_key_secret_or_fail >"$found" 2>/dev/null; then
    echo "  [!] The cluster did not answer whether it holds the vault signing key this run generated." >&2
    echo "      If a Secret listed by this command holds VAULT_SIGNING_KEY, that is the only copy: keep it." >&2
    echo "        kubectl get secret -n $NAMESPACE -l app.kubernetes.io/instance=$RELEASE" >&2
  elif [[ -s "$found" ]]; then
    report_unsaved_vault_key "$(head -1 "$found")"
  else
    echo "  [!] No Secret of this release holds the vault signing key this run generated, so no pod can have" >&2
    echo "      signed with it, and there is nothing to save." >&2
  fi
}

# The command that writes the chart's Secret back from helm's own record of
# revision $1. The chart applies its Secret as a hook, which helm deletes and
# creates again on every upgrade, so a helm killed between the two leaves a
# release whose Secret is only in that record. The selector picks the hooks
# that are not Jobs: the Secret, and the ConfigMap and ServiceAccount beside it.
print_restore_secret() {
  echo "    helm get hooks ${RELEASE} --namespace ${NAMESPACE} --revision $1 \\" >&2
  echo "      | kubectl apply --namespace ${NAMESPACE} -f - -l 'app.kubernetes.io/instance=${RELEASE},!app.kubernetes.io/component'" >&2
}

# A release helm left pending, and the commands that clear it. helm refuses
# every upgrade of one, so no re-run of this installer gets past it.
# $1 = status, $2 = revision, $3 = true when the chart's Secret is known to be
# missing.
report_pending_record() {
  local status="$1" revision="$2" secret_missing="${3:-false}" kind=secret
  echo "" >&2
  echo "  helm records release '${RELEASE}' as ${status} (revision ${revision:-unknown}) in namespace '${NAMESPACE}':" >&2
  echo "  an install, upgrade or rollback of it started and never recorded an end. helm refuses" >&2
  echo "  every upgrade of the release until that is cleared." >&2
  echo "" >&2
  echo "  If another helm run is still working on it, let that finish. If none is:" >&2
  echo "" >&2
  if [[ "$secret_missing" == true ]]; then
    echo "  First write the release's Secret back. The cluster no longer has it, and helm's record" >&2
    echo "  of this revision holds the vault signing key and the database password that were in it:" >&2
    echo "" >&2
    print_restore_secret "${revision:-<revision>}"
    echo "" >&2
    echo "  Then clear the record:" >&2
    echo "" >&2
  fi
  if [[ -n "$LAST_DEPLOYED_REVISION" ]]; then
    echo "    helm rollback ${RELEASE} ${LAST_DEPLOYED_REVISION} --namespace ${NAMESPACE}" >&2
    echo "" >&2
    echo "  That returns the release to revision ${LAST_DEPLOYED_REVISION}, the last one deployed. A migration" >&2
    echo "  that already ran stays applied." >&2
  else
    case "${HELM_DRIVER:-secret}" in
      configmap|configmaps) kind=configmap ;;
    esac
    echo "    kubectl delete ${kind} sh.helm.release.v1.${RELEASE}.v${revision:-<revision>} --namespace ${NAMESPACE}" >&2
    echo "" >&2
    echo "  helm lists no deployed revision of this release, so there is none to roll back to. That" >&2
    echo "  command removes helm's record of the attempt and nothing it created: the Secret with" >&2
    echo "  the vault signing key and any database volume stay, and the next run takes them over." >&2
    echo "  Do not helm uninstall instead: on bundled PostgreSQL that deletes the database volume." >&2
  fi
  echo "" >&2
  echo "  Then run this installer again with the same arguments:" >&2
  echo "    ${SELF} <the same arguments>" >&2
}

# report_pending_record for a release this run found pending after it started
# helm. Whether the chart's Secret survived decides which commands are safe, so
# with no answer to that it prints none.
report_left_pending() {
  local found="${SECRET_DIR}/chart-secret" missing=false
  if ! operator_named secrets.existingSecret && ! values_files_declare declares_existing_secret \
     && ! { [[ "$RELEASE_EXISTS" == true ]] && [[ "$RELEASE_ON_EXISTING_SECRET" == true ]]; }; then
    if ! run_bounded 10 chart_secret >"$found" 2>/dev/null; then
      echo "  [!] helm left release '${RELEASE}' ${RECORD_STATUS}, and refuses every upgrade of it until that is cleared." >&2
      echo "      Run this installer again once the cluster answers: it prints the command that clears it." >&2
      return 0
    fi
    [[ -s "$found" ]] || missing=true
  fi
  report_pending_record "$RECORD_STATUS" "$RECORD_REVISION" "$missing"
}

# Where a run that stopped without explaining itself leaves the install. Every
# cluster call is bounded: the API server may be what stopped answering.
stopped_standing() {
  local rc=0
  case "$RUN_STAGE" in
    before)
      echo "  [!] This run had not started helm, so it changed nothing in release '${RELEASE}' (namespace '${NAMESPACE}')." >&2
      if [[ "$NAMESPACE_CREATED" == true ]]; then
        echo "      It had created the namespace, which stays." >&2
      fi
      if [[ -n "$VAULT_KEY" ]]; then
        echo "      The vault signing key it generated went nowhere and is discarded; the next run makes another." >&2
      fi
      echo "      To install, run it again with the same arguments:" >&2
      echo "        ${SELF} <the same arguments>" >&2
      return 0 ;;
    finished)
      echo "  [!] The install had finished; only its closing summary was cut short." >&2
      report_generated_key
      echo "      Running this installer again changes nothing it already applied, and prints the summary:" >&2
      echo "        ${SELF} <the same arguments>" >&2
      return 0 ;;
    applied)
      echo "  [!] helm had finished: its manifests are applied. This run ended while it was waiting for the" >&2
      echo "      migration or the pods, which carry on in the cluster without it. Whether they are up:" >&2
      echo "        kubectl get pods -n ${NAMESPACE} -l app.kubernetes.io/instance=${RELEASE}" >&2
      report_generated_key
      echo "      Running this installer again waits for them and prints the closing steps:" >&2
      echo "        ${SELF} <the same arguments>" >&2
      return 0 ;;
  esac

  read_release_record run_bounded 10 || rc=$?
  if [[ "$rc" -eq 2 ]]; then
    echo "  [!] This run ended while helm was working on release '${RELEASE}', and the cluster did not answer" >&2
    echo "      how helm left it${RECORD_ERROR:+ (${RECORD_ERROR})}. Ask it before anything else:" >&2
    echo "        helm status ${RELEASE} --namespace ${NAMESPACE}" >&2
    echo "      Then run this installer again with the same arguments. If helm left the release pending, that" >&2
    echo "      run says so and prints the command that clears it." >&2
  elif [[ "$rc" -eq 1 ]]; then
    echo "  [!] helm has no record of release '${RELEASE}', so it applied nothing. Run this installer again with" >&2
    echo "      the same arguments: ${SELF} <the same arguments>" >&2
  elif [[ -n "$PRIOR_REVISION" && "$RECORD_REVISION" == "$PRIOR_REVISION" ]]; then
    echo "  [!] helm had not recorded a new revision: release '${RELEASE}' is still at revision ${RECORD_REVISION} (${RECORD_STATUS})." >&2
    echo "      Run this installer again with the same arguments: ${SELF} <the same arguments>" >&2
  else
    case "$RECORD_STATUS" in
      pending-*)
        report_left_pending ;;
      deployed)
        echo "  [!] helm records revision ${RECORD_REVISION} of release '${RELEASE}' as deployed: its manifests are applied. This" >&2
        echo "      run did not wait for the pods. Run it again to do that, with the same arguments:" >&2
        echo "        ${SELF} <the same arguments>" >&2 ;;
      *)
        echo "  [!] helm records revision ${RECORD_REVISION:-unknown} of release '${RELEASE}' as ${RECORD_STATUS:-in a state it did not name}. A Job it had started" >&2
        echo "      (the migration, the database check) can still be running. Nothing has to be removed: run" >&2
        echo "      this installer again with the same arguments, and it carries on from there:" >&2
        echo "        ${SELF} <the same arguments>" >&2 ;;
    esac
  fi
  report_generated_key
}

cleanup() {
  # Capture first: anything run before this read would overwrite $?.
  local status=$?
  # A signal in here would restart the handler, or end it before it has said
  # where things stand.
  trap '' INT TERM HUP PIPE
  set +e
  if [[ "$HELM_OUTPUT_PENDING" == true ]]; then
    cat "${SECRET_DIR}/helm.out"
    cat "${SECRET_DIR}/helm.err" >&2
  fi
  # The key files go before anything that can take time. The directory made in
  # their place holds only what helm and kubectl answer below.
  [[ -n "$SECRET_DIR" ]] && rm -rf "$SECRET_DIR"
  SECRET_DIR="$(mktemp -d 2>/dev/null)"
  if [[ "$KEYGEN_POD" == true ]]; then
    if ! run_bounded 15 kubectl delete pod agledger-keygen --namespace "$NAMESPACE" --ignore-not-found --wait=false >/dev/null 2>&1; then
      echo "  [!] The key-generation pod could not be deleted, and its log holds the private key it made. Delete it:" >&2
      echo "        kubectl delete pod agledger-keygen --namespace ${NAMESPACE} --ignore-not-found" >&2
    fi
  fi
  if [[ "$INTERRUPTED" == true ]] || [[ "$status" -ne 0 && "$EXIT_EXPLAINED" != true ]]; then
    stopped_standing
  fi
  [[ -n "$SECRET_DIR" ]] && rm -rf "$SECRET_DIR"
  return 0
}
trap cleanup EXIT

# INT, TERM, HUP (a dropped SSH session) and PIPE (the reader of a piped run is
# gone) all end the run through `exit`, so the EXIT trap runs with a non-zero
# status. PIPE is ignored from here on: a failed write must not end the script
# before that trap has run to its end.
handle_signal() {
  trap '' INT TERM HUP PIPE
  set +e
  INTERRUPTED=true
  echo "" >&2
  if [[ "$1" == PIPE ]]; then
    echo "  [!] Interrupted: what was reading this run's output is gone." >&2
  else
    echo "  [!] Interrupted ($1)." >&2
  fi
  exit "$2"
}
trap 'handle_signal INT 130' INT
trap 'handle_signal TERM 143' TERM
trap 'handle_signal HUP 129' HUP
trap 'handle_signal PIPE 141' PIPE

# A run ended by KILL or a power loss runs no trap and leaves its directory,
# private key included. The name carries the pid of the run that made it, so one
# that is still going keeps its own.
remove_stale_secret_dirs() {
  local dir pid
  for dir in "${TMPDIR:-/tmp}"/agledger-helm-install.*.*; do
    [[ -d "$dir" && ! -L "$dir" && -O "$dir" ]] || continue
    pid="${dir##*/agledger-helm-install.}"
    pid="${pid%%.*}"
    [[ "$pid" =~ ^[0-9]+$ ]] || continue
    kill -0 "$pid" 2>/dev/null && continue
    [[ -n "$(find "$dir" -prune -mmin +60 2>/dev/null)" ]] || continue
    rm -rf "$dir"
    info "Removed ${dir}, left by a run that was killed. It can hold a private key."
  done
}
remove_stale_secret_dirs

SECRET_DIR=$(mktemp -d "${TMPDIR:-/tmp}/agledger-helm-install.$$.XXXXXX")
chmod 700 "$SECRET_DIR"
# mktemp honours TMPDIR, and the path ends up inside a `--set-file` argument.
# helm's own strvals parser splits that argument on commas and reads a
# backslash as an escape, so neither can be quoted around. A quote or a space
# is refused with them: a TMPDIR carrying one is not a path this script should
# be building helm arguments out of. Name the cause rather than let helm report
# "unexpected arguments".
case "$SECRET_DIR" in
  *[,\\\'\"[:space:]]*) fatal "TMPDIR path contains a space, quote, comma or backslash (${SECRET_DIR}); helm cannot read a secret from it. Set TMPDIR to a simple path and re-run." ;;
esac

# Does this release already exist? `helm install` refuses a name that is in use,
# so with it the ONLY way to correct a value would be `helm uninstall` and a
# fresh install, which on a bundled-PG release means the database too. The
# install is a `helm upgrade --install`, and everything below that would
# generate, prompt for, or overwrite state reads this first.
#
# A FAILED release counts as existing: helm keeps the name, and `helm upgrade`
# is what clears it. That is the common case here, since the release most in
# need of a re-run is the one whose first install did not finish.
RELEASE_EXISTS=false
RELEASE_VALUES="${SECRET_DIR}/release-values.yaml"
: > "$RELEASE_VALUES"
chmod 600 "$RELEASE_VALUES"
# "No such release" is helm's own answer and nothing else's: an API server that
# timed out or a refused read, taken for a first install, generates a vault key
# and drops the release's values over a live chain.
RECORD_RC=0
read_release_record || RECORD_RC=$?
if [[ "$RECORD_RC" -eq 2 ]]; then
  fatal "helm could not say whether release '${RELEASE}' exists in namespace '${NAMESPACE}', and installing over one that does would replace the key its chain is signed with. Nothing was changed. helm said: ${RECORD_ERROR:-nothing}. Check: helm status ${RELEASE} --namespace ${NAMESPACE}"
fi
if [[ "$RECORD_RC" -eq 0 ]] \
   && ! helm list --namespace "$NAMESPACE" --uninstalled -q 2>/dev/null | grep -qx -- "$RELEASE"; then
  # `helm status` also succeeds for a release left behind by
  # `helm uninstall --keep-history`: the name and the revision history survive,
  # every resource is gone. helm's own `--install` routes THAT to the install
  # path and drops the reuse flag with it, so treating it as existing here would
  # leave the chart with no vault key and no issuer, and a first-install failure
  # to explain it. `helm list --uninstalled` is helm's own name for the state,
  # so this cannot drift from the branch helm will take.
  RELEASE_EXISTS=true
  # The values the operator supplied, and only those. `-o yaml` rather than the
  # default table form, which prefixes a "USER-SUPPLIED VALUES:" header the
  # `declares_*` matchers below would have to know about; without it this is the
  # same YAML shape a values file has and they read it unchanged. It can carry a
  # database password, which is why it lives under SECRET_DIR.
  #
  # A failure here is fatal, not swallowed. Every `release_declares` consumer
  # reads this file, an unreadable one is indistinguishable from a release that
  # declares nothing, and the consequence of that mistake is the issuer prompt
  # defaulting to https://localhost over the permanent issuer of a live chain.
  # Refuse rather than guess.
  if ! helm get values "$RELEASE" --namespace "$NAMESPACE" -o yaml >"$RELEASE_VALUES" 2>/dev/null; then
    fatal "Release '${RELEASE}' exists in namespace '${NAMESPACE}' but its values could not be read, and this run would have to guess what it already holds. The issuer is recorded in the database and a different one refuses to boot, so it stops instead of guessing. Check: helm get values ${RELEASE} --namespace ${NAMESPACE}"
  fi
  info "Release '${RELEASE}' already exists in namespace '${NAMESPACE}'; reconciling it in place."
fi

# True when the existing release already answers for a value, so this run has no
# business asking for one or generating one. Always false on a first install.
release_declares() {
  [[ "$RELEASE_EXISTS" == true ]] && "$@" "$RELEASE_VALUES"
}

# `secrets.existingSecret:` or `secrets.vaultSigningKey:` with a value, under the
# top-level `secrets:` block. Same shape as the issuer matcher, and for the same
# reason: `existingSecret` also appears under `postgres` and under `ingress.tls`.
declares_secrets_key() {
  awk '
    /^[^[:space:]#]/ { top = $0; sub(/:.*/, "", top) }
    top == "secrets" && /^[[:space:]]+(existingSecret|vaultSigningKey):[[:space:]]*[^[:space:]#]/ { found = 1 }
    END { exit found ? 0 : 1 }
  ' "$1" 2>/dev/null
}

declares_existing_secret() {
  awk '
    /^[^[:space:]#]/ { top = $0; sub(/:.*/, "", top) }
    top == "secrets" && /^[[:space:]]+existingSecret:[[:space:]]*[^[:space:]#]/ { found = 1 }
    END { exit found ? 0 : 1 }
  ' "$1" 2>/dev/null
}
# Custody by KMS: the process holds no key, and the chart refuses a vault
# signing key beside the ARN.
declares_kms_key() {
  awk '
    /^[^[:space:]#]/ { top = $0; sub(/:.*/, "", top) }
    top == "signing" && /^[[:space:]]+kmsKeyArn:[[:space:]]*[^[:space:]#"'"'"']/ { found = 1 }
    top == "signing" && /^[[:space:]]+kmsKeyArn:[[:space:]]*["'"'"'][^"'"'"']/ { found = 1 }
    END { exit found ? 0 : 1 }
  ' "$1" 2>/dev/null
}

# The Secret the chart manages for this release, or empty. Non-zero when the
# cluster did not answer.
chart_secret() {
  kubectl get secret --namespace "$NAMESPACE" -l "app.kubernetes.io/instance=${RELEASE}" \
    -o jsonpath='{range .items[?(@.data.API_KEY_SECRET)]}{.metadata.name}{"\n"}{end}' 2>/dev/null
}

# The database TLS CA cert path a values file names under
# `config.nodeExtraCaCerts`, or empty when it names none. Read the same shape
# declares_issuer/release_issuer use for the issuer: a top-level `config:`
# block naming the key.
#
# An explicitly EMPTY value reads back as empty, and that is the whole point:
# `--no-ca-cert` records `config.nodeExtraCaCerts: ""` in the release's own
# values, which is how the chart's configmap reads "no CA at all". A matcher
# that answered "this release has a CA" to that string left a release with no
# CA keeping the one it does not have, and the --db default below never
# applied on the re-run that most needed it.
ca_cert_in() {
  awk '
    /^[^[:space:]#]/ { top = $0; sub(/:.*/, "", top) }
    top == "config" && /^[[:space:]]+nodeExtraCaCerts:[[:space:]]*/ {
      v = $0
      sub(/^[[:space:]]+nodeExtraCaCerts:[[:space:]]*/, "", v)
      sub(/[[:space:]]+#.*/, "", v)
      gsub(/["'"'"']/, "", v)
      sub(/[[:space:]]+$/, "", v)
      # YAML nulls are a cert the release does not have, the same as "".
      if (v == "null" || v == "Null" || v == "NULL" || v == "~") { v = "" }
      print v; exit
    }
  ' "$1" 2>/dev/null || true
}

# The `image.tag` a values file names, or empty when it names none. Same shape
# as ca_cert_in: a top-level `image:` block naming the key.
image_tag_in() {
  awk '
    /^[^[:space:]#]/ { top = $0; sub(/:.*/, "", top) }
    top == "image" && /^[[:space:]]+tag:[[:space:]]*/ {
      v = $0
      sub(/^[[:space:]]+tag:[[:space:]]*/, "", v)
      sub(/[[:space:]]+#.*/, "", v)
      gsub(/["'"'"']/, "", v)
      sub(/[[:space:]]+$/, "", v)
      if (v == "null" || v == "Null" || v == "NULL" || v == "~") { v = "" }
      print v; exit
    }
  ' "$1" 2>/dev/null || true
}

# True when the release's own recorded values already carry a CA cert to keep.
declares_ca_cert() {
  [[ -n "$(ca_cert_in "$1")" ]]
}

# The CA cert path the existing release already carries, or empty. Read for
# one purpose: naming which cert this run is keeping when the --db default
# below would otherwise --set over a custom CA the release already holds.
release_ca_cert() {
  ca_cert_in "$RELEASE_VALUES"
}

# `--reset-then-reuse-values` (applied to HELM_CMD further down) and the
# `helm get metadata`/`helm history` reads the version-adopt block just below
# this both need helm 3.14+. Checked here, once, before either one runs, so a
# reconcile on an older helm fails on ITS OWN unmet requirement instead of
# reaching the version-adopt block and failing on "helm get metadata: unknown
# command" with no explanation of why that command doesn't exist.
if [[ "$RELEASE_EXISTS" == true ]] \
   && ! helm upgrade --help 2>/dev/null | grep -q -- '--reset-then-reuse-values'; then
  fatal "This helm has no --reset-then-reuse-values (added in helm 3.14), and reconciling '${RELEASE}' without it either resets every value you set at install time or pins the old chart's defaults over the new chart's, and cannot read the deployed version safely either. Upgrade helm, or run \`helm upgrade\` yourself against your own values file."
fi

# The newest revision of the release whose status is one of the `|`-separated
# list in $1. Empty when there is none.
#
# `helm get metadata` with no --revision answers for the LAST revision, not
# the one actually serving traffic: after a failed upgrade (the new revision
# FAILED, the previous one is still `deployed`), the last revision is the
# failed one, and adopting its version would move the install to the very
# version that just failed to roll out. `helm history` is what names which
# revision holds which status; `revision_chart_version` then reads the one
# this picks.
#
# `|| true` on BOTH branches. A failing `helm history` under `pipefail` makes
# the pipeline non-zero, and the caller assigns this in a plain
# `VAR="$(release_revision ...)"`, which `set -e` exits on: the run would end
# on the "reconciling it in place" line with no error of its own. Answering
# empty instead reaches the refusal, which names what to do.
release_revision() {
  local want="$1"
  if command -v jq >/dev/null 2>&1; then
    helm history "$RELEASE" --namespace "$NAMESPACE" -o json 2>/dev/null \
      | jq -r --arg want "$want" \
          '($want | split("|")) as $w | [.[] | select(.status as $st | $w | index($st))] | sort_by(.revision) | last | .revision // empty' \
          2>/dev/null || true
  else
    # No jq: `helm history -o yaml` is a flat list of flat records, in a fixed
    # field order (revision, updated, status, chart, app_version, then
    # description; sigs.k8s.io/yaml preserves JSON key order), so "revision"
    # always precedes the "status" it belongs to and a sequential scan cannot
    # attribute one record's status to a different record's revision. The
    # first key of each record is rendered on the same line as the list
    # marker ("- revision: 1"), every other key on its own 2-space-indented
    # line ("  status: deployed"), so both forms are matched and the value is
    # read from the last field either way.
    { helm history "$RELEASE" --namespace "$NAMESPACE" -o yaml 2>/dev/null \
      | awk -v want="$want" '
          BEGIN { n = split(want, list, "|"); for (i = 1; i <= n; i++) { ok[list[i]] = 1 } }
          /^- revision: |^  revision: / { r = $NF }
          /^- status: |^  status: /     { if ($NF in ok) print r }
        ' | tail -1; } || true
  fi
}

# The chart version one revision of the release was installed from, or empty.
# `|| true` for the same reason release_revision carries it.
revision_chart_version() {
  local rev="$1"
  [[ -n "$rev" ]] || return 0
  if command -v jq >/dev/null 2>&1; then
    helm get metadata "$RELEASE" --namespace "$NAMESPACE" --revision "$rev" -o json 2>/dev/null \
      | jq -r '.version // empty' 2>/dev/null || true
  else
    # No jq: `helm get metadata -o yaml` is a flat scalar document, so a
    # plain line match on `version:` cannot collide with a nested key of the
    # same name.
    { helm get metadata "$RELEASE" --namespace "$NAMESPACE" --revision "$rev" -o yaml 2>/dev/null \
      | sed -n 's/^version: *"\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' | head -1; } || true
  fi
}

# The statuses a revision can hold and still be one this run may reconcile on.
# `uninstalling` is deliberately absent: a release part-way through
# `helm uninstall` has resources mid-deletion, helm does not refuse an upgrade
# against it, and reinstalling over one is not what a re-run of this script
# means. That state refuses below and `report_pending_state` names the way out.
ATTEMPTED_STATUSES='failed|pending-install|pending-upgrade|pending-rollback|superseded'

# helm refuses an upgrade of a pending release before it runs a single hook, so
# this run would spend a version lookup and a signature check to be told so.
if [[ "$RELEASE_EXISTS" == true ]]; then
  PRIOR_REVISION="$RECORD_REVISION"
  LAST_DEPLOYED_REVISION="$(release_revision deployed)"
  if declares_existing_secret "$RELEASE_VALUES"; then RELEASE_ON_EXISTING_SECRET=true; fi
  if [[ "$RECORD_STATUS" == pending-* ]]; then
    SECRET_MISSING=false
    if [[ "$RELEASE_ON_EXISTING_SECRET" != true ]]; then
      FOUND_SECRET="$(chart_secret)" \
        || fatal "Release '${RELEASE}' is ${RECORD_STATUS}, and the cluster did not answer whether its Secret is still there, which decides how to clear that safely. Check: kubectl get secret --namespace ${NAMESPACE} -l app.kubernetes.io/instance=${RELEASE}, then run this installer again."
      [[ -n "$FOUND_SECRET" ]] || SECRET_MISSING=true
    fi
    report_pending_record "$RECORD_STATUS" "$RECORD_REVISION" "$SECRET_MISSING"
    fatal "This run changed nothing."
  fi
fi

# On an existing release, a run with no --version must not silently move the
# chart/image version. Nothing else in this script sets --version in that
# case: helm's own OCI resolution defaults an unset --version to the newest
# published tag, and so does the Docker Hub lookup just below when
# verification runs. Neither one warns before doing it. Read the version off
# the release itself instead.
#
# Two revisions can answer, in this order:
#   - the newest `deployed` one, which is what is actually serving;
#   - failing that, the newest revision of any status, which is what the last
#     attempt named. A release whose every revision is `failed` or `pending-*`
#     is the ordinary shape of a first install that died in the migrate hook,
#     and that is precisely the release the failure report tells the operator
#     to run this installer against again. Reconciling on the version that
#     attempt already named moves nothing; resolving the newest published tag
#     from Docker Hub would.
# Only a release that names no readable chart version at all is refused, and
# then --version is the one thing that can answer.
if [[ -z "$VERSION" ]] && [[ "$RELEASE_EXISTS" == true ]]; then
  ADOPT_REVISION="$(release_revision deployed)"
  ADOPT_FROM="deployed"
  if [[ -z "$ADOPT_REVISION" ]]; then
    ADOPT_REVISION="$(release_revision "$ATTEMPTED_STATUSES")"
    ADOPT_FROM="last-attempt"
  fi
  if [[ -z "$ADOPT_REVISION" ]]; then
    fatal "Release '${RELEASE}' exists in namespace '${NAMESPACE}' but none of its revisions is one this run can reconcile on: none is deployed, and none is a finished or failed install or upgrade. A release part-way through 'helm uninstall' is the usual cause. Finish or reverse that first, or pass --version X.Y.Z to reconcile on the version you intend. Check: helm history ${RELEASE} --namespace ${NAMESPACE}"
  fi
  ADOPT_VERSION="$(revision_chart_version "$ADOPT_REVISION")"
  if [[ -z "$ADOPT_VERSION" ]]; then
    fatal "Release '${RELEASE}' exists in namespace '${NAMESPACE}' but revision ${ADOPT_REVISION} names no chart version this run can read, so it cannot tell what version to reconcile on. Pass --version X.Y.Z to reconcile on the version you intend. Check: helm history ${RELEASE} --namespace ${NAMESPACE}"
  fi
  VERSION="$ADOPT_VERSION"
  if [[ "$ADOPT_FROM" == "deployed" ]]; then
    info "No --version given; keeping the version this release is already on (revision ${ADOPT_REVISION}): $VERSION"
  else
    info "No revision of '${RELEASE}' has reached 'deployed' status yet, so there is no running version to keep."
    info "Reconciling on the version its last attempt used (revision ${ADOPT_REVISION}): $VERSION"
  fi
fi

# Resolve a concrete version so the chart + image can be pinned AND verified.
# cosign needs a concrete tag, not a floating "latest". Only reached on a FIRST
# install: an existing release either adopted a version off its own revisions
# above, or this script already refused rather than reach here with VERSION
# still empty.
#
# Not attempted against a mirrored chart: the tag list comes from Docker Hub,
# and an enclave that cannot reach it would wait out the timeout to learn a
# version its own registry may not even carry. There the operator names it.
if [[ -z "$VERSION" ]] && [[ "$CHART" != "$DEFAULT_CHART" ]]; then
  if [[ -n "$IMAGE_TAG" ]]; then
    info "Chart is not the Docker Hub one, so no version was resolved from it. The image tag is ${IMAGE_TAG}, as given."
  else
    info "Chart is not the Docker Hub one, so no version was resolved from it. Pass --version X.Y.Z to pin the image tag."
  fi
elif [[ -z "$VERSION" ]] && [[ "${AGLEDGER_SKIP_VERIFY:-false}" != "true" ]]; then
  if command -v curl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
    # `|| true`: under `set -euo pipefail` a no-match `grep` would otherwise abort
    # the whole script instead of falling through to the graceful message below.
    #
    # Field-wise numeric sort, not `sort -V`: -V is GNU-only and BSD sort
    # (macOS) errors out, which would silently resolve no version at all. The
    # grep ahead of it leaves only bare numeric triples, where the two
    # orderings agree (1.9.0 < 1.10.0 included).
    VERSION=$(curl -fsSL --max-time 10 \
      "https://hub.docker.com/v2/repositories/agledger/agledger-chart/tags?page_size=100" 2>/dev/null \
      | jq -r '.results[].name' 2>/dev/null \
      | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -t. -k1,1n -k2,2n -k3,3n | tail -1 || true)
    [[ -n "$VERSION" ]] && info "Resolved latest chart version: $VERSION"
  fi
  [[ -z "$VERSION" ]] && info "Could not resolve a concrete version to verify. Pass --version X.Y.Z to enable verification."
fi

# Verify the chart and the image before installing / running them.
# Resolve the image to a digest and verify THAT (not the mutable tag), so the
# keygen pod below runs exactly the bytes we verified, with no verify-then-repoint gap.
IMAGE_REF_TAG="${IMAGE_TAG:-$VERSION}"
IMG_REF="${IMAGE_REPO}${IMAGE_REF_TAG:+:$IMAGE_REF_TAG}"

# A release signature is an OCI referrer on Docker Hub. `helm pull` writes a
# .tgz that carries none, and every way of copying an image to a mirror drops
# them except `oras cp -r`, so a mirrored artifact cannot be checked here.
#
# The two are judged separately. Overriding one does not make the other
# unverifiable, and treating them as one flag meant `--image <mirror>` silently
# stopped checking the Docker Hub chart it was still installing.
CHART_MIRRORED=false
IMAGE_MIRRORED=false
[[ "$CHART" != "$DEFAULT_CHART" ]] && CHART_MIRRORED=true
[[ "$IMAGE_REPO" != "$DEFAULT_IMAGE_REPO" ]] && IMAGE_MIRRORED=true

if [[ "$CHART_MIRRORED" == true || "$IMAGE_MIRRORED" == true ]] \
   && [[ "${AGLEDGER_REQUIRE_VERIFY:-false}" == "true" ]]; then
  MIRRORED_WHAT="chart ${CHART}"
  [[ "$CHART_MIRRORED" == true && "$IMAGE_MIRRORED" == true ]] && MIRRORED_WHAT="chart ${CHART} and image ${IMAGE_REPO}"
  [[ "$CHART_MIRRORED" == false ]] && MIRRORED_WHAT="image ${IMAGE_REPO}"
  echo "  [!] AGLEDGER_REQUIRE_VERIFY=true, and this run installs a mirrored ${MIRRORED_WHAT}," >&2
  echo "  [!] which carries no release signature to check." >&2
  echo "  [!] Verify the release first, offline from its carried bundle:" >&2
  echo "  [!]   ./scripts/verify-release.sh --version <X.Y.Z> --image ${IMAGE_REPO} --bundle-dir <dir>" >&2
  fatal "Then re-run without AGLEDGER_REQUIRE_VERIFY; this run will say that it verified nothing."
fi

if [[ -n "$VERSION" || -n "$IMAGE_TAG" ]]; then
  if [[ -z "$VERSION" ]]; then
    :
  elif [[ "$CHART_MIRRORED" == true ]]; then
    info "Chart ${CHART} is not the signed Docker Hub chart. NOTHING VERIFIES IT on this run."
  else
    verify_ref "registry-1.docker.io/agledger/agledger-chart:$VERSION" "Helm chart"
  fi
  if [[ "$IMAGE_MIRRORED" == true ]]; then
    info "Image ${IMAGE_REPO} is a mirror, and the release signature does not travel with one."
    info "NOTHING VERIFIES IT on this run. Check it with scripts/verify-release.sh."
  else
    IMG_DIGEST=$(resolve_dockerhub_digest agledger/agledger "$IMAGE_REF_TAG")
    if [[ "${IMG_DIGEST:-}" == sha256:* ]]; then
      verify_ref "registry-1.docker.io/agledger/agledger@$IMG_DIGEST" "container image"
      IMG_REF="agledger/agledger@$IMG_DIGEST"
    else
      verify_ref "registry-1.docker.io/agledger/agledger:$IMAGE_REF_TAG" "container image"
    fi
  fi
elif [[ "${AGLEDGER_SKIP_VERIFY:-false}" != "true" ]] && [[ "${AGLEDGER_REQUIRE_VERIFY:-false}" == "true" ]]; then
  fatal "AGLEDGER_REQUIRE_VERIFY=true but no concrete version to verify. Pass --version X.Y.Z."
fi

# Determine database mode.
#
# On an existing release, silence: the prompt below defaults to BUNDLED, so a
# re-run that only meant to correct the issuer would answer "1" for an operator
# with no terminal and hand an external-database install a bundled PostgreSQL.
# The release already names its database and --reset-then-reuse-values carries
# that forward; only --db or --bundled on THIS run changes it.
if [[ -n "$DB_URL" ]]; then
  info "Using external database"
  # The CA cert this run applies is resolved further down, next to where it is
  # sent, because the guards that decide it (operator_named,
  # values_files_declare) are declared below this block.
elif [[ "$BUNDLED" == "true" ]]; then
  info "Using bundled PostgreSQL (dev/test only)"
elif [[ "$RELEASE_EXISTS" == true ]]; then
  info "Keeping the database configuration the release already has. Pass --db <url> or --bundled to change it."
else
  echo ""
  echo "  Choose a database option:"
  echo "    1) Bundled PostgreSQL (free, dev/test)"
  echo "    2) External database (Aurora, RDS, Cloud SQL)"
  echo ""
  ask db_choice "  Option [1]: " 1 "--bundled or --db <url>"
  # shellcheck disable=SC2154  # assigned by `ask` via printf -v
  case "$db_choice" in
    1) BUNDLED=true; info "Using bundled PostgreSQL" ;;
    2) ask DB_URL "  DATABASE_URL: " "" "--db <url>"
       [[ -n "$DB_URL" ]] || fatal "DATABASE_URL is required for external database"
       if [[ -z "$CA_CERT" ]]; then
         echo ""
         echo "  Database TLS root CA?"
         echo "    Press Enter to use the bundled AWS RDS / Aurora cert (${DEFAULT_RDS_CA})"
         echo "    Type a path inside the container for a custom CA"
         echo "    Type 'none' to skip (most managed Postgres providers require a CA)"
         ask CA_CERT "  CA cert [${DEFAULT_RDS_CA}]: " "$DEFAULT_RDS_CA" "--ca-cert <path> or --no-ca-cert"
       fi
       ;;
    *) fatal "Invalid option" ;;
  esac
fi

# values_files_declare <matcher-fn>: true when any values file the operator
# handed us satisfies the matcher, which is called with one filename. A function
# rather than a regexp because the two callers need different precision: one is
# looking for a top-level key, the other has to tell `config.externalUrl` from
# `database.externalUrl`, which a pattern anchored on indentation cannot.
# Whether the operator named this value themselves in their own arguments.
#
# `--set-file` below is not "a --set that reads from a file": helm merges ALL
# FileValues AFTER all Values (MergeValues, pkg/cli/values/options.go),
# whatever order the flags appear in, so it beats an operator's own
# `--set secrets.vaultSigningKey=...` even though EXTRA_ARGS is appended after
# it. Their value winning is exactly what this script's own keygen-failure
# message and the chart's secret.yaml guard both tell them to rely on, so when
# they name one we stay out of the way entirely: no keygen pod, no flag of
# ours, and no "save this key" line naming a key they never asked for.
#
# Only their `--set*` forms are checked, not a values file: by helm's own
# precedence any `--set` beats `-f`, so a values file is not a way to name these
# two keys over this script.
#
# `operator_named KEY` is true when an assignment's key is KEY or a path under
# it (`ingress.hosts` is named by `ingress.hosts[0].host=...`), and
# `operator_named KEY=VALUE` also requires that value. The key is compared
# whole, never as a substring: `secrets.vaultSigningKeyPrevious` names the
# predecessor key, not `secrets.vaultSigningKey`. Only the five `--set*` flags
# are read, as `--set K=V` and as `--set=K=V`, and their comma lists are split
# the way helm splits them: `\,` stays inside a value, and `--set-literal` is a
# single assignment.
operator_named() {
  local want="$1" want_key want_val="" has_val=false
  local arg flag="" pending="" rest seg key
  want_key="${want%%=*}"
  if [[ "$want" == *=* ]]; then has_val=true; want_val="${want#*=}"; fi
  for arg in ${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"}; do
    if [[ -n "$pending" ]]; then
      flag="$pending"; pending=""; rest="$arg"
    else
      case "$arg" in
        --set|--set-string|--set-file|--set-json|--set-literal)
          pending="$arg"; continue ;;
        --set=*|--set-string=*|--set-file=*|--set-json=*|--set-literal=*)
          flag="${arg%%=*}"; rest="${arg#*=}" ;;
        *) continue ;;
      esac
    fi
    [[ "$flag" == "--set-literal" ]] || rest="${rest//\\,/ }"
    while :; do
      if [[ "$flag" == "--set-literal" ]]; then seg="$rest"; else seg="${rest%%,*}"; fi
      if [[ "$seg" == *=* ]]; then
        key="${seg%%=*}"
        if [[ "$has_val" == true ]]; then
          [[ "$key" == "$want_key" && "${seg#*=}" == "$want_val" ]] && return 0
        else
          [[ "$key" == "$want_key" || "$key" == "$want_key".* || "$key" == "$want_key"\[* ]] && return 0
        fi
      fi
      [[ "$flag" != "--set-literal" && "$rest" == *,* ]] || break
      rest="${rest#*,}"
    done
  done
  return 1
}

values_files_declare() {
  # Values files reach us two ways: the script's own --values, and any values
  # flag that fell through to EXTRA_ARGS. Only --set beats a values file on
  # Helm precedence, so overriding one the operator wrote is the case actually
  # worth guarding.
  #
  # Helm accepts six spellings of the values flag and all six render, so all
  # six have to be recognised here. The attached forms
  # (--values=F, -f=F, -fF) arrive as a SINGLE token, so a lookahead on the
  # previous token never sees a filename: the guard fell through and appended
  # --set openshift.enabled=true, beating the explicit `false` the operator
  # wrote in the file.
  # `${EXTRA_ARGS[@]+...}`: expanding an EMPTY array under `set -u` is an
  # unbound-variable error on bash 3.2, which is what macOS ships. The guard
  # expands to nothing at all when the array is empty, and to the quoted
  # elements when it is not.
  local candidate prev="" file
  for candidate in "$EXTRA_VALUES" ${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"}; do
    file=""
    case "$candidate" in
      --values=*) file="${candidate#--values=}" ;;
      -f=*)       file="${candidate#-f=}" ;;
      -f?*)       file="${candidate#-f}" ;;
      *)
        # Detached forms: `-f FILE`, `--values FILE`, and the script's own
        # --values, which is already a bare filename.
        if [[ "$prev" == "-f" || "$prev" == "--values" || "$candidate" == "$EXTRA_VALUES" ]]; then
          file="$candidate"
        fi
        ;;
    esac
    prev="$candidate"
    # --values is a pflag StringSlice, so helm also accepts a comma list under
    # any of the six spellings and reads every element. Check each one.
    if [[ -n "$file" ]]; then
      local part
      local IFS=,
      for part in $file; do
        [[ -n "$part" ]] \
          && "$@" "$part" \
          && return 0
      done
    fi
  done
  return 1
}

# The image.tag a values file names, printed, for values_files_declare to stop
# at the first file that names one.
print_image_tag() {
  local tag
  tag="$(image_tag_in "$1")"
  [[ -n "$tag" ]] && printf '%s\n' "$tag"
}

# The value this run's --set gives KEY, or empty. The last --set wins, as in
# helm. Plain `--set K=V` and `--set=K=V`, including comma lists.
set_value_of() {
  local want="$1" arg pending=false seg found=""
  for arg in ${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"}; do
    if [[ "$pending" == true ]]; then
      pending=false
    else
      case "$arg" in
        --set|--set-string) pending=true; continue ;;
        --set=*|--set-string=*) arg="${arg#*=}" ;;
        *) continue ;;
      esac
    fi
    local IFS=,
    for seg in $arg; do
      [[ "$seg" == "${want}="* ]] && found="${seg#*=}"
    done
  done
  printf '%s' "$found"
}

# The image tag this run deploys when it does not move the tag itself: a
# reconcile without --version. --set first, then this run's values files, then
# the release's own values, which --reset-then-reuse-values carries forward.
# Empty when nothing names one (the chart's appVersion applies), or when this
# run's --version sets it.
RUN_IMAGE_TAG=""
RUN_IMAGE_TAG_FROM=""
if [[ "$RELEASE_EXISTS" == true ]] && [[ "$VERSION_GIVEN" != true ]] && [[ -z "$IMAGE_TAG" ]]; then
  RUN_IMAGE_TAG="$(set_value_of image.tag)"
  RUN_IMAGE_TAG_FROM="set"
  if [[ -z "$RUN_IMAGE_TAG" ]]; then
    RUN_IMAGE_TAG="$(values_files_declare print_image_tag || true)"
    RUN_IMAGE_TAG_FROM=values
  fi
  if [[ -z "$RUN_IMAGE_TAG" ]]; then
    RUN_IMAGE_TAG="$(image_tag_in "$RELEASE_VALUES")"
    RUN_IMAGE_TAG_FROM=release
  fi
  # The keygen pod runs the image the workloads will. A Docker Hub image was
  # resolved to its verified digest above and keeps it.
  if [[ -n "$RUN_IMAGE_TAG" && "$IMAGE_MIRRORED" == true ]]; then
    IMG_REF="${IMAGE_REPO}:${RUN_IMAGE_TAG}"
  fi
fi

# True when the operator has already expressed an openshift.enabled preference,
# in any of the three ways they can reach the chart from here.
#
# Matches `openshift.enabled` rather than a bare `openshift`, because
# EXTRA_ARGS is the catch-all for unrecognized arguments and an OpenShift
# install carries the string in ordinary values: a Route hostname is
# `*.openshiftapps.com` on ROSA, and an internal registry mirror is
# `image-registry.openshift-image-registry.svc`. A bare substring match made
# the most likely OpenShift command the one that silently skipped the flag.
declares_openshift_block() {
  grep -q '^[[:space:]]*openshift:' "$1" 2>/dev/null
}

operator_set_openshift() {
  operator_named openshift.enabled && return 0
  values_files_declare declares_openshift_block
}

# True when the operator has already said what the Server's published identity
# is, by any route: --set config.externalUrl, an ingress host the chart derives
# it from, or either of those in a values file. Their answer stands; ours would
# be a --set, which beats a values file.
# The three shapes a values file can answer the issuer question with, and
# nothing else. They are the chart's own resolution order in `agledger.externalUrl`:
# config.externalUrl, then the first ingress host, then route.host. Leaving the
# Route out is not a smaller net, it is a wrong answer on OpenShift, which is
# the platform this script already detects and configures for: an operator who
# exposed the Server with `--set route.enabled=true --set route.host=...` and no
# config.externalUrl would be asked the question again on a re-run, and a run
# with no terminal answers it https://localhost.
#
# `externalUrl` alone is not one of them: `database.externalUrl` is the
# connection string on the standard external-database values file, and reading
# that as a published identity would skip the prompt on the most common file
# there is. `ingress:` alone is not one either, because `ingress.enabled: false`
# is the shipped default shape and derives no host. So the block a key sits
# under is tracked, and an exposure counts only when it actually names a host.
declares_issuer() {
  awk '
    /^[^[:space:]#]/ { top = $0; sub(/:.*/, "", top) }
    top == "config"  && /^[[:space:]]+externalUrl:[[:space:]]*[^[:space:]#]/ { found = 1 }
    top == "ingress" && /^[[:space:]]+enabled:[[:space:]]*true/            { ing_on = 1 }
    top == "ingress" && /^[[:space:]]+-?[[:space:]]*host:[[:space:]]*[^[:space:]#]/ { ing_host = 1 }
    top == "route"   && /^[[:space:]]+enabled:[[:space:]]*true/            { rt_on = 1 }
    top == "route"   && /^[[:space:]]+host:[[:space:]]*[^[:space:]#]/      { rt_host = 1 }
    END { exit (found || (ing_on && ing_host) || (rt_on && rt_host)) ? 0 : 1 }
  ' "$1" 2>/dev/null
}

operator_set_issuer() {
  [[ -n "$EXTERNAL_URL" ]] && return 0
  operator_named config.externalUrl && return 0
  { operator_named ingress.hosts && operator_named ingress.enabled=true; } && return 0
  { operator_named route.host && operator_named route.enabled=true; } && return 0
  values_files_declare declares_issuer && return 0
  # An existing release already answers this, and re-prompting would default to
  # https://localhost for an operator with no terminal: a re-run meant to add a
  # backup CronJob would re-issue the Server under a name it never had.
  release_declares declares_issuer
}

# The issuer the existing release publishes, or empty. Read for one purpose:
# saying out loud that a --external-url which differs from it is a change of
# issuer, which the chart refuses at render unless it was announced. Rows
# already written keep the issuer they were signed with.
#
# Only the explicit config.externalUrl is read back. A release whose issuer is
# derived from an ingress or a Route publishes a host, not a URL, and the scheme
# the chart puts in front of it depends on the TLS block: reconstructing that
# here would risk warning about a difference that is only this script's own
# guess. `declares_issuer` above already stops such a release being re-issued;
# this is the narrower job of naming the value when we can read it verbatim.
release_issuer() {
  awk '
    /^[^[:space:]#]/ { top = $0; sub(/:.*/, "", top) }
    top == "config" && /^[[:space:]]+externalUrl:[[:space:]]*[^[:space:]#]/ {
      sub(/^[[:space:]]+externalUrl:[[:space:]]*/, ""); gsub(/["'"'"']/, ""); print; exit
    }
  ' "$RELEASE_VALUES" 2>/dev/null || true
}

# The Server's published identity. AGLEDGER_EXTERNAL_URL is the issuer (`iss`)
# signed into every record, receipt and certificate, and the database records it
# on the first boot: rows already written keep it, a different value refuses to
# boot, and moving off it takes the change procedure. The chart refuses to render a
# production install that supplies neither this nor an ingress host, which is
# why this asks rather than defaulting quietly.
#
# With nobody to ask, it refuses instead of taking the prompt's default. Every
# other prompt here has a default that can be changed on a re-run; this one is
# signed into the chain the first boot writes, so an unattended install with no
# --external-url would make https://localhost the recorded issuer of a Server
# that has a domain. Saying https://localhost on purpose is one flag.
#
# The refusal is for the run where nothing at all speaks to the issuer. The
# matchers above recognise an ingress or Route exposure only when one source
# carries both its host and its `enabled`, so an exposure split across a values
# file and a --set, a --set-json block, or an existing release (one in a
# non-production nodeEnv takes the chart's own fallback) is not proof of "no
# issuer". Those runs pass nothing of ours and leave the answer to the chart,
# which refuses a production render that has none.
declares_exposure_block() {
  grep -qE '^(ingress|route):' "$1" 2>/dev/null
}
issuer_left_to_chart() {
  [[ "$RELEASE_EXISTS" == true ]] && return 0
  operator_named ingress || operator_named route || operator_named config.nodeEnv && return 0
  values_files_declare declares_exposure_block
}
ISSUER_REFUSAL="No terminal answered the external URL prompt, and neither your arguments, a values file nor an existing release names one. It is the issuer signed into every record this Server writes and cannot be changed for rows already written, so this installer does not choose it for you. Nothing was installed. Re-run with --external-url https://<your domain>, or --external-url https://localhost for a node with no domain."
if operator_set_issuer; then
  if [[ -n "$EXTERNAL_URL" ]]; then
    :
  elif operator_named config.externalUrl \
       || { operator_named ingress.hosts && operator_named ingress.enabled=true; } \
       || { operator_named route.host && operator_named route.enabled=true; } \
       || values_files_declare declares_issuer; then
    info "Using the external URL from your own configuration."
  else
    info "Keeping the external URL the release already publishes."
  fi
elif [[ -z "$TTY_IN" ]] && issuer_left_to_chart; then
  info "No terminal to ask for the external URL on; leaving it to your configuration and the release."
  info "The chart refuses a production render that ends up with no issuer, naming what to set."
elif [[ -z "$TTY_IN" ]]; then
  fatal "$ISSUER_REFUSAL"
else
  echo ""
  echo "  Public URL this Server will be reachable at."
  echo "    Signed into every record as the issuer and recorded at the first boot;"
  echo "    moving off it later takes the issuer change procedure."
  echo "    Press Enter for https://localhost if this node has no domain yet."
  echo ""
  ask EXTERNAL_URL "  External URL [https://localhost]: " "https://localhost" "--external-url <url>"
  # A terminal that opened but could not be read (a backgrounded run) is the
  # same nobody-to-ask case.
  if [[ "$ASK_DEFAULTED" == true ]]; then
    fatal "$ISSUER_REFUSAL"
  fi
fi
if [[ -n "$EXTERNAL_URL" ]]; then
  info "Chain issuer: ${EXTERNAL_URL}"
  PRIOR_ISSUER="$(release_issuer)"
  if [[ -n "$PRIOR_ISSUER" && "$PRIOR_ISSUER" != "$EXTERNAL_URL" ]]; then
    info "The release currently publishes ${PRIOR_ISSUER}. The chart refuses this change unless it"
    info "was announced: POST /v1/admin/issuer/change {\"issuer\": \"${EXTERNAL_URL}\"} on the running"
    info "release, then re-run with --set issuerChange.confirmedUrl=${EXTERNAL_URL}. Rows already written keep the old one."
  fi
fi

# Generate vault signing key using the AGLedger container.
# AGLEDGER_SIGNING_ALGORITHM: ml-dsa-87 (default), ml-dsa-65 or es384. es384
# is for FIPS-mode clusters, whose providers compute neither ML-DSA nor
# Ed25519. Chain consumers need @agledger/verify >= 3.0.0 for any of the
# three. The key is always made by the image: host OpenSSL below 3.5 has no
# ML-DSA.
FIPS="${AGLEDGER_FIPS:-false}"
case "$FIPS" in
  true|false) ;;
  *) fatal "AGLEDGER_FIPS must be true or false, got: ${FIPS}" ;;
esac
if [[ "$FIPS" == true ]]; then
  [[ "${AGLEDGER_SIGNING_ALGORITHM:-es384}" == es384 ]] \
    || fatal "AGLEDGER_FIPS=true needs an ES384 vault key: the FIPS provider computes neither ML-DSA nor Ed25519. Unset AGLEDGER_SIGNING_ALGORITHM or set it to es384."
  SIGNING_ALGORITHM=es384
else
  SIGNING_ALGORITHM="${AGLEDGER_SIGNING_ALGORITHM:-ml-dsa-87}"
fi
case "$SIGNING_ALGORITHM" in
  ml-dsa-87|ml-dsa-65|es384) ;;
  *) fatal "AGLEDGER_SIGNING_ALGORITHM must be ml-dsa-87, ml-dsa-65 or es384, got: ${SIGNING_ALGORITHM}" ;;
esac
# Whether the vault signing key already exists somewhere this install will read
# it from. `--set-file` beats the chart's own `lookup`-based preservation (helm
# merges all FileValues after all Values), so generating one unconditionally and
# passing it re-keys the chain on every re-run: entries written before it stay
# signed by a key the new Secret no longer carries, and `verifyChain` reports a
# break the operator never made.
#
# Three places it can already be, all of which mean "do not generate":
#   - the chart-managed Secret, which the chart preserves by `lookup`. It is a
#     hook resource, so it outlives `helm uninstall` and a deleted release
#     record: it is read whether or not helm knows the release;
#   - a `secrets.existingSecret` the operator owns, where the chart writes no
#     Secret at all, so a generated key would be printed and used by nothing;
#   - `secrets.vaultSigningKey` in the release's own values.
# Returns 0 when one holds a key, 1 when none does, and 2 when the cluster did
# not answer, which is not evidence that there is none.
release_holds_vault_key() {
  local held
  held="$(kubectl get secret --namespace "$NAMESPACE" \
        -l "app.kubernetes.io/instance=${RELEASE}" \
        -o jsonpath='{.items[*].data.VAULT_SIGNING_KEY}' 2>/dev/null)" || return 2
  [[ -z "${held// /}" ]] || return 0
  release_declares declares_secrets_key || return 1
}

# Why the keygen pod has not started, when the reason is that its image cannot
# be pulled: "<reason>: <message>", or nothing. The api, worker and every hook
# Job run that same image, so an install past this point fails the same way.
keygen_pull_failure() {
  local reason message
  reason="$(kubectl get pod agledger-keygen --namespace "$NAMESPACE" \
    -o jsonpath='{.status.containerStatuses[0].state.waiting.reason}' 2>/dev/null || true)"
  case "$reason" in
    ErrImagePull|ImagePullBackOff|InvalidImageName|ErrImageNeverPull|RegistryUnavailable) ;;
    *) return 0 ;;
  esac
  message="$(kubectl get pod agledger-keygen --namespace "$NAMESPACE" \
    -o jsonpath='{.status.containerStatuses[0].state.waiting.message}' 2>/dev/null || true)"
  printf '%s%s' "$reason" "${message:+: $message}"
}

# The pin of a base64 DER private key: the SHA-256 of its SPKI, as
# generate-signing-key.js prints it. Empty when openssl cannot derive it (OpenSSL below 3.5 cannot read an ML-DSA key).
vault_key_pin_of() {
  local hex
  command -v openssl >/dev/null 2>&1 || return 0
  hex="$(printf '%s' "$1" | openssl base64 -d -A 2>/dev/null \
    | openssl pkey -inform DER -pubout -outform DER 2>/dev/null | openssl dgst -sha256 -r 2>/dev/null | cut -d' ' -f1 || true)"
  [[ "$hex" =~ ^[0-9a-f]{64}$ ]] && printf 'sha256:%s' "$hex"
  return 0
}

# A release that has pods or a database volume and no Secret lost it to a helm
# killed between deleting that hook resource and creating it again. An upgrade
# from there generates a new API_KEY_SECRET and a new bundled database password,
# and every key issued and the database itself stop answering to them.
if [[ "$RELEASE_EXISTS" == true ]] \
   && ! operator_named secrets.existingSecret \
   && ! values_files_declare declares_existing_secret \
   && [[ "$RELEASE_ON_EXISTING_SECRET" != true ]]; then
  FOUND_SECRET="$(chart_secret)" \
    || fatal "The cluster did not answer whether release '${RELEASE}' still has its Secret, and upgrading without it would replace the secrets it held. Nothing was changed. Check: kubectl get secret --namespace ${NAMESPACE} -l app.kubernetes.io/instance=${RELEASE}"
  if [[ -z "$FOUND_SECRET" ]]; then
    RELEASE_STATE="$(kubectl get deployment,pvc --namespace "$NAMESPACE" -l "app.kubernetes.io/instance=${RELEASE}" -o name 2>/dev/null)" \
      || fatal "Release '${RELEASE}' has no Secret, and the cluster did not answer whether it has pods or a database volume that depend on one. Nothing was changed. Check: kubectl get deployment,pvc --namespace ${NAMESPACE} -l app.kubernetes.io/instance=${RELEASE}"
    if [[ -n "$RELEASE_STATE" ]] \
       || { ! release_declares declares_secrets_key && ! release_declares declares_kms_key; }; then
      echo "" >&2
      echo "  Release '${RELEASE}' exists and its Secret does not. A helm run that is killed while it" >&2
      echo "  replaces that Secret leaves this. helm's record of revision ${PRIOR_REVISION:-<revision>} still holds what was in" >&2
      echo "  it (the vault signing key, API_KEY_SECRET, a bundled database's password). Write it back:" >&2
      echo "" >&2
      print_restore_secret "${PRIOR_REVISION:-<revision>}"
      echo "" >&2
      echo "  If the Secret was deleted some other way, restore it from your backup instead." >&2
      fatal "This run changed nothing: upgrading without that Secret would generate new secrets over the ones the database and every issued API key depend on. Run this installer again once it is back."
    fi
  fi
fi

HOLDS_KEY=0
if operator_named secrets.vaultSigningKey || operator_named secrets.existingSecret \
   || operator_named signing.kmsKeyArn; then
  :
else
  release_holds_vault_key || HOLDS_KEY=$?
fi
# Display only, never passed to helm: --set-file would copy the key into the
# release's stored values, which the chart's lookup exists to keep it out of.
REUSED_VAULT_KEY=""
if operator_named secrets.vaultSigningKey || operator_named secrets.existingSecret; then
  info "Using the vault signing key from your own --set; not generating one."
elif operator_named signing.kmsKeyArn || values_files_declare declares_kms_key \
     || release_declares declares_kms_key; then
  info "The Server signs with a KMS key (signing.kmsKeyArn); not generating a vault signing key."
elif [[ "$HOLDS_KEY" -eq 2 ]]; then
  fatal "The cluster did not answer whether namespace '${NAMESPACE}' already holds a vault signing key for '${RELEASE}', and a new one over it would orphan every entry it signed. Nothing was changed. Check: kubectl get secret --namespace ${NAMESPACE} -l app.kubernetes.io/instance=${RELEASE}"
elif [[ "$HOLDS_KEY" -eq 0 ]]; then
  if [[ "$RELEASE_EXISTS" == true ]]; then
    info "The release already holds a vault signing key; reusing it rather than generating one."
  else
    info "An earlier install of '${RELEASE}' left its Secret in namespace '${NAMESPACE}', and it holds a vault signing key; reusing it."
  fi
  info "Generating one here would re-key the chain and orphan every entry already signed."
  # Read back so the summary prints it: a first run that stopped at the rollout
  # wait never reached the line that prints the key it generated.
  VAULT_KEY_SECRET="$(vault_key_secret)"
  if [[ -n "$VAULT_KEY_SECRET" ]]; then
    REUSED_VAULT_KEY="$(kubectl get secret "$VAULT_KEY_SECRET" --namespace "$NAMESPACE" \
      -o jsonpath='{.data.VAULT_SIGNING_KEY}' 2>/dev/null | base64 --decode 2>/dev/null || true)"
    [[ -n "$REUSED_VAULT_KEY" ]] && VAULT_KEY_PIN="$(vault_key_pin_of "$REUSED_VAULT_KEY")"
  fi
  # The algorithm of a PKCS#8 key is the OID in its AlgorithmIdentifier:
  # Ed25519 06 03 2b 65 70, P-256 06 08 2a 86 48 ce 3d 03 01 07, P-384
  # 06 05 2b 81 04 00 22. Ed25519 and P-256 keys no longer sign entries, so
  # pods given one stop at boot; it belongs in vaultSigningKeyPrevious. The
  # FIPS provider computes only the P-384 one.
  if [[ -n "${REUSED_VAULT_KEY:-}" ]]; then
    REUSED_KEY_HEX="$(printf '%s' "$REUSED_VAULT_KEY" | base64 --decode 2>/dev/null | od -An -tx1 | tr -d ' \n' || true)"
    REUSED_KEY_LEGACY=""
    case "$REUSED_KEY_HEX" in
      *06032b6570*) REUSED_KEY_LEGACY="Ed25519" ;;
      *06082a8648ce3d030107*) REUSED_KEY_LEGACY="ES256 (P-256)" ;;
    esac
    if [[ -n "$REUSED_KEY_LEGACY" ]]; then
      error "The release's vault signing key is ${REUSED_KEY_LEGACY}. This release verifies such a key but no longer"
      error "signs with it, so the pods would stop at boot. Move it to secrets.vaultSigningKeyPrevious"
      error "and set a new secrets.vaultSigningKey, as README.md \"Switching an install that already"
      error "has a chain\" describes, then re-run."
      fatal "Refusing to upgrade against a vault signing key the Server cannot sign with."
    fi
    if [[ "$FIPS" == true && "$REUSED_KEY_HEX" != *06052b81040022* ]]; then
      error "AGLEDGER_FIPS=true was requested, but the release's vault signing key is not ES384 (P-384),"
      error "the only vault key algorithm the FIPS provider computes. Rotate to an ES384 key first, as"
      error "README.md \"Switching an install that already has a chain\" describes, then re-run."
      fatal "Refusing to activate FIPS against a key the provider cannot use."
    fi
  fi
elif values_files_declare declares_secrets_key; then
  # --set-file beats a values file, so a generated key would displace theirs.
  info "Using the vault signing key your own values file names; not generating one."
else
  # A Secret of this release that holds API_KEY_SECRET and no vault signing key
  # had the key taken out of it, or belongs to a KMS install this run did not
  # name the key of: outside KMS custody the chart writes the two together.
  # Either way the database belongs to a key that is not the one this branch
  # would generate, and a Server given that one cannot sign.
  KEYLESS_SECRET="$(chart_secret)" \
    || fatal "The cluster did not answer whether namespace '${NAMESPACE}' holds a Secret of '${RELEASE}' that lost its vault signing key, and a new key over an install that had one would leave the Server unable to sign. Nothing was changed. Check: kubectl get secret --namespace ${NAMESPACE} -l app.kubernetes.io/instance=${RELEASE}"
  KEYLESS_SECRET="$(printf '%s\n' "$KEYLESS_SECRET" | head -1)"
  if [[ -n "$KEYLESS_SECRET" ]]; then
    echo "" >&2
    echo "  Secret ${KEYLESS_SECRET} in namespace '${NAMESPACE}' belongs to '${RELEASE}' and holds no VAULT_SIGNING_KEY," >&2
    echo "  and nothing given to this run names a key." >&2
    echo "" >&2
    echo "  If this install signs with a KMS key, its Secret never held one. Name the KMS key and run again:" >&2
    echo "" >&2
    echo "    --set signing.kmsKeyArn=<arn>" >&2
    echo "" >&2
    echo "  Otherwise the key was removed from the Secret after the chart wrote it. The database's key" >&2
    echo "  registry and every entry on the chain belong to that key: a Server given a new one reports" >&2
    echo "  its signing key unanchored and its pods never become ready. Put the key back first." >&2
    echo "" >&2
    if [[ "$RELEASE_EXISTS" == true ]]; then
      echo "  helm's record of revision ${PRIOR_REVISION:-<revision>} holds the Secret as that revision wrote it, key included:" >&2
      echo "" >&2
      print_restore_secret "${PRIOR_REVISION:-<revision>}"
      echo "" >&2
      echo "  That writes every value of the Secret as the revision had it. If an upgrade has run since" >&2
      echo "  the key was removed, name the last revision from before it" >&2
      echo "  (helm history ${RELEASE} --namespace ${NAMESPACE}), or restore the key from your backup." >&2
      echo "" >&2
      echo "  To start with a new key instead, for a new, empty database only: helm uninstall ${RELEASE}" >&2
      echo "  --namespace ${NAMESPACE}, delete the Secret (keep a copy), and run this installer again." >&2
    else
      echo "  From your backup, through a file so the key is in no command line:" >&2
      echo "" >&2
      echo "    umask 077 && printf '{\"stringData\":{\"VAULT_SIGNING_KEY\":\"%s\"}}' '<key>' > vault-key-patch.json" >&2
      echo "    kubectl patch secret ${KEYLESS_SECRET} --namespace ${NAMESPACE} --type merge --patch-file vault-key-patch.json" >&2
      echo "    rm vault-key-patch.json" >&2
      echo "" >&2
      echo "  To start with a new key instead, for a new, empty database only: delete the Secret (keep" >&2
      echo "  a copy) and run this installer again." >&2
    fi
    fatal "This run changed nothing: generating a vault signing key over an install that had one would re-key the chain. Run this installer again once the key is back."
  fi
  info "Generating ${SIGNING_ALGORITHM} vault signing key..."
  # The pod runs in the namespace the workload will run in, not whatever the
  # kubectl context points at: Pod Security Admission, quotas and image-pull
  # secrets are namespaced, so a keygen that passes in `default` says nothing
  # about the namespace being installed into, and a pod left behind by an
  # interrupted run is invisible from there. helm's --create-namespace runs
  # after the render, which is after this, so the namespace is made here.
  if ! kubectl get namespace "$NAMESPACE" >/dev/null 2>&1; then
    # Re-read on failure rather than trusting the create's exit status: two runs
    # racing here means the second one loses to AlreadyExists, which is the one
    # failure that is not a failure.
    { kubectl create namespace "$NAMESPACE" >/dev/null 2>&1 && NAMESPACE_CREATED=true; } \
      || kubectl get namespace "$NAMESPACE" >/dev/null 2>&1 \
      || fatal "Namespace '${NAMESPACE}' does not exist and could not be created. Create it (kubectl create namespace ${NAMESPACE}) or install into one that exists."
  fi
  # POSIX sed to read the key, not `grep -oP`: PCRE lookbehind is GNU-only and
  # BSD grep (macOS) rejects -P outright. This script is piped straight from
  # curl to bash, so it stands alone and cannot use lib-compose's helper.
  # `--attach`, never `-it`. Under `curl ... | bash` the script's source is stdin,
  # and `-i` hands that pipe to the pod, which drains the rest of the script.
  # `--attach` streams the pod's output and waits for it to exit (what `--rm`
  # needs) without claiming stdin; `</dev/null` closes the door behind it.
  #
  # Output is KEPT, not sent to /dev/null. Everything that stops this pod
  # producing a key reports itself on stderr and nowhere else: a name still held
  # by an earlier run (AlreadyExists), a restricted PSA namespace refusing the
  # pod, an exhausted quota, an image the node cannot pull. Discarded, all four
  # are one empty string, and the script fell through to openssl or to a
  # "could not generate" that named none of them.
  # The key itself lands in here on the happy path, so it is created at 600
  # before anything writes to it. SECRET_DIR is already 700 and removed on exit.
  KEYGEN_LOG="${SECRET_DIR}/keygen.log"
  : > "$KEYGEN_LOG"
  chmod 600 "$KEYGEN_LOG"
  # No `--rm`: on a pull failure the attach only times out, and the pod has to
  # still be there to say why. It is deleted below once read, and first here,
  # so a pod an interrupted run left behind is not read as this run's answer.
  kubectl delete pod agledger-keygen --namespace "$NAMESPACE" --ignore-not-found --wait=true >/dev/null 2>&1 || true
  KEYGEN_POD=true
  kubectl run agledger-keygen --attach --restart=Never \
    --namespace "$NAMESPACE" \
    --image="$IMG_REF" \
    --command -- /nodejs/bin/node dist/scripts/generate-signing-key.js --algorithm "$SIGNING_ALGORITHM" \
    >"$KEYGEN_LOG" 2>&1 </dev/null || true
  # The attach can connect after the container has already exited (on a node
  # that pulls the image first, the container then runs in well under a
  # second), and returns rc 0 with only its banner. The pod's log still holds
  # the key and its pin, so it is read before the pod is deleted.
  if ! grep -q '^VAULT_SIGNING_KEY=' "$KEYGEN_LOG"; then
    kubectl wait pod/agledger-keygen --namespace "$NAMESPACE" \
      --for=jsonpath='{.status.phase}'=Succeeded --timeout=60s >/dev/null 2>&1 || true
    kubectl logs agledger-keygen --namespace "$NAMESPACE" >>"$KEYGEN_LOG" 2>/dev/null || true
  fi
  KEYGEN_PULL_FAILURE="$(keygen_pull_failure)"
  # The pod's log holds the key this install signs with, so one that is not
  # deleted here is tried again, and named, when the run ends.
  if kubectl delete pod agledger-keygen --namespace "$NAMESPACE" --ignore-not-found --wait=false >/dev/null 2>&1; then
    KEYGEN_POD=false
  fi
  VAULT_KEY=$(sed -n 's/^VAULT_SIGNING_KEY=\([^[:space:]][^[:space:]]*\).*/\1/p' "$KEYGEN_LOG" | head -1 || true)
  VAULT_KEY_PIN=$(sed -n 's/^Pin: \(sha256:[0-9a-f]\{64\}\).*/\1/p' "$KEYGEN_LOG" | head -1 || true)

  if [[ -z "$VAULT_KEY" ]]; then
    echo "  [!] The keygen pod produced no key. What it reported:" >&2
    if [[ -s "$KEYGEN_LOG" ]]; then
      sed 's/^/      /' "$KEYGEN_LOG" >&2
    else
      echo "      (nothing at all)" >&2
    fi
    # Name the pull failure here: the install would otherwise fail on the same
    # pull at the first hook Job, minutes later and less clearly.
    if [[ -n "$KEYGEN_PULL_FAILURE" ]]; then
      fatal "The cluster cannot pull ${IMG_REF} (${KEYGEN_PULL_FAILURE}). The api, worker and every hook Job run this image, so nothing was installed. Fix the image reference, or the nodes' access to the registry (imagePullSecrets, a mirror, egress), then run this installer again."
    fi
  fi

  # --set-file, not --set: an argument is world-readable through `ps` and
  # /proc for the length of the install, and this is the private key every
  # record on the chain is signed with.
  [[ -n "$VAULT_KEY" ]] || fatal "Could not generate a vault signing key. Only the AGLedger image makes one (host OpenSSL below 3.5 has no ML-DSA, and a key from it would not match the algorithm the Server signs with). Generate it with the image and pass it as a file:
    umask 077
    docker run --rm ${IMG_REF} dist/scripts/generate-signing-key.js --algorithm ${SIGNING_ALGORITHM} | sed -n 's/^VAULT_SIGNING_KEY=//p' | tr -d '\\n' > vault-signing-key
    ${SELF} --set-file secrets.vaultSigningKey=./vault-signing-key ..."

  info "Vault signing key generated"
fi

# The instance id on a first install onto secrets.existingSecret. The chart
# refuses that render without `instanceId`: with no ConfigMap to read back, a
# renderer would mint a new id on every sync and the Server refuses to boot
# under a second one. This run is a real install, so it mints the id once and
# passes it, and the operator pins it in the values they keep. Any other first
# install lets the chart generate it into its ConfigMap, and a release that
# exists keeps what it has.
declares_instance_id() {
  grep -qE '^instanceId:[[:space:]]*[^[:space:]#"]' "$1" 2>/dev/null \
    || grep -qE '^instanceId:[[:space:]]*"[^"]' "$1" 2>/dev/null
}
# A v4 UUID from whatever this host has. The script is piped from curl, so it
# cannot lean on a helper library.
generate_instance_id() {
  local raw
  if [[ -r /proc/sys/kernel/random/uuid ]]; then
    tr -d '[:space:]' < /proc/sys/kernel/random/uuid
  elif command -v uuidgen >/dev/null 2>&1; then
    uuidgen | tr '[:upper:]' '[:lower:]'
  elif command -v openssl >/dev/null 2>&1; then
    raw="$(openssl rand -hex 16)"
    printf '%s-%s-4%s-%x%s-%s\n' "${raw:0:8}" "${raw:8:4}" "${raw:13:3}" "$(( (16#${raw:16:1} & 3) | 8 ))" "${raw:17:3}" "${raw:20:12}"
  else
    return 1
  fi
}
INSTANCE_ID=""
# The ConfigMap an earlier install left, which the chart reads its id back from.
# It is a hook resource and outlives the release record, like the Secret above.
held_instance_id() {
  kubectl get configmap --namespace "$NAMESPACE" -l "app.kubernetes.io/instance=${RELEASE}" \
    -o jsonpath='{.items[*].data.AGLEDGER_INSTANCE_ID}' 2>/dev/null
}
if [[ "$RELEASE_EXISTS" != true ]] \
   && ! operator_named instanceId && ! values_files_declare declares_instance_id \
   && { operator_named secrets.existingSecret || values_files_declare declares_existing_secret; }; then
  HELD_INSTANCE_ID="$(held_instance_id)" \
    || fatal "The cluster did not answer whether an earlier install of '${RELEASE}' left an instance id in namespace '${NAMESPACE}', and the Server refuses to boot under a second one. Nothing was changed. Check: kubectl get configmap --namespace ${NAMESPACE} -l app.kubernetes.io/instance=${RELEASE}"
  if [[ -n "${HELD_INSTANCE_ID// /}" ]]; then
    info "An earlier install of '${RELEASE}' left its ConfigMap in namespace '${NAMESPACE}'; keeping the instance id it holds."
  else
    INSTANCE_ID="$(generate_instance_id)" \
      || fatal "secrets.existingSecret is set and this host has no way to generate a UUID for instanceId (no /proc/sys/kernel/random/uuid, uuidgen or openssl). Pass --set instanceId=<a new UUID> and pin it in your values."
    info "Generated instanceId ${INSTANCE_ID} for this first install on secrets.existingSecret; pin it in your values (see the closing notes)."
  fi
fi

if [[ -n "$VAULT_KEY" ]]; then
  # No trailing newline: --set-file uses the file's bytes verbatim as the value.
  printf '%s' "$VAULT_KEY" > "${SECRET_DIR}/vault-signing-key"
  chmod 600 "${SECRET_DIR}/vault-signing-key"
fi
if [[ -n "$EXTERNAL_URL" ]]; then
  # Not a secret, but --set-file for the reason the database URL uses it:
  # helm's own --set parser splits a VALUE on unescaped commas, which silently
  # truncates a URL carrying one into the permanent issuer of every row.
  # --set-file reads the file's bytes verbatim, and the path is under
  # SECRET_DIR, which is already refused if it carries a separator.
  printf '%s' "$EXTERNAL_URL" > "${SECRET_DIR}/external-url"
fi

# Build the helm command as an ARRAY and run it directly, never as a string
# through `eval`: eval re-parses the pass-through arguments this script
# advertises as shell a second time.
#
# `upgrade --install`, not `install`: `helm install` refuses a name that is
# already in use, so correcting one value meant `helm uninstall` first, which on
# a bundled-PostgreSQL release takes the database with it. This form installs
# when there is nothing there and reconciles when there is.
HELM_CMD=(helm upgrade --install "$RELEASE" "$CHART")
HELM_CMD+=(--namespace "$NAMESPACE" --create-namespace)

if [[ "$RELEASE_EXISTS" == true ]]; then
  # Values the operator supplied at install time have to survive a reconcile:
  # without a reuse flag helm resets every one of them to the chart's defaults,
  # so a re-run that only meant to correct the issuer would also drop the
  # replica count, the ingress and the database.
  #
  # NOT `--reuse-values`, which re-coalesces the OLD chart's defaults over the
  # new one and silently pins whatever the new chart changed (an image tag, a
  # grace period). `--reset-then-reuse-values` takes the NEW chart's defaults,
  # lays the last release's own values over them, and then this run's flags.
  # Availability (helm 3.14+) was already checked above, before the
  # version-adopt block that also needs it.
  HELM_CMD+=(--reset-then-reuse-values)
fi

if [[ -n "$VAULT_KEY" ]]; then
  HELM_CMD+=(--set-file "secrets.vaultSigningKey=${SECRET_DIR}/vault-signing-key")
fi
if [[ -n "$INSTANCE_ID" ]]; then
  HELM_CMD+=(--set "instanceId=${INSTANCE_ID}")
fi
if [[ -n "$EXTERNAL_URL" ]]; then
  HELM_CMD+=(--set-file "config.externalUrl=${SECRET_DIR}/external-url")
fi
if [[ "$FIPS" == true ]]; then
  HELM_CMD+=(--set fips.enabled=true)
fi
if [[ "$IS_OPENSHIFT" == true ]]; then
  if operator_set_openshift; then
    info "OpenShift detected; leaving openshift.enabled to your own configuration."
  elif release_declares declares_openshift_block; then
    info "OpenShift detected; leaving openshift.enabled to what the release already sets."
  else
    HELM_CMD+=(--set openshift.enabled=true)
    info "OpenShift detected (security.openshift.io API group present)."
    info "Setting openshift.enabled=true so the SCC assigns the uid instead of the chart"
    info "requesting 65532, which restricted-v2 refuses. Container hardening is unchanged."
  fi
fi

# `--version` selects a version from a repository, and a local .tgz IS the
# version, so helm refuses the two together. A mirrored chart may be either.
if [[ -n "$VERSION" ]] && [[ ! -e "$CHART" ]]; then
  HELM_CMD+=(--version "$VERSION")
fi

# A mirrored image has to be named in the values too: the chart's own default is
# agledger/agledger on Docker Hub, and an enclave cannot reach it. The tag comes
# from --version, so without one the chart stays on its appVersion, which is the
# right answer for a mirror that copied the release under its own version.
#
# On a reconcile the tag comes from --version only when THIS run names one. The
# version adopted off the release's revisions above is the CHART's version, and
# a mirror may carry the image under a tag of its own (with a local .tgz,
# `--version <tag>` never reaches the chart's metadata at all). Setting the
# chart version over the release's own image.tag moves a re-run meant to fix a
# CA onto an image the mirror may not hold. Left unset,
# --reset-then-reuse-values keeps the tag the release runs.
#
# --image-tag names the image tag itself, on a mirror or on Docker Hub, and
# takes the place of --version for it.
if [[ "$IMAGE_REPO" != "$DEFAULT_IMAGE_REPO" ]]; then
  HELM_CMD+=(--set "image.repository=${IMAGE_REPO}")
fi
if [[ -n "$IMAGE_TAG" ]]; then
  HELM_CMD+=(--set "image.tag=${IMAGE_TAG}")
elif [[ "$IMAGE_REPO" != "$DEFAULT_IMAGE_REPO" ]] \
  && [[ -n "$VERSION" ]] && { [[ "$VERSION_GIVEN" == true ]] || [[ "$RELEASE_EXISTS" != true ]]; }; then
  HELM_CMD+=(--set "image.tag=${VERSION}")
fi
if [[ -n "$RUN_IMAGE_TAG" && "$RUN_IMAGE_TAG_FROM" == release ]]; then
  info "Keeping the image tag the release already runs: ${RUN_IMAGE_TAG}. Pass --version or --image-tag to move it."
fi

# DB_URL first, in the same order the database decision above announces it:
# `--bundled --db <url>` in one run prints "Using external database" up there,
# and reaching the bundled branch first sent the flag it never announced and
# never sent the URL.
if [[ -n "$DB_URL" ]]; then
  if operator_named database.externalUrl; then
    info "Using the database URL from your own --set; ignoring --db."
  else
    printf '%s' "$DB_URL" > "${SECRET_DIR}/database-url"
    chmod 600 "${SECRET_DIR}/database-url"
    HELM_CMD+=(--set-file "database.externalUrl=${SECRET_DIR}/database-url")
  fi
elif [[ "$BUNDLED" == "true" ]]; then
  HELM_CMD+=(--set postgres.bundled.enabled=true)
  # database.externalUrl wins over postgres.bundled.enabled in the chart, and
  # --reset-then-reuse-values lays the previous release's own values over the
  # chart defaults, so on a release that already names an external database the
  # bundled flag alone changes nothing: the run would report a bundled install
  # and reconcile the external one. Saying --bundled on this run clears it.
  # An operator's own --set is the exception, and wins anyway: EXTRA_ARGS is
  # appended after this, and helm takes the last --set of a key.
  if operator_named database.externalUrl; then
    info "Keeping the database URL from your own --set; --bundled sets the bundled flag only."
  else
    HELM_CMD+=(--set database.externalUrl="")
  fi
fi

# The database TLS CA cert, resolved and sent here rather than inside the
# --db branch above. `--ca-cert` and `--no-ca-cert` say what this Server
# should trust when it talks to its database, and that means the same thing on
# a reconcile that names no database as it does on a first install. Sent from
# inside that branch, `--no-ca-cert` on a plain reconcile set nothing, printed
# nothing, and left the release on the cert it already carried, while the
# header documents the flag without qualification.
#
# The headless default: `--db` with neither flag gets the same cert the
# interactive database menu offers, so a `curl | bash -s -- --db ...`
# one-liner reaches an Aurora/RDS database instead of failing the handshake.
# It runs the same way on a reconcile, so `--db` on the re-run after a TLS
# failure applies the cert the first run lacked. Three things outrank it, and
# all three are the operator having already answered: their own `--set`, their
# own values file, and a CA the release itself carries. `--set` and
# `--set-file` both beat a values file, and this default is a `--set`, so
# without those first two checks it would silently override an answer helm's
# own precedence says should win. A release whose recorded CA is EMPTY carries
# none (that is what --no-ca-cert writes), so it takes the default like any
# other release with none.
if [[ -z "$CA_CERT" ]] && [[ -n "$DB_URL" ]] && ! operator_named config.nodeExtraCaCerts; then
  if values_files_declare declares_ca_cert; then
    info "Using the TLS CA cert your own values file names."
  elif release_declares declares_ca_cert; then
    info "Keeping the TLS CA cert the release already has: $(release_ca_cert)"
  else
    CA_CERT="$DEFAULT_RDS_CA"
  fi
fi

if operator_named config.nodeExtraCaCerts; then
  # EXTRA_ARGS is appended after this and helm takes the last --set of a key,
  # so theirs wins whatever this sends. Sending one anyway and reporting it
  # would name a cert the render does not use.
  info "Using the TLS CA cert from your own --set."
elif [[ -n "$CA_CERT" && "$CA_CERT" != "none" ]]; then
  HELM_CMD+=(--set "config.nodeExtraCaCerts=$CA_CERT")
  info "Using TLS CA cert: $CA_CERT"
elif [[ "$CA_CERT" == "none" ]]; then
  # A reconcile's --reset-then-reuse-values carries the release's existing
  # config.nodeExtraCaCerts forward unless something on THIS run overrides
  # it, so --no-ca-cert has to --set it to empty rather than simply not
  # setting anything: an empty string is what configmap.yaml's
  # `{{- if .Values.config.nodeExtraCaCerts }}` reads as absent, dropping
  # NODE_EXTRA_CA_CERTS from the rendered env. Harmless on a first install,
  # where there is nothing to clear.
  HELM_CMD+=(--set "config.nodeExtraCaCerts=")
  info "Skipping the TLS CA cert (--no-ca-cert)."
fi

[[ -n "$EXTRA_VALUES" ]] && HELM_CMD+=(-f "$EXTRA_VALUES")
HELM_CMD+=(${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"})

# helm reports a failed hook as a single line naming the Job, and it
# never reads that Job's log. On the runtime-role gate the log IS the diagnosis
# (the role it connected as, the privilege that is missing, and the GRANT that
# supplies it), so print it here, in the same output as the failure, rather than
# leaving the operator to work out that a failed install left a Job behind worth
# looking at.
#
# Speaks only about a gate run THIS invocation started. Every other install
# failure falls through to helm's own message, which already says what it was.

# Identity of the gate Job that already exists, read before helm runs.
#
# The chart keeps a failed gate Job for 24h on purpose, so one is often still
# lying around from an earlier attempt. Without this, a re-run that fails before
# the hook runs at all would find the old Job, and the operator would be told
# the database role cannot serve, under a report naming grants they have already
# applied, while helm's actual message scrolled off the top.
# `before-hook-creation` deletes and recreates the Job whenever the hook really
# runs, so a changed uid is exactly "this run got that far".
preflight_job_uid() {
  kubectl get job --namespace "$NAMESPACE" \
      -l "app.kubernetes.io/instance=${RELEASE},app.kubernetes.io/component=preflight" \
      -o jsonpath='{.items[0].metadata.uid}' 2>/dev/null || true
}

report_preflight() {
  local uid succeeded failed job pod
  uid="$(preflight_job_uid)"
  if [[ -z "$uid" || "$uid" == "$PREFLIGHT_UID_BEFORE" ]]; then return 0; fi

  job="$(kubectl get job --namespace "$NAMESPACE" \
      -l "app.kubernetes.io/instance=${RELEASE},app.kubernetes.io/component=preflight" \
      -o name 2>/dev/null | head -1 || true)"
  if [[ -z "$job" ]]; then return 0; fi
  succeeded="$(kubectl get "$job" --namespace "$NAMESPACE" -o jsonpath='{.status.succeeded}' 2>/dev/null || true)"
  if [[ "$succeeded" == "1" ]]; then return 0; fi
  failed="$(kubectl get "$job" --namespace "$NAMESPACE" -o jsonpath='{.status.failed}' 2>/dev/null || true)"

  # The newest pod, by name, rather than `kubectl logs <job>`. The Job retries
  # once, so there can be two, and asked for the Job kubectl prints "Found 2
  # pods, using ..." into the middle of the report and then picks one for
  # itself. Sorting takes the last attempt deliberately.
  pod="$(kubectl get pod --namespace "$NAMESPACE" \
      -l "app.kubernetes.io/instance=${RELEASE},app.kubernetes.io/component=preflight" \
      --sort-by=.metadata.creationTimestamp -o name 2>/dev/null | tail -1 || true)"

  echo "" >&2
  if [[ -n "$failed" && "$failed" != "0" ]]; then
    # What ran is preflight, and a privilege failure is only its most likely
    # verdict: it also reports a database it cannot reach and a PostgreSQL too
    # old to run on. Let the report say which; do not put a diagnosis in the
    # header that the exit status does not establish.
    echo "  The database check that runs before anything serves did not pass. Its report:" >&2
  else
    echo "  The database check that runs before anything serves did not finish." >&2
    echo "  What it printed before it stopped:" >&2
  fi
  echo "" >&2
  # --tail=-1 because a selector-resolved read defaults to the last 10 lines,
  # and the half that gets truncated is the remedy.
  kubectl logs "${pod:-$job}" --namespace "$NAMESPACE" --tail=-1 2>&1 | sed 's/^/  /' >&2 || true
  echo "" >&2
  if [[ "$RELEASE_EXISTS" == true ]]; then
    # An upgrade: the pods read the runtime ConfigMap, which Helm writes only
    # after every hook passes, so a refused upgrade leaves it as it was.
    echo "  Migrations are applied and no Deployment was rolled: the pods already running" >&2
    echo "  keep serving, and any of them that restarts (a scale-out, a drain, an OOM)" >&2
    echo "  starts under the ConfigMap it was serving with, which is written only once" >&2
    echo "  every check passes. The chart Secret is written before the checks, so a secret" >&2
    echo "  value this run changed is already in place for such a restart. Apply what the" >&2
    echo "  report asks for and run this installer again." >&2
  else
    echo "  Migrations are applied and no workload was created, so fixing this costs" >&2
    echo "  nothing but a re-run. Apply what the report asks for, then run this" >&2
    echo "  installer again: it reconciles the release in place and does not need" >&2
    echo "  it removed first, so nothing already written is lost." >&2
  fi
}

# What the database check warned about on a run that passed it. A warning does
# not stop the install, and a Job that succeeded is otherwise never read, so a
# finding such as a runtime role that owns the audit chain's tables would be in
# the Job's log and nowhere the operator looks.
report_preflight_warnings() {
  local uid pod warnings
  uid="$(preflight_job_uid)"
  if [[ -z "$uid" || "$uid" == "$PREFLIGHT_UID_BEFORE" ]]; then return 0; fi
  pod="$(kubectl get pod --namespace "$NAMESPACE" \
      -l "app.kubernetes.io/instance=${RELEASE},app.kubernetes.io/component=preflight" \
      --sort-by=.metadata.creationTimestamp -o name 2>/dev/null | tail -1 || true)"
  if [[ -z "$pod" ]]; then return 0; fi
  # The report marks each warning with a yellow sign; the colour codes are dropped.
  warnings="$(kubectl logs "$pod" --namespace "$NAMESPACE" --tail=-1 2>/dev/null \
      | sed 's/\x1b\[[0-9;]*m//g' | grep '⚠' || true)"
  if [[ -z "$warnings" ]]; then return 0; fi
  echo ""
  echo "  [!] The database check passed with warnings:"
  printf '%s\n' "$warnings" | sed 's/^[[:space:]]*/      /'
}

# Identity of the migrate Job that already exists, read before helm runs. Same
# before-hook-creation reasoning as preflight_job_uid: the migrate hook runs
# first (weight -5, preflight is 0), so a failure here means preflight's own
# UID never changes and report_preflight below reports nothing, correctly.
#
# On the bundled-Postgres path the migrate Job is a normal resource named
# `-migrate-<revision>-<spec hash>`, not a hook, so `before-hook-creation` never deletes
# the previous one and several coexist (24h TTL). An unsorted list from the
# API server reads alphabetically for small counts (`-migrate-1` before
# `-migrate-2`), which is oldest-first, the opposite of what a freshly failed
# run needs. Sort by creation time and take the newest.
migrate_job_uid() {
  local job
  job="$(kubectl get job --namespace "$NAMESPACE" \
      -l "app.kubernetes.io/instance=${RELEASE},app.kubernetes.io/component=migrate" \
      --sort-by=.metadata.creationTimestamp -o name 2>/dev/null | tail -1 || true)"
  [[ -n "$job" ]] || return 0
  kubectl get "$job" --namespace "$NAMESPACE" -o jsonpath='{.metadata.uid}' 2>/dev/null || true
}

# The migrate Job runs on one of two paths, and what a failure has already done
# differs between them, so the report reads the path off the Job rather than
# off this run's flags. On an external database it is a pre-install/pre-upgrade
# hook: helm stops before touching the api and worker, and fails. On bundled
# PostgreSQL it is an ordinary resource applied beside the new api and worker,
# so helm returns success and records the revision `deployed` (this installer
# runs it without --wait), and when the revision changed the api's pod template
# under the Recreate strategy, the pods that were serving are already gone.
#
# $1 is `deployed` when called after helm returned success; the report then
# says what that status does not mean. Two readings taken before helm ran:
# API_AVAILABLE_BEFORE, the api Deployment's available replica count, and
# API_GENERATION_BEFORE, its metadata.generation. A generation that did not
# move means this revision replaced no pod (the migrate Job is named per
# revision, so even a re-run that changes nothing runs one), and the pods that
# were serving still are.
report_migrate() {
  local after="${1:-}"
  local uid succeeded failed job pod log hook strategy generation exit_code foreign=false
  uid="$(migrate_job_uid)"
  if [[ -z "$uid" || "$uid" == "$MIGRATE_UID_BEFORE" ]]; then return 0; fi

  job="$(kubectl get job --namespace "$NAMESPACE" \
      -l "app.kubernetes.io/instance=${RELEASE},app.kubernetes.io/component=migrate" \
      --sort-by=.metadata.creationTimestamp -o name 2>/dev/null | tail -1 || true)"
  if [[ -z "$job" ]]; then return 0; fi
  succeeded="$(kubectl get "$job" --namespace "$NAMESPACE" -o jsonpath='{.status.succeeded}' 2>/dev/null || true)"
  if [[ "$succeeded" == "1" ]]; then return 0; fi
  failed="$(kubectl get "$job" --namespace "$NAMESPACE" -o jsonpath='{.status.failed}' 2>/dev/null || true)"
  if [[ -z "$failed" || "$failed" == "0" ]]; then return 0; fi

  pod="$(kubectl get pod --namespace "$NAMESPACE" \
      -l "app.kubernetes.io/instance=${RELEASE},app.kubernetes.io/component=migrate" \
      --sort-by=.metadata.creationTimestamp -o name 2>/dev/null | tail -1 || true)"
  log="$(kubectl logs "${pod:-$job}" --namespace "$NAMESPACE" --tail=-1 --all-containers=true 2>&1 || true)"
  # The migrate CLI exits 65 (EX_DATAERR) when the database's recorded
  # baseline is another build's. That refusal is the one no re-run clears, so
  # the closing advice differs for it.
  if [[ -n "$pod" ]]; then
    exit_code="$(kubectl get "$pod" --namespace "$NAMESPACE" \
        -o jsonpath='{.status.containerStatuses[?(@.name=="migrate")].state.terminated.exitCode}' 2>/dev/null || true)"
    if [[ "$exit_code" == "65" ]]; then foreign=true; fi
  fi

  echo "" >&2
  # A TLS handshake failure is one of several ways this fails (bad
  # credentials, a missing DDL grant, an unreachable host, a lock timeout, a
  # frozen-baseline checksum mismatch); let the log say which, the same as
  # report_preflight does for its own gate.
  hook="$(kubectl get "$job" --namespace "$NAMESPACE" \
      -o jsonpath='{.metadata.annotations.helm\.sh/hook}' 2>/dev/null || true)"
  if [[ -n "$hook" ]]; then
    echo "  The migration hook (${job#job/}) did not pass. Its report:" >&2
  else
    echo "  The migration Job (${job#job/}) did not pass. Its report:" >&2
  fi
  echo "" >&2
  echo "    kubectl logs ${job} --namespace $NAMESPACE --tail=-1 --all-containers=true" >&2
  echo "" >&2
  # shellcheck disable=SC2001  # multi-line sed, parameter expansion not equivalent
  echo "$log" | sed 's/^/  /' >&2
  # Named only when the log actually shows a TLS handshake failure: a bad
  # grant or an unreachable host is not fixed by --ca-cert, and naming it on
  # every migrate failure sends the operator chasing a cert that was never
  # the problem.
  #
  # The whole command, not the flag on its own. The re-run is a reconcile of
  # this release, and a reconcile applies the CA only when a flag names one:
  # the database, the issuer and the signing key it already holds are carried
  # forward without being repeated. The version THIS run used is repeated,
  # because a flagless re-run reads the version off the release and a run that
  # was moving the release to a new one would otherwise reconcile the old
  # version back with nothing saying so.
  if grep -qiE 'unable to get local issuer certificate|self-signed certificate|certificate verify failed|SSL error|tls:' <<< "$log"; then
    echo "" >&2
    echo "  That looks like a TLS handshake failure against the database: it presented" >&2
    echo "  a certificate this Server has no root CA for. Re-run with the CA it needs:" >&2
    echo "" >&2
    echo "    ${SELF} --ca-cert ${DEFAULT_RDS_CA}${VERSION:+ --version ${VERSION}} --namespace ${NAMESPACE} --release ${RELEASE}" >&2
    echo "" >&2
    echo "  ${DEFAULT_RDS_CA} is bundled in the image and covers" >&2
    echo "  AWS RDS and Aurora. For another provider's root CA, name your own path" >&2
    echo "  inside the container in its place, or pass --no-ca-cert instead if this" >&2
    echo "  database does not require TLS. Either flag applies to a reconcile exactly" >&2
    echo "  as it does to a first install." >&2
  fi
  echo "" >&2
  if [[ -n "$hook" && "$foreign" == true ]]; then
    echo "  The api and worker were not touched: helm stops at a failed hook." >&2
    report_foreign_baseline_advice external
    return 0
  fi
  if [[ -n "$hook" ]]; then
    echo "  The api and worker were not touched: helm stops at a failed hook. If it" >&2
    echo "  ran partway, migrations already applied are skipped on a re-run. Apply" >&2
    echo "  what the report asks for, then run this installer again: it reconciles" >&2
    echo "  the release in place and does not need it removed first." >&2
    return 0
  fi
  if [[ "$after" == "deployed" ]]; then
    echo "  helm lists this revision as deployed. That says helm applied the" >&2
    echo "  manifests, not that the migration succeeded: on bundled PostgreSQL the" >&2
    echo "  migration Job is an ordinary resource, not a hook, and this installer" >&2
    echo "  runs helm without --wait. This run's exit status carries the failure." >&2
    echo "" >&2
  fi
  if [[ "${API_AVAILABLE_BEFORE:-0}" == "0" ]]; then
    echo "  No api pod was serving when this run started. If an earlier revision of" >&2
    echo "  this release did serve (an upgrade that failed before this run), roll back" >&2
    echo "  to it to restore service; helm history ${RELEASE} --namespace ${NAMESPACE}" >&2
    if [[ "$foreign" == true ]]; then
      echo "  lists them." >&2
      report_foreign_baseline_advice bundled
      return 0
    fi
    echo "  lists them. Otherwise apply what the report asks for, then run this" >&2
    echo "  installer again: it reconciles the release in place and does not need it" >&2
    echo "  removed first." >&2
    return 0
  fi
  generation="$(kubectl get deployment --namespace "$NAMESPACE" \
      -l "app.kubernetes.io/instance=${RELEASE},app.kubernetes.io/component=api" \
      -o jsonpath='{.items[0].metadata.generation}' 2>/dev/null || true)"
  if [[ -n "${API_GENERATION_BEFORE:-}" && "$generation" == "$API_GENERATION_BEFORE" ]]; then
    echo "  This revision changed nothing the api runs with, so no api pod was" >&2
    if [[ "$foreign" == true ]]; then
      echo "  replaced and the pods that were serving still are." >&2
      report_foreign_baseline_advice bundled
      return 0
    fi
    echo "  replaced and the pods that were serving still are. Apply what the report" >&2
    echo "  asks for, then run this installer again; migrations already applied are" >&2
    echo "  skipped on a re-run." >&2
    return 0
  fi
  strategy="$(kubectl get deployment --namespace "$NAMESPACE" \
      -l "app.kubernetes.io/instance=${RELEASE},app.kubernetes.io/component=api" \
      -o jsonpath='{.items[0].spec.strategy.type}' 2>/dev/null || true)"
  if [[ "$strategy" == "Recreate" ]]; then
    echo "  The api was already replaced: under the Recreate strategy the pods that" >&2
    echo "  were serving stopped when helm applied this revision, and the new ones" >&2
    echo "  refuse to start against this database, so nothing is serving." >&2
    echo "  Roll back to restore service on the previous revision:" >&2
  else
    echo "  The api pods that were serving keep serving as far as the rollout" >&2
    echo "  strategy (${strategy:-unknown}) leaves them up: the new ones refuse to start" >&2
    echo "  against this database and never become ready. Roll back to put the" >&2
    echo "  release back on the previous revision:" >&2
  fi
  echo "" >&2
  echo "    helm rollback ${RELEASE} --namespace ${NAMESPACE}" >&2
  if [[ "$foreign" == true ]]; then
    report_foreign_baseline_advice bundled
    return 0
  fi
  echo "" >&2
  echo "  Then apply what the report asks for and run this installer again;" >&2
  echo "  migrations already applied are skipped on a re-run." >&2
}

# The closing advice for a migration refused on a foreign baseline. The runner
# applied nothing and refuses this database on every run, so running this
# installer again is no remedy until the release names another database.
# $1 is `external` (the hook path) or `bundled`.
report_foreign_baseline_advice() {
  echo "" >&2
  echo "  The migration refused this database because its recorded baseline is" >&2
  echo "  another build's (exit status 65). Running this installer again against" >&2
  echo "  the same database is refused the same way: this release runs only against" >&2
  echo "  a new, empty database, as the report above says. Keep this database for" >&2
  echo "  the build that wrote it." >&2
  if [[ "$1" == "external" ]]; then
    report_foreign_baseline_urls
  else
    echo "" >&2
    echo "  On bundled PostgreSQL this database is on the release's data volume" >&2
    echo "  (kubectl get pvc --namespace ${NAMESPACE} -l app.kubernetes.io/instance=${RELEASE},app.kubernetes.io/component=postgres)," >&2
    echo "  which a re-run of this release keeps. To install this release on a new" >&2
    echo "  database and keep this one, run this installer with a new --release name," >&2
    echo "  or in a new --namespace: that install gets a data volume of its own." >&2
    echo "  Do not helm uninstall this release to free the name: the chart sets no" >&2
    echo "  keep policy on that claim, so helm deletes it, and under the usual Delete" >&2
    echo "  reclaim policy the volume and this database go with it." >&2
  fi
}

# Which database URLs the migrate step reads, so the advice names every one a
# new database has to replace. The migrate CLI connects with the first of
# DATABASE_URL_MIGRATE, DATABASE_URL_DIRECT and DATABASE_URL it is given. The
# chart writes them from database.externalUrl (--db), secrets.databaseUrlMigrate
# and secrets.databaseUrlDirect, each independently, and a reconcile carries
# the last two forward; under secrets.existingSecret it writes none of them.
report_foreign_baseline_urls() {
  echo "" >&2
  echo "  The migration connects with the first of DATABASE_URL_MIGRATE," >&2
  echo "  DATABASE_URL_DIRECT and DATABASE_URL it is given, so each one this release" >&2
  echo "  sets has to name the new database." >&2
  if named_anywhere secrets.existingSecret; then
    echo "  This release reads them from its own Secret (secrets.existingSecret), which" >&2
    echo "  neither --db nor any --set writes: change them in that Secret, then run" >&2
    echo "  this installer again." >&2
    return 0
  fi
  echo "  Run this installer again with:" >&2
  echo "" >&2
  echo "    --db <new database URL>   (DATABASE_URL)" >&2
  if named_anywhere secrets.databaseUrlMigrate; then
    echo "    --set secrets.databaseUrlMigrate=<owner URL on the new database>   (DATABASE_URL_MIGRATE, which this release sets)" >&2
  fi
  if named_anywhere secrets.databaseUrlDirect; then
    echo "    --set secrets.databaseUrlDirect=<direct URL to the new database>   (DATABASE_URL_DIRECT, which this release sets)" >&2
  fi
}

# The worker runs what the api queues (gate evaluation, webhook delivery, the
# scheduled maintenance jobs), and its strategy defaults to Recreate, so a
# worker that cannot start leaves none of that running while the api answers
# every request and its own rollout reports success. Called when the worker's
# rollout did not finish; $1 is its Deployment (`deployment/<name>`). What it
# says comes from the cluster: how many worker pods are ready now, and whether
# this revision changed the worker's pod template (WORKER_TEMPLATE_BEFORE, read
# before helm ran; empty when there was no worker to read). The template, not
# the generation: an autoscaler or a replica count moves the generation
# without changing what a worker pod runs.
report_worker() {
  local deploy="$1" ready template selector
  selector="app.kubernetes.io/instance=${RELEASE},app.kubernetes.io/component=worker"
  ready="$(kubectl get "$deploy" --namespace "$NAMESPACE" -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)"
  template="$(kubectl get "$deploy" --namespace "$NAMESPACE" -o jsonpath='{.spec.template}' 2>/dev/null || true)"
  echo "" >&2
  echo "  The api is ready. The worker (${deploy#*/}) did not finish its rollout." >&2
  if [[ "${ready:-0}" == "0" ]]; then
    echo "  No worker pod is ready, so nothing runs the jobs the api queues (gate" >&2
    echo "  evaluation, webhook delivery, scheduled maintenance). They wait in the" >&2
    echo "  database until a worker runs." >&2
  else
    echo "  ${ready} worker pod(s) are ready, and the rollout of this revision did not" >&2
    echo "  finish." >&2
  fi
  echo "" >&2
  echo "  A worker's log names why it stopped. --previous reads the container that" >&2
  echo "  last crashed; without it, the one running now:" >&2
  echo "" >&2
  echo "    kubectl logs ${deploy} --namespace ${NAMESPACE} --previous" >&2
  echo "    kubectl logs ${deploy} --namespace ${NAMESPACE}" >&2
  echo "" >&2
  echo "  A container that never started (an image it cannot pull, a pod that" >&2
  echo "  cannot be scheduled) has no log. Its pods' events name why, and what kept" >&2
  echo "  one from passing its probes:" >&2
  echo "" >&2
  echo "    kubectl describe pod --namespace ${NAMESPACE} -l ${selector}" >&2
  echo "" >&2
  if [[ -z "${WORKER_TEMPLATE_BEFORE:-}" ]]; then
    echo "  Fix what they name, then run this installer again: it reconciles the" >&2
    echo "  release in place and does not need it removed first." >&2
    return 0
  fi
  if [[ "$template" == "$WORKER_TEMPLATE_BEFORE" ]]; then
    echo "  This revision did not change the worker's pod template, so rolling back" >&2
    echo "  one revision starts it on nothing different. If an earlier revision ran a" >&2
    echo "  worker, helm history ${RELEASE} --namespace ${NAMESPACE} lists the" >&2
    echo "  revisions and helm rollback ${RELEASE} <revision> --namespace ${NAMESPACE}" >&2
    echo "  returns to one. Otherwise fix what they name, then run this installer again." >&2
    return 0
  fi
  echo "  This revision changed the worker. To put the release back on the previous" >&2
  echo "  revision, the api with it:" >&2
  echo "" >&2
  echo "    helm rollback ${RELEASE} --namespace ${NAMESPACE}" >&2
  echo "" >&2
  echo "  Or fix what its log names and run this installer again: it reconciles the" >&2
  echo "  release in place." >&2
}

# The bundled PostgreSQL claims its volume from the cluster's default
# StorageClass unless postgres.bundled.storageClassName names one, and stock EKS
# 1.30+ has no default. The claim then sits Pending, Postgres never schedules,
# and the API the wait below watches crash-loops on ECONNREFUSED, so the one
# log the failure line points at names the symptom and not the cause.
#
# Echoes `present`, `absent <comma list of classes>` or `unknown` (the cluster
# would not say, RBAC included). Only `absent` stops an install.
default_storage_class_state() {
  local rows
  rows="$(kubectl get storageclass -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.metadata.annotations.storageclass\.kubernetes\.io/is-default-class}{"\t"}{.metadata.annotations.storageclass\.beta\.kubernetes\.io/is-default-class}{"\n"}{end}' 2>/dev/null)" \
    || { echo unknown; return 0; }
  if printf '%s\n' "$rows" | awk -F'\t' '$2 == "true" || $3 == "true" { found = 1 } END { exit !found }'; then
    echo present
    return 0
  fi
  local names
  names="$(printf '%s\n' "$rows" | awk -F'\t' 'NF && $1 != "" { printf "%s%s", sep, $1; sep = ", " }')"
  echo "absent ${names:-none}"
}

# The release's bundled data claim, when it is still Pending. Only that one: a
# backup claim on a WaitForFirstConsumer class sits Pending until its CronJob
# first runs, which says nothing about why the API is not up.
pending_claims() {
  kubectl get pvc --namespace "$NAMESPACE" -l "app.kubernetes.io/instance=${RELEASE},app.kubernetes.io/component=postgres" \
    -o jsonpath='{range .items[?(@.status.phase=="Pending")]}{.metadata.name}{"\n"}{end}' 2>/dev/null || true
}

# The bundled data claim this release already holds, if any. An existing claim
# is bound (or will be) whatever the default class is now, so it needs no check.
bundled_claim_exists() {
  [[ -n "$(kubectl get pvc --namespace "$NAMESPACE" \
    -l "app.kubernetes.io/instance=${RELEASE},app.kubernetes.io/component=postgres" -o name 2>/dev/null)" ]]
}

# Block, flow and JSON spellings, quoted or bare; an empty value is not a name.
declares_storage_class() {
  grep -Eq 'storageClassName"?[[:space:]]*:[[:space:]]*["'"'"']?[A-Za-z0-9]' "$1" 2>/dev/null
}

# The scalar a block-style values file gives a dotted key (`backup.persistence.enabled`),
# unquoted, or empty when the file names none. Flow and JSON spellings read as
# unnamed, so a guard built on this one skips rather than refuses on them.
yaml_scalar_at() {
  awk -v want="$2" '
    /^[[:space:]]*(#|$)/ { next }
    {
      match($0, /^[[:space:]]*/); ind = RLENGTH
      line = substr($0, ind + 1)
      if (line !~ /^[A-Za-z0-9_.-]+:/) next
      key = line; sub(/:.*/, "", key)
      val = line; sub(/^[^:]*:[[:space:]]*/, "", val)
      while (depth > 0 && inds[depth] >= ind) depth--
      depth++; inds[depth] = ind; keys[depth] = key
      path = keys[1]
      for (i = 2; i <= depth; i++) path = path "." keys[i]
      if (path == want) {
        sub(/[[:space:]]+#.*/, "", val)
        gsub(/["'"'"']/, "", val)
        sub(/[[:space:]]+$/, "", val)
        if (val == "null" || val == "~") val = ""
        print val; exit
      }
    }
  ' "$1" 2>/dev/null || true
}

# Predicates over one values file, in the shape values_files_declare and
# release_declares take: the key (and value) first, the file last.
yaml_says() { [[ "$(yaml_scalar_at "$3" "$1")" == "$2" ]]; }
yaml_names() { [[ -n "$(yaml_scalar_at "$2" "$1")" ]]; }

# True when the chart will see `true` for a boolean key whose default is false:
# this run's --set first, then its values files, then the release's own values,
# which --reset-then-reuse-values carries forward.
setting_true() {
  operator_named "$1=true" && return 0
  operator_named "$1" && return 1
  # Helm lets the last values file win; this reads any file saying false as
  # false, so files that disagree skip the guard rather than trip it.
  values_files_declare yaml_says "$1" false && return 1
  values_files_declare yaml_says "$1" true && return 0
  values_files_declare yaml_names "$1" && return 1
  release_declares yaml_says "$1" true
}

# True when any source this run reaches the chart through names the key.
named_anywhere() {
  operator_named "$1" || values_files_declare yaml_names "$1" || release_declares yaml_names "$1"
}

# The backup claim this release already holds, if any. Bound or binding, it
# needs no class from this run.
backup_claim_exists() {
  [[ -n "$(kubectl get pvc --namespace "$NAMESPACE" \
    -l "app.kubernetes.io/instance=${RELEASE},app.kubernetes.io/component=backup" -o name 2>/dev/null)" ]]
}

# A values file spelling `backup` in flow or JSON style, which yaml_scalar_at
# cannot read. The backup guard skips rather than guess at one.
declares_backup_inline() {
  grep -Eq '"backup"[[:space:]]*:|backup:[[:space:]]*\{' "$1" 2>/dev/null
}

# True when this run renders the chart-managed backup claim with no class of its
# own, which then takes the cluster default (templates/backup.yaml).
backup_claim_needs_default_class() {
  ! values_files_declare declares_backup_inline \
    && { setting_true backup.cronJob.enabled || setting_true backup.preUpgrade.enabled; } \
    && setting_true backup.persistence.enabled \
    && ! named_anywhere backup.persistence.existingClaim \
    && ! named_anywhere backup.persistence.storageClassName \
    && ! backup_claim_exists
}

if [[ "$BUNDLED" == "true" ]] && [[ -z "$DB_URL" ]] && ! operator_named database.externalUrl \
  && ! operator_named postgres.bundled.storageClassName \
  && ! values_files_declare declares_storage_class \
  && ! release_declares declares_storage_class \
  && ! bundled_claim_exists; then
  SC_STATE="$(default_storage_class_state)"
  # `absent none`: no StorageClass at all, which a cluster serving claims from
  # hand-made volumes can have. Said, not refused.
  if [[ "$SC_STATE" == "absent none" ]]; then
    info "This cluster has no StorageClass. The bundled PostgreSQL's volume claim binds only if a volume without a class is waiting for it."
  elif [[ "$SC_STATE" == absent* ]]; then
    fatal "The bundled PostgreSQL needs a volume, and this cluster has no default StorageClass, so its claim would stay Pending and the install would time out. Name a class and re-run with it: --set postgres.bundled.storageClassName=<class>. Classes on this cluster: ${SC_STATE#absent }."
  fi
fi

# The backup claim takes the default class the same way, and nothing waits on
# it: the install succeeds, the claim sits Pending, and every backup Job that
# mounts it sits Pending behind it, so no backup is ever taken and nothing says
# so. Same states as above, same answer.
if backup_claim_needs_default_class; then
  SC_STATE="$(default_storage_class_state)"
  if [[ "$SC_STATE" == "absent none" ]]; then
    info "This cluster has no StorageClass. The backup volume claim binds only if a volume without a class is waiting for it."
  elif [[ "$SC_STATE" == absent* ]]; then
    fatal "Backups write to a volume claim, and this cluster has no default StorageClass, so the claim would stay Pending and no backup would ever run. Name a class and re-run with it: --set backup.persistence.storageClassName=<class>. Classes on this cluster: ${SC_STATE#absent }."
  fi
fi

if [[ "$RELEASE_EXISTS" == true ]]; then
  info "Reconciling AGLedger..."
else
  info "Installing AGLedger..."
fi
echo ""
MIGRATE_UID_BEFORE="$(migrate_job_uid)"
PREFLIGHT_UID_BEFORE="$(preflight_job_uid)"
API_AVAILABLE_BEFORE="$(kubectl get deployment --namespace "$NAMESPACE" \
    -l "app.kubernetes.io/instance=${RELEASE},app.kubernetes.io/component=api" \
    -o jsonpath='{.items[0].status.availableReplicas}' 2>/dev/null || true)"
API_GENERATION_BEFORE="$(kubectl get deployment --namespace "$NAMESPACE" \
    -l "app.kubernetes.io/instance=${RELEASE},app.kubernetes.io/component=api" \
    -o jsonpath='{.items[0].metadata.generation}' 2>/dev/null || true)"
WORKER_TEMPLATE_BEFORE="$(kubectl get deployment --namespace "$NAMESPACE" \
    -l "app.kubernetes.io/instance=${RELEASE},app.kubernetes.io/component=worker" \
    -o jsonpath='{.items[0].spec.template}' 2>/dev/null || true)"
# helm's stderr is kept as well as shown, to tell a claim whose storageClassName
# the chart cannot change in place from every other failed install.
HELM_ERR="${SECRET_DIR}/helm.err"
HELM_RC=0
#
# Its stdout goes to a file too, and HUP is ignored in it: a helm that dies of a
# dropped session or of a write to a pipe nobody reads leaves the release
# pending, which no re-run gets past. INT and TERM reach it, and it records the
# release as failed before it exits, which a re-run does get past.
HELM_OUT="${SECRET_DIR}/helm.out"
: > "$HELM_OUT"
: > "$HELM_ERR"
RUN_STAGE=helm
HELM_OUTPUT_PENDING=true
(trap '' HUP; exec "${HELM_CMD[@]}") >"$HELM_OUT" 2>"$HELM_ERR" || HELM_RC=$?
[[ "$HELM_RC" -ne 0 ]] || RUN_STAGE=applied
HELM_OUTPUT_PENDING=false
cat "$HELM_OUT"
cat "$HELM_ERR" >&2
if [[ "$HELM_RC" -ne 0 ]]; then
  report_migrate
  report_preflight
  # A refusal by helm for a release another run left pending, or a helm that was
  # killed itself.
  if read_release_record && [[ "$RECORD_STATUS" == pending-* ]]; then
    report_left_pending
  fi
  report_generated_key
  if grep -qi 'PersistentVolumeClaim' "$HELM_ERR" && grep -qi 'spec is immutable' "$HELM_ERR" && [[ -n "$(pending_claims)" ]]; then
    fatal "Install failed: a volume claim's spec cannot be changed once it exists, and this release's bundled PostgreSQL claim ($(pending_claims | tr '\n' ' ')) is still Pending, so a new storageClassName cannot reach it. A claim that never bound holds nothing: delete it, then run this installer again with the same arguments: kubectl delete pvc -n $NAMESPACE $(pending_claims | tr '\n' ' ')"
  fi
  fatal "Install failed. See the error above."
fi
report_preflight_warnings

echo ""
if [[ "$RELEASE_EXISTS" == true ]]; then
  info "AGLedger reconciled. Waiting for pods..."
else
  info "AGLedger installed. Waiting for pods..."
fi

# Resource names come from the chart's fullname template, which is
# "<release>-<chart name>" and the chart is named agledger-chart: a name built
# here from the release alone never resolves, and a fullnameOverride would
# defeat any construction anyway. Ask the cluster instead. Every chart resource
# carries the standard instance + component labels, so this holds through a
# rename of either.

# The release's Deployment for one component, into FOUND_DEPLOY. Not a
# `$(kubectl ... | head -1)`: under pipefail a kubectl error there ends the run
# with no message at all. kubectl's own error stays on screen, and the run ends
# naming what it could not do, after the vault key lines.
find_deployment() {
  local component="$1" selector out
  selector="app.kubernetes.io/instance=${RELEASE},app.kubernetes.io/component=${component}"
  if ! out="$(kubectl get deployment --namespace "$NAMESPACE" -l "$selector" -o name)"; then
    report_unsaved_vault_key
    fatal "helm reported success, but kubectl could not list the ${component} deployment (its error is above), so this run cannot wait for it. Check: helm status $RELEASE -n $NAMESPACE && kubectl get all -n $NAMESPACE"
  fi
  if [[ -z "$out" ]]; then
    report_unsaved_vault_key
    fatal "helm reported success, but no deployment in namespace '$NAMESPACE' carries the labels $selector. Check: helm status $RELEASE -n $NAMESPACE && kubectl get all -n $NAMESPACE"
  fi
  FOUND_DEPLOY="${out%%$'\n'*}"
}

API_SELECTOR="app.kubernetes.io/instance=${RELEASE},app.kubernetes.io/component=api"
find_deployment api
API_DEPLOY="$FOUND_DEPLOY"
API_SVC="$(kubectl get service --namespace "$NAMESPACE" -l "$API_SELECTOR" -o name 2>/dev/null | head -1 || true)"

# On bundled PostgreSQL the migrate Job is an ordinary resource, so helm returns
# while it may still be running. Nothing in the chart holds the api and worker
# back for it: until PostgreSQL answers and the migration lands, the new pods
# exit and restart with a growing backoff. Timing the rollout from here would report
# a slow migration as a failed install. Wait for the Job this run created first,
# and say which of the two is the holdup. On the external path the Job is a hook
# that finished before helm returned, so this reads it once and moves on.
MIGRATE_WAIT_SECONDS="${AGLEDGER_MIGRATE_WAIT_SECONDS:-900}"
wait_for_migrate() {
  local uid job succeeded failed waited=0
  uid="$(migrate_job_uid)"
  [[ -n "$uid" && "$uid" != "$MIGRATE_UID_BEFORE" ]] || return 0
  job="$(kubectl get job --namespace "$NAMESPACE" \
      -l "app.kubernetes.io/instance=${RELEASE},app.kubernetes.io/component=migrate" \
      --sort-by=.metadata.creationTimestamp -o name 2>/dev/null | tail -1 || true)"
  [[ -n "$job" ]] || return 0
  while :; do
    succeeded="$(kubectl get "$job" --namespace "$NAMESPACE" -o jsonpath='{.status.succeeded}' 2>/dev/null || true)"
    [[ "${succeeded:-0}" -ge 1 ]] 2>/dev/null && return 0
    failed="$(kubectl get "$job" --namespace "$NAMESPACE" \
      -o jsonpath='{.status.conditions[?(@.type=="Failed")].status}' 2>/dev/null || true)"
    if [[ "$failed" == "True" ]]; then
      report_migrate deployed
      report_unsaved_vault_key
      fatal "The migration Job ${job#*/} failed, so the API and worker refuse to start against this database; their logs name the same reason. The report above says what is serving and what to run next."
    fi
    # The Job waits on the bundled PostgreSQL, which cannot start on a claim
    # that never binds; that wait never ends, so name the claim instead.
    if [[ "$waited" -ge 60 && -n "$(pending_claims)" ]]; then
      report_unsaved_vault_key
      fatal "The migration Job ${job#*/} is waiting on the bundled PostgreSQL, whose volume claim is still Pending ($(pending_claims | tr '\n' ' ')). Usually no StorageClass serves it. Check: kubectl describe pvc -n $NAMESPACE, then re-run with --set postgres.bundled.storageClassName=<class>. A claim's class cannot be changed once it exists, so delete the Pending claim first; one that never bound holds nothing: kubectl delete pvc -n $NAMESPACE $(pending_claims | tr '\n' ' ')"
    fi
    if [[ "$waited" -ge "$MIGRATE_WAIT_SECONDS" ]]; then
      report_unsaved_vault_key
      fatal "The migration Job ${job#*/} is still running after ${MIGRATE_WAIT_SECONDS}s. The install is not failed: an API or worker pod that finds the database not ready exits, and Kubernetes restarts it until the migration has completed. Follow it with: kubectl logs -f ${job} -n ${NAMESPACE}"
    fi
    if [[ "$waited" -eq 0 ]]; then
      info "Waiting for the migration Job ${job#*/}. An API or worker pod that starts before it completes can exit, and Kubernetes restarts it: restarts during this wait are expected."
    fi
    sleep 5
    waited=$((waited + 5))
    MIGRATE_WAITED=true
  done
}
MIGRATE_WAITED=false
wait_for_migrate
# A pod that crashed while the migration ran sits in CrashLoopBackOff, which
# the kubelet caps at 300s, so its next start can be that far off once the
# migration lands. Give the rollout that long before calling it failed.
ROLLOUT_TIMEOUT=120
[[ "$MIGRATE_WAITED" == true ]] && ROLLOUT_TIMEOUT=360

# Don't swallow the rollout status: a crashlooping image would
# otherwise pass through silently and the script prints "Next steps:" as if
# the install succeeded. Surface the real exit so the customer sees the bad
# install before they try to use it.

# kubectl writes its progress to this run's own output, so a reader that has gone
# ends it by SIGPIPE (141), which says nothing about the pods.
wait_for_rollout() {
  local rc=0
  kubectl rollout status "$1" --namespace "$NAMESPACE" --timeout="${ROLLOUT_TIMEOUT}s" || rc=$?
  [[ "$rc" -ne 141 ]] || handle_signal PIPE 141
  return "$rc"
}

if ! wait_for_rollout "$API_DEPLOY"; then
  report_unsaved_vault_key
  # A claim still Pending is the cause whatever the API log says: nothing that
  # mounts it can start, and the API only reports the database it cannot reach.
  PENDING="$(pending_claims)"
  if [[ -n "$PENDING" ]]; then
    fatal "Pod did not become ready within ${ROLLOUT_TIMEOUT}s: the bundled PostgreSQL's volume claim is still Pending ($(printf '%s' "$PENDING" | tr '\n' ' ')). Usually no StorageClass serves it. Check: kubectl describe pvc -n $NAMESPACE, then re-run with --set postgres.bundled.storageClassName=<class>. A claim's class cannot be changed once it exists, so delete the Pending claim first; one that never bound holds nothing: kubectl delete pvc -n $NAMESPACE $(pending_claims | tr '\n' ' ')"
  fi
  fatal "Pod did not become ready within ${ROLLOUT_TIMEOUT}s. Check: kubectl logs $API_DEPLOY -n $NAMESPACE --previous"
fi

# A ready api says nothing about the worker, which rolls on its own (Recreate by
# default, so a worker that cannot start leaves none running). The chart always
# renders it; at worker.replicaCount 0 its rollout is complete at once.
find_deployment worker
WORKER_DEPLOY="$FOUND_DEPLOY"
if ! wait_for_rollout "$WORKER_DEPLOY"; then
  report_unsaved_vault_key
  report_worker "$WORKER_DEPLOY"
  fatal "The worker did not become ready within ${ROLLOUT_TIMEOUT}s, so the install is not complete. The report above says what is running and where to look."
fi

RUN_STAGE=finished
echo ""
echo "  Next steps:"
echo "    1. Create platform API key:"
echo "       kubectl exec $API_DEPLOY -n $NAMESPACE -- env NODE_OPTIONS= /nodejs/bin/node dist/scripts/init.js --non-interactive"
echo ""
echo "    2. Port-forward to access API:"
echo "       kubectl port-forward ${API_SVC:-svc/<name from: kubectl get svc -n $NAMESPACE>} -n $NAMESPACE 3001:80"
echo "       curl http://localhost:3001/health"
echo ""
echo "    3. View license status:"
echo "       curl -H 'Authorization: Bearer <platform-key>' http://localhost:3001/v1/admin/license"
echo ""
if [[ -n "$VAULT_KEY" ]]; then
  echo "    Vault signing key (save this for backup/rotation):"
  echo "       $VAULT_KEY"
  echo ""
elif [[ -n "$REUSED_VAULT_KEY" ]]; then
  echo "    Vault signing key, read back from Secret ${VAULT_KEY_SECRET} (save this for backup/rotation):"
  echo "       $REUSED_VAULT_KEY"
  echo ""
fi
if [[ -n "${VAULT_KEY_PIN:-}" ]]; then
  # The fingerprint is the pin's first 16 hex characters: both are SHA-256 of
  # the same public key, and the fingerprint is what the Server reports.
  echo "    Vault signing key pin (not secret; give it to anyone who verifies this install offline):"
  echo "       $VAULT_KEY_PIN"
  echo "    Its first 16 hex characters, ${VAULT_KEY_PIN:7:16}, are the key fingerprint: the"
  echo "    signingKey.keyId that /health reports and the key id at /v1/verification-keys."
  echo ""
fi
if [[ -n "$INSTANCE_ID" ]]; then
  echo "    Instance id (not secret; the prefix this Server's external anchors are written under)."
  echo "    Pin it in the values file you keep for this release, because on secrets.existingSecret"
  echo "    the chart refuses to render without it:"
  echo "       instanceId: \"$INSTANCE_ID\""
  echo ""
fi
if [[ "$FIPS" == true ]]; then
  echo "    FIPS: every pod runs with the image's OpenSSL FIPS provider (fips.enabled, AGLEDGER_FIPS=true),"
  echo "    and the vault signing key is ES384. Confirm the provider loaded (1 means active):"
  echo "       kubectl exec $API_DEPLOY -n $NAMESPACE -- env NODE_OPTIONS= /nodejs/bin/node -e \\"
  echo "         \"console.log(require('crypto').getFips())\""
  echo "    GET /v1/conformance reports the same answer as capabilities.fipsMode."
  echo "    See the FIPS section of the install README."
  echo ""
elif [[ "$SIGNING_ALGORITHM" == es384 ]]; then
  echo "    This Server signs with ES384, but its pods are NOT running the OpenSSL FIPS provider."
  echo "    To activate it, re-run this installer with AGLEDGER_FIPS=true."
  echo ""
fi
echo "    Documentation: https://agledger.ai/docs"
echo "    Licensing: https://agledger.ai/pricing"
echo ""
