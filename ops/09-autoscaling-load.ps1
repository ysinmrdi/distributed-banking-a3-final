$ErrorActionPreference = 'Stop'

function Kube([string[]]$Arguments) {
    $output = & minikube -p banking-a3 kubectl -- @Arguments
    if ($LASTEXITCODE -ne 0) { throw "Kubernetes command failed: $($Arguments -join ' ')" }
    return $output
}

$role = (Kube @('get','service','shard-a-db','-n','banking','-o','jsonpath={.spec.selector.role}') | Out-String).Trim()
if ($role -eq 'primary') { $primaryPod = 'shard-a-primary-0' }
elseif ($role -eq 'standby') { $primaryPod = 'shard-a-standby-0' }
else { throw "Unknown Shard A primary role: $role" }

function Read-Balance([string]$pod) {
    $value = (Kube @('exec','-n','banking',$pod,'--','psql','-U','bankuser','-d','shard_a_db','-t','-A','-c',"SELECT balance FROM accounts WHERE account_id='A0500';") | Out-String).Trim()
    return [decimal]::Parse($value, [Globalization.CultureInfo]::InvariantCulture)
}

$before = Read-Balance $primaryPod
Write-Host "Active Shard A primary: $primaryPod"
Write-Host "Database balance before: $before"
Write-Host 'Starting a read workload through the Gateway...'

$program = @'
import concurrent.futures
import time
import httpx

url = 'http://127.0.0.1:8000/balance/A0500'
end = time.monotonic() + 160

def worker(_):
    ok = failed = 0
    with httpx.Client(timeout=8.0) as client:
        while time.monotonic() < end:
            try:
                response = client.get(url)
                if response.status_code == 200:
                    ok += 1
                else:
                    failed += 1
            except Exception:
                failed += 1
            time.sleep(0.02)
    return ok, failed

with concurrent.futures.ThreadPoolExecutor(max_workers=8) as executor:
    results = list(executor.map(worker, range(8)))
print('Load: successful GET requests =', sum(x[0] for x in results))
print('Load: unsuccessful requests =', sum(x[1] for x in results))
'@

$job = Start-Job -ArgumentList $program -ScriptBlock {
    param([string]$python)
    $python | & minikube -p banking-a3 kubectl -- exec -i -n banking deployment/gateway -- python -
    if ($LASTEXITCODE -ne 0) { throw 'Load generator failed' }
}

$scaled = $false
try {
    for ($i = 0; $i -lt 18; $i++) {
        Start-Sleep -Seconds 10
        $current = (Kube @('get','hpa','bank-a-hpa','-n','banking','-o','jsonpath={.status.currentReplicas}') | Out-String).Trim()
        $ready = (Kube @('get','deployment','bank-a','-n','banking','-o','jsonpath={.status.readyReplicas}') | Out-String).Trim()
        $target = (Kube @('get','hpa','bank-a-hpa','-n','banking','-o','jsonpath={.status.currentMetrics[0].resource.current.averageUtilization}') | Out-String).Trim()
        Write-Host "HPA: CPU=${target}% replicas=$current ready=$ready"
        if ([int]$current -ge 3 -and [int]$ready -ge 3) { $scaled = $true }
        if ($job.State -ne 'Running') { break }
    }
    Wait-Job $job | Out-Null
    Receive-Job $job
    if ($job.State -ne 'Completed') { throw 'Load generator job failed' }
} finally {
    if ($job.State -eq 'Running') { Stop-Job $job }
    Remove-Job $job -Force
}

$after = Read-Balance $primaryPod
Write-Host "Database balance after: $after"
if ($after -ne $before) { throw "Unexpected balance change: before=$before after=$after" }
if (-not $scaled) { throw 'HPA did not reach 3 ready Bank A replicas during this workload' }
Write-Host 'PASS: HPA increased Bank A from 2 to 3 ready replicas under real Gateway traffic; database balance unchanged.' -ForegroundColor Green
