$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/cluster.ps1')
$base = 'http://127.0.0.1:18085'
$setting = 'COORDINATOR_TEST_PAUSE_AFTER_COMMIT_DECISION_SECONDS'
$settingEnabled = $false
$job = $null

function Get-Balance([string]$shard, [string]$account) {
    $database = "shard_${shard}_db"
    $sql = "SELECT balance FROM accounts WHERE account_id='$account';"
    $primary = Get-BankingPrimaryPod -Shard $shard
    $output = & minikube -p banking-a3 kubectl -- exec -n banking $primary -- psql -U bankuser -d $database -t -A -c $sql
    if ($LASTEXITCODE -ne 0) { throw "Could not read $account from PostgreSQL" }
    return [decimal]::Parse(($output | Out-String).Trim(), [Globalization.CultureInfo]::InvariantCulture)
}

function Get-TxRecord([string]$mode, [string]$requestId) {
    $query = @'
import json, sqlite3, sys, uuid
mode, request_id = sys.argv[1:3]
with sqlite3.connect('/data/coordinator.db') as db:
    db.row_factory = sqlite3.Row
    if mode == 'pending':
        row = db.execute("SELECT count(*) AS count FROM distributed_transactions WHERE state <> 'COMPLETED'").fetchone()
    else:
        tx = 'tx_' + uuid.uuid5(uuid.NAMESPACE_URL, request_id).hex
        row = db.execute('SELECT transaction_id, state, decision, source_status, destination_status FROM distributed_transactions WHERE transaction_id=?', (tx,)).fetchone()
    print(json.dumps(dict(row) if row else {}))
'@
    $output = $query | & minikube -p banking-a3 kubectl -- exec -i -n banking coordinator-0 -- python - $mode $requestId
    if ($LASTEXITCODE -ne 0) { throw 'Could not read Coordinator SQLite state' }
    return ($output | Out-String | ConvertFrom-Json)
}

function Get-PreparedCount([string]$shard, [string]$transactionId) {
    $gid = 'bank_' + $shard.ToUpperInvariant() + '_' + $transactionId
    $database = "shard_${shard}_db"
    $sql = "SELECT count(*) FROM pg_prepared_xacts WHERE gid='$gid' AND database=current_database();"
    $primary = Get-BankingPrimaryPod -Shard $shard
    $output = & minikube -p banking-a3 kubectl -- exec -n banking $primary -- psql -U bankuser -d $database -t -A -c $sql
    if ($LASTEXITCODE -ne 0) { throw "Could not inspect prepared transactions in Shard $shard" }
    return [int](($output | Out-String).Trim())
}

function Get-PodUid {
    $output = & minikube -p banking-a3 kubectl -- get pod coordinator-0 -n banking -o 'jsonpath={.metadata.uid}'
    if ($LASTEXITCODE -ne 0) { throw 'Could not read Coordinator Pod identity' }
    return ($output | Out-String).Trim()
}

