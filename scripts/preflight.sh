#!/usr/bin/env bash
# Valida el contrato con infra, el tag y que las credenciales sean de la cuenta esperada.
# Uso: preflight.sh <git-sha>
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

validate_contract
validate_tag "${1:-}"

caller=$(aws sts get-caller-identity --output json | jq -r '.Account') ||
  die "no se pudo obtener la identidad con sts get-caller-identity"
[[ "$caller" == "$AWS_ACCOUNT_ID" ]] ||
  die "las credenciales son de la cuenta $caller, pero AWS_ACCOUNT_ID=$AWS_ACCOUNT_ID"

log "preflight OK: cuenta $AWS_ACCOUNT_ID, repo $ECR_REPOSITORY, env $DEPLOY_ENV, regiones: $DEPLOY_REGIONS"
