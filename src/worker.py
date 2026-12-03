
"""Worker FinOps: procesa trabajos de Redis y guarda reportes en PostgreSQL."""

import json
import logging
import os
import time
import uuid

from datetime import datetime, timezone

import psycopg2
import redis

from config import settings
from src.optimizacion import calcular_resultado


# --------------------------------------------------
# CONFIGURACIÓN
# --------------------------------------------------

logging.basicConfig(
    level=os.getenv("LOG_LEVEL", "INFO"),
    format="%(asctime)s [%(levelname)s] %(message)s",
)

log = logging.getLogger("finops.worker")

COLA = "finops:cola"
MAX_INTENTOS = 3

cliente_redis = redis.Redis(
    host=os.getenv("REDIS_HOST", "localhost"),
    port=int(os.getenv("REDIS_PORT", "6379")),
    decode_responses=True,
    socket_connect_timeout=5,
    socket_timeout=10,
)


# --------------------------------------------------
# CONEXIÓN A POSTGRESQL
# --------------------------------------------------

def conectar_postgres():
    """Establece conexión con PostgreSQL."""
    return psycopg2.connect(
        **settings.POSTGRES,
        connect_timeout=5,
    )


# --------------------------------------------------
# GUARDAR REPORTE
# --------------------------------------------------

def guardar_reporte(job_id, nombre, resultado, completado_en):
    """Guarda el resultado del trabajo en PostgreSQL."""

    sql = """
        INSERT INTO reportes (
            id,
            nombre,
            costo_actual_usd_mes,
            costo_optimizado_usd_mes,
            ahorro_usd_mes,
            ahorro_pct,
            completado_en
        )
        VALUES (%s, %s, %s, %s, %s, %s, %s)
        ON CONFLICT (id) DO UPDATE SET
            nombre = EXCLUDED.nombre,
            costo_actual_usd_mes = EXCLUDED.costo_actual_usd_mes,
            costo_optimizado_usd_mes = EXCLUDED.costo_optimizado_usd_mes,
            ahorro_usd_mes = EXCLUDED.ahorro_usd_mes,
            ahorro_pct = EXCLUDED.ahorro_pct,
            completado_en = EXCLUDED.completado_en;
    """

    with conectar_postgres() as conexion:
        with conexion.cursor() as cursor:
            cursor.execute(
                sql,
                (
                    job_id,
                    nombre,
                    resultado["costo_actual_usd_mes"],
                    resultado["costo_optimizado_usd_mes"],
                    resultado["ahorro_usd_mes"],
                    resultado["ahorro_pct"],
                    completado_en,
                ),
            )


# --------------------------------------------------
# PROCESAMIENTO DE TRABAJOS
# --------------------------------------------------

def procesar_job(job_id):
    """Procesa un trabajo recibido desde la cola Redis."""

    clave = f"finops:job:{job_id}"

    datos = cliente_redis.hgetall(clave)

    if not datos:
        log.warning("No se encontró el trabajo %s", job_id)
        return

    cliente_redis.hset(clave, "estado", "procesando")

    entrada = json.loads(datos["entrada"])
    nombre = datos["nombre"]

    # Ejecutar los cálculos de optimización.
    resultado = calcular_resultado(entrada)

    completado_en = datetime.now(timezone.utc).isoformat()

    # Guardar el historial permanente en PostgreSQL.
    guardar_reporte(
        job_id,
        nombre,
        resultado,
        completado_en,
    )

    # Actualizar el trabajo en Redis.
    cliente_redis.hset(
        clave,
        mapping={
            "estado": "completado",
            "resultado": json.dumps(resultado, ensure_ascii=False),
            "completado_en": completado_en,
        },
    )

    log.info("Trabajo %s completado correctamente", job_id)


# --------------------------------------------------
# MANEJO DE ERRORES Y REINTENTOS
# --------------------------------------------------

def registrar_fallo(job_id, error):
    """Registra un error en el hash del trabajo."""

    clave = f"finops:job:{job_id}"

    sobre_error = {
        "error": {
            "codigo": "ERROR_PROCESAMIENTO",
            "mensaje": "No se pudo procesar el trabajo.",
            "detalles": [],
            "request_id": uuid.uuid4().hex[:8],
        }
    }

    log.exception(
        "Falló el trabajo %s: %s",
        job_id,
        error,
    )

    cliente_redis.hset(
        clave,
        mapping={
            "estado": "fallido",
            "error": json.dumps(sobre_error, ensure_ascii=False),
            "completado_en": datetime.now(timezone.utc).isoformat(),
        },
    )


def procesar_con_reintentos(job_id):
    """Reintenta el procesamiento hasta tres veces."""

    for intento in range(1, MAX_INTENTOS + 1):
        try:
            procesar_job(job_id)
            return

        except Exception as error:
            log.warning(
                "Intento %d/%d fallido para %s: %s",
                intento,
                MAX_INTENTOS,
                job_id,
                error,
            )

            if intento < MAX_INTENTOS:
                time.sleep(intento * 2)
            else:
                registrar_fallo(job_id, error)


# --------------------------------------------------
# BUCLE PRINCIPAL
# --------------------------------------------------

def ejecutar_worker():
    """Escucha continuamente la cola de trabajos Redis."""

    log.info("Worker iniciado. Esperando trabajos...")

    while True:
        try:
            trabajo = cliente_redis.brpop(COLA, timeout=5)

            if trabajo is None:
                continue

            _, job_id = trabajo

            log.info("Trabajo recibido: %s", job_id)

            procesar_con_reintentos(job_id)

        except redis.RedisError as error:
            log.error("Error de conexión con Redis: %s", error)
            time.sleep(5)


if __name__ == "__main__":
    ejecutar_worker()
