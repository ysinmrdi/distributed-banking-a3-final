import asyncio
import json
import logging
import os
import re
import socket
import uuid
from urllib.parse import urlsplit
from contextlib import asynccontextmanager
from decimal import Decimal
from pathlib import Path

import httpx
from fastapi import FastAPI, HTTPException, Request
from fastapi.responses import FileResponse, JSONResponse
from pydantic import BaseModel, Field


logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s %(levelname)s %(message)s"
)

logger = logging.getLogger(__name__)

with open(Path(__file__).with_name("shard_map.json"), encoding="utf-8") as file:
    SHARD_MAP = json.load(file)["shards"]

COORDINATOR_URL = os.getenv(
    "COORDINATOR_URL",
    "http://coordinator:8000"
).rstrip("/")

round_robin_positions = {shard: 0 for shard in SHARD_MAP}
selection_locks = {shard: asyncio.Lock() for shard in SHARD_MAP}


class MoneyRequest(BaseModel):
    request_id: str | None = Field(default=None, min_length=8, max_length=128, pattern=r"^[A-Za-z0-9_-]+$")
    account_id: str = Field(pattern=r"^A\d{4}$")
    amount: Decimal = Field(
        gt=Decimal("0"),
        max_digits=18,
        decimal_places=2
    )


class TransferRequest(BaseModel):
    request_id: str | None = Field(default=None, min_length=8, max_length=128, pattern=r"^[A-Za-z0-9_-]+$")
    from_account: str = Field(pattern=r"^A\d{4}$")
    to_account: str = Field(pattern=r"^A\d{4}$")
    amount: Decimal = Field(
        gt=Decimal("0"),
        max_digits=18,
        decimal_places=2
    )


@asynccontextmanager
async def lifespan(app: FastAPI):
    app.state.client = httpx.AsyncClient(
        timeout=httpx.Timeout(150.0, connect=5.0)
    )
    yield
    await app.state.client.aclose()


app = FastAPI(
    title="Banking Gateway",
    version="1.0.0",
    lifespan=lifespan
)


@app.get("/", include_in_schema=False)
async def dashboard():
    return FileResponse(
        Path(__file__).with_name("static") / "index.html"
    )


def resolve_shard(account_id: str) -> str:
    if not re.fullmatch(r"A\d{4}", account_id):
        raise HTTPException(
            status_code=400,
            detail="Invalid account number"
        )

    account_number = int(account_id[1:])

    for shard_id, config in SHARD_MAP.items():
        start = int(config["start_account"][1:])
        end = int(config["end_account"][1:])

        if start <= account_number <= end:
            return shard_id

    raise HTTPException(
        status_code=400,
        detail="Account does not belong to any configured shard"
    )


async def check_replica(client: httpx.AsyncClient, url: str) -> bool:
    try:
        response = await client.get(f"{url}/health")

        if response.status_code != 200:
            return False

        return response.json().get("status") == "healthy"

    except (httpx.HTTPError, ValueError):
        return False


async def resolve_replica_urls(shard_id: str) -> list[str]:
    endpoints = []
    for url in SHARD_MAP[shard_id]["replicas"]:
        parsed = urlsplit(url)
        try:
            records = await asyncio.get_running_loop().getaddrinfo(
                parsed.hostname, parsed.port or 80, type=socket.SOCK_STREAM
            )
            endpoints.extend(f"http://{item[4][0]}:{parsed.port or 80}" for item in records)
        except OSError as exc:
            logger.warning("shard=%s replica_discovery_failed=%s", shard_id, exc)
    return sorted(set(endpoints))


async def select_replica(
    shard_id: str,
    client: httpx.AsyncClient,
    excluded: set[str] | None = None
) -> str:
    replicas = await resolve_replica_urls(shard_id)

    results = await asyncio.gather(
        *(check_replica(client, url) for url in replicas)
    )

    healthy_replicas = [
        url
        for url, healthy in zip(replicas, results)
        if healthy and url not in (excluded or set())
    ]

    if not healthy_replicas:
        raise HTTPException(
            status_code=503,
            detail=f"No healthy replicas available for shard {shard_id}"
        )

    async with selection_locks[shard_id]:
        position = round_robin_positions[shard_id] % len(healthy_replicas)
        selected = healthy_replicas[position]

        round_robin_positions[shard_id] = (
            position + 1
        ) % len(healthy_replicas)

    logger.info(
        "shard=%s selected_replica=%s",
        shard_id,
        selected
    )

    return selected


