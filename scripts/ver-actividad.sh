#!/usr/bin/env bash
# Muestra de un vistazo el estado del proyecto: local y en AWS.
# Uso:  ./scripts/ver-actividad.sh
#
# Reescrito para el APF3. La versión anterior tenía cableados los IDs de las
# dos EC2 del APF2 (app y data, con Docker Compose), que se destruyeron el
# 2026-10-22 y ya no existen: el script fallaba en cada invocación. Ahora hay
# una sola instancia, corre k3s, y se resuelve por el state de Terraform o por
# etiquetas, igual que scripts/tunel-ssm.sh.
set -uo pipefail

cd "$(dirname "$0")/.."

# Forzados a propósito: la SCP de la organización solo permite us-east-2, y el
# proyecto siempre usa este perfil. Así el script no depende de lo que tengas
# exportado en la terminal.
PERFIL=finops-demo
REGION=us-east-2
aws() { command aws --profile "$PERFIL" --region "$REGION" "$@"; }

# k3s trae kubectl dentro de su propio binario, así que no hace falta instalar
# nada en la instancia ni exportar KUBECONFIG: 'k3s kubectl' ya lee
# /etc/rancher/k3s/k3s.yaml. Los comandos de SSM corren como root.
K=/usr/local/bin/k3s

# Ejecuta un comando dentro de una instancia por SSM y espera el resultado
en_instancia() {
  local inst=$1 cmd=$2 id estado

  # El comando se incrusta en un JSON hecho a mano, así que una comilla doble
  # lo rompería en silencio. Mejor fallar aquí: usa comillas simples.
  case "$cmd" in
    *'"'*) echo "  ERROR interno: el comando lleva comillas dobles."; return ;;
  esac

  id=$(aws ssm send-command --document-name AWS-RunShellScript \
       --instance-ids "$inst" --parameters "commands=[\"$cmd\"]" \
       --query Command.CommandId --output text 2>&1)

  if [[ "$id" == *rror* || "$id" == *denied* ]]; then
    echo "  ERROR: $id" | head -2
    return
  fi

  for _ in $(seq 1 20); do
    sleep 2
    estado=$(aws ssm get-command-invocation --command-id "$id" --instance-id "$inst" \
             --query Status --output text 2>/dev/null)
    [ "$estado" = "Success" ] || [ "$estado" = "Failed" ] && break
  done

  aws ssm get-command-invocation --command-id "$id" --instance-id "$inst" \
      --query StandardOutputContent --output text 2>&1 | sed 's/^/  /'

  if [ "$estado" = "Failed" ]; then
    aws ssm get-command-invocation --command-id "$id" --instance-id "$inst" \
        --query StandardErrorContent --output text 2>&1 | sed 's/^/  ! /' | head -5
  fi
}

# ===================== CLÚSTER LOCAL (k3d) =====================
echo "=============== CLÚSTER LOCAL (k3d) ==============="
if command -v k3d >/dev/null; then
  CLUSTER=$(k3d cluster list --no-headers 2>/dev/null | awk 'NR==1{print $1}')
  if [ -n "$CLUSTER" ]; then
    k3d cluster list
    echo
    kubectl --context "k3d-$CLUSTER" -n finops get pods,hpa 2>&1 | sed 's/^/  /'
  else
    echo "  (no hay ningún clúster de k3d)"
  fi
else
  echo "  (k3d no está instalado)"
fi

# ===================== INSTANCIAS EN AWS =====================
echo
echo "=============== INSTANCIAS EN AWS ==============="
# Sin filtro de estado: una instancia detenida es justo lo que hay que ver para
# comprobar que el scheduler del área 5 hizo su trabajo.
aws ec2 describe-instances --filters "Name=tag:Project,Values=finops-demo" \
  "Name=instance-state-name,Values=running,stopped,stopping,pending" \
  --query 'Reservations[].Instances[].{Nombre:Tags[?Key==`Name`]|[0].Value,Id:InstanceId,Estado:State.Name,Horario:Tags[?Key==`Schedule`]|[0].Value,IPprivada:PrivateIpAddress}' \
  --output table 2>&1

echo "  Horario=office-hours marca las instancias que el scheduler del área 5"
echo "  puede apagar. El nodo de k3s nunca lo lleva, a propósito."

# ===================== QUÉ INSTANCIA ES EL NODO =====================
# Primero el output de Terraform, que es la fuente de verdad; si el state no
# tiene nada aplicado, se busca por etiqueta.
NODO=""
if command -v terraform >/dev/null; then
  NODO="$(cd infra && terraform output -raw k3s_instance_id 2>/dev/null || true)"
  [ "$NODO" = "null" ] && NODO=""
fi

if [ -z "$NODO" ]; then
  NODO="$(aws ec2 describe-instances \
    --filters 'Name=tag:Name,Values=finops-k3s' \
              'Name=tag:Project,Values=finops-demo' \
              'Name=instance-state-name,Values=running' \
    --query 'Reservations[].Instances[].InstanceId' \
    --output text 2>/dev/null | awk '{print $1}')"
fi

if [ -z "$NODO" ] || [ "$NODO" = "None" ]; then
  echo
  echo "=============== CLÚSTER EN AWS ==============="
  echo "  No hay ninguna EC2 'finops-k3s' corriendo: nada que consultar."
  echo "  Se levanta con 'terraform apply' en infra/ (enable_compute = true)."
  echo
  echo "Grafana (con el port-forward abierto): http://localhost:3000"
  exit 0
fi

# El agente SSM necesita salida por el NAT. Sin él no hay ninguna otra vía:
# la instancia no tiene IP pública ni reglas de entrada.
PING="$(aws ssm describe-instance-information \
  --filters "Key=InstanceIds,Values=$NODO" \
  --query 'InstanceInformationList[0].PingStatus' \
  --output text 2>/dev/null || echo None)"

echo
echo "=============== CLÚSTER EN AWS ($NODO) ==============="

if [ "$PING" != "Online" ]; then
  echo "  El agente SSM no está Online (estado: $PING)."
  echo "  Causas probables: enable_nat=false, la instancia acaba de arrancar,"
  echo "  o falta el instance profile. Sin SSM no se puede consultar nada."
  exit 0
fi

echo "--- nodos ---"
en_instancia "$NODO" "$K kubectl get nodes -o wide"

echo "--- pods, HPA y servicios del namespace finops ---"
en_instancia "$NODO" "$K kubectl -n finops get pods,hpa,svc"

echo "--- últimas ejecuciones del scheduler (área 5) ---"
en_instancia "$NODO" "$K kubectl -n finops get cronjobs,jobs"

echo "--- reportes guardados en PostgreSQL ---"
en_instancia "$NODO" "$K kubectl -n finops exec deploy/finops-postgres -- psql -U finops -d finops -c 'select count(*) as reportes, max(completado_en) as ultimo from reportes;'"

echo
echo "Túneles:  ./scripts/tunel-ssm.sh          (Ingress -> https://localhost:8443)"
echo "          ./scripts/tunel-ssm.sh kubectl  (API de k3s -> localhost:6443)"
echo "Grafana:  kubectl -n finops port-forward svc/finops-grafana 3000:3000"
