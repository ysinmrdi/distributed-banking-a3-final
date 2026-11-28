import os
import json
import re
import logging
from contextlib import contextmanager
from decimal import Decimal

import psycopg2
from psycopg2 import sql
from fastapi import FastAPI, HTTPException
from pydantic import BaseModel, Field



SHARD_ID = os.getenv("SHARD_ID", "A").upper()
REPLICA_ID = os.getenv("REPLICA_ID", os.getenv("HOSTNAME", f"{SHARD_ID}-LOCAL"))

DATABASE_URLS = {
    "A": "postgresql://bankuser:bankpass_dev@shard-a-db:5432/shard_a_db",
    "B": "postgresql://bankuser:bankpass_dev@shard-b-db:5432/shard_b_db",
}

DATABASE_URL = os.getenv(
    "DATABASE_URL",
    DATABASE_URLS.get(SHARD_ID)
)

if SHARD_ID not in ("A", "B"):
    raise RuntimeError("SHARD_ID must be A or B")



logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s %(levelname)s %(message)s"
)

logger = logging.getLogger(__name__)




app = FastAPI(
    title=f"Banking Shard {SHARD_ID}",
    version="1.0.0"
)




@contextmanager
def get_connection():
    connection = psycopg2.connect(
        DATABASE_URL,
        connect_timeout=5
    )

    try:
        yield connection
        connection.commit()

    except Exception:
        connection.rollback()
        raise

    finally:
        connection.close()




def validate_account(account_id: str):

    if not re.fullmatch(r"A\d{4}", account_id):
        raise HTTPException(
            status_code=400,
            detail="Invalid account number"
        )

    number = int(account_id[1:])

    if SHARD_ID == "A":
        valid = 1 <= number <= 1000
    else:
        valid = 1001 <= number <= 2000

    if not valid:
        raise HTTPException(
            status_code=400,
            detail=f"Account does not belong to Shard {SHARD_ID}"
        )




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




@app.get("/live")
def live():
    return {"status": "alive", "service": "banking", "shard": SHARD_ID}


@app.get("/ready")
def ready():
    return health()


@app.get("/health")
def health():

    try:
        with get_connection() as connection:
            with connection.cursor() as cursor:
                cursor.execute("SELECT 1")
                cursor.fetchone()

        return {
            "status": "healthy",
            "shard": SHARD_ID,
            "replica": REPLICA_ID
        }

    except Exception:
        logger.exception("Database health check failed")

        raise HTTPException(
            status_code=503,
            detail="Database unavailable"
        )



@app.get("/balance/{account_id}")
def get_balance(account_id: str):

    validate_account(account_id)

    with get_connection() as connection:
        with connection.cursor() as cursor:

            cursor.execute(
                """
                SELECT balance
                FROM accounts
                WHERE account_id = %s
                """,
                (account_id,)
            )

            row = cursor.fetchone()

    if row is None:
        raise HTTPException(
            status_code=404,
            detail="Account not found"
        )

    balance = row[0]

    logger.info(
        "operation=balance account=%s shard=%s replica=%s",
        account_id,
        SHARD_ID,
        REPLICA_ID
    )

    return {
        "status": "success",
        "account_id": account_id,
        "balance": f"{balance:.2f}",
        "shard": SHARD_ID,
        "replica": REPLICA_ID
    }




def reserve_request(cursor, request_id, fingerprint):
    if request_id is None:
        return None
    cursor.execute(
        "INSERT INTO request_results(request_id, fingerprint) VALUES (%s, %s) "
        "ON CONFLICT(request_id) DO NOTHING",
        (request_id, fingerprint)
    )
    cursor.execute(
        "SELECT fingerprint, response FROM request_results WHERE request_id = %s FOR UPDATE",
        (request_id,)
    )
    row = cursor.fetchone()
    if row[0] != fingerprint:
        raise HTTPException(status_code=409, detail="Request ID belongs to different parameters")
    return row[1]


