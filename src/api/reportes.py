"""Lectura del histórico en PostgreSQL — docs/api-contrato.md §3 (/api/reportes).

ÚNICO punto de la API acoplado a Postgres. Si la base no está, este endpoint
devuelve 503 y todo lo demás sigue funcionando: la degradación es deliberada.

Tabla que debe crear el área 3 en src/sql/schema.sql:

    CREATE TABLE reportes (
        id               UUID PRIMARY KEY,
        nombre           VARCHAR(60)    NOT NULL,
        costo_actual_usd_mes     NUMERIC(12,2) NOT NULL,
        costo_optimizado_usd_mes NUMERIC(12,2) NOT NULL,
        ahorro_usd_mes           NUMERIC(12,2) NOT NULL,
        ahorro_pct               NUMERIC(5,2)  NOT NULL,
        completado_en    TIMESTAMPTZ    NOT NULL
    );
"""
from src.api import config
from src.api.errors import DependenciaNoDisponible

CONSULTA = """
    SELECT id, nombre, costo_actual_usd_mes, ahorro_usd_mes,
           ahorro_pct, completado_en
      FROM reportes
     ORDER BY completado_en DESC
     LIMIT %s
"""


def _conectar(timeout: int = 2):
    # Sin credenciales no se intenta conectar: es un error de despliegue (falta
    # el Secret), no una base caída, y conviene que el mensaje lo diga.
    if not config.credenciales_pg_presentes():
        raise DependenciaNoDisponible(
            "postgres",
            "Credenciales no configuradas: falta POSTGRES_USER o "
            "POSTGRES_PASSWORD (Secret finops-secret).",
        )

    try:
        import psycopg2
    except ImportError as exc:                        # dependencia ausente
        raise DependenciaNoDisponible("postgres", "psycopg2 no instalado") from exc

    try:
        return psycopg2.connect(
            host=config.POSTGRES_HOST,
            port=config.POSTGRES_PORT,
            dbname=config.POSTGRES_DB,
            user=config.POSTGRES_USER,
            password=config.POSTGRES_PASSWORD,
            connect_timeout=timeout,
        )
    except Exception as exc:                          # psycopg2.OperationalError y afines
        raise DependenciaNoDisponible("postgres", str(exc).strip()) from exc


def disponible() -> bool:
    """Para GET /api/health, que NO debe fallar si Postgres está caído."""
    try:
        con = _conectar(timeout=config.TIMEOUT_SONDA_PG)
    except DependenciaNoDisponible:
        return False
    try:
        with con.cursor() as cur:
            cur.execute("SELECT 1")
        return True
    except Exception:
        return False
    finally:
        con.close()


def listar(limite: int) -> list[dict]:
    con = _conectar()
    try:
        with con.cursor() as cur:
            cur.execute(CONSULTA, (limite,))
            filas = cur.fetchall()
    except Exception as exc:
        # La tabla puede no existir todavía si el área 3 no entregó: eso es
        # una dependencia no disponible, no un 500 de la API.
        raise DependenciaNoDisponible("postgres", str(exc).strip()) from exc
    finally:
        con.close()

    return [
        {
            "id": str(f[0]),
            "nombre": f[1],
            "costo_actual_usd_mes": float(f[2]),
            "ahorro_usd_mes": float(f[3]),
            "ahorro_pct": float(f[4]),
            "completado_en": f[5].strftime("%Y-%m-%dT%H:%M:%SZ"),
        }
        for f in filas
    ]
