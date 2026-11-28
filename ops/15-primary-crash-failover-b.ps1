$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$assets = Join-Path $PSScriptRoot 'assets'
$manifest = Join-Path $root 'k8s\02-db-b.yaml'

function Kube([string[]]$Arguments) {
    & minikube -p banking-a3 kubectl -- @Arguments
    if ($LASTEXITCODE -ne 0) { throw "Kubernetes command failed: $($Arguments -join ' ')" }
}
function KubeValue([string[]]$Arguments) {
    $output = & minikube -p banking-a3 kubectl -- @Arguments
    if ($LASTEXITCODE -ne 0) { throw "Kubernetes command failed: $($Arguments -join ' ')" }
    return ($output -join "`n").Trim()
}
function Sql([string]$Pod, [string]$Query) {
    $output = & minikube -p banking-a3 kubectl -- exec -n banking $Pod -- psql -X -v ON_ERROR_STOP=1 -U bankuser -d shard_b_db -t -A -c $Query
    if ($LASTEXITCODE -ne 0) { throw "SQL command failed on $Pod" }
    return ($output -join "`n").Trim()
}
function Required([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw "STOP: $Message" }
}

Write-Host '[1/6] Verifying original shard B topology and transaction safety...'
$role = KubeValue -Arguments @('get','service/shard-b-db','-n','banking','-o','jsonpath={.spec.selector.role}')
if ($role -eq 'standby') {
    Required ((KubeValue -Arguments @('get','statefulset/shard-b-primary','-n','banking','-o','jsonpath={.spec.replicas}')) -eq '0') 'Old primary is not fenced.'
    Required ((Sql 'shard-b-standby-0' 'SELECT pg_is_in_recovery();') -eq 'f') 'Promoted server is not a primary.'
    Required ((Sql 'shard-b-rebuilt-0' 'SELECT pg_is_in_recovery();') -eq 't') 'Replacement is not a standby.'
    Required ((Sql 'shard-b-standby-0' "SELECT count(*) FROM pg_stat_replication WHERE application_name='standby_b' AND state='streaming' AND sync_state='sync';") -eq '1') 'No synchronous replication to replacement.'
    Write-Host 'PASS: Shard B failover has already been completed and is healthy.' -ForegroundColor Green
    exit 0
}
Required ($role -eq 'primary') 'Unexpected Service selector; no changes made.'
Required ((KubeValue -Arguments @('get','statefulset/shard-b-primary','-n','banking','-o','jsonpath={.spec.replicas}')) -eq '1') 'Original primary StatefulSet replica count is not 1.'
Required ((KubeValue -Arguments @('get','statefulset/shard-b-standby','-n','banking','-o','jsonpath={.spec.replicas}')) -eq '1') 'Original standby StatefulSet replica count is not 1.'
Required ((Sql 'shard-b-primary-0' 'SELECT pg_is_in_recovery();') -eq 'f') 'Original primary is not writable.'
Required ((Sql 'shard-b-standby-0' 'SELECT pg_is_in_recovery();') -eq 't') 'Original standby is not in recovery.'
Required ((Sql 'shard-b-primary-0' 'SELECT count(*) FROM pg_prepared_xacts;') -eq '0') 'There are prepared transactions; aborting to protect 2PC.'
Required ((Sql 'shard-b-primary-0' "SELECT count(*) FROM pg_stat_replication WHERE application_name='standby_b' AND state='streaming' AND sync_state='sync';") -eq '1') 'Synchronous standby is not streaming.'
$fingerprintSql = "SELECT count(*)::text || '|' || coalesce(sum(balance),0)::text || '|' || md5(string_agg(account_id || ':' || balance::text, ';' ORDER BY account_id)) FROM accounts;"
$before = Sql 'shard-b-primary-0' $fingerprintSql
Required ($before -eq (Sql 'shard-b-standby-0' $fingerprintSql)) 'Account data differs between primary and standby.'
$accountBefore = Sql 'shard-b-primary-0' "SELECT account_id || '=' || balance::text FROM accounts WHERE account_id IN ('A1500','A1501') ORDER BY account_id;"
$restartBefore = [int](KubeValue -Arguments @('get','pod/shard-b-primary-0','-n','banking','-o','jsonpath={.status.containerStatuses[0].restartCount}'))
Write-Host "Before failure: $accountBefore | account checksum: $before"
Write-Host 'IMPORTANT: Do not run independent bank operations until this script finishes.'

Write-Host '[2/6] Abruptly stopping PostgreSQL, then fencing its StatefulSet...'
# Unlike shard A, shard B's kubectl exec process runs as root. PostgreSQL
# itself runs as postgres; pg_ctl must be invoked as that database owner.
$execUid = KubeValue -Arguments @('exec','-n','banking','shard-b-primary-0','--','id','-u')
Required ($execUid -eq '0') 'Unexpected shard B exec user; crash not attempted. Inspect container securityContext.'

