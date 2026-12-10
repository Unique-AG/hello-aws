#!/usr/bin/env bash
#######################################
# Mint the break-glass IAM_OWNER PAT — and nothing else
#######################################
# A human admin can only get a token through the hosted login, so if that login
# is ever unreachable this machine PAT is the only way back into the instance.
# setup-zitadel.sh creates it as step 8 of a ten-step bootstrap that also
# rotates the scope-management PAT, re-asserts the OIDC application and deletes
# the provision user. None of that is safe against a running instance, so this
# does step 8 alone.
#
# Usage:
#   ZITADEL_PAT=<iam-owner-pat> BREAKGLASS_USER_ID=<id> \
#     scripts/mint-breakglass-pat.sh <env> [--check]
#
#   BREAKGLASS_USER_ID is required once the account exists; the run that
#   creates it prints the value to record. An installation bootstrapped before
#   that, run --check: it writes nothing and reports the id to confirm against
#   the account that already holds IAM_OWNER.
#   scripts/mint-breakglass-pat.sh <env>            # reads the PAT from stdin
#
#   --check  report what exists and what would change; write nothing
#
# The token is never an argument: anyone on the host can read those out of the
# process list, and log masking does not reach them.
#
# Prerequisites: aws CLI with credentials (AWS_PROFILE), curl, jq, yq, and a
# PAT belonging to a machine user with IAM_OWNER.
#
# Domain and region come from 06-applications/<env>/instance-config.yaml.
#######################################

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[1;33m'; BLUE=$'\033[0;34m'; NC=$'\033[0m'
info() { echo "${BLUE}→${NC} $*"; }
log()  { echo "${GREEN}✓${NC} $*"; }
warn() { echo "${YELLOW}!${NC} $*" >&2; }
error() { echo "${RED}✗${NC} $*" >&2; exit 1; }

ENV=""
CHECK=false
for a in "$@"; do
  case "$a" in
    --check) CHECK=true ;;
    -*) error "Unknown option: $a" ;;
    *) [ -z "$ENV" ] || error "Give one environment, not two"; ENV="$a" ;;
  esac
done
[ -n "$ENV" ] || error "Usage: ZITADEL_PAT=<pat> $0 <env> [--check]"

for cmd in aws curl jq yq; do
  command -v "$cmd" >/dev/null 2>&1 || error "$cmd is required but not found"
done

# The token never reaches the command line. An explicit env var wins; otherwise
# read one line from stdin so it can be piped from a password manager.
PAT="${ZITADEL_PAT:-}"
if [ -z "$PAT" ]; then
  [ -t 0 ] && info "Paste the IAM_OWNER PAT (it will not be echoed):"
  IFS= read -rs PAT || true
  echo
fi
[ -n "$PAT" ] || error "No PAT supplied. Set ZITADEL_PAT or pipe it on stdin."

#######################################
# Configuration
#######################################
INSTANCE_CONFIG="${PROJECT_ROOT}/06-applications/${ENV}/instance-config.yaml"
[ -f "$INSTANCE_CONFIG" ] || error "No instance config at ${INSTANCE_CONFIG}"

DOMAIN_IDENTITY=$(yq -r '.domain.identity // ""' "$INSTANCE_CONFIG")
CONFIG_REGION=$(yq -r '.aws.region // ""' "$INSTANCE_CONFIG")
CLUSTER_NAME=$(yq -r '.aws.eks.clusterName // ""' "$INSTANCE_CONFIG")
for v in DOMAIN_IDENTITY CONFIG_REGION CLUSTER_NAME; do
  case "${!v}" in
    ""|"<"*) error "${v} is unset or still a placeholder in ${INSTANCE_CONFIG##*/}" ;;
  esac
done

AWS_REGION="${AWS_REGION:-$CONFIG_REGION}"
ZITADEL_HOST="https://${DOMAIN_IDENTITY}"
SECRETS_KMS_ALIAS="alias/kms-${CLUSTER_NAME#eks-}-secrets-manager"
BREAKGLASS_USER="break-glass"
BREAKGLASS_DESCRIPTION="Recovery principal; see docs/security-baseline.md"
AWS_SM_BREAKGLASS_ID="manual-zitadel-iam-owner-pat"

