$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$files = @(Get-ChildItem -LiteralPath $root -Recurse -File -Filter '*.ps1' |
    Where-Object { $_.FullName -notmatch '[\\/](\.git|\.venv|venv)[\\/]' })

$failed = @()
foreach ($file in $files) {
    $tokens = $null
    $parseErrors = $null
    [System.Management.Automation.Language.Parser]::ParseFile(
        $file.FullName,
        [ref]$tokens,
        [ref]$parseErrors
    ) | Out-Null

    if ($parseErrors.Count -gt 0) {
        foreach ($parseError in $parseErrors) {
            $failed += [pscustomobject]@{
                File = $file.FullName.Substring($root.Length + 1)
                Line = $parseError.Extent.StartLineNumber
                Message = $parseError.Message
            }
        }
    }
}

if ($failed.Count -gt 0) {
    $failed | Format-Table -AutoSize | Out-Host
    throw "PowerShell syntax validation failed for $($failed.Count) parser error(s)."
}

Write-Host "PASS: PowerShell parser validated $($files.Count) script files." -ForegroundColor Green
