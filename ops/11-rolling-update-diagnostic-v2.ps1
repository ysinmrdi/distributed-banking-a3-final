$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/image.ps1')

function Run([string]$Command, [string[]]$Arguments) {
    & $Command @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Command failed (exit $LASTEXITCODE): $($Arguments -join ' ')" }
}
function Kube([string[]]$Arguments) {
    $result = & minikube -p banking-a3 kubectl -- @Arguments
    if ($LASTEXITCODE -ne 0) { throw "kubectl failed: $($Arguments -join ' ')" }
    return $result
}
function Read-Balance([string]$Pod, [string]$Account) {
    $value = (Kube @('exec','-n','banking',$Pod,'--','psql','-U','bankuser','-d','shard_a_db','-t','-A','-c',"SELECT balance FROM accounts WHERE account_id='$Account';") | Out-String).Trim()
    return [decimal]::Parse($value, [Globalization.CultureInfo]::InvariantCulture)
}

$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$selector = (Kube @('get','service','shard-a-db','-n','banking','-o','jsonpath={.spec.selector.role}') | Out-String).Trim()
if ($selector -eq 'primary') { $primary = 'shard-a-primary-0' }
elseif ($selector -eq 'standby') { $primary = 'shard-a-standby-0' }
else { throw "Unexpected Shard A Service selector: $selector" }

$original = (Kube @('get','deployment','bank-a','-n','banking','-o','jsonpath={.spec.template.spec.containers[0].image}') | Out-String).Trim()
if ($original -ne $BankingImage) { throw "Unexpected starting image: $original. Stop to avoid overwriting an existing update." }
$sumBefore = (Read-Balance $primary 'A0500') + (Read-Balance $primary 'A0501')
Write-Host "Primary: $primary; bank-a image: $original; initial total: $sumBefore"

Write-Host 'Building a distinct test image (same banking code, version label v2)...'
Run 'docker' @('build','--pull=false','--build-arg',"PIP_INDEX_URL=$PipIndexUrl",'--build-arg',"APP_VERSION=$BankingImageVersion",'--label','banking.test.version=v2','-t',$RollingTestImage,$root)
Run 'minikube' @('-p','banking-a3','image','load',$RollingTestImage)

$python = @'
from concurrent.futures import ThreadPoolExecutor
import httpx, json, time, uuid

base = 'http://127.0.0.1:8000'
end = time.monotonic() + 115

def reader(_):
    good = bad = 0
    samples = []
    with httpx.Client(timeout=10.0) as client:
        while time.monotonic() < end:
            try:
                response = client.get(base + '/balance/A0500')
                if response.status_code == 200:
                    good += 1
                else:
                    bad += 1
                    if len(samples) < 4:
                        samples.append('GET HTTP %s %s' % (response.status_code, response.text[:160]))
            except Exception as exc:
                bad += 1
                if len(samples) < 4:
                    samples.append('GET %s: %s' % (type(exc).__name__, str(exc)[:160]))
            time.sleep(0.07)
    return {'reads_ok':good, 'reads_failed':bad, 'writes_ok':0, 'writes_failed':0, 'samples':samples}

def writer(direction):
    good = bad = 0
    samples = []
    src, dst = ('A0500','A0501') if direction == 0 else ('A0501','A0500')
    with httpx.Client(timeout=20.0) as client:
        while time.monotonic() < end:
            payload = {'request_id':'roll-' + uuid.uuid4().hex, 'from_account':src, 'to_account':dst, 'amount':'1.00'}
            try:
                response = client.post(base + '/transfer',json=payload)
                if response.status_code == 200:
                    good += 1
                else:
                    bad += 1
                    if len(samples) < 5:
                        samples.append('POST %s->%s HTTP %s %s' % (src, dst, response.status_code, response.text[:160]))
            except Exception as exc:
                bad += 1
                if len(samples) < 5:
                    samples.append('POST %s->%s %s: %s' % (src, dst, type(exc).__name__, str(exc)[:160]))
            time.sleep(0.45)
    return {'reads_ok':0, 'reads_failed':0, 'writes_ok':good, 'writes_failed':bad, 'samples':samples}

