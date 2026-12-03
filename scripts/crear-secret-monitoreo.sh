#!/usr/bin/env bash
# Crea los Secrets del monitoreo (ÁREA 5) SIN escribirlos en ningún archivo
# versionado — criterio 5 de la rúbrica: "ningún secreto subido".
#
#   finops-alertmanager : configuración de Alertmanager con el bot de Telegram
#   finops-grafana      : usuario y contraseña de administración de Grafana
#
# Variables (del entorno, o de .env si existe):
#   TELEGRAM_BOT_TOKEN  token que entrega @BotFather        (obligatorio)
#   TELEGRAM_CHAT_ID    id numérico del chat que recibe     (obligatorio)
#   GRAFANA_USER        por defecto: admin
#   GRAFANA_PASSWORD    por defecto: se pide cambiarla
#
#   TELEGRAM_BOT_TOKEN='123:abc' TELEGRAM_CHAT_ID='987654' \
#   GRAFANA_PASSWORD='una-clave' ./scripts/crear-secret-monitoreo.sh
#
# Cómo obtener los datos de Telegram (gratis):
#   1. Hablar con @BotFather, enviar /newbot y copiar el token.
#   2. Enviarle un mensaje cualquiera al bot nuevo.
#   3. Abrir https://api.telegram.org/bot<TOKEN>/getUpdates y copiar "chat":{"id":...}
set -euo pipefail

cd "$(dirname "$0")/.."
[ -f .env ] && . ./.env

: "${TELEGRAM_BOT_TOKEN:?Falta TELEGRAM_BOT_TOKEN (ver instrucciones al inicio del script)}"
: "${TELEGRAM_CHAT_ID:?Falta TELEGRAM_CHAT_ID (ver instrucciones al inicio del script)}"
GRAFANA_USER="${GRAFANA_USER:-admin}"
: "${GRAFANA_PASSWORD:?Falta GRAFANA_PASSWORD: elige una contraseña para Grafana}"

CONFIG=$(mktemp)
trap 'rm -f "$CONFIG"' EXIT

cat > "$CONFIG" <<EOF
route:
  receiver: telegram
  group_by: [alertname]
  group_wait: 10s
  group_interval: 1m
  repeat_interval: 1h
receivers:
  - name: telegram
    telegram_configs:
      - bot_token: "${TELEGRAM_BOT_TOKEN}"
        chat_id: ${TELEGRAM_CHAT_ID}
        parse_mode: ""
        send_resolved: true
        message: |-
          [{{ .Status | toUpper }}] {{ .CommonLabels.alertname }}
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