def finish_request(cursor, request_id, response):
    if request_id is not None:
        cursor.execute(
            "UPDATE request_results SET response = %s::jsonb WHERE request_id = %s",
            (json.dumps(response), request_id)
        )


@app.post("/deposit")
def deposit(data: MoneyRequest):
    validate_account(data.account_id)
    with get_connection() as connection:
        with connection.cursor() as cursor:
            cached = reserve_request(cursor, data.request_id, f"deposit:{data.account_id}:{data.amount}")
            if cached is not None:
                return cached
            cursor.execute(
                "UPDATE accounts SET balance = balance + %s WHERE account_id = %s RETURNING balance",
                (data.amount, data.account_id)
            )
            row = cursor.fetchone()
            if row is None:
                raise HTTPException(status_code=404, detail="Account not found")
            result = {
                "status": "success", "operation": "deposit", "account_id": data.account_id,
                "amount": str(data.amount), "balance": f"{row[0]:.2f}",
                "shard": SHARD_ID, "replica": REPLICA_ID, "request_id": data.request_id
            }
            finish_request(cursor, data.request_id, result)
    logger.info("operation=deposit shard=%s replica=%s account=%s request_id=%s", SHARD_ID, REPLICA_ID, data.account_id, data.request_id)
    return result


@app.post("/withdraw")
def withdraw(data: MoneyRequest):
    validate_account(data.account_id)
    with get_connection() as connection:
        with connection.cursor() as cursor:
            cached = reserve_request(cursor, data.request_id, f"withdraw:{data.account_id}:{data.amount}")
            if cached is not None:
                return cached
            cursor.execute(
                "UPDATE accounts SET balance = balance - %s WHERE account_id = %s AND balance >= %s RETURNING balance",
                (data.amount, data.account_id, data.amount)
            )
            row = cursor.fetchone()
            if row is None:
                cursor.execute("SELECT 1 FROM accounts WHERE account_id = %s", (data.account_id,))
                if cursor.fetchone() is None:
                    raise HTTPException(status_code=404, detail="Account not found")
                raise HTTPException(status_code=409, detail="Insufficient funds")
            result = {
                "status": "success", "operation": "withdraw", "account_id": data.account_id,
                "amount": str(data.amount), "balance": f"{row[0]:.2f}",
                "shard": SHARD_ID, "replica": REPLICA_ID, "request_id": data.request_id
            }
            finish_request(cursor, data.request_id, result)
    logger.info("operation=withdraw shard=%s replica=%s account=%s request_id=%s", SHARD_ID, REPLICA_ID, data.account_id, data.request_id)
    return result


@app.post("/transfer")
def transfer(data: TransferRequest):
    validate_account(data.from_account)
    validate_account(data.to_account)
    if data.from_account == data.to_account:
        raise HTTPException(status_code=400, detail="Source and destination accounts must differ")
    fingerprint = f"transfer:{data.from_account}:{data.to_account}:{data.amount}"
    with get_connection() as connection:
        with connection.cursor() as cursor:
            cached = reserve_request(cursor, data.request_id, fingerprint)
            if cached is not None:
                return cached
            cursor.execute(
                "SELECT account_id, balance FROM accounts WHERE account_id IN (%s, %s) ORDER BY account_id FOR UPDATE",
                (data.from_account, data.to_account)
            )
            rows = cursor.fetchall()
            if len(rows) != 2:
                raise HTTPException(status_code=404, detail="Account not found")
            balances = dict(rows)
            if balances[data.from_account] < data.amount:
                raise HTTPException(status_code=409, detail="Insufficient funds")
            cursor.execute(
                "UPDATE accounts SET balance = balance - %s WHERE account_id = %s RETURNING balance",
                (data.amount, data.from_account)
            )
            sender = cursor.fetchone()[0]
            cursor.execute(
                "UPDATE accounts SET balance = balance + %s WHERE account_id = %s RETURNING balance",
                (data.amount, data.to_account)
            )
            receiver = cursor.fetchone()[0]
            result = {
                "status": "success", "operation": "same_shard_transfer",
                "from_account": data.from_account, "to_account": data.to_account,
                "amount": str(data.amount), "sender_balance": f"{sender:.2f}",
                "receiver_balance": f"{receiver:.2f}", "shard": SHARD_ID,
                "replica": REPLICA_ID, "request_id": data.request_id
            }
            finish_request(cursor, data.request_id, result)
    logger.info("operation=same_shard_transfer shard=%s replica=%s request_id=%s", SHARD_ID, REPLICA_ID, data.request_id)
    return result


