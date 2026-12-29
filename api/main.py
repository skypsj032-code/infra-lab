import os
import time
from datetime import datetime
from typing import Any

import psycopg
from fastapi import FastAPI, HTTPException, Request, Response, status
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Gauge, Histogram, generate_latest
from pydantic import BaseModel, Field

DB_HOST = os.getenv("DB_HOST", "db")
DB_PORT = int(os.getenv("DB_PORT", "5432"))
POSTGRES_DB = os.getenv("POSTGRES_DB", "infralab")
APP_DB_USER = os.getenv("APP_DB_USER", "app_user")
APP_DB_PASSWORD = os.getenv("APP_DB_PASSWORD", "")

REQUEST_COUNT = Counter(
    "http_requests_total",
    "Total HTTP requests handled by FastAPI",
    ["method", "path", "status"],
)
REQUEST_LATENCY = Histogram(
    "http_request_duration_seconds",
    "HTTP request latency in seconds",
    ["method", "path"],
    buckets=(0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0),
)
DB_UP = Gauge(
    "db_up",
    "PostgreSQL connectivity status (1=up, 0=down)",
)

app = FastAPI(title="Infra Lab API", version="1.0.0")


class ItemCreate(BaseModel):
    name: str = Field(..., min_length=1, max_length=200)


class ItemResponse(BaseModel):
    id: int
    name: str
    created_at: datetime


def get_db_connection(timeout: int = 3) -> psycopg.Connection[Any]:
    return psycopg.connect(
        host=DB_HOST,
        port=DB_PORT,
        dbname=POSTGRES_DB,
        user=APP_DB_USER,
        password=APP_DB_PASSWORD,
        connect_timeout=timeout,
    )


def check_db_connectivity(timeout: int = 2) -> bool:
    try:
        with get_db_connection(timeout=timeout) as conn:
            with conn.cursor() as cur:
                cur.execute("SELECT 1")
                cur.fetchone()
        DB_UP.set(1)
        return True
    except psycopg.Error:
        DB_UP.set(0)
        return False


def _route_label(request: Request) -> str:
    route = request.scope.get("route")
    if route is not None and hasattr(route, "path"):
        return str(route.path)
    return "unmatched"


@app.middleware("http")
async def record_metrics(request: Request, call_next):
    if request.url.path == "/metrics":
        return await call_next(request)

    start = time.perf_counter()
    status_code = 500
    try:
        response = await call_next(request)
        status_code = response.status_code
        return response
    finally:
        elapsed = time.perf_counter() - start
        path = _route_label(request)
        REQUEST_COUNT.labels(
            method=request.method,
            path=path,
            status=str(status_code),
        ).inc()
        REQUEST_LATENCY.labels(
            method=request.method,
            path=path,
        ).observe(elapsed)


@app.get("/health")
def health() -> dict[str, str]:
    return {"status": "ok"}


@app.get("/ready")
def ready() -> dict[str, str]:
    if not check_db_connectivity():
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Database unavailable",
        )
    return {"status": "ready", "database": "up"}


@app.get("/items", response_model=list[ItemResponse])
def list_items() -> list[ItemResponse]:
    try:
        with get_db_connection() as conn:
            with conn.cursor() as cur:
                cur.execute(
                    "SELECT id, name, created_at FROM public.items ORDER BY id ASC"
                )
                rows = cur.fetchall()
        DB_UP.set(1)
        return [
            ItemResponse(id=row[0], name=row[1], created_at=row[2])
            for row in rows
        ]
    except psycopg.Error as exc:
        DB_UP.set(0)
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Database error",
        ) from exc


@app.post("/items", response_model=ItemResponse, status_code=status.HTTP_201_CREATED)
def create_item(payload: ItemCreate) -> ItemResponse:
    try:
        with get_db_connection() as conn:
            with conn.cursor() as cur:
                cur.execute(
                    "INSERT INTO public.items (name) VALUES (%s) "
                    "RETURNING id, name, created_at",
                    (payload.name,),
                )
                row = cur.fetchone()
            conn.commit()
        DB_UP.set(1)
        return ItemResponse(id=row[0], name=row[1], created_at=row[2])
    except psycopg.Error as exc:
        DB_UP.set(0)
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Database error",
        ) from exc


@app.delete("/items/{item_id}")
def delete_item(item_id: int) -> dict[str, Any]:
    try:
        with get_db_connection() as conn:
            with conn.cursor() as cur:
                cur.execute(
                    "DELETE FROM public.items WHERE id = %s RETURNING id",
                    (item_id,),
                )
                row = cur.fetchone()
            conn.commit()
        DB_UP.set(1)
    except psycopg.Error as exc:
        DB_UP.set(0)
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Database error",
        ) from exc

    if row is None:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Item not found",
        )
    return {"deleted": True, "id": row[0]}


@app.get("/metrics")
def metrics() -> Response:
    check_db_connectivity()
    return Response(content=generate_latest(), media_type=CONTENT_TYPE_LATEST)
