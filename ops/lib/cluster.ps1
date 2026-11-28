# Resolve the writable database Pod from the live Service selector.
# After a managed failover, the pod ending in "standby-0" is the new primary.
function Get-BankingPrimaryPod([ValidateSet('a','b')][string]$Shard) {
    $service = "shard-$Shard-db"
    $value = & minikube -p banking-a3 kubectl -- get "service/$service" -n banking '-o=jsonpath={.spec.selector.role}'
    if ($LASTEXITCODE -ne 0) { throw "Cannot inspect the $service selector." }
    $role = ($value | Out-String).Trim()
    if ($role -notin @('primary','standby')) {
        throw "Unexpected $service role '$role'; refusing to guess which Pod is writable."
    }
    $pod = "shard-$Shard-$role-0"
    & minikube -p banking-a3 kubectl -- get "pod/$pod" -n banking -o name | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Writable DB Pod $pod is unavailable." }
    return $pod
}