class PrepareTransactionRequest(BaseModel):
    transaction_id: str = Field(pattern=r"^[A-Za-z0-9_-]{1,64}$")
    operation: str = Field(pattern=r"^(DEBIT|CREDIT)$")
    account_id: str = Field(pattern=r"^A\d{4}$")
    amount: Decimal = Field(
        gt=Decimal("0"),
        max_digits=18,
        decimal_places=2
    )


class TransactionDecisionRequest(BaseModel):
    transaction_id: str = Field(pattern=r"^[A-Za-z0-9_-]{1,64}$")


def transaction_gid(transaction_id: str) -> str:
    return f"bank_{SHARD_ID}_{transaction_id}"


@contextmanager
def transaction_lock(transaction_id: str):
    connection = psycopg2.connect(
        DATABASE_URL,
        connect_timeout=5
    )
    connection.autocommit = True
    locked = False

    try:
        with connection.cursor() as cursor:
            cursor.execute(
                "SELECT pg_advisory_lock(hashtextextended(%s, 0))",
                (transaction_id,)
            )
        locked = True
        yield

    finally:
        if locked:
            try:
                with connection.cursor() as cursor:
                    cursor.execute(
                        "SELECT pg_advisory_unlock(hashtextextended(%s, 0))",
                        (transaction_id,)
                    )
            finally:
                connection.close()
        else:
            connection.close()


def get_participant_record(transaction_id: str):
    with get_connection() as connection:
        with connection.cursor() as cursor:
            cursor.execute(
                """
                SELECT gid, operation, account_id, amount, status
                FROM participant_transactions
                WHERE transaction_id = %s
                """,
                (transaction_id,)
            )
            return cursor.fetchone()


def prepared_transaction_exists(gid: str) -> bool:
    with get_connection() as connection:
        with connection.cursor() as cursor:
            cursor.execute(
                """
                SELECT 1
                FROM pg_prepared_xacts
                WHERE gid = %s
                  AND database = current_database()
                """,
                (gid,)
            )
            return cursor.fetchone() is not None


def ensure_participant_record(data: PrepareTransactionRequest, gid: str):
    with get_connection() as connection:
        with connection.cursor() as cursor:
            cursor.execute(
                """
                INSERT INTO participant_transactions (
                    transaction_id, gid, operation, account_id, amount, status
                )
                VALUES (%s, %s, %s, %s, %s, 'PREPARING')
                ON CONFLICT (transaction_id) DO NOTHING
                """,
                (
                    data.transaction_id,
                    gid,
                    data.operation,
                    data.account_id,
                    data.amount
                )
            )

            cursor.execute(
                """
                SELECT gid, operation, account_id, amount, status
                FROM participant_transactions
                WHERE transaction_id = %s
                """,
                (data.transaction_id,)
            )
            record = cursor.fetchone()

    if record is None:
        raise HTTPException(
            status_code=409,
            detail="Transaction ID or GID is already in use"
        )

    same_request = (
        record[0] == gid
        and record[1] == data.operation
        and record[2] == data.account_id
        and record[3] == data.amount
    )

    if not same_request:
        raise HTTPException(
            status_code=409,
            detail="Transaction ID is already used with different transaction data"
        )

    return record


