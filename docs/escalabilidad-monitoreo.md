# Escalabilidad y monitoreo (área 5)

Todo es software libre y gratuito. No se usa ningún servicio de pago de AWS
(ni CloudWatch, ni Managed Grafana, ni EKS).

## 1. Qué resuelve

| Pregunta | Respuesta |
|---|---|
| ¿Qué pasa si sube la carga? | El **HPA** agrega réplicas de la API (1 a 4). |
| ¿Cómo sabemos que el sistema está sano? | **Prometheus + Grafana** muestran CPU, memoria, red y latencia. |
| ¿Cómo nos enteramos de un problema? | **Alertmanager** avisa por **correo (Gmail)**. |
| ¿Cómo ahorramos dinero? | Dos **CronJobs** apagan y encienden instancias en horario laboral. |

## 2. Archivos

| Archivo | Para qué sirve |
|---|---|
| `k8s/31-hpa.yaml` | Autoescalado de la API |
| `k8s/70-prometheus.yaml` | Recolecta métricas y define las alertas |
| `k8s/71-exporters.yaml` | node-exporter (nodo) y redis-exporter (cola) |
| `k8s/72-alertmanager.yaml` | Envía las alertas por correo (Gmail) |
| `k8s/73-grafana.yaml` | Grafana con el dashboard ya cargado |
| `k8s/80-cronjob-scheduler.yaml` | Apagado y encendido automático de EC2 |
| `scripts/crear-secret-monitoreo.sh` | Crea los Secrets (Gmail para alertas, clave de Grafana) |
| `scripts/prueba-carga.sh` | Genera carga para ver el HPA en acción |

## 3. Autoescalado

| Componente | Mecanismo | Métrica | Umbral | Mín. | Máx. | Cooldown |
|---|---|---|---|---|---|---|
| `finops-api` | HPA | CPU | 70 % de lo solicitado (100m) | 1 | 4 | Sube sin espera; baja tras 120 s, 1 pod por minuto |

- **Solo hay un nodo** (EC2 t3.medium), por eso se escalan **pods**, no
  máquinas. Un Auto Scaling Group no aplica: no hay un grupo de nodos que
  crezca. Es una decisión de costo: un segundo nodo duplicaría el gasto.
- 4 réplicas como máximo porque el nodo tiene 2 vCPU y también aloja a
  PostgreSQL, Redis, el worker y el monitoreo.
- El HPA necesita `metrics-server`, que **k3s ya trae instalado**.
- El worker mantiene 1 réplica fija (es del área 3).

## 4. Qué se monitorea

| Métrica | Tipo | Fuente | Alerta | Canal |
|---|---|---|---|---|
| CPU, memoria y red del nodo | Infraestructura | node-exporter | — | — |
| CPU, memoria y red por pod | Infraestructura | cAdvisor (kubelet) | CPU de la API > 85 % por 5 min | Correo |
| Latencia p95 de la API | Aplicación | `/metrics` de la API | > 500 ms por 3 min | Correo |
| API disponible | Aplicación | Prometheus (`up`) | Caída por 1 min | Correo |
| Trabajos en la cola | Negocio | redis-exporter | > 20 por 2 min | Correo |
| Trabajos creados / rechazados | Negocio | `/metrics` de la API | — | — |
| Ahorro estimado (USD/mes) | Negocio | PostgreSQL (tabla `reportes`) | — | — |

Prometheus raspa la API **pod por pod** (`kubernetes_sd_configs`, `role:
endpoints`), no por el ClusterIP del Service: con el HPA en varias réplicas,
raspar el Service mezclaría los contadores de pods distintos en una sola serie
y `rate()` leería cada cambio de pod como un reinicio de contador.

El dashboard se llama **FinOps — Escalabilidad y monitoreo** y se abre solo al
entrar a Grafana.

## 5. Cómo desplegarlo

Requisito: clúster k3s con el namespace `finops` (`k8s/00-namespace.yaml`) y el
Secret `finops-secret` ya creados por el área 1.

```bash
# 1. Secrets del monitoreo (Gmail para las alertas y clave de Grafana)
ALERTA_GMAIL_USUARIO='...@gmail.com' ALERTA_GMAIL_CLAVE='...' GRAFANA_PASSWORD='...' \
  ./scripts/crear-secret-monitoreo.sh

# 2. Manifiestos del área 5
kubectl apply -f k8s/31-hpa.yaml -f k8s/70-prometheus.yaml \
  -f k8s/71-exporters.yaml -f k8s/72-alertmanager.yaml \
  -f k8s/73-grafana.yaml -f k8s/80-cronjob-scheduler.yaml

# 3. Ver Grafana (el Ingress lo publica el área 4)
kubectl -n finops port-forward svc/finops-grafana 3000:3000
# abrir http://localhost:3000
```

