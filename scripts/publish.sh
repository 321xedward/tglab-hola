#!/usr/bin/env bash
# Construye y publica la imagen en la región primaria con tag = SHA del commit.
# Los tags son inmutables: si el tag ya existe (reintento del mismo commit), omite build y push.
# Uso: publish.sh <git-sha>
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

validate_contract
TAG="${1:-}"
validate_tag "$TAG"

IMAGE="$(registry_for "$ECR_PRIMARY_REGION")/$ECR_REPOSITORY:$TAG"

rc=0
digest=$(image_digest "$ECR_PRIMARY_REGION" "$TAG") || rc=$?
case $rc in
  0)
    warn "la imagen $TAG ya existe en ECR ($digest); se omite build/push"
    exit 0
    ;;
  1) ;;
  *) die "no se pudo consultar ECR en $ECR_PRIMARY_REGION" ;;
esac

log "build $IMAGE"
docker build --platform linux/amd64 --build-arg "APP_VERSION=${TAG:0:7}" -t "$IMAGE" .
log "push $IMAGE"
docker push "$IMAGE"
