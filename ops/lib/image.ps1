# Single application image shared by Bank A, Bank B, Gateway and Coordinator.
# Update the repository/tag here when publishing a new application version.
$DockerHubNamespace = 'yasinmoradi'
$DockerHubRepository = 'distributed-banking-a3'
$BankingImageVersion = '1.0.0'
$BankingImage = '{0}/{1}:{2}' -f $DockerHubNamespace, $DockerHubRepository, $BankingImageVersion
$DockerHubRepositoryUrl = "https://hub.docker.com/r/$DockerHubNamespace/$DockerHubRepository"

$LocalBankingImage = 'banking-a3:local'
$RollingTestImage = 'banking-a3:rolling-v2'
$PythonBaseImage = 'python:3.12-slim'
$PostgresImage = 'postgres:16'

# Override before running a build if the default PyPI endpoint is unreachable:
#   $env:PIP_INDEX_URL = 'https://mirrors.aliyun.com/pypi/simple/'
if ([string]::IsNullOrWhiteSpace($env:PIP_INDEX_URL)) {
    $PipIndexUrl = 'https://pypi.org/simple'
} else {
    $PipIndexUrl = $env:PIP_INDEX_URL
}

# Optional public mirrors used only if the official image pull fails.
$PythonMirrorImage = 'swr.cn-north-4.myhuaweicloud.com/ddn-k8s/docker.io/library/python:3.12-slim'
$PostgresMirrorImage = 'swr.cn-north-4.myhuaweicloud.com/ddn-k8s/docker.io/postgres:16'
