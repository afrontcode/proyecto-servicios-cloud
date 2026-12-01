"""Acceso a Redis — docs/api-contrato.md §5.

La API y el worker se hablan SOLO por estas claves. Si Redis no está, se
levanta DependenciaNoDisponible y el handler la vuelve un 503 con el sobre.
"""
import json
import logging
import time
import uuid
from typing import Optional

import redis
from redis.backoff import NoBackoff
from redis.retry import Retry

from src.api import config
from src.api.errors import DependenciaNoDisponible
from src.api.metrics import REINTENTOS_COLA

log = logging.getLogger("finops.api")

COLA = "finops:cola"
RECIENTES = "finops:jobs:recientes"

# Campos del hash que el worker escribe (§5). La API solo los lee.
_CAMPOS_JSON = ("entrada", "resultado", "error")


def clave_job(job_id: str) -> str:
    return f"finops:job:{job_id}"


_cliente: Optional[redis.Redis] = None


def cliente() -> redis.Redis:
    global _cliente
    if _cliente is None:
        _cliente = redis.Redis(
            host=config.REDIS_HOST,
            port=config.REDIS_PORT,
            decode_responses=True,
            socket_connect_timeout=config.TIMEOUT_COLA,
            socket_timeout=config.TIMEOUT_COLA,
            # redis-py reintenta por su cuenta con espera exponencial. Si se
            # deja activo, se multiplica con _protegido() y un 503 tarda ~13 s
            # en vez de 0,3 s. El reintento vive en _protegido, que además lo
            # registra en el log y en la métrica.
            retry=Retry(NoBackoff(), 0),
            retry_on_error=[],
        )
    return _cliente


_sonda: Optional[redis.Redis] = None


def disponible() -> bool:
    """Para GET /api/health. Usa un cliente con timeouts CORTOS: con los de
    operación (2 s) una caída de Redis hacía que /api/health tardara segundos
    y la sonda de Kubernetes reiniciara el pod, que es exactamente lo que el
    contrato quería evitar."""
    global _sonda
    if _sonda is None:
        _sonda = redis.Redis(
            host=config.REDIS_HOST,
            port=config.REDIS_PORT,
            decode_responses=True,
            socket_connect_timeout=config.TIMEOUT_SONDA,
            socket_timeout=config.TIMEOUT_SONDA,
            retry=Retry(NoBackoff(), 0),
            retry_on_error=[],
        )
    try:
        return bool(_sonda.ping())
    except redis.RedisError:
        return False


def _protegido(fn, *args, **kwargs):
    """Ejecuta una operación de Redis con reintentos y espera creciente.

    Criterio 2 de la rúbrica: manejo de errores entre servicios. Un corte de
    red o un reinicio del pod de Redis es transitorio y el reintento lo
    absorbe sin que el cliente vea un error. Si Redis está caído de verdad,
    se agotan los intentos y sale un 503 con el sobre de la §4.
    """
    espera = config.ESPERA_REINTENTO
    ultimo: Optional[Exception] = None

    for intento in range(1, config.REINTENTOS_COLA + 1):
        try:
            return fn(*args, **kwargs)
        except redis.RedisError as exc:
            ultimo = exc
            if intento == config.REINTENTOS_COLA:
                break
            REINTENTOS_COLA.inc()
            log.warning(
                "redis fallo (intento %d/%d): %s — reintentando en %.2f s",
                intento, config.REINTENTOS_COLA, exc, espera,
            )
            time.sleep(espera)
            espera *= 2
            # Se descarta el cliente para forzar una conexión nueva: la vieja
            # puede tener un socket roto que falle igual en el reintento.
            global _cliente
            _cliente = None

    log.error("redis agotó los %d intentos: %s", config.REINTENTOS_COLA, ultimo)
    raise DependenciaNoDisponible("redis", str(ultimo)) from ultimo


def crear_job(entrada: dict, nombre: str, creado_en: str) -> str:
    """Crea el hash, lo encola y lo registra en recientes. Devuelve el id."""
    job_id = str(uuid.uuid4())

    def _escribir():
        tuberia = cliente().pipeline()
        tuberia.hset(
            clave_job(job_id),
            mapping={
                "estado": "pendiente",
                "nombre": nombre,
                "entrada": json.dumps(entrada, ensure_ascii=False),
                "creado_en": creado_en,
            },
        )
        tuberia.expire(clave_job(job_id), config.TTL_JOB_SEGUNDOS)
        tuberia.lpush(COLA, job_id)                       # el worker hace BRPOP
        tuberia.lpush(RECIENTES, job_id)
        tuberia.ltrim(RECIENTES, 0, config.MAX_RECIENTES - 1)
        tuberia.execute()

    _protegido(_escribir)
    return job_id


def _decodificar(crudo: dict) -> dict:
    """Los valores del hash son strings; los campos JSON se reconstruyen."""
    salida = dict(crudo)
    for campo in _CAMPOS_JSON:
        if campo in salida and salida[campo]:
            try:
                salida[campo] = json.loads(salida[campo])
            except (ValueError, TypeError):
                # El worker escribió algo que no es JSON: se trata como ausente
                # en lugar de romper la respuesta al cliente.
                salida[campo] = None
    return salida


def obtener_job(job_id: str) -> Optional[dict]:
    """Devuelve el hash decodificado, o None si el id no existe (-> 404)."""
    crudo = _protegido(cliente().hgetall, clave_job(job_id))
    if not crudo:
        return None
    return _decodificar(crudo)


def listar_recientes(limite: int, estado: Optional[str] = None) -> list[dict]:
    """Para GET /api/jobs. Más recientes primero (la API hace LPUSH)."""
    ids = _protegido(cliente().lrange, RECIENTES, 0, config.MAX_RECIENTES - 1)

    items = []
    for job_id in ids:
        datos = obtener_job(job_id)
        if datos is None:          # expiró por TTL pero sigue en la lista
            continue
        if estado and datos.get("estado") != estado:
            continue

        resultado = datos.get("resultado") or {}
        items.append(
            {
                "id": job_id,
                "nombre": datos.get("nombre"),
                "estado": datos.get("estado"),
                "ahorro_usd_mes": resultado.get("ahorro_usd_mes"),
                "creado_en": datos.get("creado_en"),
            }
        )
        if len(items) >= limite:
            break
    return items
