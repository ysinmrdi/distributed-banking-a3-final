$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/image.ps1')

function Kube([string[]]$Arguments) {
    $result = & minikube -p banking-a3 kubectl -- @Arguments
    if ($LASTEXITCODE -ne 0) { throw "kubectl failed: $($Arguments -join ' ')" }
    return $result
}
function Read-DbTotal([string]$Pod) {
    $q = "SELECT SUM(balance) FROM accounts WHERE account_id IN ('A0500','A0501');"
    $value = (Kube @('exec','-n','banking',$Pod,'--','psql','-U','bankuser','-d','shard_a_db','-t','-A','-c',$q) | Out-String).Trim()
    return [decimal]::Parse($value,[Globalization.CultureInfo]::InvariantCulture)
}
function Read-Pending([string]$Pod) {
    $value = (Kube @('exec','-n','banking',$Pod,'--','psql','-U','bankuser','-d','shard_a_db','-t','-A','-c','SELECT count(*) FROM pg_prepared_xacts WHERE database=current_database();') | Out-String).Trim()
    return [int]$value
}

$deployment = (Kube @('get','deployment','bank-a','-n','banking','-o','json') | Out-String | ConvertFrom-Json)
$original = [string]$deployment.spec.template.spec.containers[0].image
if ($original -ne $BankingImage) { throw "Unexpected start image: $original. Stop; do not modify the deployment." }
if ([string]$deployment.spec.template.spec.containers[0].imagePullPolicy -ne 'IfNotPresent') { throw 'Expected imagePullPolicy IfNotPresent; aborting test.' }
if ([string]$deployment.spec.strategy.rollingUpdate.maxUnavailable -ne '0') { throw 'Expected maxUnavailable=0; aborting test.' }
if ([int]$deployment.status.availableReplicas -lt 2) { throw 'Bank A needs at least two available replicas before testing.' }
$selector = (Kube @('get','service','shard-a-db','-n','banking','-o','jsonpath={.spec.selector.role}') | Out-String).Trim()
if ($selector -eq 'primary') { $primary = 'shard-a-primary-0' }
elseif ($selector -eq 'standby') { $primary = 'shard-a-standby-0' }
else { throw "Unexpected DB owner role: $selector" }
$totalBefore = Read-DbTotal $primary
if ((Read-Pending $primary) -ne 0) { throw 'Pre-existing prepared transactions detected. Aborting.' }
Write-Host "Baseline: image=$original, available=$($deployment.status.availableReplicas), primary=$primary, total=$totalBefore"

$python = @'
from concurrent.futures import ThreadPoolExecutor
import httpx, json, time, uuid
base = 'http://127.0.0.1:8000'
end = time.monotonic() + 78

def reader(_):
    good = bad = 0
    samples = []
    with httpx.Client(timeout=10) as client:
        while time.monotonic() < end:
            try:
                res = client.get(base + '/balance/A0500')
                if res.status_code == 200:
                    good += 1
                else:
                    bad += 1
                    if len(samples) < 3: samples.append('GET HTTP %s %s' % (res.status_code, res.text[:120]))
            except Exception as e:
                bad += 1
                if len(samples) < 3: samples.append('GET %s %s' % (type(e).__name__, str(e)[:120]))
            time.sleep(.12)
    return good,bad,0,0,samples

def writer(direction):
    good = bad = 0
    samples = []
    src,dst = ('A0500','A0501') if direction == 0 else ('A0501','A0500')
    with httpx.Client(timeout=20) as client:
        while time.monotonic() < end:
            payload = {'request_id':'bad-update-' + uuid.uuid4().hex,'from_account':src,'to_account':dst,'amount':'1.00'}
            try:
                res = client.post(base + '/transfer',json=payload)
                if res.status_code == 200:
                    good += 1
                else:
                    bad += 1
                    if len(samples) < 3: samples.append('POST HTTP %s %s' % (res.status_code,res.text[:120]))
            except Exception as e:
                bad += 1
                if len(samples) < 3: samples.append('POST %s %s' % (type(e).__name__,str(e)[:120]))
            time.sleep(.55)
    return 0,0,good,bad,samples

with ThreadPoolExecutor(max_workers=4) as executor:
    r = list(executor.map(lambda item: item[0](item[1]),[(reader,0),(reader,1),(writer,0),(writer,1)]))
summary = {'reads_ok':sum(x[0] for x in r), 'reads_failed':sum(x[1] for x in r),
           'writes_ok':sum(x[2] for x in r), 'writes_failed':sum(x[3] for x in r),
           'failures':[msg for x in r for msg in x[4]][:12]}
print('RESULT_JSON:' + json.dumps(summary), flush=True)
'@

