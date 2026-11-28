$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$manifests = Join-Path $root 'k8s'
$assets = Join-Path $PSScriptRoot 'assets'

function KubeOutput([string[]]$Arguments) {
    $output = & minikube -p banking-a3 kubectl -- @Arguments
    if ($LASTEXITCODE -ne 0) { throw "Kubernetes query failed: $($Arguments -join ' ')" }
    return ($output | Out-String).Trim()
}

function Apply-Manifest([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) {
        throw "Required manifest is missing: $Path"
    }
    & minikube -p banking-a3 kubectl -- apply -f $Path
    if ($LASTEXITCODE -ne 0) { throw "Manifest apply failed: $Path" }
}

# The repository intentionally stores the tested post-failover DB manifests.
# Fresh clusters must use the original bootstrap assets. Select the appropriate
# files at apply time; never overwrite tracked k8s/*.yaml files on disk.
$namespace = KubeOutput -Arguments @('get','namespace/banking','-o','name','--ignore-not-found')
$isEmpty = ($namespace -eq '')
if (-not $isEmpty) {
    $present = KubeOutput -Arguments @('get','statefulsets,deployments,pvc','-n','banking','-o','name')
    $isEmpty = ($present -eq '')
}

$dbManifests = @{}
foreach ($s in @('a','b')) {
    $current = Join-Path $manifests "02-db-$s.yaml"
    $after = Join-Path $assets "02-db-$s.afterfailover.yaml"
    $initialName = if ($s -eq 'a') { '02-db-a.initial.yaml' } else { '02-db-b.beforefailover.saved.yaml' }
    $initial = Join-Path $assets $initialName

    foreach ($required in @($current,$after,$initial)) {
        if (-not (Test-Path -LiteralPath $required)) {
            throw "Required database manifest is missing: $required"
        }
    }

    $currentHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $current).Hash
    $afterHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $after).Hash
    $initialHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $initial).Hash

    if ($currentHash -ne $afterHash -and $currentHash -ne $initialHash) {
        throw "Shard $s manifest is not a recognized initial or post-failover version. No resources applied."
    }

    if ($isEmpty) {
        $dbManifests[$s] = $initial
        continue
    }

    $role = KubeOutput -Arguments @('get',"service/shard-$s-db",'-n','banking','-o=jsonpath={.spec.selector.role}')
    if ($role -eq 'primary') {
        $primaryReplicas = KubeOutput -Arguments @('get',"statefulset/shard-$s-primary",'-n','banking','-o=jsonpath={.spec.replicas}')
        $standbyReplicas = KubeOutput -Arguments @('get',"statefulset/shard-$s-standby",'-n','banking','-o=jsonpath={.spec.replicas}')
        if ($primaryReplicas -ne '1' -or $standbyReplicas -ne '1') {
            throw "Shard $s Service selects the original Primary, but StatefulSet replicas are primary=$primaryReplicas standby=$standbyReplicas. Refusing to alter an unexpected topology."
        }
        $dbManifests[$s] = $initial
    }
    elseif ($role -eq 'standby') {
        if ($currentHash -ne $afterHash) {
            throw "Shard $s is routed to the promoted Primary, but its checked-in YAML is not the verified post-failover manifest. Refusing unsafe apply."
        }
        $primaryReplicas = KubeOutput -Arguments @('get',"statefulset/shard-$s-primary",'-n','banking','-o=jsonpath={.spec.replicas}')
        $standbyReplicas = KubeOutput -Arguments @('get',"statefulset/shard-$s-standby",'-n','banking','-o=jsonpath={.spec.replicas}')
        $rebuiltReplicas = KubeOutput -Arguments @('get',"statefulset/shard-$s-rebuilt",'-n','banking','-o=jsonpath={.spec.replicas}')
        if ($primaryReplicas -ne '0' -or $standbyReplicas -ne '1' -or $rebuiltReplicas -ne '1') {
            throw "Shard $s post-failover StatefulSet replicas are unexpected: primary=$primaryReplicas standby=$standbyReplicas rebuilt=$rebuiltReplicas. Refusing unsafe apply."
        }
        $dbManifests[$s] = $after
    }
    else {
        throw "Unexpected or missing Shard $s Service selector '$role'. No resources applied."
    }
}

if ($isEmpty) {
    Write-Host 'Fresh installation detected: applying original Primary/Standby bootstrap manifests from ops/assets/.' -ForegroundColor Yellow
}
else {
    Write-Host 'Existing banking namespace detected: selecting database manifests to match live Service routing.'
}

$applyOrder = @(
    (Join-Path $manifests '00-namespace.yaml'),
    (Join-Path $manifests '01-common.yaml'),
    $dbManifests['a'],
    $dbManifests['b'],
    (Join-Path $manifests '03-apps.yaml'),
    (Join-Path $manifests '04-hpa.yaml'),
    (Join-Path $manifests '05-network-policy.yaml')
)

foreach ($file in $applyOrder) {
    Apply-Manifest $file
}

Write-Host 'Manifests applied without modifying local YAML files. Run 02-check.ps1 after Pods settle.' -ForegroundColor Green
