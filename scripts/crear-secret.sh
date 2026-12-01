#!/usr/bin/env bash
# Crea el Secret finops-secret en el clúster SIN escribirlo en ningún archivo
# versionado — criterio 5 de la rúbrica: "ningún secreto subido".
#
# Toma las credenciales de las variables de entorno, o de .env si existe, y si
# no hay ninguna usa las de laboratorio.
#
#   POSTGRES_PASSWORD='...' ./scripts/crear-secret.sh
set -euo pipefail

cd "$(dirname "$0")/.."
[ -f .env ] && . ./.env

USUARIO="${POSTGRES_USER:-finops}"
CLAVE="${POSTGRES_PASSWORD:-finops}"

if [ "$CLAVE" = "finops" ]; then
  echo "AVISO: usando la contraseña de laboratorio por defecto."
  echo "       Para la entrega: POSTGRES_PASSWORD='...' $0"
fi

# --dry-run + apply: idempotente, sirve igual para crear y para rotar.
kubectl create secret generic finops-secret \
  --namespace finops \
  --from-literal=POSTGRES_USER="$USUARIO" \
  --from-literal=POSTGRES_PASSWORD="$CLAVE" \
  --dry-run=client -o yaml \
  | kubectl label --local -f - project=finops-demo -o yaml \
  | kubectl apply -f -

echo "Secret finops-secret listo en el namespace finops."
kubectl get secret finops-secret -n finops
