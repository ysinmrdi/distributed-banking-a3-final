import asyncio
import json
import logging
import os
import sqlite3
import uuid
from contextlib import asynccontextmanager, contextmanager
from decimal import Decimal
from pathlib import Path

import httpx
from fastapi import FastAPI, HTTPException, Request
from fastapi.responses import JSONResponse
from pydantic import BaseModel, Field


logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s %(levelname)s %(message)s"
)
logger = logging.getLogger(__name__)

SHARD_MAP_FILE = Path(__file__).resolve().parent.parent / "gateway" / "shard_map.json"

with open(SHARD_MAP_FILE, encoding="utf-8") as file:
    SHARD_MAP = json.load(file)["shards"]

DATABASE_FILE = Path(
    os.getenv("COORDINATOR_DB_PATH", "/data/coordinator.db")
)

transaction_locks = {}


class TransferRequest(BaseModel):
    request_id: str | None = Field(default=None, min_length=8, max_length=128, pattern=r"^[A-Za-z0-9_-]+$")
    from_account: str = Field(pattern=r"^A\d{4}$")
    to_account: str = Field(pattern=r"^A\d{4}$")
    amount: Decimal = Field(
        gt=Decimal("0"),
        max_digits=18,
        decimal_places=2
    )


@contextmanager
def database():
    DATABASE_FILE.parent.mkdir(parents=True, exist_ok=True)

    connection = sqlite3.connect(str(DATABASE_FILE), timeout=30)
    connection.row_factory = sqlite3.Row
    connection.execute("PRAGMA busy_timeout=30000")
    connection.execute("PRAGMA synchronous=FULL")

    try:
        yield connection
        connection.commit()
    except Exception:
        connection.rollback()
        raise
    finally:
        connection.close()


def initialize_database():
    with database() as connection:
        connection.execute("PRAGMA journal_mode=WAL")

        connection.execute(
            """
            CREATE TABLE IF NOT EXISTS distributed_transactions (
                transaction_id TEXT PRIMARY KEY,
                from_account TEXT NOT NULL,
                to_account TEXT NOT NULL,
                amount TEXT NOT NULL,
                source_shard TEXT NOT NULL,
                destination_shard TEXT NOT NULL,
                state TEXT NOT NULL,
                decision TEXT,
                source_status TEXT NOT NULL DEFAULT 'NOT_SENT',
                destination_status TEXT NOT NULL DEFAULT 'NOT_SENT',
                error TEXT,
                created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
                updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
            )
            """
        )


def create_transaction(transaction_id, data, source_shard, destination_shard):
    with database() as connection:
        connection.execute(
            """
            INSERT INTO distributed_transactions (
                transaction_id, from_account, to_account, amount,
                source_shard, destination_shard, state
            )
            VALUES (?, ?, ?, ?, ?, ?, 'INITIATED')
            """,
            (
                transaction_id,
                data.from_account,
                data.to_account,
                str(data.amount),
                source_shard,
                destination_shard
            )
        )


def get_transaction(transaction_id):
    with database() as connection:
        row = connection.execute(
            """
            SELECT *
            FROM distributed_transactions
            WHERE transaction_id = ?
            """,
            (transaction_id,)
        ).fetchone()

        return dict(row) if row else None


def update_transaction(transaction_id, **values):
    allowed = {
        "state",
        "decision",
        "source_status",
        "destination_status",
        "error"
    }

    if not values or not set(values).issubset(allowed):
        raise ValueError("Invalid transaction update")

    assignments = [f"{column} = ?" for column in values]
    assignments.append("updated_at = CURRENT_TIMESTAMP")

    with database() as connection:
        connection.execute(
            f"""
            UPDATE distributed_transactions
            SET {", ".join(assignments)}
            WHERE transaction_id = ?
            """,
            list(values.values()) + [transaction_id]
        )


def unresolved_transactions():
    with database() as connection:
        rows = connection.execute(
            """
            SELECT transaction_id
            FROM distributed_transactions
            WHERE state <> 'COMPLETED'
            ORDER BY created_at
            """
        ).fetchall()

        return [row["transaction_id"] for row in rows]


def transaction_lock(transaction_id):
    if transaction_id not in transaction_locks:
        transaction_locks[transaction_id] = asyncio.Lock()

    return transaction_locks[transaction_id]


def resolve_shard(account_id):
    number = int(account_id[1:])

    for shard_id, config in SHARD_MAP.items():
        start = int(config["start_account"][1:])
        end = int(config["end_account"][1:])

        if start <= number <= end:
            return shard_id

    raise HTTPException(
        status_code=400,
        detail=f"Account {account_id} is not assigned to a shard"
    )


