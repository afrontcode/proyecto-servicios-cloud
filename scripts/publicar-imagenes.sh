#!/usr/bin/env bash
# Construye las imágenes de la API y del worker y las pone donde Kubernetes
# pueda encontrarlas.
#
# Los manifiestos piden ghcr.io/afrontcode/finops-{api,worker}:v1 con
# imagePullPolicy: IfNotPresent, así que valen DOS caminos y este script hace
# los dos:
#
#   ./scripts/publicar-imagenes.sh            # las importa en el k3d local
#   ./scripts/publicar-imagenes.sh ghcr       # las publica en GHCR (para la EC2)
#
# El nodo de la EC2 no tiene builder: k3s trae containerd embebido y el
# proyecto decidió no instalar Docker allí (infra/user_data_k3s.sh). Por eso el
# camino de la EC2 es publicar en GHCR y dejar que k3s las baje por el NAT.
#
# Si no quieres publicar nada, el plan B manual está al final de este archivo.
set -euo pipefail

cd "$(dirname "$0")/.."

REGISTRO=ghcr.io/afrontcode
TAG=v1
USUARIO="${GHCR_USUARIO:-afrontcode}"

MODO="${1:-local}"

# Imagen -> Dockerfile
IMAGENES=(
  "finops-api:Dockerfile.api"
  "finops-worker:Dockerfile.worker"
)

command -v docker >/dev/null || { echo "ERROR: falta docker para construir." >&2; exit 1; }

# --- 1. Construcción (común a los dos modos) ---
for par in "${IMAGENES[@]}"; do
  NOMBRE="${par%%:*}"
  ARCHIVO="${par##*:}"
  REFERENCIA="$REGISTRO/$NOMBRE:$TAG"

  echo "==> construyendo $REFERENCIA  ($ARCHIVO)"
  docker build -f "$ARCHIVO" -t "$REFERENCIA" .
done

echo

case "$MODO" in
  local)
    command -v k3d >/dev/null || { echo "ERROR: falta k3d." >&2; exit 1; }

    # El nombre del clúster no está fijado en ningún sitio del repositorio, así
    # que se toma el primero que exista, o el de la variable CLUSTER.
    CLUSTER="${CLUSTER:-$(k3d cluster list --no-headers 2>/dev/null | awk 'NR==1{print $1}')}"

    if [ -z "$CLUSTER" ]; then
      echo "ERROR: no hay ningún clúster de k3d. Créalo primero:" >&2
      echo "       k3d cluster create finops -p '8080:80@loadbalancer'" >&2
      exit 1
    fi

    for par in "${IMAGENES[@]}"; do
      REFERENCIA="$REGISTRO/${par%%:*}:$TAG"
      echo "==> importando $REFERENCIA en el clúster '$CLUSTER'"
      k3d image import "$REFERENCIA" -c "$CLUSTER"
    done

    echo
    echo "Listo. Con IfNotPresent, Kubernetes usa estas copias y no baja nada."
    ;;

  ghcr)
    if [ -z "${GHCR_TOKEN:-}" ]; then
      echo "ERROR: falta GHCR_TOKEN." >&2
      echo >&2
      echo "  Necesitas un token clásico de GitHub con el permiso write:packages:" >&2
      echo "    https://github.com/settings/tokens" >&2
      echo >&2
      echo "  Y se pasa por variable de entorno, NUNCA como argumento, para que" >&2
      echo "  no quede en el historial del shell:" >&2
      echo "    GHCR_TOKEN='ghp_...' ./scripts/publicar-imagenes.sh ghcr" >&2
      exit 1
    fi

    # --password-stdin: el token no aparece en 'ps' ni en el historial.
    printf '%s' "$GHCR_TOKEN" | docker login ghcr.io -u "$USUARIO" --password-stdin

    for par in "${IMAGENES[@]}"; do
      REFERENCIA="$REGISTRO/${par%%:*}:$TAG"
      echo "==> publicando $REFERENCIA"
      docker push "$REFERENCIA"
    done

    docker logout ghcr.io >/dev/null 2>&1 || true

    echo
    echo "PASO MANUAL QUE FALTA — una sola vez por paquete:"
    echo "  Los paquetes nacen PRIVADOS. k3s en la EC2 no tiene credenciales de"
    echo "  GHCR, así que hay que marcarlos públicos o el pod quedará en"
    echo "  ImagePullBackOff con 'unauthorized':"
    echo
    echo "    https://github.com/users/$USUARIO/packages/container/finops-api/settings"
    echo "    https://github.com/users/$USUARIO/packages/container/finops-worker/settings"
    echo
    echo "  -> Danger Zone -> Change visibility -> Public"
    echo
    echo "Comprobación desde cualquier máquina sin login:"
    echo "  docker pull $REGISTRO/finops-api:$TAG"
    ;;

  *)
    echo "ERROR: modo desconocido '$MODO'. Usa 'local' o 'ghcr'." >&2
    exit 2
    ;;
esac

# ---------------------------------------------------------------------------
# PLAN B: sin publicar nada en GHCR
#
# Funciona porque imagePullPolicy es IfNotPresent: si la imagen ya está en el
# containerd del nodo, no se baja de ningún registro.
#
#   1. En tu máquina:
#        docker save ghcr.io/afrontcode/finops-api:v1 | gzip > /tmp/api.tar.gz
#   2. Subir el archivo a la EC2. No hay SCP (no hay SSH) y send-command no
#      admite megabytes, así que hace falta un bucket intermedio:
#        aws s3 cp /tmp/api.tar.gz s3://<bucket>/
#      y añadir s3:GetObject al rol de la instancia.
#   3. Dentro de la EC2, por SSM:
#        aws s3 cp s3://<bucket>/api.tar.gz - | gunzip | sudo k3s ctr images import -
#        sudo k3s ctr images ls | grep finops
#
# Es más trabajo y más piezas que GHCR, por eso el camino principal es GHCR.
# ---------------------------------------------------------------------------
