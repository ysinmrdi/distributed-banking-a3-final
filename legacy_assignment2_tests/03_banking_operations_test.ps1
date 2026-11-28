$ErrorActionPreference = "Stop"
$baseUrl = "http://localhost:18085"

function Get-Balance($account) {
    $result = Invoke-RestMethod "$baseUrl/balance/$account"
    return [decimal]$result.balance
}

function Send-Request($path, $data) {
    $body = $data | ConvertTo-Json -Compress

    Invoke-RestMethod `
        -Uri "$baseUrl/$path" `
        -Method Post `
        -ContentType "application/json" `
        -Body $body
}

$accountA = "A0500"
$accountB = "A0501"

$beforeA = Get-Balance $accountA
$beforeB = Get-Balance $accountB

Write-Host "Initial balances:"
Write-Host "${accountA}: $beforeA"
Write-Host "${accountB}: $beforeB"

Send-Request "deposit" @{
    account_id = $accountA
    amount = 2
} | Out-Null

if ((Get-Balance $accountA) -ne ($beforeA + 2)) {
    throw "Deposit failed"
}

Write-Host "`nDeposit: PASS"

Send-Request "withdraw" @{
    account_id = $accountA
    amount = 2
} | Out-Null

if ((Get-Balance $accountA) -ne $beforeA) {
    throw "Withdraw failed"
}

Write-Host "Withdraw: PASS"

if ($beforeA -lt 1 -or $beforeB -lt 1) {
    throw "Insufficient initial balance for transfer test"
}

Send-Request "transfer" @{
    from_account = $accountA
    to_account = $accountB
    amount = 1
} | Out-Null

if (
    (Get-Balance $accountA) -ne ($beforeA - 1) -or
    (Get-Balance $accountB) -ne ($beforeB + 1)
) {
    throw "Same-shard transfer failed"
}

Write-Host "Same-shard transfer: PASS"

Send-Request "transfer" @{
    from_account = $accountB
    to_account = $accountA
    amount = 1
} | Out-Null

if (
    (Get-Balance $accountA) -ne $beforeA -or
    (Get-Balance $accountB) -ne $beforeB
) {
    throw "Reverse transfer failed"
}

Write-Host "Reverse transfer: PASS"

$rejected = $false

try {
    Send-Request "transfer" @{
        from_account = $accountA
        to_account = $accountB
        amount = ($beforeA + 100000)
    } | Out-Null
}
catch {
    if (
        $_.Exception.Response -and
        [int]$_.Exception.Response.StatusCode -eq 409
    ) {
        $rejected = $true
    }
    else {
        throw
    }
}

if (-not $rejected) {
    throw "Insufficient funds test failed"
}

if (
    (Get-Balance $accountA) -ne $beforeA -or
    (Get-Balance $accountB) -ne $beforeB
) {
    throw "Final balance mismatch"
}

Write-Host "Insufficient funds: PASS"

Write-Host "`nFinal balances:"
Write-Host "${accountA}: $(Get-Balance $accountA)"
Write-Host "${accountB}: $(Get-Balance $accountB)"

Write-Host "`nAll banking operations tests passed."
