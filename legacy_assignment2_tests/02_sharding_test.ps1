$ErrorActionPreference = "Stop"

$shards = @(
    @{
        Name = "A"
        Service = "shard-a-db"
        Database = "shard_a_db"
        Start = "A0001"
        End = "A1000"
    },
    @{
        Name = "B"
        Service = "shard-b-db"
        Database = "shard_b_db"
        Start = "A1001"
        End = "A2000"
    }
)

$totalAccounts = 0

foreach ($shard in $shards) {
    $sql = "SELECT COUNT(*), COUNT(DISTINCT account_id), MIN(account_id), MAX(account_id), COUNT(*) FILTER (WHERE account_id NOT BETWEEN '$($shard.Start)' AND '$($shard.End)') FROM accounts;"

    $result = docker compose exec -T $shard.Service `
        psql -X -U bankuser -d $shard.Database `
        -v ON_ERROR_STOP=1 -t -A -c $sql

    if ($LASTEXITCODE -ne 0) {
        throw "Database query failed for Shard $($shard.Name)"
    }

    $values = $result.Trim() -split '\|'

    if ($values.Count -ne 5) {
        throw "Invalid query result for Shard $($shard.Name)"
    }

    $count = [int]$values[0]
    $unique = [int]$values[1]
    $first = $values[2]
    $last = $values[3]
    $invalid = [int]$values[4]

    Write-Host "`nShard $($shard.Name)"
    Write-Host "Accounts: $count"
    Write-Host "Unique accounts: $unique"
    Write-Host "Range: $first - $last"
    Write-Host "Out of range: $invalid"

    if (
        $count -ne 1000 -or
        $unique -ne 1000 -or
        $first -ne $shard.Start -or
        $last -ne $shard.End -or
        $invalid -ne 0
    ) {
        throw "Sharding test failed for Shard $($shard.Name)"
    }

    $totalAccounts += $count

    Write-Host "Result: PASS"
}

if ($totalAccounts -ne 2000) {
    throw "Invalid total account count"
}

Write-Host "`nTotal accounts: $totalAccounts"
Write-Host "All sharding tests passed."
