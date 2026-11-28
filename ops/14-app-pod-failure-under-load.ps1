$ErrorActionPreference = 'Stop'

function Kube([string[]]$Arguments) {
    $output = & minikube -p banking-a3 kubectl -- @Arguments
    if ($LASTEXITCODE -ne 0) { throw "kubectl failed: $($Arguments -join ' ')" }
    return $output
}
function Db-Value([string]$Pod, [string]$Sql) {
    return (Kube @('exec','-n','banking',$Pod,'--','psql','-U','bankuser','-d','shard_a_db','-t','-A','-c',$Sql) | Out-String).Trim()
}

$role = (Kube @('get','service','shard-a-db','-n','banking','-o','jsonpath={.spec.selector.role}') | Out-String).Trim()
if ($role -eq 'primary') { $primary = 'shard-a-primary-0' }
elseif ($role -eq 'standby') { $primary = 'shard-a-standby-0' }
else { throw "Unexpected Shard A DB role: $role" }

$deployment = (Kube @('get','deployment','bank-a','-n','banking','-o','json') | Out-String | ConvertFrom-Json)
if ([int]$deployment.status.availableReplicas -lt 2) { throw 'Bank A needs at least two ready replicas.' }
$beforePods = (Kube @('get','pods','-n','banking','-l','app=bank-a','-o','json') | Out-String | ConvertFrom-Json).items
$readyPods = @($beforePods | Where-Object { $_.status.phase -eq 'Running' -and @($_.status.containerStatuses | Where-Object { $_.ready }).Count -gt 0 } | Sort-Object { $_.metadata.name })
if ($readyPods.Count -lt 2) { throw 'Not enough ready Bank A Pods.' }
$oldNames = @($beforePods | ForEach-Object { [string]$_.metadata.name })
$target = [string]$readyPods[0].metadata.name
$before = [decimal]::Parse((Db-Value $primary "SELECT SUM(balance) FROM accounts WHERE account_id IN ('A0500','A0501');"), [Globalization.CultureInfo]::InvariantCulture)
if ([int](Db-Value $primary 'SELECT count(*) FROM pg_prepared_xacts WHERE database=current_database();') -ne 0) { throw 'Prepared transactions exist before test.' }
Write-Host "Primary=$primary; initial total=$before; Bank A ready=$($readyPods.Count); selected Pod=$target"

$python = @'
from concurrent.futures import ThreadPoolExecutor
import httpx, time, uuid, json
BASE = 'http://127.0.0.1:8000'
END = time.monotonic() + 80

def reader(_):
    ok = failed = 0
    samples = []
    with httpx.Client(timeout=12) as client:
        while time.monotonic() < END:
            try:
                result = client.get(BASE + '/balance/A0500')
                if result.status_code == 200:
                    ok += 1
                else:
                    failed += 1
                    if len(samples) < 4: samples.append('GET HTTP %s %s' % (result.status_code, result.text[:120]))
            except Exception as exc:
                failed += 1
                if len(samples) < 4: samples.append('GET %s: %s' % (type(exc).__name__, str(exc)[:120]))
            time.sleep(.11)
    return (ok,failed,0,0,samples)

def writer(direction):
    ok = failed = 0
    samples = []
    source, destination = ('A0500','A0501') if direction == 0 else ('A0501','A0500')
    with httpx.Client(timeout=25) as client:
        while time.monotonic() < END:
            request = {'request_id':'pod-failure-' + uuid.uuid4().hex,
                       'from_account':source, 'to_account':destination, 'amount':'1.00'}
            try:
                result = client.post(BASE + '/transfer', json=request)
                if result.status_code == 200:
                    ok += 1
                else:
                    failed += 1
                    if len(samples) < 4: samples.append('POST HTTP %s %s' % (result.status_code,result.text[:120]))
            except Exception as exc:
                failed += 1
                if len(samples) < 4: samples.append('POST %s: %s' % (type(exc).__name__,str(exc)[:120]))
            time.sleep(.48)
    return (0,0,ok,failed,samples)

