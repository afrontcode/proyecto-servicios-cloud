#!/usr/bin/env bash
# Túnel SSM hacia el nodo k3s del APF3.
#
# Es la ÚNICA forma de alcanzar el Ingress: la instancia vive en una subred
# privada, sin IP pública, y su security group no tiene ninguna regla de
# entrada. El túnel no abre nada en la red — sale por el agente SSM, que habla
# hacia afuera. Esa es la respuesta a la pregunta técnica del área 1 ("¿cómo se
# alcanza un Ingress en una instancia sin IP pública?").
#
#   ./scripts/tunel-ssm.sh                    # Ingress -> https://localhost:8443
#   ./scripts/tunel-ssm.sh kubectl            # API de k3s -> localhost:6443
#   ./scripts/tunel-ssm.sh ingress i-0abc...  # instancia explícita
#
# Ocupa la terminal mientras corre; se corta con Ctrl-C.
set -euo pipefail

cd "$(dirname "$0")/.."

# Forzados a propósito, igual que en ver-actividad.sh: la SCP de la
# organización solo permite us-east-2 y el proyecto siempre usa este perfil.
PERFIL=finops-demo
REGION=us-east-2
aws() { command aws --profile "$PERFIL" --region "$REGION" "$@"; }

MODO="${1:-ingress}"
INSTANCIA="${2:-}"

case "$MODO" in
  ingress)
    PUERTO_REMOTO=443
    PUERTO_LOCAL=8443
    PRUEBA="curl -k https://localhost:8443/api/health"
    ;;
  kubectl)
    # El kubeconfig de /etc/rancher/k3s/k3s.yaml apunta a 127.0.0.1:6443, así
    # que con el túnel en el mismo puerto sirve sin editar el server.
    PUERTO_REMOTO=6443
    PUERTO_LOCAL=6443
    PRUEBA="KUBECONFIG=~/.kube/k3s-finops.yaml kubectl get nodes"
    ;;
  *)
    echo "ERROR: modo desconocido '$MODO'. Usa 'ingress' o 'kubectl'." >&2
    exit 2
    ;;
esac

# --- Requisitos locales ---
command -v aws >/dev/null || { echo "ERROR: falta el AWS CLI." >&2; exit 1; }

if ! command -v session-manager-plugin >/dev/null; then
  echo "ERROR: falta session-manager-plugin." >&2
  echo "       El AWS CLI no puede abrir sesiones SSM sin él. Instalación:" >&2
  echo "       https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html" >&2
  exit 1
fi

# --- Qué instancia ---
# Primero el output de Terraform, que es la fuente de verdad; si el state no
# tiene nada aplicado, se busca por etiqueta.
if [ -z "$INSTANCIA" ] && command -v terraform >/dev/null; then
  INSTANCIA="$(cd infra && terraform output -raw k3s_instance_id 2>/dev/null || true)"
  [ "$INSTANCIA" = "null" ] && INSTANCIA=""
fi

if [ -z "$INSTANCIA" ]; then
  echo "El state no da ninguna instancia; buscando por etiqueta..."
  INSTANCIA="$(aws ec2 describe-instances \
    --filters 'Name=tag:Name,Values=finops-k3s' \
              'Name=tag:Project,Values=finops-demo' \
              'Name=instance-state-name,Values=running' \
    --query 'Reservations[].Instances[].InstanceId' \
    --output text 2>/dev/null | awk '{print $1}')"
fi

if [ -z "$INSTANCIA" ] || [ "$INSTANCIA" = "None" ]; then
  echo "ERROR: no hay ninguna EC2 'finops-k3s' corriendo." >&2
  echo "       Revisa que terraform apply se haya ejecutado con" >&2
  echo "       enable_network=true, enable_nat=true y enable_compute=true." >&2
  exit 1
fi

# --- ¿El agente SSM responde? ---
# Esta comprobación ahorra la confusión más probable de la demo: el agente SSM
# necesita salida a internet, y la sacan por el NAT Gateway. Con enable_nat=false
# (el valor por defecto, para no pagar los ~0.045 USD/h) la instancia arranca
# bien pero NUNCA aparece en SSM, y el túnel falla sin decir por qué.
ESTADO="$(aws ssm describe-instance-information \
  --filters "Key=InstanceIds,Values=$INSTANCIA" \
  --query 'InstanceInformationList[0].PingStatus' \
  --output text 2>/dev/null || echo None)"

if [ "$ESTADO" != "Online" ]; then
  echo "ERROR: el agente SSM de $INSTANCIA no está Online (estado: $ESTADO)." >&2
  echo >&2
  echo "  Causas, de la más probable a la menos:" >&2
  echo "   1. enable_nat=false: sin NAT Gateway el agente no alcanza a AWS." >&2
  echo "   2. La instancia acaba de arrancar — el agente tarda 1-2 minutos." >&2
  echo "   3. Falta el instance profile con el rol ec2_ssm en la instancia." >&2
  exit 1
fi

echo "Instancia:  $INSTANCIA"
echo "Túnel:      localhost:$PUERTO_LOCAL  ->  $INSTANCIA:$PUERTO_REMOTO"
echo "Prueba:     $PRUEBA"
echo "            (Ctrl-C para cerrar el túnel)"
echo

exec aws ssm start-session \
  --target "$INSTANCIA" \
  --document-name AWS-StartPortForwardingSession \
  --parameters "{\"portNumber\":[\"$PUERTO_REMOTO\"],\"localPortNumber\":[\"$PUERTO_LOCAL\"]}"
