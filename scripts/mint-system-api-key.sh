#!/usr/bin/env bash
#######################################
# Mint the key pair for a Zitadel system API user
#######################################
# A system API user is declared in Zitadel's own configuration with its public
# key, not created through the API, so this needs no Zitadel credential at all.
# That is the point: the nightly reconcile check can have its own identity
# without first holding the IAM_OWNER token that only a human can obtain.
#
# The private key goes straight to Secrets Manager and is never printed. The
# public key is written into the environment's Zitadel overlay, where it is not
# a secret.
#
# Usage:
#   AWS_PROFILE=<profile> scripts/mint-system-api-key.sh <env> [--check]
#
#   --check   report what exists and what would change; write nothing
#   --rotate  replace a pair that is already in place, without deleting first
#
# Zitadel rejects a user id containing a capital letter.
#
# Prerequisites: aws CLI with credentials, openssl, yq.
#######################################

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[1;33m'; BLUE=$'\033[0;34m'; NC=$'\033[0m'
info() { echo "${BLUE}→${NC} $*"; }
log()  { echo "${GREEN}✓${NC} $*"; }
warn() { echo "${YELLOW}!${NC} $*"; }
error() { echo "${RED}✗${NC} $*" >&2; exit 1; }

USER_NAME="reconcile-reader"
SECRET_ID="zitadel-reconcile-reader-key"

CHECK=false
ROTATE=false
ENV=""
while [ $# -gt 0 ]; do
  case "$1" in
    --check) CHECK=true ;;
    --rotate) ROTATE=true ;;
    -*) error "Unknown option: $1" ;;
    *) ENV="$1" ;;
  esac
  shift
done
[ -n "$ENV" ] || error "Usage: $0 <env> [--check]"

for cmd in aws openssl yq; do
  command -v "$cmd" >/dev/null 2>&1 || error "$cmd is required but not found"
done

OVERLAY="${PROJECT_ROOT}/06-applications/${ENV}/value-overlays/zitadel/zitadel.yaml"
[ -f "$OVERLAY" ] || error "No Zitadel overlay at ${OVERLAY}"

$CHECK && warn "--check: nothing will be written"

# What is already there
# A deleted secret keeps its metadata for the recovery window while its value
# is already unreadable, so Name alone would report a key the workflow cannot
# fetch.
SECRET_META=$(aws secretsmanager describe-secret --secret-id "$SECRET_ID" \
  --query '[Name, DeletedDate]' --output text 2>/dev/null || true)
STORED_NAME=""
case "$SECRET_META" in
  "") ;;
  *$'\t'None) STORED_NAME="${SECRET_META%%$'\t'*}" ;;
  *) warn "${SECRET_ID} is scheduled for deletion; its value is already gone."
     warn "Restore it (restore-secret) or wait out the window, then re-run." ;;
esac
EXISTING_KEY=$(yq -r \
  ".zitadel.configmapConfig.SystemAPIUsers[]? | select(has(\"${USER_NAME}\")) | .${USER_NAME}.KeyData // \"\"" \
  "$OVERLAY" 2>/dev/null || true)

info "secret ${SECRET_ID}: ${STORED_NAME:-absent}"
info "public key in ${ENV} overlay: $([ -n "$EXISTING_KEY" ] && echo present || echo absent)"

if [ -n "$STORED_NAME" ] && [ -n "$EXISTING_KEY" ] && ! $ROTATE; then
  log "Both halves are in place; nothing to mint. Pass --rotate to replace them."
  exit 0
fi

if { [ -n "$STORED_NAME" ] && [ -z "$EXISTING_KEY" ]; } \
  || { [ -z "$STORED_NAME" ] && [ -n "$EXISTING_KEY" ]; }; then
  warn "Only one half is in place. Minting replaces both, and a token signed"
  warn "with the old key stops working."
fi

$CHECK && { log "--check: would mint a new RSA 2048 pair for ${USER_NAME}"; exit 0; }

# Keep both halves off the terminal and out of the repository.
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
chmod 700 "$WORK"

info "Generating an RSA 2048 key pair..."
openssl genrsa -traditional -out "${WORK}/key.pem" 2048 2>/dev/null
openssl rsa -in "${WORK}/key.pem" -pubout -out "${WORK}/key.pub" 2>/dev/null
log "Key pair generated"


# The public half goes first. It is not a secret, and if the next step fails
# the overlay holds a key with no counterpart, which the check above reports
# as incomplete. Storing first and failing here would instead leave a new
# private key beside the old public one, and a re-run would call that done.
# Zitadel takes the public key base64-encoded in KeyData.
KEY_DATA=$(base64 < "${WORK}/key.pub" | tr -d '\n')

info "Writing the public key into the ${ENV} overlay..."
USER_NAME="$USER_NAME" KEY_DATA="$KEY_DATA" yq -i '
  .zitadel.configmapConfig.SystemAPIUsers =
    ((.zitadel.configmapConfig.SystemAPIUsers // [])
      | map(select(has(strenv(USER_NAME)) | not)))
    + [{strenv(USER_NAME): {
         "KeyData": strenv(KEY_DATA),
         "Memberships": [{"MemberType": "IAM", "Roles": ["IAM_OWNER_VIEWER"]}]
       }}]
' "$OVERLAY"
log "Public key written to ${OVERLAY#"$PROJECT_ROOT"/}"

info "Storing the private key in Secrets Manager..."
# Base64 so the stored value is one line: a PEM's newlines survive neither the
# CLI's text output nor Actions' log masking, which works a line at a time.
base64 < "${WORK}/key.pem" | tr -d '\n' > "${WORK}/key.b64"
if [ -n "$STORED_NAME" ]; then
  aws secretsmanager put-secret-value --secret-id "$SECRET_ID" \
    --secret-string "file://${WORK}/key.b64" >/dev/null
else
  aws secretsmanager create-secret --name "$SECRET_ID" \
    --description "Zitadel system API user ${USER_NAME}; private key, base64, generated" \
    --secret-string "file://${WORK}/key.b64" >/dev/null
fi
log "Private key stored as ${SECRET_ID}"

echo
log "Minted. Next:"
echo "   1. Commit the overlay change and get it onto deploy/${ENV}; Zitadel reads"
echo "      the key when ${USER_NAME} first presents a token."
echo "   2. Confirm the reader works. Minting stored the key; it did not put it"
echo "      in this shell, so pass it in:"
echo
echo "      ZITADEL_SYSTEM_KEY=\$(aws secretsmanager get-secret-value \\"
echo "        --secret-id ${SECRET_ID} --query SecretString --output text) \\"
echo "        scripts/reconcile-zitadel-instance.sh ${ENV}"