def set_participant_status(
    transaction_id: str,
    gid: str,
    new_status: str,
    expected_statuses: list[str]
):
    with get_connection() as connection:
        with connection.cursor() as cursor:
            cursor.execute(
                """
                UPDATE participant_transactions
                SET status = %s,
                    updated_at = CURRENT_TIMESTAMP
                WHERE transaction_id = %s
                  AND gid = %s
                  AND status = ANY(%s)
                RETURNING status
                """,
                (
                    new_status,
                    transaction_id,
                    gid,
                    expected_statuses
                )
            )
            updated = cursor.fetchone()

            if updated is not None:
                return

            cursor.execute(
                """
                SELECT status
                FROM participant_transactions
                WHERE transaction_id = %s
                  AND gid = %s
                """,
                (transaction_id, gid)
            )
            current = cursor.fetchone()

    if current is None or current[0] != new_status:
        raise HTTPException(
            status_code=409,
            detail="Participant transaction has a conflicting state"
        )


def prepare_account_change(data: PrepareTransactionRequest, gid: str):
    connection = psycopg2.connect(
        DATABASE_URL,
        connect_timeout=5
    )

    try:
        with connection.cursor() as cursor:
            if data.operation == "DEBIT":
                cursor.execute(
                    """
                    UPDATE accounts
                    SET balance = balance - %s
                    WHERE account_id = %s
                      AND balance >= %s
                    RETURNING balance
                    """,
                    (data.amount, data.account_id, data.amount)
                )
            else:
                cursor.execute(
                    """
                    UPDATE accounts
                    SET balance = balance + %s
                    WHERE account_id = %s
                    RETURNING balance
                    """,
                    (data.amount, data.account_id)
                )

            row = cursor.fetchone()

            if row is None:
                cursor.execute(
                    "SELECT 1 FROM accounts WHERE account_id = %s",
                    (data.account_id,)
                )
                account_exists = cursor.fetchone()

                if account_exists is None:
                    raise HTTPException(
                        status_code=404,
                        detail="Account not found"
                    )

                raise HTTPException(
                    status_code=409,
                    detail="Insufficient funds"
                )

            cursor.execute(
                sql.SQL("PREPARE TRANSACTION {}").format(sql.Literal(gid))
            )

    except Exception:
        connection.rollback()
        raise

    finally:
        connection.close()



def execute_prepared_decision(command: str, gid: str):
    if command not in ("COMMIT", "ROLLBACK"):
        raise ValueError("Unsupported prepared transaction command")

    connection = psycopg2.connect(
        DATABASE_URL,
        connect_timeout=5
    )
    connection.autocommit = True

    try:
        with connection.cursor() as cursor:
            statement = sql.SQL("{} PREPARED {}").format(
                sql.SQL(command),
                sql.Literal(gid)
            )
            cursor.execute(statement)

    finally:
        connection.close()



def participant_response(status: str, transaction_id: str):
    return {
        "status": status,
        "transaction_id": transaction_id,
        "shard": SHARD_ID,
        "replica": REPLICA_ID
    }


@app.post("/transactions/prepare")
def prepare_transaction(data: PrepareTransactionRequest):
    validate_account(data.account_id)
    gid = transaction_gid(data.transaction_id)

    with transaction_lock(data.transaction_id):
        record = ensure_participant_record(data, gid)
        current_status = record[4]

        if current_status == "PREPARED":
            if prepared_transaction_exists(gid):
                return {
                    **participant_response("PREPARED", data.transaction_id),
                    "gid": gid
                }

            raise HTTPException(
                status_code=409,
                detail="Prepared transaction is missing from the database"
            )

        if current_status == "PREPARING":
            if prepared_transaction_exists(gid):
                set_participant_status(
                    data.transaction_id,
                    gid,
                    "PREPARED",
                    ["PREPARING"]
                )
            else:
                try:
                    prepare_account_change(data, gid)
                except HTTPException:
                    if prepared_transaction_exists(gid):
                        set_participant_status(
                            data.transaction_id,
                            gid,
                            "PREPARED",
                            ["PREPARING"]
                        )
                    else:
                        set_participant_status(
                            data.transaction_id,
                            gid,
                            "ABORTED",
                            ["PREPARING"]
                        )
                        raise
                except Exception:
                    if prepared_transaction_exists(gid):
                        set_participant_status(
                            data.transaction_id,
                            gid,
                            "PREPARED",
                            ["PREPARING"]
                        )
                    else:
                        raise
                else:
                    set_participant_status(
                        data.transaction_id,
                        gid,
                        "PREPARED",
                        ["PREPARING"]
                    )

            return {
                **participant_response("PREPARED", data.transaction_id),
                "gid": gid
            }

        raise HTTPException(
            status_code=409,
            detail=f"Transaction cannot be prepared from state {current_status}"
        )


