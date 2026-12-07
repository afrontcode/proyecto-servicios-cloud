# Contrato de la API — FinOps APF3

**Versión:** 1.0 · **Responsable:** áreas 1 y 2 · **Estado:** cerrado para v1

Este archivo es el Paso 0 del reparto. Define los endpoints, la forma exacta
del JSON de entrada y salida, los códigos de error, y las convenciones de
nombres y puertos. Todo lo que esté aquí se puede implementar y probar sin que
exista el worker, Postgres ni el frontend.

Regla de oro del contrato: **la API valida y encola, el worker calcula.** La API
nunca hace el trabajo pesado.

---

## 1. Convenciones (Paso 0)

| Concepto | Valor |
|---|---|
| Namespace de Kubernetes | `finops` |
| Imagen de la API | `ghcr.io/afrontcode/finops-api:v1` |
| Imagen del worker | `ghcr.io/afrontcode/finops-worker:v1` |
| Imagen del frontend | `ghcr.io/afrontcode/finops-frontend:v1` |
| Prefijo de rutas de la API | `/api` (lo sirve la propia API; el Ingress **no** lo reescribe) |

| Servicio | Nombre del Service | Puerto |
|---|---|---|
| API | `finops-api` | `8000` |
| Frontend | `finops-frontend` | `80` |
| PostgreSQL | `finops-postgres` | `5432` |
| Redis | `finops-redis` | `6379` |

Dentro del clúster se llaman por DNS corto: `finops-redis:6379`,
`finops-postgres:5432`.

---

## 2. Configuración que lee la API

De aquí salen `k8s/01-configmap.yaml` y `k8s/02-secret.yaml` del área 1.
**Ningún otro valor se lee del entorno.**

### ConfigMap `finops-config` (no sensible)

| Variable | Valor por defecto | Para qué |
|---|---|---|
| `REDIS_HOST` | `finops-redis` | Host de la cola |
| `REDIS_PORT` | `6379` | Puerto de la cola |
| `POSTGRES_HOST` | `finops-postgres` | Solo para `GET /api/reportes` |
| `POSTGRES_PORT` | `5432` | |
| `POSTGRES_DB` | `finops` | |
| `OFFICE_START_HOUR` | `8` | Horario laboral, de `config/settings.py` |
| `OFFICE_END_HOUR` | `20` | |
| `WORK_DAYS` | `0,1,2,3,4` | Lunes=0 … viernes=4 |
| `LOG_LEVEL` | `INFO` | |

### Secret `finops-secret` (sensible)

| Clave | Para qué |
|---|---|
| `POSTGRES_USER` | Usuario de la base |
| `POSTGRES_PASSWORD` | Contraseña de la base |

Las credenciales van en el Secret y nunca en el ConfigMap. Es una de las
preguntas que la rúbrica puede hacer.

**Las dos claves del Secret no tienen valor por defecto**, a diferencia de
todas las del ConfigMap. Un default sería una credencial escrita en el código
fuente, y haría que una API sin su Secret se conectara con una contraseña
inventada en lugar de avisar. Si faltan —o están vacías—, `/api/reportes`
responde `503` indicando que faltan las credenciales, el arranque lo registra
en el log, y el resto de la API funciona con normalidad.

El resto de variables **sí** tiene default, y es deliberado: son valores no
sensibles que documentan la forma esperada y permiten arrancar la API sin un
entorno completo. El ConfigMap los sobrescribe, así que no son configuración
embebida.

---

## 3. Endpoints

Todas las rutas van bajo `/api`. Todas las respuestas son `application/json`.

| Método | Ruta | Qué hace | Necesita |
|---|---|---|---|
| `GET` | `/api/health` | Liveness y readiness | nada |
| `GET` | `/api/pricing` | Precios de referencia | nada |
| `POST` | `/api/jobs` | Valida y encola un análisis | Redis |
| `GET` | `/api/jobs/{id}` | Estado y resultado de un análisis | Redis |
| `GET` | `/api/jobs` | Últimos análisis encolados | Redis |
| `GET` | `/api/reportes` | Histórico persistido | Postgres |
| `GET` | `/metrics` | Métricas Prometheus (sin `/api`) | nada |

FastAPI publica además `/api/docs` con el OpenAPI generado. Sirve como
evidencia del criterio 2 sin trabajo extra.

---

