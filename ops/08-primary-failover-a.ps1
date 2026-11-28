$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$assets = Join-Path $PSScriptRoot 'assets'
$manifest = Join-Path $root 'k8s\02-db-a.yaml'

function Kube([string[]]$Arguments) {
    & minikube -p banking-a3 kubectl -- @Arguments
    if ($LASTEXITCODE -ne 0) { throw "Kubernetes command failed: $($Arguments -join ' ')" }
}
function Sql([string]$Pod, [string]$Query) {
    $output = & minikube -p banking-a3 kubectl -- exec -n banking $Pod -- psql -U bankuser -d shard_a_db -t -A -c $Query
    if ($LASTEXITCODE -ne 0) { throw "SQL command failed on $Pod" }
    return ($output -join "`n").Trim()
}
function Required([bool]$Test, [string]$Message) {
    if (-not $Test) { throw $Message }
}

$serviceRole = & minikube -p banking-a3 kubectl -- get service shard-a-db -n banking -o 'jsonpath={.spec.selector.role}'
if ($LASTEXITCODE -ne 0) { throw 'Database Service not found' }
if ($serviceRole -eq 'standby') {
    Write-Host 'Failover routing already active; checking its current state.'
    Required ((Sql 'shard-a-standby-0' 'SELECT pg_is_in_recovery();') -eq 'f') 'Promoted database is not writable.'
    Required ((Sql 'shard-a-rebuilt-0' 'SELECT pg_is_in_recovery();') -eq 't') 'Rebuilt replica is not in recovery.'
    Required ((Sql 'shard-a-standby-0' "SELECT count(*) FROM pg_stat_replication WHERE application_name='standby_a' AND state='streaming' AND sync_state='sync';") -eq '1') 'New standby is not streaming synchronously.'
    Write-Host 'PASS: Shard A failover state is healthy.' -ForegroundColor Green
    exit 0
}
Required ($serviceRole -eq 'primary') 'Unexpected Service selector. Aborting.'
Required ((Sql 'shard-a-primary-0' 'SELECT pg_is_in_recovery();') -eq 'f') 'Original primary is not writable.'
Required ((Sql 'shard-a-standby-0' 'SELECT pg_is_in_recovery();') -eq 't') 'Existing standby is not in recovery.'
Required ((Sql 'shard-a-primary-0' 'SELECT count(*) FROM pg_prepared_xacts;') -eq '0') 'Prepared transactions exist; stop and resolve them first.'
Required ((Sql 'shard-a-primary-0' "SELECT count(*) FROM pg_stat_replication WHERE application_name='standby_a' AND state='streaming' AND sync_state='sync';") -eq '1') 'Synchronous standby not available.'
$beforePrimary = Sql 'shard-a-primary-0' "SELECT balance FROM accounts WHERE account_id='A0500';"
$beforeStandby = Sql 'shard-a-standby-0' "SELECT balance FROM accounts WHERE account_id='A0500';"
Required ($beforePrimary -eq $beforeStandby) 'Primary/standby balances disagree.'
Write-Host "Verified balance on both copies: $beforePrimary"
Write-Host 'Fencing original primary...'
Kube -Arguments @('scale','statefulset/shard-a-primary','--replicas=0','-n','banking')
Kube -Arguments @('wait','--for=delete','pod/shard-a-primary-0','-n','banking','--timeout=150s')
Write-Host 'Original primary is stopped. Promoting the synchronized standby...'
Required ((Sql 'shard-a-standby-0' 'SELECT pg_promote(true,60);') -eq 't') 'PostgreSQL promotion failed.'
Required ((Sql 'shard-a-standby-0' 'SELECT pg_is_in_recovery();') -eq 'f') 'Promoted server is still read-only.'
Required ((Sql 'shard-a-standby-0' "SELECT balance FROM accounts WHERE account_id='A0500';") -eq $beforePrimary) 'Account balance mismatch after promotion.'
Write-Host 'Rebuilding a physical standby from the promoted primary...'
Sql 'shard-a-standby-0' "ALTER SYSTEM SET synchronous_standby_names = '';" | Out-Host
Required ((Sql 'shard-a-standby-0' 'SELECT pg_reload_conf();') -eq 't') 'PostgreSQL config reload failed.'
Kube -Arguments @('apply','-f',(Join-Path $assets '08-shard-a-rebuilt.yaml'))
Kube -Arguments @('rollout','status','statefulset/shard-a-rebuilt','-n','banking','--timeout=300s')
Required ((Sql 'shard-a-rebuilt-0' 'SELECT pg_is_in_recovery();') -eq 't') 'New standby is writable; refusing routing switch.'
Required ((Sql 'shard-a-rebuilt-0' "SELECT balance FROM accounts WHERE account_id='A0500';") -eq $beforePrimary) 'New standby balance mismatch.'
Sql 'shard-a-standby-0' "ALTER SYSTEM SET synchronous_standby_names = 'FIRST 1 (standby_a)';" | Out-Host
Required ((Sql 'shard-a-standby-0' 'SELECT pg_reload_conf();') -eq 't') 'Synchronous standby configuration reload failed.'
$sync = Sql 'shard-a-standby-0' "SELECT count(*) FROM pg_stat_replication WHERE application_name='standby_a' AND state='streaming' AND sync_state='sync';"
Required ($sync -eq '1') 'New standby is not synchronous; clients will remain disconnected.'
Write-Host 'New synchronous replica verified. Persisting the new topology and switching Service...'
Copy-Item -LiteralPath (Join-Path $assets '02-db-a.afterfailover.yaml') -Destination $manifest -Force
Kube -Arguments @('apply','-f',$manifest)
$role = & minikube -p banking-a3 kubectl -- get service shard-a-db -n banking -o 'jsonpath={.spec.selector.role}'
Required ($role -eq 'standby') 'Service was not switched to the promoted primary.'
$oldCount = & minikube -p banking-a3 kubectl -- get statefulset shard-a-primary -n banking -o 'jsonpath={.spec.replicas}'
Required ($oldCount -eq '0') 'Old primary is not fenced.'
$check = Sql 'shard-a-standby-0' "SELECT balance FROM accounts WHERE account_id='A0500';"
Required ($check -eq $beforePrimary) 'Balance after switch differs.'
Write-Host "PASS: Primary failure/recovery, synchronous standby restored, balance=$check; old primary remains fenced." -ForegroundColor Green
Write-Host 'The k8s/02-db-a.yaml file was updated to match the live failover state.'
