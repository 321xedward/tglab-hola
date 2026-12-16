#!/usr/bin/env bash
# Funciones comunes para preflight.sh, publish.sh y deploy.sh. Se carga con `source`.

# Variables que inyecta el proyecto CodeBuild (contrato con infra).
REQUIRED_VARS=(AWS_ACCOUNT_ID ECR_REPOSITORY ECR_PRIMARY_REGION DEPLOY_ENV DEPLOY_REGIONS CONTAINER_NAME)

log() { printf '[%s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }
warn() { printf 'AVISO: %s\n' "$*"; }
err() { printf 'ERROR: %s\n' "$*" >&2; }
die() {
  err "$*"
  exit 1
}

# require_env VAR...: falla si alguna variable falta o está vacía.
require_env() {
  local v missing=0
  for v in "$@"; do
    if [[ -z "${!v:-}" ]]; then
      err "falta la variable $v (la inyecta el proyecto CodeBuild; en local expórtala a mano)"
      missing=1
    fi
  done
  [[ $missing -eq 0 ]] || exit 1
}

# validate_contract: variables presentes y con formato válido.
validate_contract() {
  require_env "${REQUIRED_VARS[@]}"
  [[ "$AWS_ACCOUNT_ID" =~ ^[0-9]{12}$ ]] ||
    die "AWS_ACCOUNT_ID='$AWS_ACCOUNT_ID' no es un ID de cuenta de 12 dígitos"
  local entry
  for entry in $DEPLOY_REGIONS; do
    [[ "$entry" =~ ^[a-z]{2}(-[a-z]+)+-[0-9]+:[a-z0-9]+$ ]] ||
      die "DEPLOY_REGIONS: entrada '$entry' inválida; formato esperado 'region:abreviatura' (ej. us-east-1:use1)"
  done
}

# validate_tag TAG: el tag debe ser un SHA de git, nunca "latest".
validate_tag() {
  local tag="${1:-}"
  [[ -n "$tag" ]] || die "no se recibió el tag de la imagen (SHA del commit)"
  [[ "$tag" != "latest" ]] || die "el tag 'latest' no está permitido"
  [[ "$tag" =~ ^[0-9a-f]{7,40}$ ]] || die "el tag '$tag' no parece un SHA de git"
}

registry_for() { printf '%s.dkr.ecr.%s.amazonaws.com' "$AWS_ACCOUNT_ID" "$1"; }

# image_digest REGION TAG: imprime el digest de la imagen con ese tag.
# Devuelve 1 si la imagen (o el repo) aún no existe en la región y 2 ante otro error.
image_digest() {
  local region="$1" tag="$2" out digest
  if out=$(aws ecr describe-images --region "$region" --repository-name "$ECR_REPOSITORY" \
    --image-ids "imageTag=$tag" --output json 2>&1); then
    digest=$(jq -r '.imageDetails[0].imageDigest // empty' <<<"$out")
    if [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]; then
      printf '%s\n' "$digest"
      return 0
    fi
    err "describe-images en $region devolvió un digest inesperado: '$digest'"
    return 2
  fi
  if [[ "$out" == *ImageNotFoundException* || "$out" == *RepositoryNotFoundException* ]]; then
    return 1
  fi
  err "describe-images falló en $region: $out"
  return 2
}
