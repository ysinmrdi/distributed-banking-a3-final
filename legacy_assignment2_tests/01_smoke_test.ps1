$ErrorActionPreference = "Stop"
$baseUrl = "http://localhost:18085"

$health = Invoke-RestMethod "$baseUrl/health"

if ($health.status -ne "healthy") {
    throw "Gateway health check failed"
}

Write-Host "Gateway: PASS"

$accounts = @(
    @{ Id = "A0500"; Shard = "A" },
    @{ Id = "A1500"; Shard = "B" }
)

foreach ($account in $accounts) {
    $replicas = @()

    for ($i = 0; $i -lt 12; $i++) {
        $result = Invoke-RestMethod "$baseUrl/balance/$($account.Id)"

        if ($result.shard -ne $account.Shard) {
            throw "Wrong shard for $($account.Id)"
        }

        if ([string]::IsNullOrWhiteSpace($result.replica)) {
            throw "Missing replica for $($account.Id)"
        }

        $replicas += $result.replica
    }

    $distribution = @($replicas | Group-Object)

    if ($distribution.Count -ne 2) {
        throw "Load balancing failed for $($account.Id)"
    }

    Write-Host "`nAccount: $($account.Id)"
    Write-Host "Shard: $($account.Shard)"

    $distribution |
        Select-Object Name, Count |
        Format-Table -AutoSize |
        Out-Host

    Write-Host "Routing: PASS"
    Write-Host "Load balancing: PASS"
}

Write-Host "`nAll smoke tests passed."
