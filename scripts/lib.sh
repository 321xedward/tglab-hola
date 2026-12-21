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

# validate_full_sha SHA: SHA completo de git (40 hex en minúscula).
validate_full_sha() {
  [[ "${1:-}" =~ ^[0-9a-f]{40}$ ]]
}

# read_manifest FILE: valida deploy/targets.json sin llamar a AWS.
# Debe ser un objeto JSON cuyas claves sean exactamente las regiones de DEPLOY_REGIONS
# y cuyos valores sean SHAs completos.
read_manifest() {
  local file="$1" entry region sha bad=0
  [[ -f "$file" ]] || die "no existe el manifiesto $file"
  jq -e 'type == "object"' "$file" >/dev/null 2>&1 ||
    die "$file no es un objeto JSON válido"

  local expected=() key
  for entry in $DEPLOY_REGIONS; do expected+=("${entry%%:*}"); done
  for region in "${expected[@]}"; do
    if ! jq -e --arg r "$region" 'has($r)' "$file" >/dev/null; then
      err "$file: falta la región $region (DEPLOY_REGIONS=$DEPLOY_REGIONS)"
      bad=1
      continue
    fi
    sha=$(jq -r --arg r "$region" '.[$r] | if type == "string" then . else tojson end' "$file")
    if ! validate_full_sha "$sha"; then
      err "$file: el SHA de $region ('$sha') debe tener 40 caracteres hexadecimales en minúscula"
      bad=1
    fi
  done
  while IFS= read -r key; do
    if [[ " ${expected[*]} " != *" $key "* ]]; then
      err "$file: la región '$key' no está en DEPLOY_REGIONS ($DEPLOY_REGIONS)"
      bad=1
    fi
  done < <(jq -r 'keys[]' "$file")
  [[ $bad -eq 0 ]] || exit 1
}

# manifest_sha FILE REGION: SHA del manifiesto para la región (ya validado con read_manifest).
manifest_sha() { jq -r --arg r "$2" '.[$r]' "$1"; }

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
