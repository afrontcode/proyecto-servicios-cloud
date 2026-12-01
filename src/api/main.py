"""API FinOps — área 2 del APF3. Implementa docs/api-contrato.md.

Principio del contrato: la API valida y encola, el worker calcula. La API
nunca hace el trabajo pesado, y por eso puede responder en milisegundos y
escalar horizontalmente con el HPA del área 5.
"""
import asyncio
import logging
import time
import uuid
from contextlib import asynccontextmanager

from fastapi import APIRouter, FastAPI, HTTPException, Query, Request, Response
from prometheus_client import CONTENT_TYPE_LATEST, generate_latest

from config.pricing import (
    EBS_GP3_GB_MONTH,
    ELASTIC_IP_HOURLY,
    HOURS_PER_MONTH,
    INSTANCE_HOURLY,
    SNAPSHOT_GB_MONTH,
)
from src.api import config, reportes, store
from src.api.errors import (
    DependenciaNoDisponible,
    nuevo_request_id,
    registrar_manejadores,
    request_id_actual,
)
from src.api.metrics import (
    DEPENDENCIA_ARRIBA,
    JOBS_CREADOS,
    LATENCIA,
    PETICIONES,
)
from src.api.models import Estado, JobAceptado, JobIn, ahora_iso

logging.basicConfig(
    level=getattr(logging, config.LOG_LEVEL.upper(), logging.INFO),
    format="%(asctime)s %(levelname)s %(name)s %(message)s",
)
log = logging.getLogger("finops.api")

# Estado de las dependencias. Lo escribe SOLO la tarea de fondo; /api/health
# lo lee sin hacer I/O, para que las sondas de Kubernetes nunca se queden
# esperando a Redis o a Postgres.
_salud = {"redis": False, "postgres": False, "sondeado": False}


async def _refrescar_salud():
    """Sondea las dependencias cada TTL segundos, fuera del camino de las
    peticiones. Los sondeos son bloqueantes, así que van a un hilo."""
    while True:
        try:
            redis_ok, postgres_ok = await asyncio.gather(
                asyncio.to_thread(store.disponible),
                asyncio.to_thread(reportes.disponible),
            )
            _salud.update(redis=redis_ok, postgres=postgres_ok, sondeado=True)
            DEPENDENCIA_ARRIBA.labels("redis").set(1 if redis_ok else 0)
            DEPENDENCIA_ARRIBA.labels("postgres").set(1 if postgres_ok else 0)
        except asyncio.CancelledError:
            raise
        except Exception:
            # Un fallo del sondeo no debe tumbar la API: se registra y se
            # reintenta en el siguiente ciclo.
            log.exception("fallo al refrescar el estado de dependencias")
        await asyncio.sleep(config.TTL_CACHE_SALUD)


@asynccontextmanager
async def lifespan(_app: FastAPI):
    if not config.credenciales_pg_presentes():
        log.warning(
            "sin credenciales de PostgreSQL: /api/reportes responderá 503. "
            "El resto de la API funciona con normalidad."
        )
    tarea = asyncio.create_task(_refrescar_salud())
    try:
        yield
    finally:
        tarea.cancel()


app = FastAPI(
    lifespan=lifespan,
    title="FinOps API",
    version=config.VERSION,
    docs_url="/api/docs",
    openapi_url="/api/openapi.json",
)
registrar_manejadores(app)
api = APIRouter(prefix="/api")


@app.middleware("http")
async def contexto(request: Request, call_next):
    """Asigna request_id, aplica el límite de 1 MiB y mide la latencia."""
    request_id_actual.set(nuevo_request_id())
    inicio = time.perf_counter()

    # §4: cuerpo sobre 1 MiB -> 413 CUERPO_MUY_GRANDE
    largo = request.headers.get("content-length")
    if largo and largo.isdigit() and int(largo) > config.MAX_CUERPO_BYTES:
        from src.api.errors import sobre

        respuesta = sobre(413)
    else:
        respuesta = await call_next(request)

    # La plantilla de la ruta, no la URL concreta: evita explotar la
    # cardinalidad de las métricas con un label por cada UUID.
    ruta = request.scope.get("route")
    etiqueta = getattr(ruta, "path", request.url.path)

    PETICIONES.labels(request.method, etiqueta, str(respuesta.status_code)).inc()
    LATENCIA.labels(request.method, etiqueta).observe(time.perf_counter() - inicio)
    respuesta.headers["X-Request-ID"] = request_id_actual.get()
    return respuesta


