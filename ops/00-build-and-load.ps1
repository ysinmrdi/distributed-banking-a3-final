$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/image.ps1')

$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path

function Run([string]$Command, [string[]]$Arguments) {
    & $Command @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "$Command failed (exit $LASTEXITCODE): $($Arguments -join ' ')"
    }
}

function Ensure-DockerImage([string]$Image, [string]$MirrorImage) {
    Write-Host "Pulling official image: $Image"
    & docker pull $Image 2>&1 | Out-Null
    if ($LASTEXITCODE -eq 0) { return }

    if (-not [string]::IsNullOrWhiteSpace($MirrorImage)) {
        Write-Warning "Official pull failed. Trying configured mirror: $MirrorImage"
        & docker pull $MirrorImage 2>&1 | Out-Null
        if ($LASTEXITCODE -eq 0) {
            Run 'docker' @('tag', $MirrorImage, $Image)
            return
        }
    }

    & docker image inspect $Image *> $null
    if ($LASTEXITCODE -eq 0) {
        Write-Warning "Using previously cached image after pull attempts failed: $Image"
        return
    }

    throw "Could not obtain $Image from Docker Hub, the configured mirror, or the local cache."
}

Ensure-DockerImage $PythonBaseImage $PythonMirrorImage
Ensure-DockerImage $PostgresImage $PostgresMirrorImage

Write-Host "`nBuilding application image from source..."
Run 'docker' @(
    'build',
    '--pull=false',
    '--build-arg', "PIP_INDEX_URL=$PipIndexUrl",
    '--build-arg', "APP_VERSION=$BankingImageVersion",
    '-t', $BankingImage,
    '-t', $LocalBankingImage,
    $root
)

Write-Host "`nLoading application and PostgreSQL images into Minikube..."
Run 'minikube' @('-p','banking-a3','image','load',$BankingImage)
Run 'minikube' @('-p','banking-a3','image','load',$PostgresImage)

Write-Host "`nPASS: Source-built application image and PostgreSQL image are loaded into Minikube." -ForegroundColor Green
Write-Host "Kubernetes application image: $BankingImage"
Write-Host "Local build alias (not used by Kubernetes manifests): $LocalBankingImage"
