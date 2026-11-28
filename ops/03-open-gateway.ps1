$ErrorActionPreference = 'Stop'
Write-Host 'Keep this PowerShell window open. Gateway URL: http://127.0.0.1:18085'
& minikube -p banking-a3 kubectl -- port-forward -n banking service/gateway 18085:8000 --address 127.0.0.1
