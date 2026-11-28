$ErrorActionPreference = "Stop"

$baseUrl = "http://localhost:18085"
$account = "A0500"
$stopped = $false

$initial = Invoke-RestMethod "$baseUrl/balance/$account"
Invoke-RestMethod "http://localhost:8001/balance/$account" | Out-Null

Write-Host "Initial balance: $($initial.balance)"

try {
    docker compose stop bank-a1 | Out-Null

    if ($LASTEXITCODE -ne 0) {
        throw "Could not stop A1"
    }

    $stopped = $true
    Write-Host "A1 stopped"

    $ready = $false
    $consecutive = 0

    for ($i = 0; $i -lt 30; $i++) {
        try {
            $response = Invoke-RestMethod "$baseUrl/balance/$account" -TimeoutSec 5

            if ($response.replica -eq "A2") {
                $consecutive++
            }
            else {
                $consecutive = 0
            }

            if ($consecutive -ge 3) {
                $ready = $true
                break
            }
        }
        catch {
            $consecutive = 0
        }

        Start-Sleep -Seconds 2
    }

    if (-not $ready) {
        throw "Gateway did not switch to A2"
    }

    Write-Host "Failover detected: A2"

    $success = 0

    for ($i = 0; $i -lt 20; $i++) {
        $response = Invoke-RestMethod "$baseUrl/balance/$account" -TimeoutSec 5

        if ($response.replica -ne "A2") {
            throw "Unexpected replica: $($response.replica)"
        }

        if ([decimal]$response.balance -ne [decimal]$initial.balance) {
            throw "Balance mismatch"
        }

        $success++
    }

    Write-Host "Successful requests: $success/20"
    Write-Host "Failover: PASS"
}
finally {
    if ($stopped) {
        docker compose start bank-a1 | Out-Null

        if ($LASTEXITCODE -ne 0) {
            Write-Warning "A1 could not be restarted"
        }
        else {
            Write-Host "A1 restarted"
        }
    }
}
