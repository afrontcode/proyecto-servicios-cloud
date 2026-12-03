#!/usr/bin/env bash
# Crea los Secrets del monitoreo (ÁREA 5) SIN escribirlos en ningún archivo
# versionado — criterio 5 de la rúbrica: "ningún secreto subido".
#
#   finops-alertmanager : configuración de Alertmanager con el envío por Gmail
#   finops-grafana      : usuario y contraseña de administración de Grafana
#
# Variables (del entorno, o de .env si existe):
#   ALERTA_GMAIL_USUARIO   cuenta Gmail que ENVÍA las alertas      (obligatorio)
#   ALERTA_GMAIL_CLAVE     contraseña de aplicación de esa cuenta   (obligatorio)
#   ALERTA_CORREO_DESTINO  correo que las RECIBE (por defecto, el mismo remitente)
#   GRAFANA_USER           por defecto: admin
#   GRAFANA_PASSWORD       contraseña de Grafana                    (obligatorio)
#
#   ALERTA_GMAIL_USUARIO='tu@gmail.com' ALERTA_GMAIL_CLAVE='abcd efgh ijkl mnop' \
#   GRAFANA_PASSWORD='una-clave' ./scripts/crear-secret-monitoreo.sh
#
# Cómo obtener la contraseña de aplicación de Gmail (gratis):
#   1. Tener activada la verificación en dos pasos en la cuenta de Google.
#   2. Abrir https://myaccount.google.com/apppasswords
#   3. Ponerle un nombre (por ejemplo "finops") y copiar las 16 letras.
#   No es la contraseña normal de Gmail: se puede borrar cuando se quiera.
set -euo pipefail

cd "$(dirname "$0")/.."
[ -f .env ] && . ./.env

: "${ALERTA_GMAIL_USUARIO:?Falta ALERTA_GMAIL_USUARIO (ver instrucciones al inicio del script)}"
: "${ALERTA_GMAIL_CLAVE:?Falta ALERTA_GMAIL_CLAVE (ver instrucciones al inicio del script)}"
: "${GRAFANA_PASSWORD:?Falta GRAFANA_PASSWORD: elige una contraseña para Grafana}"
DESTINO="${ALERTA_CORREO_DESTINO:-$ALERTA_GMAIL_USUARIO}"
CLAVE_SIN_ESPACIOS="${ALERTA_GMAIL_CLAVE// /}"
GRAFANA_USER="${GRAFANA_USER:-admin}"

CONFIG=$(mktemp)
trap 'rm -f "$CONFIG"' EXIT

cat > "$CONFIG" <<EOF
global:
  smtp_smarthost: smtp.gmail.com:587
  smtp_from: "${ALERTA_GMAIL_USUARIO}"
  smtp_auth_username: "${ALERTA_GMAIL_USUARIO}"
  smtp_auth_password: "${CLAVE_SIN_ESPACIOS}"
  smtp_require_tls: true
route:
  receiver: correo
  group_by: [alertname]
  group_wait: 10s
  group_interval: 1m
  repeat_interval: 1h
receivers:
  - name: correo
    email_configs:
      - to: "${DESTINO}"
        send_resolved: true
        headers:
          Subject: '[FinOps] {{ .Status | toUpper }}: {{ .CommonLabels.alertname }}'
        text: |-
          {{ range .Alerts }}{{ .Annotations.resumen }}
          {{ .Annotations.detalle }}
          {{ end }}
EOF

# --dry-run + apply: idempotente, sirve igual para crear y para rotar.
kubectl create secret generic finops-alertmanager \
  --namespace finops \
  --from-file=alertmanager.yml="$CONFIG" \
  --dry-run=client -o yaml \
  | kubectl label --local -f - project=finops-demo -o yaml \
  | kubectl apply -f -

kubectl create secret generic finops-grafana \
  --namespace finops \
  --from-literal=GF_SECURITY_ADMIN_USER="$GRAFANA_USER" \
  --from-literal=GF_SECURITY_ADMIN_PASSWORD="$GRAFANA_PASSWORD" \
  --dry-run=client -o yaml \
  | kubectl label --local -f - project=finops-demo -o yaml \
  | kubectl apply -f -

echo "Secrets del monitoreo listos en el namespace finops."