# Bounded, and the authorization header arrives on stdin rather than in argv.
# Prints the body; returns non-zero on a transport error or any non-2xx, so a
# rejected write can never be read as a successful one.
api() {
  local method="$1" endpoint="$2" data="${3:-}"
  local args=(-s --connect-timeout 10 --max-time 30 -w '\n%{http_code}'
    -X "$method" "${ZITADEL_HOST}${endpoint}"
    --header @-
    -H "Content-Type: application/json")
  [ -n "$data" ] && args+=(-d "$data")
  local out status body
  out=$(printf 'Authorization: Bearer %s' "$PAT" | curl "${args[@]}") \
    || { echo "could not reach ${ZITADEL_HOST}" >&2; return 1; }
  status=${out##*$'\n'}
  body=${out%$'\n'*}
  printf '%s' "$body"
  { [ "$status" -ge 200 ] && [ "$status" -lt 300 ]; } || return 1
}

info "Instance ${ZITADEL_HOST}, region ${AWS_REGION}"
$CHECK && warn "--check: nothing will be written"

#######################################
# Who the caller is, before trusting the token
#######################################
ME=$(api GET "/auth/v1/users/me") || error "The supplied PAT did not authenticate"
CALLER_ID=$(echo "$ME" | jq -r '.user.id // empty')
[ -n "$CALLER_ID" ] || error "Could not read the caller's identity from the token"
log "Authenticated as user ${CALLER_ID}"

#######################################
# The break-glass machine user
#######################################
BG_USER_ID=""
BG_SEARCH=$(api POST "/v2beta/users" \
  "{\"queries\":[{\"userNameQuery\":{\"userName\":\"${BREAKGLASS_USER}\",\"method\":\"TEXT_QUERY_METHOD_EQUALS\"}}]}") \
  || error "Could not search for ${BREAKGLASS_USER}"
BG_USER_ID=$(echo "$BG_SEARCH" | jq -r '.result[0].userId // empty')

# A name is not an identity, and neither is anything else set at creation time.
# BREAKGLASS_USER_ID is the server's own id for the account, recorded when this
# script created it, and IAM_OWNER is granted only to that id.
if [ -n "$BG_USER_ID" ]; then
  if [ -z "${BREAKGLASS_USER_ID:-}" ]; then
    # --check writes nothing, so it can report the id an older install never
    # recorded. The account already holding IAM_OWNER below is the one to trust.
    $CHECK || error "Set BREAKGLASS_USER_ID to the id recorded when ${BREAKGLASS_USER} was created; refusing to grant IAM_OWNER on a lookup alone. Re-run with --check to read the id and confirm it against the IAM_OWNER member list."
    warn "BREAKGLASS_USER_ID is not set. ${BREAKGLASS_USER} resolves to ${BG_USER_ID}; record it only if the membership reported below shows it already holds IAM_OWNER."
  else
    [ "$BG_USER_ID" = "$BREAKGLASS_USER_ID" ] \
      || error "${BREAKGLASS_USER} resolves to ${BG_USER_ID}, not the recorded BREAKGLASS_USER_ID; refusing to grant IAM_OWNER. Inspect the account before re-running."
  fi
  [ "$(echo "$BG_SEARCH" | jq '(.result // []) | length')" = "1" ] \
    || error "More than one user is named ${BREAKGLASS_USER}; refusing to choose one to hold IAM_OWNER"
  echo "$BG_SEARCH" | jq -e '.result[0].machine' >/dev/null 2>&1 \
    || error "${BREAKGLASS_USER} is not a machine user; refusing to grant IAM_OWNER to an account this script did not create"
  [ "$(echo "$BG_SEARCH" | jq -r '.result[0].machine.description // empty')" = "$BREAKGLASS_DESCRIPTION" ] \
    || error "${BREAKGLASS_USER} does not carry this script's description; refusing to grant IAM_OWNER. Inspect the account before re-running."
  log "${BREAKGLASS_USER} exists (${BG_USER_ID})"
elif $CHECK; then
  info "would create machine user ${BREAKGLASS_USER}"
else
  info "Creating machine user ${BREAKGLASS_USER}..."
  BG_RESP=$(api POST "/management/v1/users/machine" \
    "{\"userName\":\"${BREAKGLASS_USER}\",\"name\":\"Break-glass IAM Owner\",\"description\":\"${BREAKGLASS_DESCRIPTION}\",\"accessTokenType\":\"ACCESS_TOKEN_TYPE_JWT\"}") \
    || error "Could not create ${BREAKGLASS_USER}"
  BG_USER_ID=$(echo "$BG_RESP" | jq -r '.userId // empty')
  [ -n "$BG_USER_ID" ] || error "Created ${BREAKGLASS_USER} but got no user id back"
  log "Created ${BREAKGLASS_USER} (${BG_USER_ID})"
  # Every later run is checked against this, so it has to outlive the terminal.
  info "Record this id with the PAT: BREAKGLASS_USER_ID=${BG_USER_ID}"
fi

#######################################
# IAM_OWNER, asserted rather than assumed
#######################################
if [ -z "$BG_USER_ID" ]; then
  info "would grant IAM_OWNER once the user exists"
elif $CHECK; then
  MEMBERS=$(api POST "/admin/v1/members/_search" '{}' 2>/dev/null || echo '{}')
  if echo "$MEMBERS" | jq -e --arg u "$BG_USER_ID" \
       '[(.result // [])[] | select(.userId == $u) | .roles[]] | index("IAM_OWNER")' >/dev/null 2>&1; then
    log "${BREAKGLASS_USER} already holds IAM_OWNER"
  else
    info "would grant IAM_OWNER to ${BREAKGLASS_USER}"
  fi
else
  # POST returns an error code when the member already exists, so only the PUT
  # is authoritative: a stored PAT without IAM_OWNER cannot recover anything.
  api POST "/admin/v1/members" "{\"userId\":\"${BG_USER_ID}\",\"roles\":[\"IAM_OWNER\"]}" >/dev/null 2>&1 || true
  BG_MEMBER=$(api PUT "/admin/v1/members/${BG_USER_ID}" '{"roles":["IAM_OWNER"]}') \
    || error "Could not grant IAM_OWNER to ${BREAKGLASS_USER}; refusing to store a credential that cannot recover the instance"
  if echo "$BG_MEMBER" | jq -e '.code' >/dev/null 2>&1; then
    error "Could not grant IAM_OWNER: $(echo "$BG_MEMBER" | jq -r '.message // .code')"
  fi
  log "IAM_OWNER granted to ${BREAKGLASS_USER}"
fi

#######################################
# Where the token goes, resolved before it is minted
#######################################
# Only a real "not found" means create. A denial must never be read as absence,
# or this would try to create a secret that exists and abandon the live one.
BG_WRITE=()
if BG_DESC_ERR=$(aws secretsmanager describe-secret --secret-id "$AWS_SM_BREAKGLASS_ID" \
     --region "$AWS_REGION" 2>&1 >/dev/null); then
  BG_WRITE=(aws secretsmanager put-secret-value --secret-id "$AWS_SM_BREAKGLASS_ID")
  log "${AWS_SM_BREAKGLASS_ID} exists; a new version would be added"
elif echo "$BG_DESC_ERR" | grep -q 'ResourceNotFoundException'; then
  BG_WRITE=(aws secretsmanager create-secret --name "$AWS_SM_BREAKGLASS_ID"
    --kms-key-id "$SECRETS_KMS_ALIAS"
    --description "Zitadel break-glass IAM_OWNER PAT")
  info "${AWS_SM_BREAKGLASS_ID} does not exist; it would be created under ${SECRETS_KMS_ALIAS}"
else
  error "Cannot read ${AWS_SM_BREAKGLASS_ID}: ${BG_DESC_ERR}"
fi

if $CHECK; then
  echo ""
  log "check complete — nothing was written"
  exit 0
fi

#######################################
# Mint, prove, store, then revoke what it supersedes
#######################################
# PATs are additive: minting does not revoke earlier ones. Without a reliable
# list, a new token would leave earlier IAM_OWNER tokens valid for ever.
BG_PATS_RESP=$(api POST "/management/v1/users/${BG_USER_ID}/pats/_search" '{}') \
  || error "Could not list existing PATs; minting now would leave earlier IAM_OWNER tokens valid"
BG_OLD_PATS=$(echo "$BG_PATS_RESP" | jq -r '[(.result // [])[].id] | join(" ")')

# This script is a recovery path, so it may well be running as the very user it
# is rotating; revoking the caller's own token mid-run would break what follows.
if [ "$CALLER_ID" = "$BG_USER_ID" ]; then
  warn "Running as ${BREAKGLASS_USER}; leaving its existing tokens in place"
  BG_OLD_PATS=""
fi

info "Minting a break-glass PAT..."
BG_PAT_RESP=$(api POST "/management/v1/users/${BG_USER_ID}/pats" \
  '{"expirationDate":"2029-01-01T00:00:00Z"}') || error "Could not mint a PAT"
BG_PAT=$(echo "$BG_PAT_RESP" | jq -r '.token // empty')
BG_PAT_ID=$(echo "$BG_PAT_RESP" | jq -r '.tokenId // empty')
[ -n "$BG_PAT" ] || error "The mint call returned no token"

# Projections are eventually consistent, so prove the token authenticates
# before it becomes the stored credential, not after.
BG_VERIFY=000
for _ in 1 2 3 4 5; do
  BG_VERIFY=$(printf 'Authorization: Bearer %s' "$BG_PAT" \
    | curl -s -o /dev/null -w '%{http_code}' --connect-timeout 10 --max-time 30 \
        "${ZITADEL_HOST}/auth/v1/users/me" --header @- || echo 000)
  [ "$BG_VERIFY" = "200" ] && break
  sleep 2
done
[ "$BG_VERIFY" = "200" ] \
  || error "The new PAT did not authenticate (HTTP ${BG_VERIFY}). Nothing was stored; delete the unused token ${BG_PAT_ID}."
log "The new token authenticates"

# stdin, not an argument: argv is readable by anyone on the host, which is the
# same reason the caller's own PAT is never passed as one.
if printf '%s' "$BG_PAT" | "${BG_WRITE[@]}" --secret-string file:///dev/stdin --region "$AWS_REGION" >/dev/null; then
  log "Break-glass PAT written to ${AWS_SM_BREAKGLASS_ID}"
else
  # The earlier token still works, so the instance stays recoverable; the new
  # one is live and unreferenced until someone removes it.
  error "Minted a PAT but could not store it in ${AWS_SM_BREAKGLASS_ID}. Any previously stored PAT still works. Delete the orphaned token ${BG_PAT_ID} or store it by hand."
fi

BG_REVOKE_FAILURES=0
for BG_OLD in $BG_OLD_PATS; do
  [ "$BG_OLD" = "$BG_PAT_ID" ] && continue
  # curl exits 0 on an HTTP error, so read the status rather than its exit code.
  BG_DEL=$(printf 'Authorization: Bearer %s' "$PAT" \
    | curl -s -o /dev/null -w '%{http_code}' --connect-timeout 10 --max-time 30 \
        -X DELETE "${ZITADEL_HOST}/management/v1/users/${BG_USER_ID}/pats/${BG_OLD}" \
        --header @- -H "Content-Type: application/json" || echo 000)
  if [ "$BG_DEL" -lt 200 ] || [ "$BG_DEL" -ge 300 ]; then
    warn "Could not revoke superseded PAT ${BG_OLD} (HTTP ${BG_DEL}); it stays valid until expiry"
    BG_REVOKE_FAILURES=$((BG_REVOKE_FAILURES + 1))
  else
    log "Revoked superseded PAT ${BG_OLD}"
  fi
done

echo ""
log "Done. ${AWS_SM_BREAKGLASS_ID} now holds a PAT for ${BREAKGLASS_USER} (IAM_OWNER)."
info "The nightly reconcile reads this secret; its next run should stop failing."

# The replacement is stored and verified, so the loop ran to the end rather than
# stopping; but a superseded IAM_OWNER PAT still accepted is not a rotation.
if [ "$BG_REVOKE_FAILURES" -gt 0 ]; then
  echo ""
  error "${BG_REVOKE_FAILURES} superseded PAT(s) could not be revoked and stay valid. Revoke them by hand."
fi
