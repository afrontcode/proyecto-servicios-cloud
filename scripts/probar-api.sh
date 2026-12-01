#!/usr/bin/env bash
# Evidencia del criterio 2 (API backend) — docs/api-contrato.md
#
# Recorre el camino feliz y TODOS los códigos de error del contrato contra una
# API ya levantada. Pensado para capturar su salida en el informe.
#
#   ./scripts/probar-api.sh [URL_BASE]      (por defecto http://127.0.0.1:8000)
set -uo pipefail

BASE="${1:-http://127.0.0.1:8000}"
fallos=0

titulo() { printf '\n\033[1m== %s\033[0m\n' "$1"; }

# comprobar <descripcion> <esperado> <metodo> <ruta> [cuerpo]
comprobar() {
  local desc="$1" esperado="$2" metodo="$3" ruta="$4" cuerpo="${5:-}"
  local args=(-s -o /tmp/.api_resp -w '%{http_code}' -X "$metodo" "$BASE$ruta")
  [ -n "$cuerpo" ] && args+=(-H 'Content-Type: application/json' -d "$cuerpo")

  local obtenido
  obtenido=$(curl "${args[@]}")
  if [ "$obtenido" = "$esperado" ]; then
    printf '  \033[32mOK\033[0m   %-3s %-46s %s\n' "$obtenido" "$desc" "$metodo $ruta"
  else
    printf '  \033[31mFALLA\033[0m %-3s %-46s esperaba %s\n' "$obtenido" "$desc" "$esperado"
    fallos=$((fallos + 1))
  fi
  cat /tmp/.api_resp
  echo
}

JOB_OK='{"nombre":"flota-demo","aplicar_horario":true,"recursos":[
  {"tipo":"instancia","id":"i-0abc123","instance_type":"t3.small","horas_encendido_mes":730},
  {"tipo":"volumen","id":"vol-0def456","size_gb":8,"huerfano":true}]}'

# Redis es del área 3 (k8s/20-redis). Sin él la cola no existe y el contrato
# manda 503, no 202: el script lo detecta para no reportar como fallo lo que
# es la degradación correcta de la §7.
REDIS_ESTADO=$(curl -s "$BASE/api/health" | grep -o '"redis":"[a-z_]*"' | cut -d'"' -f4)
if [ "$REDIS_ESTADO" = "ok" ]; then
  ESP_ENCOLAR=202; ESP_LEER=200; ESP_LISTAR=200; ESP_404=404
else
  ESP_ENCOLAR=503; ESP_LEER=503; ESP_LISTAR=503; ESP_404=503
fi

titulo "Endpoints sin dependencias (§7: viven aunque todo lo demás esté caído)"
comprobar "health siempre 200"        200 GET /api/health
comprobar "precios de referencia"     200 GET /api/pricing
comprobar "métricas para el área 5"   200 GET /metrics
comprobar "OpenAPI generado"          200 GET /api/openapi.json

if [ "$REDIS_ESTADO" = "ok" ]; then
  titulo "Camino feliz (§3)"
else
  titulo "Camino feliz (§3) — Redis NO disponible: se espera 503 por la §7"
  echo "  (despliega k8s/20-redis del área 3 para que esta sección dé 202/200)"
fi
comprobar "encola el trabajo"         "$ESP_ENCOLAR" POST /api/jobs "$JOB_OK"
ID=$(python3 -c "import json;print(json.load(open('/tmp/.api_resp'))['id'])" 2>/dev/null || echo "")
if [ -n "$ID" ]; then
  comprobar "sin worker -> 200 pendiente" "$ESP_LEER" GET "/api/jobs/$ID"
elif [ "$REDIS_ESTADO" = "ok" ]; then
  printf '  \033[31mFALLA\033[0m no se pudo leer el id del job\n'; fallos=$((fallos + 1))
fi
comprobar "lista para el frontend"    "$ESP_LISTAR" GET "/api/jobs?limite=5"

titulo "Validación y errores estructurados (§4) — los 5 puntos del criterio 2"
comprobar "falta 'nombre'"            422 POST /api/jobs \
  '{"recursos":[{"tipo":"volumen","id":"vol-1","size_gb":8}]}'
comprobar "instance_type inexistente" 422 POST /api/jobs \
  '{"nombre":"x","recursos":[{"tipo":"instancia","id":"i-1","instance_type":"t3.gigante"}]}'
comprobar "volumen sin size_gb"       422 POST /api/jobs \
  '{"nombre":"x","recursos":[{"tipo":"volumen","id":"vol-1"}]}'
comprobar "horas fuera de rango"      422 POST /api/jobs \
  '{"nombre":"x","recursos":[{"tipo":"instancia","id":"i-1","instance_type":"t3.small","horas_encendido_mes":9999}]}'
comprobar "lista de recursos vacía"   422 POST /api/jobs '{"nombre":"x","recursos":[]}'
comprobar "campo desconocido"         422 POST /api/jobs \
  '{"nombre":"x","recursos":[{"tipo":"volumen","id":"vol-1","size_gb":8}],"sobra":1}'
comprobar "id con formato no-UUID"    422 GET /api/jobs/no-soy-un-uuid
comprobar "límite fuera de rango"     422 GET "/api/jobs?limite=999"
comprobar "uuid válido inexistente"   "$ESP_404" GET /api/jobs/00000000-0000-4000-8000-000000000000
comprobar "ruta inexistente"          404 GET /api/no-existe
comprobar "método no permitido"       405 DELETE /api/jobs

titulo "Degradación parcial (§7)"
echo "  /api/reportes: 200 si el área 3 ya cargó la tabla, 503 si no."
curl -s -o /tmp/.api_resp -w '  codigo HTTP: %{http_code}\n' "$BASE/api/reportes"
cat /tmp/.api_resp; echo

rm -f /tmp/.api_resp
if [ "$fallos" -eq 0 ]; then
  printf '\n\033[32mTodas las comprobaciones pasaron.\033[0m\n'
else
  printf '\n\033[31m%d comprobacion(es) fallaron.\033[0m\n' "$fallos"
fi
exit "$fallos"
