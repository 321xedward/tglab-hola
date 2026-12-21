#!/usr/bin/env bash
# Reconcilia cada región de DEPLOY_REGIONS con el SHA que fija el manifiesto (deploy/targets.json).
# En cada región la task definition apunta, por digest, al repo ECR de esa misma región.
# Si la región ya corre ese digest, no se toca.
# Uso: deploy.sh <manifiesto>
#
# Las regiones se despliegan en orden; si una falla, las siguientes no se tocan (fail-fast).
#
# Opcionales (segundos):
#   REPLICA_TIMEOUT (default 900), REPLICA_POLL_INTERVAL (default 10): espera de la imagen.
#   ROLLOUT_TIMEOUT (default 300), ROLLOUT_POLL_INTERVAL (default 10): espera de rolloutState
#   después de services-stable (ECS puede tardar unos segundos en pasarlo a COMPLETED).
set -euo pipefail

# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

validate_contract
MANIFEST="${1:-}"
[[ -n "$MANIFEST" ]] || die "uso: deploy.sh <manifiesto> (ej. deploy/targets.json)"
read_manifest "$MANIFEST"

REPLICA_TIMEOUT="${REPLICA_TIMEOUT:-900}"
REPLICA_POLL_INTERVAL="${REPLICA_POLL_INTERVAL:-10}"
ROLLOUT_TIMEOUT="${ROLLOUT_TIMEOUT:-300}"
ROLLOUT_POLL_INTERVAL="${ROLLOUT_POLL_INTERVAL:-10}"
for v in REPLICA_TIMEOUT REPLICA_POLL_INTERVAL ROLLOUT_TIMEOUT ROLLOUT_POLL_INTERVAL; do
  [[ "${!v}" =~ ^[0-9]+$ ]] || die "$v='${!v}' debe ser un número entero de segundos"
done

# Campos que describe-task-definition devuelve pero register-task-definition no acepta.
READONLY_FIELDS='del(.taskDefinitionArn, .revision, .status, .requiresAttributes,
  .compatibilities, .registeredAt, .registeredBy, .deregisteredAt)'

# wait_for_image REGION TAG: espera a que exista TAG en la región e imprime su digest.
wait_for_image() {
  local region="$1" tag="$2" deadline=$((SECONDS + REPLICA_TIMEOUT)) rc digest
  while :; do
    rc=0
    digest=$(image_digest "$region" "$tag") || rc=$?
    case $rc in
      0)
        printf '%s\n' "$digest"
        return 0
        ;;
      1) ;;
      *) return 1 ;;
    esac
    if ((SECONDS >= deadline)); then
      err "la imagen $ECR_REPOSITORY:$tag no apareció en $region después de ${REPLICA_TIMEOUT}s"
      return 1
    fi
    log "$region: esperando la imagen $tag (replicación)..." >&2
    sleep "$REPLICA_POLL_INTERVAL"
  done
}

# deploy_region REGION REG DIGEST TAG: 0 desplegado, 3 omitido (sin servicio),
# 4 sin cambios (ya corre ese digest), 1 falló.
# Errores explícitos (|| return): set -e no aplica dentro de funciones llamadas con ||.
deploy_region() {
  local region="$1" reg="$2" digest="$3" tag="$4"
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
  local running
  running=$(jq -r --arg c "$CONTAINER_NAME" '.taskDefinition.containerDefinitions[] | select(.name == $c) | .image' <<<"$td_json")
  if [[ "$running" == "$image_ref" ]]; then
    log "$region: ya corre $digest (${tag:0:7}); sin cambios"
    return 4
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
  if ! aws ecs wait services-stable --region "$region" --cluster "$cluster" --services "$service"; then
    warn "$region: services-stable falló; reviso el estado del rollout"
  fi

  # Sondea hasta que el servicio quede en la revisión nueva con rolloutState COMPLETED.
  # services-stable puede volver antes de que ECS marque el rollout como COMPLETED.
  local deadline=$((SECONDS + ROLLOUT_TIMEOUT)) final final_td primary_td rollout reason
  while :; do
    final=$(aws ecs describe-services --region "$region" --cluster "$cluster" \
      --services "$service" --output json) || {
      err "$region: no se pudo leer el estado del servicio"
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
    case "$rollout" in
      COMPLETED)
        log "$region: desplegado $new_td (rollout COMPLETED)"
        return 0
        ;;
      FAILED)
        err "$region: rolloutState=FAILED${reason:+ (motivo: $reason)}"
        return 1
        ;;
    esac
    if ((SECONDS >= deadline)); then
      err "$region: el rollout no terminó en ${ROLLOUT_TIMEOUT}s; último rolloutState=$rollout${reason:+ (motivo: $reason)}"
      return 1
    fi
    log "$region: rolloutState=$rollout; reviso de nuevo en ${ROLLOUT_POLL_INTERVAL}s"
    sleep "$ROLLOUT_POLL_INTERVAL"
  done
}

log "deploy de $ECR_REPOSITORY según $MANIFEST en env $DEPLOY_ENV"

read -r -a regions <<<"$DEPLOY_REGIONS"
summary=()
failed_region=""
for entry in "${regions[@]}"; do
  region="${entry%%:*}"
  reg="${entry##*:}"

  if [[ -n "$failed_region" ]]; then
    summary+=("$region: sin tocar (se detuvo tras el fallo en $failed_region)")
    continue
  fi
  tag=$(manifest_sha "$MANIFEST" "$region")
  log "=== $region ($reg): ${tag} ==="

  # El digest de referencia es el de la región primaria para ese SHA; las réplicas deben coincidir.
  if ! primary_digest=$(wait_for_image "$ECR_PRIMARY_REGION" "$tag"); then
    err "la imagen $tag no está disponible en la región primaria $ECR_PRIMARY_REGION"
    summary+=("$region: falló (imagen $tag no disponible en $ECR_PRIMARY_REGION)")
    failed_region="$region"
    continue
  fi

  if [[ "$region" == "$ECR_PRIMARY_REGION" ]]; then
    digest="$primary_digest"
    log "digest en $region: $digest"
  else
    if ! digest=$(wait_for_image "$region" "$tag"); then
      summary+=("$region: falló (imagen no disponible)")
      failed_region="$region"
      continue
    fi
    if [[ "$digest" != "$primary_digest" ]]; then
      err "el digest en $region ($digest) no coincide con $ECR_PRIMARY_REGION ($primary_digest); alguien subió otra imagen con el tag $tag directo en $region"
      summary+=("$region: falló (digest distinto)")
      failed_region="$region"
      continue
    fi
    log "digest en $region: $digest (coincide con $ECR_PRIMARY_REGION)"
  fi

  rc=0
  deploy_region "$region" "$reg" "$digest" "$tag" || rc=$?
  case $rc in
    0) summary+=("$region: desplegado ${tag:0:7}") ;;
    3) summary+=("$region: omitido (sin servicio)") ;;
    4) summary+=("$region: sin cambios (ya corre ${tag:0:7})") ;;
    *)
      summary+=("$region: falló")
      failed_region="$region"
      ;;
  esac
done

log "=== resumen ==="
for line in "${summary[@]}"; do
  log "  $line"
done
if [[ -n "$failed_region" ]]; then
  err "el deploy se detuvo en $failed_region"
  exit 1
fi
