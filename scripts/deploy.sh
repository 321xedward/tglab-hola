#!/usr/bin/env bash
# Despliega la imagen <git-sha> en los servicios ECS de cada región de DEPLOY_REGIONS.
# En cada región la task definition apunta, por digest, al repo ECR de esa misma región.
# Uso: deploy.sh <git-sha>
#
# Opcionales: REPLICA_TIMEOUT (seg, default 900) y REPLICA_POLL_INTERVAL (seg, default 10).
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

validate_contract
TAG="${1:-}"
validate_tag "$TAG"

REPLICA_TIMEOUT="${REPLICA_TIMEOUT:-900}"
REPLICA_POLL_INTERVAL="${REPLICA_POLL_INTERVAL:-10}"

# Campos que describe-task-definition devuelve pero register-task-definition no acepta.
READONLY_FIELDS='del(.taskDefinitionArn, .revision, .status, .requiresAttributes,
  .compatibilities, .registeredAt, .registeredBy, .deregisteredAt)'

# wait_for_image REGION: espera a que exista TAG en la región e imprime su digest.
wait_for_image() {
  local region="$1" deadline=$((SECONDS + REPLICA_TIMEOUT)) rc digest
  while :; do
    rc=0
    digest=$(image_digest "$region" "$TAG") || rc=$?
    case $rc in
      0)
        printf '%s\n' "$digest"
        return 0
        ;;
      1) ;;
      *) return 1 ;;
    esac
    if ((SECONDS >= deadline)); then
      err "la imagen $ECR_REPOSITORY:$TAG no apareció en $region después de ${REPLICA_TIMEOUT}s"
      return 1
    fi
    log "$region: esperando la imagen $TAG (replicación)..." >&2
    sleep "$REPLICA_POLL_INTERVAL"
  done
}

