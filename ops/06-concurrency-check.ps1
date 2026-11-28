$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/cluster.ps1')

function Get-DbBalance {
    $primary = Get-BankingPrimaryPod -Shard a
    $value = & minikube -p banking-a3 kubectl -- exec -n banking $primary -- psql -U bankuser -d shard_a_db -t -A -c "SELECT balance FROM accounts WHERE account_id='A0500';"
    if ($LASTEXITCODE -ne 0) { throw 'Could not read primary database' }
    return [decimal]::Parse(($value | Out-String).Trim(), [Globalization.CultureInfo]::InvariantCulture)
}

$before = Get-DbBalance
Write-Host "Primary DB balance before: $before"

$test = @'
from concurrent.futures import ThreadPoolExecutor
from collections import Counter
import uuid
import httpx

BASE = 'http://127.0.0.1:8000'
COUNT = 20

def send(operation):
    payload = {
        'request_id': 'a3con-' + uuid.uuid4().hex,
        'account_id': 'A0500',
        'amount': '1.00',
    }
    try:
        response = httpx.post(BASE + '/' + operation, json=payload, timeout=90.0)
        data = response.json()
        return operation, response.status_code, data.get('replica', '?'), data
    except Exception as exc:
        return operation, 0, '?', {'error': str(exc)}

operations = ['deposit'] * COUNT + ['withdraw'] * COUNT
with ThreadPoolExecutor(max_workers=6) as pool:
    results = list(pool.map(send, operations))

passed = [row for row in results if row[1] == 200]
failed = [row for row in results if row[1] != 200]
replicas = Counter(row[2] for row in passed)
print('Successful operations:', len(passed), '/', len(operations))
print('Replica distribution:', dict(replicas))
if failed:
    print('Failures:', failed[:5])
    raise SystemExit(1)
if len(replicas) < 2:
    raise SystemExit('Test did not reach both replicas')
print('Concurrent requests: PASS')
'@

$test | & minikube -p banking-a3 kubectl -- exec -i -n banking deployment/gateway -- python -
if ($LASTEXITCODE -ne 0) { throw 'Concurrent request test failed; inspect balances before retrying' }

$after = Get-DbBalance
Write-Host "Primary DB balance after: $after"
if ($after -ne $before) { throw "Incorrect database balance: before=$before after=$after" }
Write-Host 'PASS: 20 concurrent deposits and 20 concurrent withdrawals; primary DB balance unchanged.' -ForegroundColor Green