async def participant_request(client, shard_id, endpoint, body):
    last_error = "No healthy replica is available"

    for base_url in SHARD_MAP[shard_id]["replicas"]:
        try:
            health = await client.get(f"{base_url}/health")

            if health.status_code != 200:
                last_error = f"{base_url} is not healthy"
                continue

            response = await client.post(
                f"{base_url}{endpoint}",
                json=body
            )

            try:
                result = response.json()
            except ValueError:
                result = {"detail": response.text}

            if response.status_code >= 500:
                last_error = result.get(
                    "detail",
                    f"Server error at {base_url}"
                )
                continue

            return response.status_code, result

        except httpx.HTTPError as exc:
            last_error = str(exc)

    raise RuntimeError(last_error)


async def prepare_participant(
    client,
    shard_id,
    transaction_id,
    operation,
    account_id,
    amount
):
    return await participant_request(
        client,
        shard_id,
        "/transactions/prepare",
        {
            "transaction_id": transaction_id,
            "operation": operation,
            "account_id": account_id,
            "amount": amount
        }
    )


async def deliver_decision(client, transaction_id):
    record = get_transaction(transaction_id)

    if record is None or record["decision"] not in ("COMMIT", "ABORT"):
        return record

    if record["decision"] == "COMMIT":
        endpoint = "/transactions/commit"
        expected_status = "COMMITTED"
    else:
        endpoint = "/transactions/abort"
        expected_status = "ABORTED"

    participants = (
        ("source_shard", "source_status"),
        ("destination_shard", "destination_status")
    )

    for shard_column, status_column in participants:
        record = get_transaction(transaction_id)

        if record[status_column] == expected_status:
            continue

        try:
            code, result = await participant_request(
                client,
                record[shard_column],
                endpoint,
                {"transaction_id": transaction_id}
            )

            acknowledged = (
                code < 400
                and result.get("status") == expected_status
            )

            if record["decision"] == "ABORT" and code == 404:
                acknowledged = True

            if acknowledged:
                update_transaction(
                    transaction_id,
                    **{status_column: expected_status}
                )
            else:
                update_transaction(
                    transaction_id,
                    error=result.get(
                        "detail",
                        f"{record[shard_column]} has not acknowledged the decision"
                    )
                )

        except Exception as exc:
            logger.warning(
                "transaction_id=%s decision=%s shard=%s error=%s",
                transaction_id,
                record["decision"],
                record[shard_column],
                exc
            )

            update_transaction(transaction_id, error=str(exc))

    record = get_transaction(transaction_id)

    if (
        record["source_status"] == expected_status
        and record["destination_status"] == expected_status
    ):
        update_transaction(transaction_id, state="COMPLETED")

    return get_transaction(transaction_id)


async def recovery_loop(app):
    while True:
        await asyncio.sleep(4)

        for transaction_id in unresolved_transactions():
            lock = transaction_lock(transaction_id)
            if lock.locked():
                continue
            async with lock:
                record = get_transaction(transaction_id)

                if record is None or record["state"] == "COMPLETED":
                    continue

                if record["decision"] is None:
                    update_transaction(
                        transaction_id,
                        state="ABORT_DECIDED",
                        decision="ABORT",
                        error="Coordinator restarted before a commit decision was recorded"
                    )

                await deliver_decision(
                    app.state.client,
                    transaction_id
                )


def response_body(record):
    status = "PENDING"

    if record["state"] == "COMPLETED":
        status = (
            "COMMITTED"
            if record["decision"] == "COMMIT"
            else "ABORTED"
        )

    return {
        "status": status,
        "transaction_id": record["transaction_id"],
        "decision": record["decision"],
        "state": record["state"],
        "from_account": record["from_account"],
        "to_account": record["to_account"],
        "amount": record["amount"],
        "source_shard": record["source_shard"],
        "destination_shard": record["destination_shard"],
        "source_status": record["source_status"],
        "destination_status": record["destination_status"],
        "error": record["error"]
    }


@asynccontextmanager
async def lifespan(app):
    initialize_database()

    app.state.client = httpx.AsyncClient(
        timeout=httpx.Timeout(30.0, connect=5.0)
    )

    task = asyncio.create_task(recovery_loop(app))

    yield

    task.cancel()

    try:
        await task
    except asyncio.CancelledError:
        pass

    await app.state.client.aclose()


app = FastAPI(
    title="Banking Transaction Coordinator",
    version="1.0.0",
    lifespan=lifespan
)


@app.get("/health")
async def health():
    try:
        with database() as connection:
            connection.execute("SELECT 1").fetchone()

        return {
            "status": "healthy",
            "service": "coordinator"
        }

    except Exception:
        logger.exception("Coordinator storage check failed")

        raise HTTPException(
            status_code=503,
            detail="Coordinator storage unavailable"
        )


