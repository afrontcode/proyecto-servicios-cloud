"""Sobre de error único de la API — docs/api-contrato.md §4.

TODOS los errores salen con esta forma. Son los 5 puntos del criterio 2 de la
rúbrica, así que aquí no hay `except: pass` ni stacktraces hacia el cliente.
"""
import logging
import uuid
from contextvars import ContextVar

import json
from http import HTTPStatus

from fastapi import Request
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse
# OJO: la HTTPException de Starlette es la CLASE PADRE de la de FastAPI. Los
# errores que genera el router solo (404 de ruta, 405) son de la de Starlette,
# así que el handler se registra sobre ella o se escapan del sobre.
from starlette.exceptions import HTTPException

from src.api.metrics import JOBS_RECHAZADOS

log = logging.getLogger("finops.api")

# request_id de la petición en curso: va en la respuesta, en la cabecera
# X-Request-ID y en el log, para poder cruzarlos durante la demo.
request_id_actual: ContextVar[str] = ContextVar("request_id", default="--------")


def nuevo_request_id() -> str:
    return uuid.uuid4().hex[:8]


# HTTP -> codigo del contrato §4
CODIGO_POR_STATUS = {
    404: "NO_ENCONTRADO",
    405: "METODO_NO_PERMITIDO",
    413: "CUERPO_MUY_GRANDE",
    422: "VALIDACION",
    503: "DEPENDENCIA_NO_DISPONIBLE",
    500: "INTERNO",
}

MENSAJE_POR_STATUS = {
    404: "El recurso solicitado no existe.",
    405: "Método no permitido en esta ruta.",
    413: "El cuerpo de la petición supera 1 MiB.",
    422: "El cuerpo de la petición no es válido.",
    503: "Una dependencia no está disponible.",
    500: "Error interno.",
}


class DependenciaNoDisponible(Exception):
    """Redis o Postgres inalcanzable -> 503 con el sobre del contrato."""

    def __init__(self, dependencia: str, detalle: str = ""):
        self.dependencia = dependencia
        self.detalle = detalle
        super().__init__(f"{dependencia} no disponible")


class JSONEnEspanol(JSONResponse):
    """JSON sin escapar los acentos: 'petición', no 'petici\\u00f3n'.

    Importa para las capturas del informe, donde el sobre de error se lee tal
    cual sale de la API.
    """

    def render(self, content) -> bytes:
        return json.dumps(content, ensure_ascii=False, allow_nan=False).encode("utf-8")


def sobre(status: int, codigo: str = "", mensaje: str = "", detalles=None) -> JSONResponse:
    """Construye la ÚNICA forma de error que la API devuelve."""
    cuerpo = {
        "error": {
            "codigo": codigo or CODIGO_POR_STATUS.get(status, "INTERNO"),
            "mensaje": mensaje or MENSAJE_POR_STATUS.get(status, "Error interno."),
            # §4: 'detalles' es siempre una lista, nunca null
            "detalles": detalles if detalles is not None else [],
            "request_id": request_id_actual.get(),
        }
    }
    return JSONEnEspanol(
        status_code=status,
        content=cuerpo,
        headers={"X-Request-ID": request_id_actual.get()},
    )


def _campo(loc) -> str:
    """('body','recursos',0,'instance_type') -> 'recursos.0.instance_type'."""
    partes = [str(p) for p in loc if p not in ("body", "query", "path")]
    return ".".join(partes) or "(cuerpo)"


def _detalle(error: dict) -> dict:
    """Vuelve un error de Pydantic en el {campo, problema} del contrato."""
    campo = _campo(error.get("loc", ()))
    problema = error.get("msg", "Valor inválido.")

    # Pydantic prefija los ValueError con 'Value error, ': fuera.
    if problema.startswith("Value error, "):
        problema = problema[len("Value error, "):]

    # Convención "campo|problema" de models.py: el validador de modelo nos dice
    # a qué campo culpar, para no reportar solo 'recursos.0'.
    if "|" in problema:
        sufijo, problema = problema.split("|", 1)
        campo = f"{campo}.{sufijo}" if campo != "(cuerpo)" else sufijo

    return {"campo": campo, "problema": problema}


def registrar_manejadores(app):
    """Los tres handlers que vuelven uniforme toda la salida de error."""

    @app.exception_handler(RequestValidationError)
    async def _validacion(request: Request, exc: RequestValidationError):
        detalles = [_detalle(e) for e in exc.errors()]
        # Solo cuenta como job rechazado el POST de creación, no cualquier 422.
        if request.method == "POST" and request.url.path.rstrip("/") == "/api/jobs":
            JOBS_RECHAZADOS.inc()
        log.warning("422 VALIDACION rid=%s detalles=%s", request_id_actual.get(), detalles)
        return sobre(422, detalles=detalles)

    @app.exception_handler(DependenciaNoDisponible)
    async def _dependencia(request: Request, exc: DependenciaNoDisponible):
        log.error("503 rid=%s dependencia=%s %s", request_id_actual.get(), exc.dependencia, exc.detalle)
        return sobre(
            503,
            mensaje=f"La dependencia '{exc.dependencia}' no está disponible.",
            detalles=[{"campo": exc.dependencia, "problema": exc.detalle or "Sin conexión."}],
        )

    @app.exception_handler(HTTPException)
    async def _http(request: Request, exc: HTTPException):
        # detail puede ser un dict para afinar codigo/mensaje/detalles
        if isinstance(exc.detail, dict):
            d = exc.detail
            return sobre(
                exc.status_code,
                codigo=d.get("codigo", ""),
                mensaje=d.get("mensaje", ""),
                detalles=d.get("detalles"),
            )
        # El router de Starlette rellena 'detail' con la frase genérica en
        # inglés ('Not Found', 'Method Not Allowed'). En ese caso gana el
        # mensaje en español del catálogo del contrato.
        try:
            frase_generica = HTTPStatus(exc.status_code).phrase
        except ValueError:
            frase_generica = ""
        detalle_propio = (
            isinstance(exc.detail, str)
            and exc.detail
            and exc.detail != frase_generica
        )
        return sobre(exc.status_code, mensaje=exc.detail if detalle_propio else "")

    @app.exception_handler(Exception)
    async def _interno(request: Request, exc: Exception):
        # §4: el stacktrace va al log con su request_id, NUNCA al cliente.
        log.exception("500 INTERNO rid=%s", request_id_actual.get())
        return sobre(500)
