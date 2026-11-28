$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/image.ps1')

& docker image inspect $BankingImage *> $null
if ($LASTEXITCODE -ne 0) {
    throw "Image $BankingImage is not available locally. Run .\ops\00-build-and-load.ps1 first."
}

Write-Host "Publishing $BankingImage to Docker Hub..."
& docker push $BankingImage
if ($LASTEXITCODE -ne 0) {
    throw "Docker Hub push failed. Confirm docker login and repository visibility."
}

Write-Host "PASS: Published image: $BankingImage" -ForegroundColor Green
Write-Host "Docker Hub: $DockerHubRepositoryUrl"
