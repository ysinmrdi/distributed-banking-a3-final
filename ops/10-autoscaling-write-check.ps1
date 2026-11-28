$ErrorActionPreference = 'Stop'

function Kube([string[]]$Arguments) {
    $output = & minikube -p banking-a3 kubectl -- @Arguments
    if ($LASTEXITCODE -ne 0) { throw "Kubernetes command failed: $($Arguments -join ' ')" }
    return $output
}

$role = (Kube @('get','service','shard-a-db','-n','banking','-o','jsonpath={.spec.selector.role}') | Out-String).Trim()
if ($role -eq 'primary') { $primaryPod = 'shard-a-primary-0' }
elseif ($role -eq 'standby') { $primaryPod = 'shard-a-standby-0' }
else { throw "Unknown Shard A database role: $role" }

function Read-Balance {
    $value = (Kube @('exec','-n','banking',$primaryPod,'--','psql','-U','bankuser','-d','shard_a_db','-t','-A','-c',"SELECT balance FROM accounts WHERE account_id='A0500';") | Out-String).Trim()
    return [decimal]::Parse($value, [Globalization.CultureInfo]::InvariantCulture)
}

$before = Read-Balance
Write-Host "Active primary: $primaryPod"
Write-Host "Balance before: $before"

$readLoad = @'
from concurrent.futures import ThreadPoolExecutor
import httpx, time
url = 'http://127.0.0.1:8000/balance/A0500'
end = time.monotonic() + 155

def worker(_):
    ok = failed = 0
    with httpx.Client(timeout=10.0) as client:
        while time.monotonic() < end:
            try:
                response = client.get(url)
                if response.status_code == 200: ok += 1
                else: failed += 1
            except Exception:
                failed += 1
            time.sleep(0.02)
    return ok, failed

with ThreadPoolExecutor(max_workers=8) as pool:
    results = list(pool.map(worker, range(8)))
print('GET successful:', sum(x[0] for x in results))
print('GET failed:', sum(x[1] for x in results))
'@

$writeLoad = @'
from concurrent.futures import ThreadPoolExecutor
from collections import Counter
import uuid, httpx

base = 'http://127.0.0.1:8000'
operations = ['deposit'] * 20 + ['withdraw'] * 20

def run(op):
    data = {'request_id':'a3scale-' + uuid.uuid4().hex, 'account_id':'A0500', 'amount':'1.00'}
    try:
        response = httpx.post(base + '/' + op, json=data, timeout=90.0)
        body = response.json()
        return response.status_code, body.get('replica', '?'), body
    except Exception as exc:
        return 0, '?', {'error': str(exc)}

with ThreadPoolExecutor(max_workers=6) as pool:
    result = list(pool.map(run, operations))
failed = [x for x in result if x[0] != 200]
print('Write requests successful:', len(result)-len(failed), '/', len(result))
print('Write replica distribution:', dict(Counter(x[1] for x in result if x[0] == 200)))
if failed:
    print('Write failures:', failed[:3])
    raise SystemExit(1)
'@

Write-Host 'Starting read workload; waiting for HPA to reach 3 ready Bank A replicas...'
$job = Start-Job -ArgumentList $readLoad -ScriptBlock {
    param([string]$code)
    $code | & minikube -p banking-a3 kubectl -- exec -i -n banking deployment/gateway -- python -
    if ($LASTEXITCODE -ne 0) { throw 'Read workload failed' }
}
$scaled = $false
try {
    for ($i = 0; $i -lt 19; $i++) {
        Start-Sleep -Seconds 8
        $replicas = (Kube @('get','deployment','bank-a','-n','banking','-o','jsonpath={.status.replicas}') | Out-String).Trim()
        $ready = (Kube @('get','deployment','bank-a','-n','banking','-o','jsonpath={.status.readyReplicas}') | Out-String).Trim()
        $cpu = (Kube @('get','hpa','bank-a-hpa','-n','banking','-o','jsonpath={.status.currentMetrics[0].resource.current.averageUtilization}') | Out-String).Trim()
        Write-Host "HPA: cpu=${cpu}% replicas=$replicas ready=$ready"
        if ([int]$replicas -ge 3 -and [int]$ready -ge 3) { $scaled = $true; break }
        if ($job.State -ne 'Running') { break }
    }
    if (-not $scaled) { throw 'HPA did not reach 3 ready replicas during load' }
    Write-Host 'Executing 20 deposits and 20 withdrawals while read traffic is active...'
    $writeLoad | & minikube -p banking-a3 kubectl -- exec -i -n banking deployment/gateway -- python -
    if ($LASTEXITCODE -ne 0) { throw 'Concurrent writes failed: inspect DB before retrying' }
    Wait-Job $job | Out-Null
    Receive-Job $job
    if ($job.State -ne 'Completed') { throw 'Read workload job did not complete successfully' }
} finally {
    if ($job.State -eq 'Running') { Stop-Job $job }
    Remove-Job $job -Force
}

$after = Read-Balance
Write-Host "Balance after: $after"
if ($before -ne $after) { throw "Balance mismatch: before=$before after=$after" }
Write-Host 'PASS: HPA scaled out; 40 concurrent banking writes succeeded during traffic; PostgreSQL balance conserved.' -ForegroundColor Green