$badImage = 'banking-a3:rollback-intentionally-missing-20261123'
Write-Host 'Starting banking workload during a deliberately failed image update...'
$job = Start-Job -ArgumentList $python -ScriptBlock {
    param($code)
    $code | & minikube -p banking-a3 kubectl -- exec -i -n banking deployment/gateway -- python -
    if ($LASTEXITCODE -ne 0) { throw 'Workload execution failed.' }
}
$rollbackRequested = $false
try {
    Start-Sleep -Seconds 5
    if ($job.State -ne 'Running') { throw 'Load generator stopped before the update.' }
    Write-Host "Deploying deliberately missing image $badImage ..."
    $rollbackRequested = $true
    Kube @('set','image','deployment/bank-a',"app=$badImage",'-n','banking') | Out-Host
    Start-Sleep -Seconds 20
    $badPods = (Kube @('get','pods','-n','banking','-l','app=bank-a','-o','json') | Out-String | ConvertFrom-Json).items |
        Where-Object { $_.spec.containers[0].image -eq $badImage }
    if (@($badPods).Count -eq 0) { throw 'No Pod was created for the deliberately broken update.' }
    $reasons = @($badPods | ForEach-Object { $_.status.containerStatuses[0].state.waiting.reason } | Where-Object { $_ })
    Write-Host "Bad update Pod state: $($reasons -join ', ')"
    $during = (Kube @('get','deployment','bank-a','-n','banking','-o','json') | Out-String | ConvertFrom-Json)
    Write-Host "Healthy replicas retained during failed update: $($during.status.availableReplicas)"
    if ([int]$during.status.availableReplicas -lt 2) { throw 'Availability dropped below two before rollback.' }
    if (@($reasons | Where-Object { $_ -match 'ErrImageNeverPull|ImagePullBackOff|ErrImagePull' }).Count -eq 0) {
        throw 'Bad image did not enter an expected image-start failure state.'
    }
    Write-Host 'Rolling back the failed update with kubectl rollout undo...'
    Kube @('rollout','undo','deployment/bank-a','-n','banking') | Out-Host
    Kube @('rollout','status','deployment/bank-a','-n','banking','--timeout=150s') | Out-Host
    $restored = (Kube @('get','deployment','bank-a','-n','banking','-o','json') | Out-String | ConvertFrom-Json)
    if ([string]$restored.spec.template.spec.containers[0].image -ne $original) { throw 'Rollback did not restore the original image.' }
    if ([int]$restored.status.availableReplicas -lt 2) { throw 'Fewer than two available replicas after rollback.' }
    Write-Host "Rollback verified: image=$original available=$($restored.status.availableReplicas)"

    Wait-Job $job | Out-Null
    $lines = @(Receive-Job $job -ErrorAction Continue)
    $lines | Out-Host
    $summaryLine = @($lines | Where-Object { "$_" -like 'RESULT_JSON:*' } | Select-Object -Last 1)
    if ($summaryLine.Count -ne 1) { throw 'Load summary missing.' }
    $summary = ("$($summaryLine[0])".Substring(12) | ConvertFrom-Json)
    $totalAfter = Read-DbTotal $primary
    $pending = Read-Pending $primary
    Write-Host "DB total: before=$totalBefore after=$totalAfter; prepared=$pending"
    Write-Host "Reads: ok=$($summary.reads_ok), failed=$($summary.reads_failed); writes: ok=$($summary.writes_ok), failed=$($summary.writes_failed)"
    if ($summary.failures.Count -gt 0) { $summary.failures | ForEach-Object { Write-Host "Failure: $_" } }
    if ($job.State -ne 'Completed') { throw 'Load generator ended abnormally.' }
    if ($totalBefore -ne $totalAfter -or $pending -ne 0) { throw 'Database-state verification failed.' }
    if ($summary.reads_failed -ne 0 -or $summary.writes_failed -ne 0 -or $summary.writes_ok -lt 1) { throw 'Requests failed under the test.' }
    Write-Host 'PASS: Failed update detected, rollback restored healthy replicas, read/write traffic succeeded, and money was conserved.' -ForegroundColor Green
}
finally {
    if ($job.State -eq 'Running') { Stop-Job $job }
    Remove-Job $job -Force
    if ($rollbackRequested) {
        $current = (Kube @('get','deployment','bank-a','-n','banking','-o','jsonpath={.spec.template.spec.containers[0].image}') | Out-String).Trim()
        if ($current -ne $original) {
            Write-Warning 'Safety restore: returning Bank A to the original image...'
            Kube @('set','image','deployment/bank-a',"app=$original",'-n','banking') | Out-Host
            Kube @('rollout','status','deployment/bank-a','-n','banking','--timeout=150s') | Out-Host
        }
    }
}
