$ErrorActionPreference = "Stop"
$projectDir = Split-Path $PSScriptRoot -Parent
$override = Join-Path $PSScriptRoot "07_recovery_override.tmp.yml"
$restore = $false
$job = $null

function Get-Balance($account) {
    $result = Invoke-RestMethod "http://localhost:18085/balance/$account" -TimeoutSec 10
    return [decimal]$result.balance
}

function Read-Record($mode, $value) {
    $python = @(
        'import sqlite3, json, sys'
        'db = sqlite3.connect("/data/coordinator.db")'
        'db.row_factory = sqlite3.Row'
        'mode, value = sys.argv[1], sys.argv[2]'
        'if mode == "before":'
        '    row = db.execute("SELECT COALESCE(MAX(rowid), 0) AS last_id, (SELECT COUNT(*) FROM distributed_transactions WHERE state <> ''COMPLETED'') AS pending FROM distributed_transactions").fetchone()'
        'elif mode == "new":'
        '    row = db.execute("SELECT transaction_id, state, decision, source_status, destination_status FROM distributed_transactions WHERE rowid > ? ORDER BY rowid LIMIT 1", (int(value),)).fetchone()'
        'else:'
        '    row = db.execute("SELECT transaction_id, state, decision, source_status, destination_status FROM distributed_transactions WHERE transaction_id = ?", (value,)).fetchone()'
        'print(json.dumps(dict(row) if row else {}))'
        'db.close()'
    ) -join "`n"

    $output = $python | docker compose exec -T coordinator python - $mode "$value"
    if ($LASTEXITCODE -ne 0) {
        throw "Could not read coordinator database"
    }
    return ($output | Out-String | ConvertFrom-Json)
}

function Get-PreparedCount($service, $database, $gid) {
    $sql = "SELECT COUNT(*) FROM pg_prepared_xacts WHERE gid = '$gid';"
    $output = docker compose exec -T $service psql -X -U bankuser -d $database -v ON_ERROR_STOP=1 -t -A -c $sql
    if ($LASTEXITCODE -ne 0) {
        throw "Could not read prepared transactions in $service"
    }
    return [int](($output | Select-Object -Last 1).Trim())
}

function Wait-Coordinator {
    for ($i = 0; $i -lt 40; $i++) {
        try {
            $health = Invoke-RestMethod "http://localhost:8005/health" -TimeoutSec 3
            if ($health.status -eq "healthy") {
                return
            }
        }
        catch {}
        Start-Sleep -Seconds 2
    }
    throw "Coordinator is not healthy"
}

