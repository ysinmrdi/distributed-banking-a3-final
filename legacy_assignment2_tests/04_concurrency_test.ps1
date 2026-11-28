$ErrorActionPreference = "Stop"

$code = @"
from concurrent.futures import ThreadPoolExecutor
from decimal import Decimal
import httpx

account = "A0500"
replicas = {
    "A1": "http://bank-a1:8000",
    "A2": "http://bank-a2:8000"
}

def balance(replica):
    r = httpx.get(f"{replicas[replica]}/balance/{account}", timeout=15)
    r.raise_for_status()
    return Decimal(str(r.json()["balance"]))

def send(task):
    replica, operation = task
    try:
        r = httpx.post(
            f"{replicas[replica]}/{operation}",
            json={"account_id": account, "amount": 1},
            timeout=20
        )
        return replica, r.status_code
    except Exception:
        return replica, 0

def run(operation):
    tasks = [
        ("A1" if i % 2 == 0 else "A2", operation)
        for i in range(20)
    ]

    with ThreadPoolExecutor(max_workers=20) as pool:
        results = list(pool.map(send, tasks))

    success = sum(status == 200 for _, status in results)
    a1 = sum(replica == "A1" and status == 200 for replica, status in results)
    a2 = sum(replica == "A2" and status == 200 for replica, status in results)

    print(f"{operation.capitalize()}: {success}/20")
    print(f"A1: {a1}, A2: {a2}")

    if success != 20 or a1 != 10 or a2 != 10:
        raise RuntimeError(f"{operation} failed: {results}")

initial = balance("A1")
print("Initial balance:", initial)

run("deposit")

after_deposit = balance("A2")
print("After deposits:", after_deposit)

if after_deposit != initial + 20:
    raise RuntimeError("Deposit balance mismatch")

run("withdraw")

final = balance("A1")
print("Final balance:", final)

if final != initial:
    raise RuntimeError("Final balance mismatch")

print("Concurrency: PASS")
"@

$code | docker compose exec -T gateway python -

if ($LASTEXITCODE -ne 0) {
    throw "Concurrency test failed"
}