@app.post("/transactions/transfer")
async def cross_shard_transfer(data: TransferRequest, request: Request):
    if data.from_account == data.to_account:
        raise HTTPException(
            status_code=400,
            detail="Source and destination accounts must differ"
        )

    source_shard = resolve_shard(data.from_account)
    destination_shard = resolve_shard(data.to_account)

    if source_shard == destination_shard:
        raise HTTPException(
            status_code=400,
            detail="The Coordinator only handles cross-shard transfers"
        )

    transaction_id = (
        f"tx_{uuid.uuid5(uuid.NAMESPACE_URL, data.request_id).hex}"
        if data.request_id else f"tx_{uuid.uuid4().hex}"
    )

    async with transaction_lock(transaction_id):
        existing = get_transaction(transaction_id)
        if existing is not None:
            if (
                existing["from_account"] != data.from_account
                or existing["to_account"] != data.to_account
                or Decimal(existing["amount"]) != data.amount
            ):
                raise HTTPException(status_code=409, detail="Request ID belongs to different parameters")
            result = response_body(existing)
            if existing["state"] != "COMPLETED":
                return JSONResponse(status_code=202, content=result)
            if existing["decision"] == "ABORT":
                return JSONResponse(status_code=409, content=result)
            return {**result, "status": "success", "operation": "cross_shard_transfer"}

        create_transaction(transaction_id, data, source_shard, destination_shard)
        update_transaction(transaction_id, state="PREPARING")


        prepare_plan = [
            ("source", source_shard, "DEBIT", data.from_account),
            ("destination", destination_shard, "CREDIT", data.to_account)
        ]
        prepare_plan.sort(key=lambda item: item[3])

        logger.info(
            "transaction_id=%s prepare_account_order=%s",
            transaction_id,
            " -> ".join(item[3] for item in prepare_plan)
        )

        prepare_results = {}


        for role, shard_id, operation, account_id in prepare_plan:
            try:
                prepare_results[role] = await prepare_participant(
                    request.app.state.client,
                    shard_id,
                    transaction_id,
                    operation,
                    account_id,
                    str(data.amount)
                )
            except Exception as exc:
                prepare_results[role] = exc

        source_result = prepare_results["source"]
        destination_result = prepare_results["destination"]

        source_prepared = (
            not isinstance(source_result, Exception)
            and source_result[0] < 400
            and source_result[1].get("status") == "PREPARED"
        )

        destination_prepared = (
            not isinstance(destination_result, Exception)
            and destination_result[0] < 400
            and destination_result[1].get("status") == "PREPARED"
        )

        update_transaction(
            transaction_id,
            source_status=(
                "PREPARED" if source_prepared else "PREPARE_FAILED"
            ),
            destination_status=(
                "PREPARED" if destination_prepared else "PREPARE_FAILED"
            )
        )

        if source_prepared and destination_prepared:
            update_transaction(
                transaction_id,
                state="PREPARED"
            )

            update_transaction(
                transaction_id,
                state="COMMIT_DECIDED",
                decision="COMMIT"
            )


            test_pause_seconds = float(
                os.getenv(
                    "COORDINATOR_TEST_PAUSE_AFTER_COMMIT_DECISION_SECONDS",
                    "0"
                )
            )

            if test_pause_seconds > 0:
                logger.warning(
                    "TEST_FAILPOINT transaction_id=%s pause_seconds=%s",
                    transaction_id,
                    test_pause_seconds
                )
                await asyncio.sleep(test_pause_seconds)

        else:
            errors = []

            for result in (source_result, destination_result):
                if isinstance(result, Exception):
                    errors.append(str(result))
                elif result[0] >= 400:
                    errors.append(
                        result[1].get(
                            "detail",
                            "Participant rejected PREPARE"
                        )
                    )

            update_transaction(
                transaction_id,
                state="ABORT_DECIDED",
                decision="ABORT",
                error="; ".join(errors) or "A participant did not vote PREPARED"
            )

        record = await deliver_decision(
            request.app.state.client,
            transaction_id
        )

    result = response_body(record)

    if record["state"] != "COMPLETED":
        return JSONResponse(
            status_code=202,
            content=result
        )

    if record["decision"] == "ABORT":
        return JSONResponse(
            status_code=409,
            content=result
        )

    return {
        **result,
        "status": "success",
        "operation": "cross_shard_transfer"
    }


@app.get("/transactions/{transaction_id}")
async def transaction_status(transaction_id: str):
    record = get_transaction(transaction_id)

    if record is None:
        raise HTTPException(
            status_code=404,
            detail="Transaction not found"
        )

    return response_body(record)