Push-Location $projectDir
try {
    if (Test-Path $override) {
        throw "Temporary recovery override already exists"
    }

    $beforeA = Get-Balance "A0500"
    $beforeB = Get-Balance "A1500"
    if ($beforeA -lt 1) {
        throw "Insufficient balance for recovery test"
    }

    $before = Read-Record "before" "0"
    if ([int]$before.pending -ne 0) {
        throw "Unfinished transactions exist. Recovery test was not started"
    }

    Write-Host "Initial balances: $beforeA, $beforeB"

    @"
services:
  coordinator:
    environment:
      COORDINATOR_TEST_PAUSE_AFTER_COMMIT_DECISION_SECONDS: "90"
"@ | Set-Content -Path $override -Encoding ASCII

    $restore = $true
    docker compose -f docker-compose.yml -f $override up -d --no-deps --force-recreate coordinator | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "Could not enable the recovery test setting"
    }
    Wait-Coordinator

    $pause = docker compose exec -T coordinator printenv COORDINATOR_TEST_PAUSE_AFTER_COMMIT_DECISION_SECONDS
    if ($LASTEXITCODE -ne 0 -or "$pause".Trim() -ne "90") {
        throw "Recovery test setting was not enabled"
    }

    $body = @{ from_account = "A0500"; to_account = "A1500"; amount = 1 } | ConvertTo-Json -Compress
    $job = Start-Job -ArgumentList $body -ScriptBlock {
        param($payload)
        try {
            Invoke-RestMethod -Uri "http://localhost:8005/transactions/transfer" -Method Post -ContentType "application/json" -Body $payload -TimeoutSec 140 | Out-Null
        }
        catch {}
    }

    $tx = $null
    for ($i = 0; $i -lt 35; $i++) {
        $record = Read-Record "new" "$($before.last_id)"
        if ($record.transaction_id -and $record.state -eq "COMMIT_DECIDED" -and $record.decision -eq "COMMIT") {
            $tx = $record.transaction_id
            break
        }
        Start-Sleep -Seconds 1
    }
    if (-not $tx) {
        throw "Durable COMMIT decision was not detected"
    }

    Write-Host "Commit decision saved: $tx"

    $aPrepared = Get-PreparedCount "shard-a-db" "shard_a_db" "bank_A_$tx"
    $bPrepared = Get-PreparedCount "shard-b-db" "shard_b_db" "bank_B_$tx"
    if ($aPrepared -ne 1 -or $bPrepared -ne 1) {
        throw "Both PostgreSQL participants must be prepared"
    }
    Write-Host "Prepared transactions: A=$aPrepared, B=$bPrepared"

    docker compose kill -s SIGKILL coordinator | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "Could not stop Coordinator"
    }
    Write-Host "Coordinator stopped"

    docker compose up -d --no-deps --force-recreate coordinator | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "Could not restart Coordinator"
    }
    Wait-Coordinator
    $restore = $false
    Write-Host "Coordinator restarted"

    $record = $null
    for ($i = 0; $i -lt 30; $i++) {
        $record = Read-Record "id" $tx
        if ($record.state -eq "COMPLETED") {
            break
        }
        Start-Sleep -Seconds 2
    }

    if (
        $record.state -ne "COMPLETED" -or
        $record.decision -ne "COMMIT" -or
        $record.source_status -ne "COMMITTED" -or
        $record.destination_status -ne "COMMITTED"
    ) {
        throw "Recovery verification failed"
    }

    Write-Host "Decision: $($record.decision)"
    Write-Host "State: $($record.state)"
    Write-Host "Participants: $($record.source_status), $($record.destination_status)"

    $afterA = Get-Balance "A0500"
    $afterB = Get-Balance "A1500"
    Write-Host "After recovery: $afterA, $afterB"

    if ($afterA -ne ($beforeA - 1) -or $afterB -ne ($beforeB + 1)) {
        throw "Balance verification failed after recovery"
    }

    $reverse = @{ from_account = "A1500"; to_account = "A0500"; amount = 1 } | ConvertTo-Json -Compress
    $reverseResult = Invoke-RestMethod -Uri "http://localhost:18085/transfer" -Method Post -ContentType "application/json" -Body $reverse -TimeoutSec 60
    if (-not $reverseResult.transaction_id) {
        throw "Reverse transfer did not return a transaction ID"
    }
    $reverseRecord = Read-Record "id" "$($reverseResult.transaction_id)"
    if (
        $reverseRecord.state -ne "COMPLETED" -or
        $reverseRecord.decision -ne "COMMIT" -or
        $reverseRecord.source_status -ne "COMMITTED" -or
        $reverseRecord.destination_status -ne "COMMITTED"
    ) {
        throw "Reverse transfer verification failed"
    }

    $finalA = Get-Balance "A0500"
    $finalB = Get-Balance "A1500"
    Write-Host "Final balances: $finalA, $finalB"

    if ($finalA -ne $beforeA -or $finalB -ne $beforeB) {
        throw "Final balance mismatch"
    }

    Write-Host "Recovery: PASS"
}
finally {
    if ($restore) {
        Write-Host "Restoring Coordinator settings..."
        docker compose up -d --no-deps --force-recreate coordinator | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Write-Warning "Coordinator could not be restored automatically"
        }
    }
    if ($job) {
        if ($job.State -eq "Running") {
            Stop-Job $job -ErrorAction SilentlyContinue
        }
        Remove-Job $job -Force -ErrorAction SilentlyContinue
    }
    if (Test-Path $override) {
        Remove-Item $override -Force
    }
    Pop-Location
}