Cómo obtener la contraseña de aplicación de Gmail (gratis): activar la
verificación en dos pasos en la cuenta de Google, abrir
https://myaccount.google.com/apppasswords, ponerle un nombre y copiar las 16
letras. No es la contraseña normal y se puede borrar cuando se quiera.

## 6. Cómo demostrarlo

1. Abrir el dashboard en una ventana.
2. Ejecutar `./scripts/prueba-carga.sh` (180 s, 40 conexiones).
3. Mostrar cómo la CPU pasa del 70 % y las réplicas suben hasta 4.
4. Al terminar la carga, mostrar cómo bajan de a una hasta 1.
5. Para la alerta de la cola: `kubectl -n finops scale deploy finops-worker --replicas=0`,
   esperar a que el pod desaparezca, enviar más de 20 trabajos a `POST /api/jobs`
   y esperar 2 minutos. Llega un correo "[FinOps] FIRING: ColaAcumulada". Al terminar:
   `kubectl -n finops scale deploy finops-worker --replicas=1`.

## 7. Scheduling (tema 13)

`k8s/80-cronjob-scheduler.yaml` apaga a las **20:00** y enciende a las
**08:00**, de lunes a viernes (hora de Lima). Solo actúa sobre instancias con
los tags `Project=finops-demo` y `Schedule=office-hours`; la EC2 del k3s no
lleva ese tag y por eso nunca se apaga sola.

Viene en modo prueba (`DRY_RUN=true`): AWS solo valida el permiso. Para activarlo
de verdad se cambia a `"false"`.

Ahorro esperado: una instancia encendida solo 12 h × 5 días = 60 de 168 h
semanales (**≈ 64 % menos horas**) frente a tenerla 24/7.

Lo que necesitaba de la plataforma (área 1) ya está en `infra/compute.tf`:

- `aws_iam_role_policy.ec2_scheduler`: `ec2:DescribeInstances` y, condicionados
  a los tags `Project=finops-demo` + `Schedule=office-hours`, `ec2:StopInstances`
  y `ec2:StartInstances`. Con esa condición el rol no puede apagar la EC2 del
  k3s ni aunque el filtro del CronJob falle.
- `http_put_response_hop_limit = 2` en `metadata_options`: sin esto el aws-cli
  del pod no obtiene credenciales por IMDS y el CronJob falla incluso en
  `DRY_RUN`.

**La instancia objetivo.** `infra/compute.tf` crea
`aws_instance.scheduler_demo`, una `t3.micro` que es la única del proyecto con
el tag `Schedule=office-hours`. Viene desactivada (`enable_scheduler_demo =
false`, ~0.0104 USD/h encendida) y se levanta solo para la demo:

```bash
cd infra && terraform apply -var enable_scheduler_demo=true
```

Sin ella los dos CronJobs responden "No hay instancias en estado … con el tag
Schedule=office-hours" y terminan bien sin hacer nada.

No se etiqueta el propio nodo de k3s en su lugar porque el CronJob corre
**dentro** de ese nodo: el de las 20:00 apagaría el host que lo ejecuta y el de
las 08:00 desaparecería con el clúster. Apagar el nodo de control tendría que
venir de fuera (EventBridge Scheduler); este scheduler gobierna instancias de
carga, que es lo que representa `finops-scheduler-demo`.

## 8. Límites conocidos

- Prometheus guarda 24 h en `emptyDir`: si el pod se reinicia, se pierde el
  historial. Es suficiente para el laboratorio.
- No hay logs centralizados (Loki consumiría memoria que el nodo no tiene). Los
  logs se consultan con `kubectl -n finops logs deploy/finops-api`.
- Se probaron en un k3s v1.30 local (Docker): el HPA subió de 1 a 4 réplicas
  bajo carga y volvió a 1; Prometheus lee los 5 orígenes; Grafana carga el
  dashboard y sus dos fuentes de datos; la alerta de la cola se dispara en
  Alertmanager. Falta probarlos en la EC2 real.
- El panel de ahorro lee la tabla `reportes`. Ya no hace falta aplicarla a
  mano: `k8s/10-postgres.yaml` la crea al inicializar la base mediante el
  ConfigMap `finops-postgres-initdb`.
- El scheduler no se probó contra AWS: sigue en modo prueba (`DRY_RUN=true`).
