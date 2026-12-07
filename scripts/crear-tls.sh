#!/usr/bin/env bash
# Crea el Secret finops-tls (tipo kubernetes.io/tls) con un certificado
# AUTOFIRMADO, para el TLS del Ingress — criterio 1 de la rúbrica.
#
# Igual que crear-secret.sh, NADA de esto se escribe en un archivo versionado:
# el criterio 5 exige "ningún secreto subido", y una clave privada en el repo
# lo tumba. El certificado se genera en un directorio temporal que se borra al
# salir, incluso si el script falla.
#
#   ./scripts/crear-tls.sh                      # CN=finops.local, 365 días
#   FINOPS_HOST=finops.utp ./scripts/crear-tls.sh
#
# Por qué autofirmado y no Let's Encrypt: no hay dominio público ni IP pública,
# así que ninguna CA puede validar nada. Ver docs/api-contrato.md §10.2.
set -euo pipefail

cd "$(dirname "$0")/.."

HOST="${FINOPS_HOST:-finops.local}"
DIAS="${FINOPS_TLS_DIAS:-365}"

command -v openssl >/dev/null || { echo "ERROR: falta openssl."; exit 1; }

TEMPORAL="$(mktemp -d)"
trap 'rm -rf "$TEMPORAL"' EXIT

# SAN con localhost y 127.0.0.1 además del CN: por el túnel SSM y por el
# port-forward se entra como 'localhost', y sin ese nombre en el certificado
# Traefik serviría el suyo de fábrica en vez de este.
openssl req -x509 -nodes -newkey rsa:2048 \
  -keyout "$TEMPORAL/tls.key" \
  -out "$TEMPORAL/tls.crt" \
  -days "$DIAS" \
  -subj "/CN=$HOST/O=finops-demo" \
  -addext "subjectAltName=DNS:$HOST,DNS:localhost,IP:127.0.0.1" \
  2>/dev/null

# --dry-run + apply: idempotente, sirve para crear y para rotar el certificado.
kubectl create secret tls finops-tls \
  --namespace finops \
  --cert="$TEMPORAL/tls.crt" \
  --key="$TEMPORAL/tls.key" \
  --dry-run=client -o yaml \
  | kubectl label --local -f - project=finops-demo -o yaml \
  | kubectl apply -f -

echo
echo "Secret finops-tls listo en el namespace finops (CN=$HOST, $DIAS días)."
kubectl get secret finops-tls -n finops
echo
echo "Certificado emitido:"
openssl x509 -in "$TEMPORAL/tls.crt" -noout -subject -dates -ext subjectAltName \
  | sed 's/^/  /'