### `GET /api/health`

`200 OK`. Reporta las dependencias pero **no falla si están caídas**: si
devolviera error, Kubernetes reiniciaría el pod de la API por una caída de
Redis, que no es su culpa.

```json
{
  "estado": "ok",
  "version": "1.0",
  "dependencias": { "redis": "ok", "postgres": "no_disponible" }
}
```

`dependencias.*` admite `"ok"` y `"no_disponible"`.

El estado de las dependencias se **cachea 10 s**: lo llaman las sondas de
Kubernetes cada pocos segundos y sondear de verdad en cada llamada hacía que
el endpoint tardara segundos cuando Redis o Postgres estaban caídos, con lo
que la sonda reiniciaba el pod. Por eso el área 5 puede ver hasta 10 s de
retraso en el gauge `finops_api_dependencia_arriba`.

---

### `GET /api/pricing`

`200 OK`. Devuelve los precios de `config/pricing.py` tal cual. No depende de
nada: es el endpoint que demuestra que la API vive aunque no haya cola.

```json
{
  "instancias_usd_hora": {
    "t3.nano": 0.0052, "t3.micro": 0.0104, "t3.small": 0.0208,
    "t3.medium": 0.0416, "t3.large": 0.0832
  },
  "ebs_gp3_usd_gb_mes": 0.08,
  "snapshot_usd_gb_mes": 0.05,
  "ip_publica_usd_hora": 0.005,
  "horas_por_mes": 730,
  "nota": "Valores aproximados de us-east-2. Sirven para estimar, no para facturar."
}
```

---

### `POST /api/jobs`

Valida el cuerpo, le asigna un `id` y lo encola. **Responde `202 Accepted`**,
no `200`: el cálculo todavía no ocurrió.

**Cuerpo:**

```json
{
  "nombre": "flota-demo",
  "aplicar_horario": true,
  "recursos": [
    { "tipo": "instancia", "id": "i-0abc123", "instance_type": "t3.small", "horas_encendido_mes": 730 },
    { "tipo": "volumen", "id": "vol-0def456", "size_gb": 8, "huerfano": true }
  ]
}
```

**Reglas de validación** (todas devuelven `422` con el sobre de error de la §4):

| Campo | Regla |
|---|---|
| `nombre` | obligatorio, 1–60 caracteres |
| `aplicar_horario` | opcional, booleano, por defecto `true` |
| `recursos` | obligatorio, entre 1 y 100 elementos |
| `recursos[].tipo` | obligatorio, uno de `instancia`, `volumen` |
| `recursos[].id` | obligatorio, 1–40 caracteres |
| `recursos[].instance_type` | obligatorio si `tipo=instancia`, debe existir en `/api/pricing` |
| `recursos[].horas_encendido_mes` | opcional, número `0–730`, por defecto `730` |
| `recursos[].size_gb` | obligatorio si `tipo=volumen`, entero `1–16384` |
| `recursos[].huerfano` | opcional, booleano, por defecto `false` |

**Respuesta `202`:**

```json
{
  "id": "9f3c1b84-2d7a-4e55-9a10-6b2f8c0d1e34",
  "estado": "pendiente",
  "nombre": "flota-demo",
  "recursos_recibidos": 2,
  "creado_en": "2026-11-30T20:57:00Z"
}
```

El `id` es un UUID v4 generado por la API.

---

### `GET /api/jobs/{id}`

**Este endpoint es el que hace que el área 2 se demuestre sola.** Si el worker
no existe, responde `200` con `estado: "pendiente"` — nunca un error. Que no
haya resultado todavía no es un fallo.

`estado` admite exactamente cuatro valores:

| Estado | Significado | `resultado` |
|---|---|---|
| `pendiente` | encolado, nadie lo tomó | `null` |
| `procesando` | el worker lo tomó | `null` |
| `completado` | terminado | objeto |
| `fallido` | el worker no pudo | `null`, y `error` con el sobre de la §4 |

`404 NO_ENCONTRADO` solo si el `id` no existe. `id` con formato no-UUID →
`422 VALIDACION`.

**Pendiente:**

```json
{
  "id": "9f3c1b84-2d7a-4e55-9a10-6b2f8c0d1e34",
  "estado": "pendiente",
  "nombre": "flota-demo",
  "creado_en": "2026-11-30T20:57:00Z",
  "resultado": null
}
```

