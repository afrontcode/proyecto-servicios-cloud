"""Modelos de entrada y salida — docs/api-contrato.md §3.

Las reglas de validación son las de la tabla del contrato, una por una.
Pydantic las convierte en 422 con el sobre de la §4 sin escribir ifs a mano.
"""
from datetime import datetime, timezone
from enum import Enum
from typing import Literal, Optional

from pydantic import BaseModel, Field, model_validator

from config.pricing import INSTANCE_HOURLY

# El validador de modelo no sabe a qué campo culpar, así que se lo decimos con
# la convención "campo|problema". errors.py la deshace para armar el detalle
# exacto que pide el contrato (p. ej. 'recursos.0.instance_type').
SEP_CAMPO = "|"


def _culpar(campo: str, problema: str) -> str:
    return f"{campo}{SEP_CAMPO}{problema}"


def ahora_iso() -> str:
    """ISO-8601 UTC con sufijo Z, como pide el contrato."""
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


class Estado(str, Enum):
    """§3: exactamente cuatro valores, ni uno más."""
    PENDIENTE = "pendiente"
    PROCESANDO = "procesando"
    COMPLETADO = "completado"
    FALLIDO = "fallido"


class RecursoIn(BaseModel):
    model_config = {"extra": "forbid"}

    tipo: Literal["instancia", "volumen"]
    id: str = Field(min_length=1, max_length=40)
    instance_type: Optional[str] = None
    horas_encendido_mes: float = Field(default=730, ge=0, le=730)
    size_gb: Optional[int] = Field(default=None, ge=1, le=16384)
    huerfano: bool = False

    @model_validator(mode="after")
    def _coherencia_por_tipo(self):
        """instance_type obligatorio en instancias, size_gb en volúmenes."""
        if self.tipo == "instancia":
            if self.instance_type is None:
                raise ValueError(_culpar(
                    "instance_type", "Campo obligatorio cuando tipo='instancia'."))
            if self.instance_type not in INSTANCE_HOURLY:
                raise ValueError(_culpar(
                    "instance_type",
                    f"Valor no reconocido: '{self.instance_type}'. "
                    f"Permitidos: {', '.join(sorted(INSTANCE_HOURLY))}.",
                ))
        elif self.tipo == "volumen" and self.size_gb is None:
            raise ValueError(_culpar(
                "size_gb", "Campo obligatorio cuando tipo='volumen'."))
        return self


class JobIn(BaseModel):
    model_config = {"extra": "forbid"}

    nombre: str = Field(min_length=1, max_length=60)
    aplicar_horario: bool = True
    recursos: list[RecursoIn] = Field(min_length=1, max_length=100)


class JobAceptado(BaseModel):
    """Respuesta 202 de POST /api/jobs."""
    id: str
    estado: Estado = Estado.PENDIENTE
    nombre: str
    recursos_recibidos: int
    creado_en: str