# deploy_region REGION REG DIGEST: 0 desplegado, 3 omitido (sin servicio), 1 falló.
# Errores explícitos (|| return): set -e no aplica dentro de funciones llamadas con ||.
deploy_region() {
  local region="$1" reg="$2" digest="$3"
  local cluster="tglab-${DEPLOY_ENV}-${reg}-ecs"
  local service="tglab-${DEPLOY_ENV}-${reg}-hola"
  local image_ref
  image_ref="$(registry_for "$region")/${ECR_REPOSITORY}@${digest}"

  local svc_json status current_td
  svc_json=$(aws ecs describe-services --region "$region" --cluster "$cluster" \
    --services "$service" --output json 2>&1) || {
    if [[ "$svc_json" == *ClusterNotFoundException* ]]; then
      warn "el clúster $cluster no existe todavía en $region; solo se publicó la imagen"
      return 3
    fi
    err "$region: describe-services falló: $svc_json"
    return 1
  }
  status=$(jq -r '.services[0].status // "MISSING"' <<<"$svc_json")
  if [[ "$status" != "ACTIVE" ]]; then
    warn "el servicio $service no existe todavía en $region (estado: $status); solo se publicó la imagen"
    return 3
  fi
  current_td=$(jq -r '.services[0].taskDefinition' <<<"$svc_json")
  log "$region: servicio $service usa $current_td"

  local td_json count input new_td
  td_json=$(aws ecs describe-task-definition --region "$region" \
    --task-definition "$current_td" --include TAGS --output json) || {
    err "$region: describe-task-definition falló para $current_td"
    return 1
  }
  count=$(jq --arg c "$CONTAINER_NAME" '[.taskDefinition.containerDefinitions[] | select(.name == $c)] | length' <<<"$td_json")
  if [[ "$count" != "1" ]]; then
    err "$region: la task definition $current_td tiene $count contenedores llamados '$CONTAINER_NAME' (se esperaba 1)"
    return 1
  fi
  input=$(jq --arg c "$CONTAINER_NAME" --arg img "$image_ref" "
    (.tags // []) as \$tags
    | .taskDefinition | $READONLY_FIELDS
    | .containerDefinitions |= map(if .name == \$c then .image = \$img else . end)
    | if (\$tags | length) > 0 then .tags = \$tags else . end" <<<"$td_json") || {
    err "$region: no se pudo preparar la nueva task definition"
    return 1
  }

  log "$region: registrando task definition con imagen $image_ref"
  new_td=$(aws ecs register-task-definition --region "$region" \
    --cli-input-json "$input" --output json | jq -r '.taskDefinition.taskDefinitionArn') || {
    err "$region: register-task-definition falló"
    return 1
  }
  [[ "$new_td" == arn:* ]] || {
    err "$region: register-task-definition no devolvió una ARN ($new_td)"
    return 1
  }
  log "$region: nueva revisión $new_td"

  aws ecs update-service --region "$region" --cluster "$cluster" --service "$service" \
    --task-definition "$new_td" --output json >/dev/null || {
    err "$region: update-service falló"
    return 1
  }

  log "$region: esperando services-stable..."
  local wait_ok=1
  aws ecs wait services-stable --region "$region" --cluster "$cluster" --services "$service" ||
    wait_ok=0

  # Verifica que el servicio quedó en la revisión nueva y que el rollout terminó.
  local final final_td primary_td rollout reason
  final=$(aws ecs describe-services --region "$region" --cluster "$cluster" \
    --services "$service" --output json) || {
    err "$region: no se pudo leer el estado final del servicio"
    return 1
  }
  final_td=$(jq -r '.services[0].taskDefinition' <<<"$final")
  primary_td=$(jq -r '[.services[0].deployments[] | select(.status == "PRIMARY")][0].taskDefinition // ""' <<<"$final")
  rollout=$(jq -r '[.services[0].deployments[] | select(.status == "PRIMARY")][0].rolloutState // "DESCONOCIDO"' <<<"$final")
  reason=$(jq -r --arg td "$new_td" '[.services[0].deployments[] | select(.taskDefinition == $td)][0].rolloutStateReason // ""' <<<"$final")

  if [[ "$final_td" != "$new_td" ]]; then
    err "$region: el circuit breaker hizo rollback a $final_td; $new_td no se estabilizó${reason:+ (motivo: $reason)}"
    return 1
  fi
  if [[ "$primary_td" != "$new_td" ]]; then
    err "$region: el deployment PRIMARY usa $primary_td, no $new_td"
    return 1
  fi
  if [[ "$rollout" != "COMPLETED" ]]; then
    err "$region: rolloutState=$rollout${reason:+ (motivo: $reason)}"
    return 1
  fi
  if [[ $wait_ok -eq 0 ]]; then
    warn "$region: services-stable falló, pero el rollout quedó en COMPLETED"
  fi
  log "$region: desplegado $new_td (rollout COMPLETED)"
  return 0
}

log "deploy $ECR_REPOSITORY:$TAG en env $DEPLOY_ENV"

primary_digest=$(wait_for_image "$ECR_PRIMARY_REGION") ||
  die "la imagen $TAG no está disponible en la región primaria $ECR_PRIMARY_REGION"
log "digest en $ECR_PRIMARY_REGION: $primary_digest"

summary=()
failed=0
for entry in $DEPLOY_REGIONS; do
  region="${entry%%:*}"
  reg="${entry##*:}"
  log "=== $region ($reg) ==="

  if [[ "$region" == "$ECR_PRIMARY_REGION" ]]; then
    digest="$primary_digest"
  else
    if ! digest=$(wait_for_image "$region"); then
      summary+=("$region: falló (imagen no disponible)")
      failed=1
      continue
    fi
    if [[ "$digest" != "$primary_digest" ]]; then
      err "el digest en $region ($digest) no coincide con $ECR_PRIMARY_REGION ($primary_digest); alguien subió otra imagen con el tag $TAG directo en $region"
      summary+=("$region: falló (digest distinto)")
      failed=1
      continue
    fi
    log "digest en $region: $digest (coincide con $ECR_PRIMARY_REGION)"
  fi

  rc=0
  deploy_region "$region" "$reg" "$digest" || rc=$?
  case $rc in
    0) summary+=("$region: desplegado") ;;
    3) summary+=("$region: omitido (sin servicio)") ;;
    *)
      summary+=("$region: falló")
      failed=1
      ;;
  esac
done

log "=== resumen ==="
for line in "${summary[@]}"; do
  log "  $line"
done
exit "$failed"