with ThreadPoolExecutor(max_workers=4) as pool:
    outcomes = list(pool.map(lambda task: task[0](task[1]), [(reader,0),(reader,1),(writer,0),(writer,1)]))
result = {'reads_ok':sum(o[0] for o in outcomes), 'reads_failed':sum(o[1] for o in outcomes),
          'writes_ok':sum(o[2] for o in outcomes), 'writes_failed':sum(o[3] for o in outcomes),
          'failure_examples':[x for o in outcomes for x in o[4]][:12]}
print('RESULT_JSON:' + json.dumps(result), flush=True)
'@

Write-Host 'Starting concurrent read/write workload...'
$job = Start-Job -ArgumentList $python -ScriptBlock {
    param([string]$code)
    $code | & minikube -p banking-a3 kubectl -- exec -i -n banking deployment/gateway -- python -
    if ($LASTEXITCODE -ne 0) { throw 'Load generator failed.' }
}
try {
    Start-Sleep -Seconds 7
    if ($job.State -ne 'Running') { throw 'Load generator stopped before the injected failure.' }
    Write-Host "Force-deleting Bank A Pod $target during active traffic..."
    Kube @('delete','pod',$target,'-n','banking','--grace-period=0','--force','--wait=false') | Out-Host
    Kube @('rollout','status','deployment/bank-a','-n','banking','--timeout=140s') | Out-Host

    $replacementFound = $false
    for ($i=0; $i -lt 24; $i++) {
        $currentPods = (Kube @('get','pods','-n','banking','-l','app=bank-a','-o','json') | Out-String | ConvertFrom-Json).items
        $ready = @($currentPods | Where-Object { $_.status.phase -eq 'Running' -and @($_.status.containerStatuses | Where-Object { $_.ready }).Count -gt 0 })
        $newReady = @($ready | Where-Object { $oldNames -notcontains [string]$_.metadata.name })
        if ($newReady.Count -ge 1 -and $ready.Count -ge 2 -and @($currentPods | Where-Object { $_.metadata.name -eq $target }).Count -eq 0) {
            Write-Host "Replacement Pod ready: $($newReady[0].metadata.name); total ready=$($ready.Count)"
            $replacementFound = $true
            break
        }
        Start-Sleep -Seconds 3
    }
    if (-not $replacementFound) { throw 'Replacement Pod was not confirmed ready.' }

    Wait-Job $job | Out-Null
    $lines = @(Receive-Job $job -ErrorAction Continue)
    $lines | Out-Host
    $line = @($lines | Where-Object { "$_" -like 'RESULT_JSON:*' } | Select-Object -Last 1)
    if ($line.Count -ne 1 -or $job.State -ne 'Completed') { throw 'Load generator did not finish normally.' }
    $summary = ("$($line[0])".Substring(12) | ConvertFrom-Json)
    $after = [decimal]::Parse((Db-Value $primary "SELECT SUM(balance) FROM accounts WHERE account_id IN ('A0500','A0501');"), [Globalization.CultureInfo]::InvariantCulture)
    $pending = [int](Db-Value $primary 'SELECT count(*) FROM pg_prepared_xacts WHERE database=current_database();')
    Write-Host "DB total: before=$before after=$after; pending prepared=$pending"
    Write-Host "Reads: ok=$($summary.reads_ok), failed=$($summary.reads_failed); Writes: ok=$($summary.writes_ok), failed=$($summary.writes_failed)"
    if (@($summary.failure_examples).Count -gt 0) { $summary.failure_examples | ForEach-Object { Write-Host "Failure: $_" } }
    if ($before -ne $after -or $pending -ne 0) { throw 'Database consistency check failed.' }
    if ($summary.reads_ok -lt 1 -or $summary.writes_ok -lt 1 -or $summary.reads_failed -gt 0 -or $summary.writes_failed -gt 0) { throw 'Banking traffic had failures. Review request IDs and DB state before retrying.' }
    Write-Host 'PASS: Application Pod failure under read/write load, new Pod ready, no failed requests, conserved DB balances.' -ForegroundColor Green
}
finally {
    if ($job.State -eq 'Running') { Stop-Job $job }
    Remove-Job $job -Force
}