with ThreadPoolExecutor(max_workers=6) as executor:
    results = list(executor.map(lambda f: f[0](f[1]), [(reader,0),(reader,1),(reader,2),(reader,3),(writer,0),(writer,1)]))
summary = {key:sum(item[key] for item in results) for key in ('reads_ok','reads_failed','writes_ok','writes_failed')}
summary['failure_examples'] = [msg for item in results for msg in item['samples']][:18]
print('RESULT_JSON:' + json.dumps(summary), flush=True)
'@

Write-Host 'Starting diagnostic concurrent reads and same-shard transfers through Gateway...'
$job = Start-Job -ArgumentList $python -ScriptBlock {
    param($program)
    $program | & minikube -p banking-a3 kubectl -- exec -i -n banking deployment/gateway -- python -
    if ($LASTEXITCODE -ne 0) { throw 'Concurrent workload returned an error. Inspect DB and request outcomes.' }
}
$updated = $false
try {
    Start-Sleep -Seconds 5
    if ($job.State -ne 'Running') { throw 'Workload did not remain active before the update' }
    Write-Host "Rolling bank-a to $RollingTestImage under load..."
    Kube @('set','image','deployment/bank-a',"app=$RollingTestImage",'-n','banking') | Out-Host
    Kube @('rollout','status','deployment/bank-a','-n','banking','--timeout=140s') | Out-Host
    $actual = (Kube @('get','deployment','bank-a','-n','banking','-o','jsonpath={.spec.template.spec.containers[0].image}') | Out-String).Trim()
    if ($actual -ne $RollingTestImage) { throw "Wrong image after rollout: $actual" }
    if ($job.State -ne 'Running') { throw 'The workload finished before the rollout could be verified' }
    $updated = $true
    Write-Host 'New image running. Restoring the original version under the same active load...'
    Kube @('set','image','deployment/bank-a',"app=$original",'-n','banking') | Out-Host
    Kube @('rollout','status','deployment/bank-a','-n','banking','--timeout=140s') | Out-Host
    Wait-Job $job | Out-Null
    $result = @(Receive-Job $job -ErrorAction Continue)
    $result | Out-Host
    $summaryLine = @($result | Where-Object { "$_" -like 'RESULT_JSON:*' } | Select-Object -Last 1)
    if ($summaryLine.Count -ne 1) { throw 'Workload summary was not produced' }
    $summary = ("$($summaryLine[0])".Substring(12) | ConvertFrom-Json)
    $sumAfter = (Read-Balance $primary 'A0500') + (Read-Balance $primary 'A0501')
    Write-Host "DB total before: $sumBefore; after: $sumAfter"
    if ($sumBefore -ne $sumAfter) { throw 'Money conservation failed' }
    Write-Host "Reads OK=$($summary.reads_ok) failed=$($summary.reads_failed); Writes OK=$($summary.writes_ok) failed=$($summary.writes_failed)"
    if ($summary.failure_examples.Count -gt 0) {
        Write-Host 'Failure examples:'
        $summary.failure_examples | ForEach-Object { Write-Host "  $_" }
    }
    if ($job.State -ne 'Completed') { throw 'Workload job failed: inspect failure details above' }
    if ($summary.reads_failed -gt 0 -or $summary.writes_failed -gt 0 -or $summary.writes_ok -le 0) { throw 'Traffic errors occurred during rolling update; see failure examples above' }
    Write-Host 'PASS: Diagnostic rolling update under traffic; no failed requests; DB total conserved.' -ForegroundColor Green
}
finally {
    if ($job.State -eq 'Running') { Stop-Job $job }
    Remove-Job $job -Force
    $current = (Kube @('get','deployment','bank-a','-n','banking','-o','jsonpath={.spec.template.spec.containers[0].image}') | Out-String).Trim()
    if ($current -ne $original) {
        Write-Warning 'Restoring bank-a to the original image after an interrupted test...'
        Kube @('set','image','deployment/bank-a',"app=$original",'-n','banking') | Out-Host
        Kube @('rollout','status','deployment/bank-a','-n','banking','--timeout=140s') | Out-Host
    }
}