**Completado:**

```json
{
  "id": "9f3c1b84-2d7a-4e55-9a10-6b2f8c0d1e34",
  "estado": "completado",
  "nombre": "flota-demo",
  "creado_en": "2026-11-30T20:57:00Z",
  "completado_en": "2026-11-30T20:57:03Z",
  "resultado": {
    "costo_actual_usd_mes": 15.82,
    "costo_optimizado_usd_mes": 5.42,
    "ahorro_usd_mes": 10.40,
    "ahorro_pct": 65.73,
    "detalle": [
      {
        "id": "i-0abc123",
        "tipo": "instancia",
        "costo_actual_usd_mes": 15.18,
        "costo_optimizado_usd_mes": 5.42,
        "ahorro_usd_mes": 9.76,
        "recomendacion": "apagar_fuera_de_horario"
      },
      {
        "id": "vol-0def456",
        "tipo": "volumen",
        "costo_actual_usd_mes": 0.64,
        "costo_optimizado_usd_mes": 0.0,
        "ahorro_usd_mes": 0.64,
        "recomendacion": "eliminar_huerfano"
      }
    ]
  }
}
```

`recomendacion` admite: `apagar_fuera_de_horario`, `eliminar_huerfano`,
`sin_accion`.

---

### `GET /api/jobs`

`200 OK`. Lista los últimos análisis, más recientes primero. Para el frontend.

Query params: `limite` (entero `1–100`, por defecto `20`), `estado` (opcional,
uno de los cuatro estados).

```json
{
  "total": 2,
  "limite": 20,
  "items": [
    { "id": "9f3c1b84-...", "nombre": "flota-demo", "estado": "completado",
      "ahorro_usd_mes": 10.40, "creado_en": "2026-11-30T20:57:00Z" }
  ]
}
```

---

### `GET /api/reportes`

`200 OK`. Histórico que el worker persistió en Postgres. Es el endpoint que le
da al área 4 su evidencia de "datos que vinieron de la base".

Es el **único** endpoint que depende de Postgres. Si la base no está
disponible responde `503 DEPENDENCIA_NO_DISPONIBLE`; los demás endpoints
siguen funcionando. Esa degradación parcial es deliberada y conviene decirla
en la defensa.

```json
{
  "total": 1,
  "items": [
    { "id": "9f3c1b84-...", "nombre": "flota-demo",
      "costo_actual_usd_mes": 15.82, "ahorro_usd_mes": 10.40,
      "ahorro_pct": 65.73, "completado_en": "2026-11-30T20:57:03Z" }
  ]
}
```

---

## 4. Errores estructurados

La rúbrica exige validación y errores estructurados para los 5 puntos del
criterio 2. **Todos** los errores de la API, sin excepción, salen con esta
forma. Un `except: pass` o un stacktrace de FastAPI sin reformatear tumba el
criterio.

```json
{
  "error": {
    "codigo": "VALIDACION",
    "mensaje": "El cuerpo de la petición no es válido.",
    "detalles": [
      { "campo": "recursos.0.instance_type", "problema": "Valor no reconocido: 't3.gigante'." },
      { "campo": "nombre", "problema": "Campo obligatorio." }
    ],
    "request_id": "c1a7e9d2"
  }
}
```

- `codigo` — enumerado, estable, en MAYÚSCULAS. El frontend decide por este
  campo, nunca por el texto de `mensaje`.
- `mensaje` — una frase para humanos.
- `detalles` — lista, siempre presente; `[]` cuando no aplica. Nunca `null`.
- `request_id` — 8 hex, también va en el log y en la cabecera
  `X-Request-ID`. Permite cruzar la respuesta con el log en la demo.

| HTTP | `codigo` | Cuándo |
|---|---|---|
| `422` | `VALIDACION` | cuerpo, query o path mal formados |
| `404` | `NO_ENCONTRADO` | el `id` no existe |
| `405` | `METODO_NO_PERMITIDO` | método no soportado en la ruta |
| `413` | `CUERPO_MUY_GRANDE` | cuerpo sobre 1 MiB |
| `503` | `DEPENDENCIA_NO_DISPONIBLE` | Redis caído en `POST`, Postgres en `/reportes` |
| `500` | `INTERNO` | cualquier excepción no prevista |

