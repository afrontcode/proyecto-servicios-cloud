#!/usr/bin/env bash
# Prueba de carga para demostrar el autoescalado (HPA) — ÁREA 5.
#
# Genera tráfico HTTP contra la API DESDE DENTRO del clúster con Apache
# Benchmark (ab) y muestra cómo el HPA sube las réplicas y luego las baja.
# No instala nada en la máquina: usa una imagen pública y gratuita (httpd).
#
#   ./scripts/prueba-carga.sh [SEGUNDOS] [CONCURRENCIA]
#   (por defecto 180 s y 40 conexiones simultáneas)
#
# Requisitos: kubectl apuntando al clúster y el HPA de k8s/31-hpa.yaml aplicado.
# Para el dashboard, abrirlo en otra ventana antes de empezar.
set -uo pipefail

NS="finops"
DURACION="${1:-180}"
CONCURRENCIA="${2:-40}"
URL="http://finops-api:8000/api/pricing"
POD="prueba-carga"

titulo() { printf '\n\033[1m== %s\033[0m\n' "$1"; }

limpiar() {
  titulo "Limpiando el pod de carga"
  kubectl -n "$NS" delete pod "$POD" --ignore-not-found --wait=false >/dev/null
}
trap limpiar EXIT

titulo "Estado inicial"
kubectl -n "$NS" get hpa finops-api
kubectl -n "$NS" get pods -l app=finops-api

titulo "Lanzando carga: ${CONCURRENCIA} conexiones durante ${DURACION} s"
kubectl -n "$NS" delete pod "$POD" --ignore-not-found --wait=true >/dev/null
# -t: tiempo máximo; -n alto: el límite real lo pone el tiempo, no el nº de peticiones.
kubectl -n "$NS" run "$POD" --image=httpd:2.4-alpine --restart=Never \
  --command -- ab -q -t "$DURACION" -c "$CONCURRENCIA" -n 100000000 "$URL" >/dev/null

titulo "Observando el HPA (cada 15 s). Ctrl+C para salir"
FIN=$((SECONDS + DURACION + 300))   # carga + 5 min para ver la bajada
while [ "$SECONDS" -lt "$FIN" ]; do
  printf '\n[%s]\n' "$(date +%H:%M:%S)"
  kubectl -n "$NS" get hpa finops-api --no-headers
  kubectl -n "$NS" get pods -l app=finops-api --no-headers | awk '{print "  "$1, $3}'
  sleep 15
done

titulo "Resultado de ab"
kubectl -n "$NS" logs "$POD" 2>/dev/null | tail -25