async def forward_request(
    client: httpx.AsyncClient,
    url: str,
    method: str,
    path: str,
    body: dict | None = None
):
    try:
        response = await client.request(
            method,
            f"{url}{path}",
            json=body
        )

        try:
            result = response.json()
        except ValueError:
            result = {"detail": response.text}

        return JSONResponse(
            status_code=response.status_code,
            content=result
        )

    except httpx.HTTPError as exc:
        logger.error("Request to %s failed: %s", url, exc)

        raise HTTPException(
            status_code=503,
            detail="Banking service is temporarily unavailable"
        ) from exc


async def forward_to_shard(
    client: httpx.AsyncClient,
    shard_id: str,
    method: str,
    path: str,
    body: dict | None = None
):
    payload = dict(body) if body is not None else None
    if method != "GET" and payload is not None and not payload.get("request_id"):
        payload["request_id"] = f"gw_{uuid.uuid4().hex}"

    attempted = set()
    for attempt in range(4):
        try:
            replica = await select_replica(shard_id, client, attempted)
        except HTTPException:
            if attempt < 3:
                attempted.clear()
                await asyncio.sleep(0.25)
                continue
            break

        try:
            response = await client.request(method, f"{replica}{path}", json=payload)
            try:
                result = response.json()
            except ValueError:
                result = {"detail": response.text}
            return JSONResponse(status_code=response.status_code, content=result)
        except httpx.TransportError as exc:
            logger.warning("Retrying shard=%s after replica=%s transport_error=%s", shard_id, replica, exc)
            attempted.add(replica)
            if attempt < 3:
                await asyncio.sleep(0.15)

    if payload is not None and payload.get("request_id"):
        return JSONResponse(
            status_code=503,
            content={
                "status": "unknown",
                "detail": "Banking request outcome is uncertain; retry with the same request_id",
                "request_id": payload["request_id"]
            }
        )
    raise HTTPException(status_code=503, detail="Banking service is temporarily unavailable")


@app.get("/health")
async def health():
    return {
        "status": "healthy",
        "service": "gateway"
    }


@app.get("/status")
async def system_status(request: Request):
    client = request.app.state.client
    result = {}

    for shard_id, config in SHARD_MAP.items():
        replicas = await resolve_replica_urls(shard_id)

        results = await asyncio.gather(
            *(check_replica(client, url) for url in replicas)
        )

        result[shard_id] = [
            {
                "url": url,
                "healthy": healthy
            }
            for url, healthy in zip(replicas, results)
        ]

    return {
        "status": "success",
        "shards": result
    }


@app.get("/balance/{account_id}")
async def get_balance(account_id: str, request: Request):
    shard_id = resolve_shard(account_id)
    client = request.app.state.client

    return await forward_to_shard(
        client,
        shard_id,
        "GET",
        f"/balance/{account_id}"
    )


@app.post("/deposit")
async def deposit(data: MoneyRequest, request: Request):
    shard_id = resolve_shard(data.account_id)
    client = request.app.state.client

    return await forward_to_shard(
        client,
        shard_id,
        "POST",
        "/deposit",
        data.model_dump(mode="json")
    )


@app.post("/withdraw")
async def withdraw(data: MoneyRequest, request: Request):
    shard_id = resolve_shard(data.account_id)
    client = request.app.state.client

    return await forward_to_shard(
        client,
        shard_id,
        "POST",
        "/withdraw",
        data.model_dump(mode="json")
    )


@app.post("/transfer")
async def transfer(data: TransferRequest, request: Request):
    if data.from_account == data.to_account:
        raise HTTPException(
            status_code=400,
            detail="Source and destination accounts must differ"
        )

    source_shard = resolve_shard(data.from_account)
    destination_shard = resolve_shard(data.to_account)

    client = request.app.state.client
    body = data.model_dump(mode="json")

    if source_shard == destination_shard:
        return await forward_to_shard(
            client,
            source_shard,
            "POST",
            "/transfer",
            body
        )

    return await forward_request(
        client,
        COORDINATOR_URL,
        "POST",
        "/transactions/transfer",
        body
    )


@app.get("/transactions/{transaction_id}")
async def transaction_status(transaction_id: str, request: Request):
    return await forward_request(request.app.state.client, COORDINATOR_URL, "GET", f"/transactions/{transaction_id}")
