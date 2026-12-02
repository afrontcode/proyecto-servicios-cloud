
"""Cálculo de costos y ahorros según docs/api-contrato.md §6."""

from config import pricing, settings


def calcular_resultado(entrada: dict) -> dict:
    nombre = entrada["nombre"]
    aplicar_horario = entrada.get("aplicar_horario", True)
    recursos = entrada["recursos"]

    # Horas laborales mensuales según la configuración del proyecto.
    horas_laborales_mes = (
        pricing.HOURS_PER_MONTH
        * (settings.OFFICE_END_HOUR - settings.OFFICE_START_HOUR)
        / 24
        * len(settings.WORK_DAYS)
        / 7
    )

    detalle = []
    costo_actual_total = 0.0
    costo_optimizado_total = 0.0

    for recurso in recursos:
        tipo = recurso["tipo"]
        recurso_id = recurso["id"]

        if tipo == "instancia":
            precio_hora = pricing.costo_hora_instancia(
                recurso["instance_type"]
            )
            horas = recurso.get("horas_encendido_mes", 730)

            costo_actual = precio_hora * horas

            if aplicar_horario:
                horas_optimizadas = min(horas, horas_laborales_mes)
                recomendacion = "apagar_fuera_de_horario"
            else:
                horas_optimizadas = horas
                recomendacion = "sin_accion"

            costo_optimizado = precio_hora * horas_optimizadas

        elif tipo == "volumen":
            size_gb = recurso["size_gb"]
            huerfano = recurso.get("huerfano", False)

            costo_actual = pricing.costo_mes_volumen(size_gb)

            if huerfano:
                costo_optimizado = 0.0
                recomendacion = "eliminar_huerfano"
            else:
                costo_optimizado = costo_actual
                recomendacion = "sin_accion"

        else:
            raise ValueError(f"Tipo de recurso no soportado: {tipo}")

        ahorro = costo_actual - costo_optimizado

        costo_actual_total += costo_actual
        costo_optimizado_total += costo_optimizado

        detalle.append({
            "id": recurso_id,
            "tipo": tipo,
            "costo_actual_usd_mes": costo_actual,
            "costo_optimizado_usd_mes": costo_optimizado,
            "ahorro_usd_mes": ahorro,
            "recomendacion": recomendacion,
        })

    ahorro_total = costo_actual_total - costo_optimizado_total

    ahorro_pct = (
        (ahorro_total / costo_actual_total) * 100
        if costo_actual_total > 0
        else 0.0
    )

    # Redondeamos solamente al preparar el resultado final.
    return {
        "costo_actual_usd_mes": round(costo_actual_total, 2),
        "costo_optimizado_usd_mes": round(costo_optimizado_total, 2),
        "ahorro_usd_mes": round(ahorro_total, 2),
        "ahorro_pct": round(ahorro_pct, 2),
        "detalle": [
            {
                **item,
                "costo_actual_usd_mes": round(
                    item["costo_actual_usd_mes"], 2
                ),
                "costo_optimizado_usd_mes": round(
                    item["costo_optimizado_usd_mes"], 2
                ),
                "ahorro_usd_mes": round(item["ahorro_usd_mes"], 2),
            }
            for item in detalle
        ],
    }
