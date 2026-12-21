#!/usr/bin/env bash
# Decide qué hace el build según los archivos que cambió el push a main.
# Imprime en stdout: "build", "deploy" o "build deploy". El detalle va a stderr (log de CodeBuild).
#   - solo cambió deploy/targets.json         -> deploy
#   - cambió deploy/targets.json y algo más   -> build deploy
#   - no cambió deploy/targets.json           -> build
#   - no se puede saber (sin PREV, PREV en ceros, fetch o diff fallan, diff vacío) -> build deploy
#     Es seguro: el deploy es idempotente y no toca regiones que ya corren su digest.
#
# Variables: CODEBUILD_WEBHOOK_PREV_COMMIT (commit anterior del push) y
# CODEBUILD_SOURCE_REPO_URL (de dónde traer ese commit; default "origin").
set -euo pipefail

MANIFEST="deploy/targets.json"
PREV="${CODEBUILD_WEBHOOK_PREV_COMMIT:-}"
REPO_URL="${CODEBUILD_SOURCE_REPO_URL:-origin}"

note() { printf 'changes: %s\n' "$*" >&2; }

fallback() {
  note "$1; se asume build deploy"
  echo "build deploy"
  exit 0
}

note "PREV=${PREV:-<vacío>} HEAD=$(git rev-parse HEAD 2>/dev/null || echo '<desconocido>')"

[[ -n "$PREV" ]] || fallback "sin CODEBUILD_WEBHOOK_PREV_COMMIT (¿build manual?)"
[[ ! "$PREV" =~ ^0+$ ]] || fallback "PREV en ceros (rama nueva)"
[[ "$PREV" =~ ^[0-9a-f]{7,40}$ ]] || fallback "PREV '$PREV' no parece un SHA"

# El clone es de profundidad 1: hay que traer el commit anterior para poder comparar.
if ! git cat-file -e "${PREV}^{commit}" 2>/dev/null; then
  git fetch -q --depth=1 "$REPO_URL" "$PREV" 2>&1 | sed 's/^/changes: git: /' >&2 || true
  git cat-file -e "${PREV}^{commit}" 2>/dev/null || fallback "no se pudo traer $PREV"
fi

files=$(git diff --name-only "$PREV" HEAD) || fallback "git diff $PREV HEAD falló"
[[ -n "$files" ]] || fallback "el diff contra $PREV está vacío"

note "archivos cambiados:"
while IFS= read -r f; do note "  $f"; done <<<"$files"

manifest_changed=0
other_changed=0
while IFS= read -r f; do
  if [[ "$f" == "$MANIFEST" ]]; then manifest_changed=1; else other_changed=1; fi
done <<<"$files"

if ((manifest_changed && other_changed)); then
  echo "build deploy"
elif ((manifest_changed)); then
  echo "deploy"
else
  echo "build"
fi