@app.post("/transactions/commit")
def commit_transaction(data: TransactionDecisionRequest):
    with transaction_lock(data.transaction_id):
        record = get_participant_record(data.transaction_id)

        if record is None:
            raise HTTPException(
                status_code=404,
                detail="Prepared participant transaction not found"
            )

        gid, operation, account_id, amount, current_status = record

        if current_status == "COMMITTED":
            return participant_response("COMMITTED", data.transaction_id)

        if current_status in ("ABORTING", "ABORTED"):
            raise HTTPException(
                status_code=409,
                detail="An abort decision has already been recorded"
            )

        if current_status == "PREPARING":
            if not prepared_transaction_exists(gid):
                raise HTTPException(
                    status_code=409,
                    detail="Transaction has not reached the prepared state"
                )

            set_participant_status(
                data.transaction_id,
                gid,
                "PREPARED",
                ["PREPARING"]
            )
            current_status = "PREPARED"

        if current_status == "PREPARED":
            if not prepared_transaction_exists(gid):
                raise HTTPException(
                    status_code=409,
                    detail="Prepared transaction is missing from the database"
                )

            set_participant_status(
                data.transaction_id,
                gid,
                "COMMITTING",
                ["PREPARED"]
            )
            current_status = "COMMITTING"

        if current_status != "COMMITTING":
            raise HTTPException(
                status_code=409,
                detail=f"Transaction cannot be committed from state {current_status}"
            )

        if prepared_transaction_exists(gid):
            execute_prepared_decision("COMMIT", gid)

        set_participant_status(
            data.transaction_id,
            gid,
            "COMMITTED",
            ["COMMITTING"]
        )

    logger.info(
        "operation=transaction_commit transaction_id=%s shard=%s replica=%s",
        data.transaction_id,
        SHARD_ID,
        REPLICA_ID
    )

    return participant_response("COMMITTED", data.transaction_id)


@app.post("/transactions/abort")
def abort_transaction(data: TransactionDecisionRequest):
    with transaction_lock(data.transaction_id):
        record = get_participant_record(data.transaction_id)

        if record is None:
            raise HTTPException(
                status_code=404,
                detail="Participant transaction not found"
            )

        gid, operation, account_id, amount, current_status = record

        if current_status == "ABORTED":
            return participant_response("ABORTED", data.transaction_id)

        if current_status in ("COMMITTING", "COMMITTED"):
            raise HTTPException(
                status_code=409,
                detail="A commit decision has already been recorded"
            )

        if current_status in ("PREPARING", "PREPARED"):
            set_participant_status(
                data.transaction_id,
                gid,
                "ABORTING",
                [current_status]
            )
            current_status = "ABORTING"

        if current_status != "ABORTING":
            raise HTTPException(
                status_code=409,
                detail=f"Transaction cannot be aborted from state {current_status}"
            )

        if prepared_transaction_exists(gid):
            execute_prepared_decision("ROLLBACK", gid)

        set_participant_status(
            data.transaction_id,
            gid,
            "ABORTED",
            ["ABORTING"]
        )

    logger.info(
        "operation=transaction_abort transaction_id=%s shard=%s replica=%s",
        data.transaction_id,
        SHARD_ID,
        REPLICA_ID
    )

    return participant_response("ABORTED", data.transaction_id)