`500` nunca expone el stacktrace: va al log con su `request_id` y al cliente
solo el sobre.

**Implementación:** en FastAPI esto son tres `exception_handler` —
`RequestValidationError`, `HTTPException` y `Exception` — que reescriben la
salida a este sobre. Es lo que lo vuelve uniforme sin repetir código.

---

## 5. Contrato de la cola (para el área 3)

La API y el worker se hablan **solo** por estas claves de Redis. El worker no
necesita leer código de la API.

| Clave | Tipo | Quién escribe | Qué contiene |
|---|---|---|---|
| `finops:cola` | List | API hace `LPUSH` | el `id` del job; el worker hace `BRPOP` |
| `finops:job:{id}` | Hash | API crea, worker actualiza | ver abajo |
| `finops:jobs:recientes` | List | API hace `LPUSH` | ids para `GET /api/jobs`, recortada a 100 |

Campos del hash `finops:job:{id}`:

| Campo | Lo escribe | Valor |
|---|---|---|
| `estado` | API → `pendiente`; worker → `procesando`/`completado`/`fallido` | |
| `nombre` | API | string |
| `entrada` | API | el JSON validado del `POST` |
| `creado_en` | API | ISO-8601 UTC |
| `resultado` | worker | el JSON de `resultado` |
| `completado_en` | worker | ISO-8601 UTC |
| `error` | worker | el sobre de la §4 si falló |

TTL del hash: 24 h. El histórico permanente es Postgres, no Redis.

### Reintentos al escribir en la cola

Un corte de red o un reinicio del pod de Redis es transitorio, así que la API
reintenta antes de rendirse: **3 intentos** con espera creciente (0,1 s y
0,2 s) y conexión nueva en cada uno, porque un socket roto falla igual al
reintentar. Agotados los intentos sale un `503` con el sobre de la §4.

Peor caso de un `503` por cola caída: **~0,3 s** si el puerto rechaza la
conexión, y ~3,3 s si el host no responde (3 × 1 s de timeout más la espera).

Cada reintento se registra en el log y en el contador
`finops_api_reintentos_cola_total`, que el área 5 puede graficar.

Importante para quien toque el cliente: `redis-py` **ya reintenta por su
cuenta** con espera exponencial. Se desactiva con `retry=Retry(NoBackoff(), 0)`
y `retry_on_error=[]`, porque si no se multiplica con el reintento propio y un
`503` pasa de 0,3 s a ~13 s.

**El worker, además de escribir el hash, inserta la fila en Postgres.** Esa es
la evidencia del área 3.

### Tabla que lee `GET /api/reportes`

El área 3 la crea en `src/sql/schema.sql`. La API solo hace `SELECT`.

```sql
CREATE TABLE reportes (
    id                       UUID PRIMARY KEY,
    nombre                   VARCHAR(60)   NOT NULL,
    costo_actual_usd_mes     NUMERIC(12,2) NOT NULL,
    costo_optimizado_usd_mes NUMERIC(12,2) NOT NULL,
    ahorro_usd_mes           NUMERIC(12,2) NOT NULL,
    ahorro_pct               NUMERIC(5,2)  NOT NULL,
    completado_en            TIMESTAMPTZ   NOT NULL
);
```

Mientras la tabla no exista, `/api/reportes` responde `503` y el resto de la
API sigue funcionando.

---

## 6. Cómo se calcula (para el área 3)

La lógica ya existe: `config/pricing.py` y `config/settings.py`. **No se
inventa nada nuevo.**

Instancia sin optimizar:

```
costo_actual = INSTANCE_HOURLY[instance_type] * horas_encendido_mes
```

Instancia con `aplicar_horario: true` — solo horario laboral:

```
horas_laborales_mes = 730 * (OFFICE_END_HOUR - OFFICE_START_HOUR) / 24 * len(WORK_DAYS) / 7
                    = 730 * 12/24 * 5/7 = 260.714 h
costo_optimizado = INSTANCE_HOURLY[instance_type] * min(horas_encendido_mes, 260.714)
recomendacion    = "apagar_fuera_de_horario"
```

Volumen:

```
costo_actual = size_gb * EBS_GP3_GB_MONTH
huerfano=true  -> costo_optimizado = 0.0,  recomendacion = "eliminar_huerfano"
huerfano=false -> costo_optimizado = costo_actual, recomendacion = "sin_accion"
```

