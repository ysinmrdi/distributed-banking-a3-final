$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/cluster.ps1')

& minikube -p banking-a3 kubectl -- get pods -n banking -o wide
if ($LASTEXITCODE -ne 0) { throw 'Could not inspect banking Pods.' }
& minikube -p banking-a3 kubectl -- get deployments,statefulsets,services,pvc,hpa -n banking
if ($LASTEXITCODE -ne 0) { throw 'Could not inspect Kubernetes resources.' }
& minikube -p banking-a3 kubectl -- top pods -n banking
if ($LASTEXITCODE -ne 0) { Write-Warning 'Pod metrics are unavailable; inspect metrics-server.' }

foreach ($s in @('a','b')) {
    $primary = Get-BankingPrimaryPod -Shard $s
    $replica = if ($primary -eq "shard-$s-primary-0") { "shard-$s-standby-0" } else { "shard-$s-rebuilt-0" }
    $db = "shard_${s}_db"
    Write-Host "`nShard $s : writable=$primary replica=$replica"
    & minikube -p banking-a3 kubectl -- exec -n banking $primary -- psql -U bankuser -d $db -c 'SELECT pg_is_in_recovery() AS is_standby; SELECT application_name,state,sync_state FROM pg_stat_replication; SELECT count(*) AS pending_prepared FROM pg_prepared_xacts;'
    if ($LASTEXITCODE -ne 0) { throw "Primary $primary check failed." }
    & minikube -p banking-a3 kubectl -- exec -n banking $replica -- psql -U bankuser -d $db -c 'SELECT pg_is_in_recovery() AS is_standby;'
    if ($LASTEXITCODE -ne 0) { throw "Replica $replica check failed." }
}
