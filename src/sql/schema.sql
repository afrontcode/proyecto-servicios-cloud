CREATE TABLE IF NOT EXISTS reportes (
    id UUID PRIMARY KEY,
    nombre VARCHAR(60) NOT NULL,
    costo_actual_usd_mes NUMERIC(12,2) NOT NULL,
    costo_optimizado_usd_mes NUMERIC(12,2) NOT NULL,
    ahorro_usd_mes NUMERIC(12,2) NOT NULL,
    ahorro_pct NUMERIC(5,2) NOT NULL,
    completado_en TIMESTAMPTZ NOT NULL
);