Totales:

```
ahorro_usd_mes = costo_actual_total - costo_optimizado_total
ahorro_pct     = ahorro_usd_mes / costo_actual_total * 100   (0 si el total es 0)
```

**Redondeo:** calcular en precisión completa y redondear a 2 decimales **solo
al serializar**. Así los dos lados dan el mismo número.

Caso de prueba verificable — el ejemplo de `POST /api/jobs` de la §3
(`t3.small` 730 h + volumen huérfano de 8 GB, `aplicar_horario: true`) debe dar
exactamente el `resultado` de la §3: `15.82`, `5.42`, `10.40`, `65.73`.

---

## 7. Qué se puede demostrar sin los demás

| Dependencia | Qué sigue funcionando |
|---|---|
| Sin worker ni Postgres (pero **con Redis**) | `/health`, `/pricing`, `/metrics`, `POST /jobs` → `202`, `GET /jobs/{id}` → `pendiente`, todos los errores de la §4 |
| Sin Postgres | todo menos `/api/reportes` |
| Sin Redis | `/health`, `/pricing`, `/metrics`; `POST /jobs` → `503` con el sobre |

La cola es la única dependencia que el camino feliz necesita de verdad: el
worker puede no existir, pero Redis sí tiene que estar. Redis es del área 3
(`k8s/20-redis`); mientras no lo entregue, hay un manifiesto provisional en el
repositorio.

Para desarrollar fuera de Kubernetes basta un Redis en Docker:

```bash
docker run -d --name finops-redis -p 6379:6379 redis:7-alpine
REDIS_HOST=localhost uvicorn src.api.main:app --port 8000
```

---

## 8. Cómo alcanzar la API

El Service es **`ClusterIP`**: la API no está expuesta fuera del clúster. Esto
es deliberado, y hay tres formas de llegar a ella según dónde estés.

### 8.1 Desde otro pod del clúster — la vía normal

Por DNS interno, con el nombre y el puerto de la §1:

```
http://finops-api:8000/api/health
```

Así la consumen el worker del área 3 y el frontend del área 4. No hace falta
exponer nada.

### 8.2 Desde tu máquina, en desarrollo — `port-forward`

```bash
kubectl port-forward -n finops svc/finops-api 8000:8000
```

Ocupa la terminal mientras corre y se corta con `Ctrl-C`. Si el puerto 8000
del host ya está ocupado, usa otro en el lado izquierdo:
`kubectl port-forward -n finops svc/finops-api 8010:8000`.

Con el túnel abierto, el OpenAPI interactivo queda en
**`http://127.0.0.1:8000/api/docs`**, que es la forma más cómoda de probar los
endpoints y de capturar evidencia para el informe.

`port-forward` es una **muleta de desarrollo, no la forma de exponer la API**.
No hay que usarlo en la demo final.

### 8.3 Desde fuera, de verdad — el Ingress con TLS

Ya existe: `k8s/50-ingress.yaml`. Enruta por path hacia los Services:

| Path | Destino | Estado |
|---|---|---|
| `/api` | `finops-api:8000` | funcionando |
| `/` | `finops-frontend:80` | comentado en el manifiesto; lo descomenta el área 4 cuando exista su Service |

**No hay `stripPrefix`, y no debe haberlo.** La API sirve `/api` por sí misma
(`APIRouter(prefix="/api")`), así que reescribir el path la rompe. Es el error
más fácil de cometer sobre este Ingress.

**TLS.** Hay dos routers: el del puerto 80 solo redirige con un 301 al 443, y
el del 443 termina el TLS con el Secret `finops-tls`. El certificado es
autofirmado y lo crea `./scripts/crear-tls.sh`; no se versiona (criterio 5).
Let's Encrypt no es viable sin dominio público ni IP pública.

En k3d el clúster mapea el 8080 del host al 80 del loadbalancer, pero **no el
443**. Para probar el HTTPS sin recrear el clúster:

```bash
./scripts/crear-tls.sh
kubectl apply -f k8s/50-ingress.yaml
kubectl port-forward -n kube-system svc/traefik 8443:443
curl -k https://localhost:8443/api/health     # 200
curl -I http://localhost:8080/api/health      # 301 -> https
```

