"""Métricas Prometheus de la API. Las raspa el área 5 desde /metrics.

Viven en su propio módulo porque las incrementan tanto main.py como
errors.py, y si se declararan en main.py habría un import circular.
"""
from prometheus_client import Counter, Gauge, Histogram

PETICIONES = Counter(
    "finops_api_peticiones_total", "Peticiones atendidas", ["metodo", "ruta", "estado"]
)
LATENCIA = Histogram(
    "finops_api_latencia_segundos", "Latencia de las peticiones", ["metodo", "ruta"]
)
JOBS_CREADOS = Counter("finops_api_jobs_creados_total", "Jobs encolados con éxito")
JOBS_RECHAZADOS = Counter(
    "finops_api_jobs_rechazados_total", "Jobs rechazados por validación"
)
REINTENTOS_COLA = Counter(
    "finops_api_reintentos_cola_total",
    "Reintentos de escritura en la cola tras un fallo transitorio",
)
DEPENDENCIA_ARRIBA = Gauge(
    "finops_api_dependencia_arriba", "1 si la dependencia responde", ["dependencia"]
)