try {
    $health = Invoke-RestMethod "$base/health" -TimeoutSec 10
    if ($health.status -ne 'healthy') { throw 'Gateway is not healthy' }

    $pending = Get-TxRecord 'pending' '-'
    if ([int]$pending.count -ne 0) { throw 'There are unresolved transactions. Test stopped to avoid changing their state.' }

    $beforeA = Get-Balance 'a' 'A0500'
    $beforeB = Get-Balance 'b' 'A1500'
    if ($beforeA -lt 1) { throw 'Insufficient funds for recovery test' }
    Write-Host "Before: A0500=$beforeA A1500=$beforeB"

    & minikube -p banking-a3 kubectl -- set env statefulset/coordinator -n banking "$setting=90"
    if ($LASTEXITCODE -ne 0) { throw 'Could not enable test failpoint' }
    $settingEnabled = $true

    & minikube -p banking-a3 kubectl -- rollout status statefulset/coordinator -n banking --timeout=180s
    if ($LASTEXITCODE -ne 0) { throw 'Coordinator did not become ready with test settings' }
    $pause = & minikube -p banking-a3 kubectl -- exec -n banking coordinator-0 -- printenv $setting
    if ($LASTEXITCODE -ne 0 -or ($pause | Out-String).Trim() -ne '90') { throw 'Test failpoint was not enabled' }

    $podUidBefore = Get-PodUid
    $requestId = 'recovery-' + [guid]::NewGuid().ToString('N')
    $body = @{request_id=$requestId;from_account='A0500';to_account='A1500';amount='1.00'} | ConvertTo-Json -Compress
    $job = Start-Job -ArgumentList $base,$body -ScriptBlock {
        param($url,$payload)
        try {
            Invoke-RestMethod "$url/transfer" -Method Post -ContentType 'application/json' -Body $payload -TimeoutSec 150 | Out-Null
        } catch {
            Write-Output "Request interrupted: $($_.Exception.Message)"
        }
    }

    $record = $null
    for ($i=0; $i -lt 60; $i++) {
        $record = Get-TxRecord 'by-request' $requestId
        if ($record.state -eq 'COMMIT_DECIDED' -and $record.decision -eq 'COMMIT') { break }
        Start-Sleep -Seconds 1
    }
    if (-not $record -or $record.state -ne 'COMMIT_DECIDED') {
        throw 'Durable COMMIT decision was not observed; Coordinator was not interrupted'
    }
    $transactionId = [string]$record.transaction_id
    Write-Host "Durable COMMIT observed: $transactionId"

    $preparedA = Get-PreparedCount 'a' $transactionId
    $preparedB = Get-PreparedCount 'b' $transactionId
    if ($preparedA -ne 1 -or $preparedB -ne 1) { throw 'Expected one prepared transaction in each PostgreSQL primary' }
    Write-Host "Prepared transactions: Shard A=$preparedA Shard B=$preparedB"

    Write-Host 'Interrupting Coordinator Pod after durable COMMIT...'
    & minikube -p banking-a3 kubectl -- delete pod coordinator-0 -n banking --grace-period=1 --wait=true --timeout=120s
    if ($LASTEXITCODE -ne 0) { throw 'Coordinator Pod deletion failed' }
    & minikube -p banking-a3 kubectl -- rollout status statefulset/coordinator -n banking --timeout=180s
    if ($LASTEXITCODE -ne 0) { throw 'Coordinator was not restored by Kubernetes' }
    $podUidAfter = Get-PodUid
    if ($podUidAfter -eq $podUidBefore) { throw 'Coordinator Pod replacement was not confirmed' }
    Write-Host 'Coordinator Pod replaced and is ready.'

    $record = $null
    for ($i=0; $i -lt 75; $i++) {
        try {
            $record = Get-TxRecord 'by-request' $requestId
            if ($record.state -eq 'COMPLETED') { break }
        } catch {}
        Start-Sleep -Seconds 1
    }
    if (-not $record -or $record.state -ne 'COMPLETED' -or $record.decision -ne 'COMMIT' -or $record.source_status -ne 'COMMITTED' -or $record.destination_status -ne 'COMMITTED') {
        throw 'Recovery failed: both participants did not confirm the durable COMMIT'
    }
    Write-Host "Recovered transaction: $($record.transaction_id) state=$($record.state) decision=$($record.decision)"
    Write-Host "Participants: A=$($record.source_status) B=$($record.destination_status)"

    $afterA = Get-Balance 'a' 'A0500'
    $afterB = Get-Balance 'b' 'A1500'
    Write-Host "After: A0500=$afterA A1500=$afterB"
    if ($afterA -ne ($beforeA-1) -or $afterB -ne ($beforeB+1) -or ($afterA+$afterB) -ne ($beforeA+$beforeB)) {
        throw 'Incorrect PostgreSQL balances after Coordinator recovery'
    }
    if ((Get-PreparedCount 'a' $transactionId) -ne 0 -or (Get-PreparedCount 'b' $transactionId) -ne 0) {
        throw 'Prepared transactions were not resolved after recovery'
    }
    Write-Host 'PASS: Coordinator crash after durable COMMIT recovered; balances and money conservation verified.' -ForegroundColor Green
}
finally {
    if ($job) {
        if ($job.State -eq 'Running') { Stop-Job $job -ErrorAction SilentlyContinue }
        Remove-Job $job -Force -ErrorAction SilentlyContinue
    }
    if ($settingEnabled) {
        Write-Host 'Removing temporary test failpoint...'
        & minikube -p banking-a3 kubectl -- set env statefulset/coordinator -n banking "$setting-"
        if ($LASTEXITCODE -eq 0) {
            & minikube -p banking-a3 kubectl -- rollout status statefulset/coordinator -n banking --timeout=180s
            if ($LASTEXITCODE -ne 0) { Write-Warning 'Coordinator did not finish rolling out after test cleanup.' }
        } else {
            Write-Warning 'Temporary Coordinator test setting was not removed.'
        }
    }
}
