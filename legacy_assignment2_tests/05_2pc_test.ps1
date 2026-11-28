$ErrorActionPreference = "Stop"
$baseUrl = "http://localhost:18085"

function Get-Balance($account) {
    $result = Invoke-RestMethod "$baseUrl/balance/$account"
    return [decimal]$result.balance
}

function Send-Transfer($from, $to, $amount) {
    $body = @{
        from_account = $from
        to_account = $to
        amount = $amount
    } | ConvertTo-Json -Compress

    return Invoke-RestMethod -Uri "$baseUrl/transfer" -Method Post -ContentType "application/json" -Body $body
}

function Read-Tx($mode, $value) {
    $python = @(
        'import sqlite3, json, sys'
        'db = sqlite3.connect("/data/coordinator.db")'
        'db.row_factory = sqlite3.Row'
        'mode, value = sys.argv[1], sys.argv[2]'
        'fields = "transaction_id, state, decision, source_status, destination_status"'
        'if mode == "last":'
        '    row = db.execute("SELECT COALESCE(MAX(rowid), 0) AS number FROM distributed_transactions").fetchone()'
        'elif mode == "new":'
        '    row = db.execute(f"SELECT {fields} FROM distributed_transactions WHERE rowid > ? ORDER BY rowid DESC LIMIT 1", (int(value),)).fetchone()'
        'else:'
        '    row = db.execute(f"SELECT {fields} FROM distributed_transactions WHERE transaction_id = ?", (value,)).fetchone()'
        'print(json.dumps(dict(row) if row else {}))'
        'db.close()'
    ) -join "`n"

    $output = $python | docker compose exec -T coordinator python - $mode "$value"
    if ($LASTEXITCODE -ne 0) {
        throw "Could not read coordinator database"
    }
    return ($output | Out-String | ConvertFrom-Json)
}

function Check-Tx($record, $decision, $status) {
    if (
        -not $record.transaction_id -or
        $record.state -ne "COMPLETED" -or
        $record.decision -ne $decision -or
        $record.source_status -ne $status -or
        $record.destination_status -ne $status
    ) {
        throw "Transaction state verification failed"
    }
    Write-Host "Transaction: $($record.transaction_id)"
    Write-Host "Decision: $($record.decision)"
    Write-Host "State: $($record.state)"
    Write-Host "Participants: $($record.source_status), $($record.destination_status)"
}

$accountA = "A0500"
$accountB = "A1500"
$beforeA = Get-Balance $accountA
$beforeB = Get-Balance $accountB

Write-Host "Initial balances: $beforeA, $beforeB"

if ($beforeA -lt 1 -or $beforeB -lt 1) {
    throw "Insufficient balance for test"
}

$result = Send-Transfer $accountA $accountB 1
Check-Tx (Read-Tx "id" $result.transaction_id) "COMMIT" "COMMITTED"

if ((Get-Balance $accountA) -ne ($beforeA - 1) -or (Get-Balance $accountB) -ne ($beforeB + 1)) {
    throw "Cross-shard transfer balance mismatch"
}
Write-Host "Cross-shard COMMIT: PASS`n"

$result = Send-Transfer $accountB $accountA 1
Check-Tx (Read-Tx "id" $result.transaction_id) "COMMIT" "COMMITTED"

if ((Get-Balance $accountA) -ne $beforeA -or (Get-Balance $accountB) -ne $beforeB) {
    throw "Reverse transfer balance mismatch"
}
Write-Host "Reverse transfer: PASS`n"

$lastRow = (Read-Tx "last" "0").number
$rejected = $false

try {
    Send-Transfer $accountA $accountB 999999 | Out-Null
}
catch {
    if ($_.Exception.Response -and [int]$_.Exception.Response.StatusCode -eq 409) {
        $rejected = $true
    }
    else {
        throw
    }
}

if (-not $rejected) {
    throw "Insufficient funds transfer was not rejected"
}

Check-Tx (Read-Tx "new" "$lastRow") "ABORT" "ABORTED"

if ((Get-Balance $accountA) -ne $beforeA -or (Get-Balance $accountB) -ne $beforeB) {
    throw "Balance changed after ABORT"
}
Write-Host "Cross-shard ABORT: PASS"

Write-Host "`nFinal balances:"
Write-Host "${accountA}: $(Get-Balance $accountA)"
Write-Host "${accountB}: $(Get-Balance $accountB)"
Write-Host "`n2PC: PASS"