En la EC2 no hay IP pública y el acceso es por **túnel SSM** hacia el 443 del
Ingress: `./scripts/tunel-ssm.sh`, y después el mismo `curl` al 8443. Es la
misma idea que el `port-forward`, pero a nivel de instancia en vez de pod.
Requiere `session-manager-plugin` instalado en la máquina que abre el túnel.

---

## 9. Cambios

| Versión | Cambio |
|---|---|
| 1.0 | Primera versión: endpoints, validación, sobre de error, contrato de cola, fórmulas, tabla `reportes`, caché de `/api/health` y formas de acceso. |

Todo lo anterior forma parte de la 1.0 porque se escribió **antes** de
compartir el contrato con el equipo: no hay nadie programando contra una
versión previa. A partir de que el equipo lo reciba, cualquier cambio sube la
versión y se avisa, porque las áreas 3 y 4 programan contra este archivo.

---

## 10. Observaciones de la rúbrica — NO son parte del contrato

Esta sección no especifica nada de la API: son huecos detectados al comparar
`docs/Rubrica_simplificada_APF3_Servicios_Cloud.docx` con
`docs/REPARTO-APF3.md`. Se anotan aquí porque es el documento que todo el
equipo va a leer.

**Atención: el reparto describe mal la rúbrica.** Dice "20 puntos, 4 criterios
de 5"; la rúbrica real son **5 criterios de 4 puntos**, y el reparto solo
distribuye los criterios 1 al 4.

### 10.1 El criterio 5 no tiene dueño — 4 pts

"Repositorio, informe y sustentación" vale 4 pts (el 20 % de la nota) y nadie
lo tiene asignado. Exige:

- commits de **todos** los integrantes desde el APF2, y **ningún secreto
  subido** (por eso el Secret real no se versiona: ver §2 y
  `k8s/02-secret.yaml.example`),
- informe con los capítulos 1 a 9 al 70 % y control de versiones en 3.0,
- observaciones del APF2 atendidas,
- cada integrante responde al menos una pregunta técnica.

### 10.2 Falta TLS en el Ingress — criterio 1 — RESUELTO

La rúbrica exige para *Logrado* "exposición segura (Ingress o API Gateway con
**TLS**)", y el nivel *En proceso* penaliza explícitamente los endpoints
públicos sin TLS. El reparto solo pide al área 4 "Ingress con rutas por path".

Afecta al criterio 1, que es del área 1, pero el archivo está en el rango del
área 4: hay que coordinarlo.

**Resuelto por el área 1** en `k8s/50-ingress.yaml` y `scripts/crear-tls.sh`:
Secret `kubernetes.io/tls` con certificado autofirmado, redirección 80 -> 443 y
el `tls:` del Ingress apuntándolo. Ver §8.3. Al área 4 solo le queda
descomentar la ruta `/` de su frontend.

### 10.3 El criterio 2 no pide validación de entrada

El reparto afirma que la rúbrica exige "validación de entrada y errores
estructurados" para el criterio 2. **No es lo que dice.** El criterio 2 pide
"manejo de errores: **timeout, reintentos o DLQ** ante una falla simulada", es
decir resiliencia entre servicios.

La validación de la §3 y el sobre de la §4 siguen siendo necesarios para la
demo y la sustentación, pero lo que marca la casilla son los timeouts y los
reintentos de la §5.

### 10.4 El criterio 4 necesita más que los dashboards de fábrica

El reparto dice "no armar dashboards a mano". Para infraestructura es
correcto, pero la rúbrica además exige:

- **latencia** junto a CPU, memoria y red → ya está en
  `finops_api_latencia_segundos`,
- **al menos una métrica de negocio** propia del tema en el dashboard → los
  paneles de `kube-prometheus-stack` solo traen infraestructura; hay que
  construir ese panel. La API ya expone `finops_api_jobs_creados_total` y
  `finops_api_jobs_rechazados_total`; lo natural para el tema FinOps sería un
  gauge de ahorro estimado en USD,
- **una alerta con canal de notificación**, y mostrar cómo se dispara → no
  está en el reparto en absoluto,
- **logs consultables en un solo lugar** → tampoco está.

### 10.5 El criterio 3 pide también el escalado hacia abajo

El reparto pide demostrar que las réplicas suben. La rúbrica pide que suban
**y vuelvan al mínimo**, y que los umbrales sean coherentes con los
requerimientos no funcionales del capítulo 2 del informe.
