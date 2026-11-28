$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/image.ps1')

function Run([string]$Command, [string[]]$Arguments) {
    & $Command @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "$Command failed (exit $LASTEXITCODE): $($Arguments -join ' ')"
    }
}

function Ensure-DockerImage([string]$Image, [string]$MirrorImage) {
    & docker pull $Image 2>&1 | Out-Null
    if ($LASTEXITCODE -eq 0) { return }

    if (-not [string]::IsNullOrWhiteSpace($MirrorImage)) {
        Write-Warning "Official pull failed. Trying mirror: $MirrorImage"
        & docker pull $MirrorImage 2>&1 | Out-Null
        if ($LASTEXITCODE -eq 0) {
            Run 'docker' @('tag', $MirrorImage, $Image)
            return
        }
    }

    & docker image inspect $Image *> $null
    if ($LASTEXITCODE -eq 0) {
        Write-Warning "Using cached image: $Image"
        return
    }
    throw "Could not obtain $Image."
}

Write-Host "Pulling the public application image: $BankingImage"
Run 'docker' @('pull', $BankingImage)

Write-Host "Preparing PostgreSQL image: $PostgresImage"
Ensure-DockerImage $PostgresImage $PostgresMirrorImage

# The Python base image is needed if the rolling-update diagnostic is run,
# because that test builds a temporary image from the supplied Dockerfile.
Write-Host "Preparing Python build base: $PythonBaseImage"
Ensure-DockerImage $PythonBaseImage $PythonMirrorImage

Write-Host "Loading images into Minikube profile banking-a3..."
Run 'minikube' @('-p','banking-a3','image','load',$BankingImage)
Run 'minikube' @('-p','banking-a3','image','load',$PostgresImage)

Write-Host "PASS: Public application image and PostgreSQL image are ready in Minikube." -ForegroundColor Green