# pg_ctl immediate terminates the PostgreSQL server without clean shutdown.
# kubectl exec normally exits 137 because its target container dies.
$oldPreference = $ErrorActionPreference
try {
    $ErrorActionPreference = 'Continue'
    & minikube -p banking-a3 kubectl -- exec -n banking shard-b-primary-0 -- gosu postgres pg_ctl -D /var/lib/postgresql/data/pgdata stop -m immediate
    $crashExit = $LASTEXITCODE
}
finally { $ErrorActionPreference = $oldPreference }
Required (($crashExit -eq 137) -or ($crashExit -eq 0)) "Crash command unexpectedly exited $crashExit; promotion aborted."
# Fence before promoting, irrespective of whether Kubernetes has already restarted the process.
Kube -Arguments @('scale','statefulset/shard-b-primary','--replicas=0','-n','banking')
Kube -Arguments @('wait','--for=delete','pod/shard-b-primary-0','-n','banking','--timeout=180s')
Required ((KubeValue -Arguments @('get','statefulset/shard-b-primary','-n','banking','-o','jsonpath={.spec.replicas}')) -eq '0') 'Original primary was not fenced.'
Required ((KubeValue -Arguments @('get','pod/shard-b-primary-0','-n','banking','-o','name','--ignore-not-found')) -eq '') 'Original primary Pod still exists; do not promote.'
Write-Host 'Fencing verified: no old primary Pod and StatefulSet replicas=0.'

Write-Host '[3/6] Promoting only the remaining standby...'
Required ((Sql 'shard-b-standby-0' 'SELECT pg_is_in_recovery();') -eq 't') 'Standby unexpectedly writable before promotion.'
Required ((Sql 'shard-b-standby-0' 'SELECT pg_promote(true,60);') -eq 't') 'Promotion failed.'
Required ((Sql 'shard-b-standby-0' 'SELECT pg_is_in_recovery();') -eq 'f') 'Promotion did not create a writable primary.'
Required ((Sql 'shard-b-standby-0' $fingerprintSql) -eq $before) 'Account checksum changed on promotion.'

Write-Host '[4/6] Rebuilding synchronous replica from new primary...'
Sql 'shard-b-standby-0' "ALTER SYSTEM SET synchronous_standby_names = '';" | Out-Host
Required ((Sql 'shard-b-standby-0' 'SELECT pg_reload_conf();') -eq 't') 'Failed to reload promotion config.'
Kube -Arguments @('apply','-f',(Join-Path $assets '15-shard-b-rebuilt.yaml'))
Kube -Arguments @('rollout','status','statefulset/shard-b-rebuilt','-n','banking','--timeout=300s')
Required ((Sql 'shard-b-rebuilt-0' 'SELECT pg_is_in_recovery();') -eq 't') 'Rebuilt database is not read-only.'
Required ((Sql 'shard-b-rebuilt-0' $fingerprintSql) -eq $before) 'Rebuilt standby differs from old primary.'
Sql 'shard-b-standby-0' "ALTER SYSTEM SET synchronous_standby_names = 'FIRST 1 (standby_b)';" | Out-Host
Required ((Sql 'shard-b-standby-0' 'SELECT pg_reload_conf();') -eq 't') 'Failed to re-enable synchronous replication.'
Required ((Sql 'shard-b-standby-0' "SELECT count(*) FROM pg_stat_replication WHERE application_name='standby_b' AND state='streaming' AND sync_state='sync';") -eq '1') 'Synchronous replication to rebuilt standby was not restored.'

Write-Host '[5/6] Saving the fenced topology in Kubernetes manifests and switching routing...'
# Keep the pre-failover manifest outside k8s/ so ops/01-install.ps1 does not reapply an old primary.
$backup = Join-Path $assets '02-db-b.beforefailover.saved.yaml'
if (-not (Test-Path -LiteralPath $backup)) { Copy-Item -LiteralPath $manifest -Destination $backup }
Copy-Item -LiteralPath (Join-Path $assets '02-db-b.afterfailover.yaml') -Destination $manifest -Force
Kube -Arguments @('apply','-f',$manifest)
Required ((KubeValue -Arguments @('get','service/shard-b-db','-n','banking','-o','jsonpath={.spec.selector.role}')) -eq 'standby') 'Gateway-facing DB Service was not switched.'
Required ((KubeValue -Arguments @('get','statefulset/shard-b-primary','-n','banking','-o','jsonpath={.spec.replicas}')) -eq '0') 'Old primary StatefulSet was unexpectedly reactivated.'

Write-Host '[6/6] Final accounting and PostgreSQL checks...'
Required ((Sql 'shard-b-standby-0' $fingerprintSql) -eq $before) 'Account data changed unexpectedly.'
Required ((Sql 'shard-b-rebuilt-0' $fingerprintSql) -eq $before) 'Replica account data mismatch.'
Required ((Sql 'shard-b-standby-0' 'SELECT count(*) FROM pg_prepared_xacts;') -eq '0') 'Prepared transactions remain.'
Required ((Sql 'shard-b-standby-0' 'SELECT pg_is_in_recovery();') -eq 'f') 'New primary is not writable.'
Required ((Sql 'shard-b-rebuilt-0' 'SELECT pg_is_in_recovery();') -eq 't') 'Rebuilt standby is not read-only.'
$accountAfter = Sql 'shard-b-standby-0' "SELECT account_id || '=' || balance::text FROM accounts WHERE account_id IN ('A1500','A1501') ORDER BY account_id;"
Write-Host "Accounts before: $accountBefore"
Write-Host "Accounts after:  $accountAfter"
Write-Host "Validated $before; original primary fenced, standby promoted, new synchronous replica ready." -ForegroundColor Green
Write-Host 'PASS: Shard B crash + managed failover + new standby + balance integrity.' -ForegroundColor Green
Write-Host 'Saved topology in k8s/02-db-b.yaml; old manifest backup is in ops/assets/.'
