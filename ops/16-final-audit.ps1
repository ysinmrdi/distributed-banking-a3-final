$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/cluster.ps1')
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path

function Check([bool]$condition, [string]$message) {
    if (-not $condition) { throw "FAIL: $message" }
    Write-Host "PASS: $message" -ForegroundColor Green
}
function KubeJson([string[]]$Arguments) {
    $output = & minikube -p banking-a3 kubectl -- @Arguments -o json
    if ($LASTEXITCODE -ne 0) { throw "Kubernetes query failed: $($Arguments -join ' ')" }
    return (($output | Out-String) | ConvertFrom-Json)
}
function Sql([string]$pod, [string]$database, [string]$query) {
    $output = & minikube -p banking-a3 kubectl -- exec -n banking $pod -- psql -U bankuser -d $database -X -t -A -c $query
    if ($LASTEXITCODE -ne 0) { throw "PostgreSQL query failed in $pod" }
    return ($output | Out-String).Trim()
}

Write-Host '[1/6] Workloads and coordinator...'
$deploy = KubeJson -Arguments @('get','deployments','-n','banking')
foreach ($name in @('bank-a','bank-b','gateway')) {
    $item = @($deploy.items | Where-Object { $_.metadata.name -eq $name })
    Check ($item.Count -eq 1) "$name Deployment exists"
    $requested = [int]$item[0].spec.replicas
    $ready = [int]$item[0].status.readyReplicas
    Check ($ready -ge $requested -and $requested -gt 0) "$name available replicas: $ready/$requested"
}
$sets = KubeJson -Arguments @('get','statefulsets','-n','banking')
$expected = @{
    'coordinator' = 1
    'shard-a-primary' = 0
    'shard-a-standby' = 1
    'shard-a-rebuilt' = 1
    'shard-b-primary' = 0
    'shard-b-standby' = 1
    'shard-b-rebuilt' = 1
}
foreach ($name in $expected.Keys) {
    $item = @($sets.items | Where-Object { $_.metadata.name -eq $name })
    Check ($item.Count -eq 1) "$name StatefulSet exists"
    $desired = [int]$item[0].spec.replicas
    $ready = [int]$item[0].status.readyReplicas
    Check ($desired -eq $expected[$name] -and $ready -eq $expected[$name]) "$name desired/ready=$desired/$ready"
}

Write-Host '[2/6] Persisted storage and autoscaling...'
$pvcs = KubeJson -Arguments @('get','pvc','-n','banking')
Check ($pvcs.items.Count -ge 7) "PVCs found: $($pvcs.items.Count)"
foreach ($pvc in $pvcs.items) { Check ($pvc.status.phase -eq 'Bound') "$($pvc.metadata.name) is Bound" }
$hpa = KubeJson -Arguments @('get','hpa','-n','banking')
foreach ($name in @('bank-a-hpa','bank-b-hpa')) {
    Check (@($hpa.items | Where-Object { $_.metadata.name -eq $name }).Count -eq 1) "$name exists"
}

Write-Host '[3/6] Post-failover manifests and PostgreSQL replication...'
$fingerprint = "SELECT count(*)::text || '|' || coalesce(sum(balance),0)::text || '|' || md5(string_agg(account_id || ':' || balance::text, ';' ORDER BY account_id)) FROM accounts;"
foreach ($s in @('a','b')) {
    $current = Join-Path $root "k8s/02-db-$s.yaml"
    $expectedManifest = Join-Path $root "ops/assets/02-db-$s.afterfailover.yaml"
    Check ((Get-FileHash -Algorithm SHA256 -LiteralPath $current).Hash -eq (Get-FileHash -Algorithm SHA256 -LiteralPath $expectedManifest).Hash) "Shard $s post-failover YAML retained"
    $svc = KubeJson -Arguments @('get',"service/shard-$s-db",'-n','banking')
    Check ($svc.spec.selector.role -eq 'standby') "Shard $s DB Service targets promoted primary"
    $primary = Get-BankingPrimaryPod -Shard $s
    $replica = "shard-$s-rebuilt-0"
    $db = "shard_${s}_db"
    Check ((Sql $primary $db 'SELECT pg_is_in_recovery();') -eq 'f') "$primary is writable"
    Check ((Sql $replica $db 'SELECT pg_is_in_recovery();') -eq 't') "$replica is read-only"
    Check ((Sql $primary $db "SELECT count(*) FROM pg_stat_replication WHERE application_name='standby_$s' AND state='streaming' AND sync_state='sync';") -eq '1') "Shard $s synchronous streaming replica connected"
    Check ((Sql $primary $db 'SELECT count(*) FROM pg_prepared_xacts;') -eq '0') "Shard $s has no prepared transactions"
    $pHash = Sql $primary $db $fingerprint
    $rHash = Sql $replica $db $fingerprint
    Check ($pHash -eq $rHash) "Shard $s primary/replica account checksums match ($pHash)"
}

Write-Host '[4/6] Coordinator unresolved transactions...'
$python = @'
import sqlite3
with sqlite3.connect('/data/coordinator.db') as db:
    print(db.execute("SELECT count(*) FROM distributed_transactions WHERE state <> 'COMPLETED'").fetchone()[0])
'@
$pending = $python | & minikube -p banking-a3 kubectl -- exec -i -n banking coordinator-0 -- python -
if ($LASTEXITCODE -ne 0) { throw 'Coordinator state inspection failed.' }
Check (($pending | Out-String).Trim() -eq '0') 'Coordinator has no unresolved transactions'

Write-Host '[5/6] Network policies...'
$policies = KubeJson -Arguments @('get','networkpolicies','-n','banking')
foreach ($name in @('only-allowed-to-bank-a','only-allowed-to-bank-b','only-allowed-to-coordinator','only-allowed-to-shard-a-postgres','only-allowed-to-shard-b-postgres')) {
    Check (@($policies.items | Where-Object { $_.metadata.name -eq $name }).Count -eq 1) "$name exists"
}

Write-Host '[6/6] Gateway availability (port-forward on 18085 is required)...'
$health = Invoke-RestMethod -Uri 'http://127.0.0.1:18085/health' -TimeoutSec 10
Check ($health.status -eq 'healthy') 'Gateway responds with healthy status'
foreach ($acct in @('A0500','A1500')) {
    $result = Invoke-RestMethod -Uri "http://127.0.0.1:18085/balance/$acct" -TimeoutSec 10
    Check ($null -ne $result.balance) "Balance API works for $acct"
}
Write-Host 'PASS: Final non-destructive audit complete (post-failover cluster).' -ForegroundColor Green