# ---------------------------------------------------------------- health
@api.get("/health")
def health():
    """200 SIEMPRE y en microsegundos: solo lee el caché que refresca la tarea
    de fondo, sin tocar la red.

    Por qué importa: si este endpoint devolviera error —o simplemente tardara
    más que el timeout de la sonda— Kubernetes reiniciaría el pod de la API
    por una caída de Redis, que no es su culpa. Sondear aquí mismo tardaba
    hasta 3,5 s porque el timeout de socket no cubre la resolución DNS.
    """
    redis_ok, postgres_ok = _salud["redis"], _salud["postgres"]
    return {
        "estado": "ok",
        "version": config.VERSION,
        "dependencias": {
            "redis": "ok" if redis_ok else "no_disponible",
            "postgres": "ok" if postgres_ok else "no_disponible",
        },
    }


# --------------------------------------------------------------- pricing
@api.get("/pricing")
def pricing():
    """Precios de config/pricing.py. No depende de nada: demuestra que la API
    vive aunque no haya cola ni base."""
    return {
        "instancias_usd_hora": INSTANCE_HOURLY,
        "ebs_gp3_usd_gb_mes": EBS_GP3_GB_MONTH,
        "snapshot_usd_gb_mes": SNAPSHOT_GB_MONTH,
        "ip_publica_usd_hora": ELASTIC_IP_HOURLY,
        "horas_por_mes": HOURS_PER_MONTH,
        "nota": "Valores aproximados de us-east-2. Sirven para estimar, no para facturar.",
    }


# ------------------------------------------------------------- POST jobs
@api.post("/jobs", status_code=202, response_model=JobAceptado)
def crear_job(cuerpo: JobIn):
    """202, no 200: el cálculo todavía no ocurrió. Solo valida y encola."""
    creado_en = ahora_iso()
    entrada = cuerpo.model_dump()
    job_id = store.crear_job(entrada, cuerpo.nombre, creado_en)

    JOBS_CREADOS.inc()
    log.info(
        "job encolado rid=%s id=%s recursos=%d",
        request_id_actual.get(), job_id, len(cuerpo.recursos),
    )
    return JobAceptado(
        id=job_id,
        nombre=cuerpo.nombre,
        recursos_recibidos=len(cuerpo.recursos),
        creado_en=creado_en,
    )


# -------------------------------------------------------------- GET jobs
@api.get("/jobs")
def listar_jobs(
    limite: int = Query(default=20, ge=1, le=100),
    estado: Estado | None = Query(default=None),
):
    items = store.listar_recientes(limite, estado.value if estado else None)
    return {"total": len(items), "limite": limite, "items": items}


@api.get("/jobs/{job_id}")
def obtener_job(job_id: uuid.UUID):
    """ESTE endpoint es el que hace que el área 2 se demuestre sola: si el
    worker no existe, responde 200 con estado 'pendiente', nunca un error.

    El tipo uuid.UUID hace que un id mal formado dé 422 VALIDACION de fábrica.
    """
    datos = store.obtener_job(str(job_id))
    if datos is None:
        raise HTTPException(
            status_code=404,
            detail={
                "mensaje": "No existe un análisis con ese id.",
                "detalles": [{"campo": "job_id", "problema": f"No encontrado: {job_id}."}],
            },
        )

    respuesta = {
        "id": str(job_id),
        "estado": datos.get("estado", Estado.PENDIENTE.value),
        "nombre": datos.get("nombre"),
        "creado_en": datos.get("creado_en"),
        "resultado": datos.get("resultado") or None,
    }
    if datos.get("completado_en"):
        respuesta["completado_en"] = datos["completado_en"]
    if datos.get("error"):
        respuesta["error"] = datos["error"]
    return respuesta


# ------------------------------------------------------------- reportes
@api.get("/reportes")
def listar_reportes(limite: int = Query(default=20, ge=1, le=100)):
    """Único endpoint que depende de Postgres. 503 si la base no está."""
    items = reportes.listar(limite)
    return {"total": len(items), "items": items}


# -------------------------------------------------------------- metrics
@app.get("/metrics")
def metrics():
    """Sin el prefijo /api, como fija el contrato. Lo raspa el área 5."""
    return Response(content=generate_latest(), media_type=CONTENT_TYPE_LATEST)


app.include_router(api)
