# Update portable-vibe-cli files from the latest GitHub release.
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$Repo = 'devilAPI/portable-vibe-cli'
$Base = if ($env:VIBE_PORTABLE_UPDATE_BASE) { $env:VIBE_PORTABLE_UPDATE_BASE } else { "https://github.com/$Repo/releases/latest/download" }
$Base = $Base.TrimEnd('/')
$Stick = $PSScriptRoot
$Work = Join-Path ([System.IO.Path]::GetTempPath()) ("portable-vibe-update-" + [guid]::NewGuid().ToString())
New-Item -ItemType Directory -Path $Work -Force | Out-Null

try {
    $zip = Join-Path $Work 'portable-vibe-cli-latest.zip'
    $shaFile = Join-Path $Work 'portable-vibe-cli-latest.zip.sha256'
    Invoke-WebRequest -UseBasicParsing -Uri "$Base/portable-vibe-cli-latest.zip" -OutFile $zip
    Invoke-WebRequest -UseBasicParsing -Uri "$Base/portable-vibe-cli-latest.zip.sha256" -OutFile $shaFile

    $expected = (Get-Content -LiteralPath $shaFile -Raw).Trim().Split()[0].ToLowerInvariant()
    $actual = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace($expected) -or $actual -ne $expected) {
        throw 'Release ZIP checksum mismatch.'
    }

    $extract = Join-Path $Work 'extract'
    Expand-Archive -LiteralPath $zip -DestinationPath $extract -Force

    $required = @('vibe-cli.exe', 'vibe-cli-linux-amd64', 'update.sh', 'update.ps1')
    foreach ($file in $required) {
        if (-not (Test-Path -LiteralPath (Join-Path $extract $file) -PathType Leaf)) {
            throw "Release ZIP is missing $file."
        }
    }

    $files = @(
        'vibe-cli.exe', 'vibe-cli-linux-amd64', 'cleanup-credentials.exe',
        'cleanup-credentials.sh', 'README.md', 'GITHUB.url', 'update.sh',
        'update.ps1', '.env'
    )
    $backup = Join-Path $Work 'backup'
    New-Item -ItemType Directory -Path $backup -Force | Out-Null
    $installed = @()

    try {
        foreach ($file in $files) {
            $source = Join-Path $extract $file
            if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { continue }
            $target = Join-Path $Stick $file
            if ($file -eq '.env' -and (Test-Path -LiteralPath $target)) { continue }

            if (Test-Path -LiteralPath $target) {
                Copy-Item -LiteralPath $target -Destination (Join-Path $backup $file) -Force
            }
            $installed += $file
            $temp = Join-Path $Stick (".$file.new")
            Copy-Item -LiteralPath $source -Destination $temp -Force
            Move-Item -LiteralPath $temp -Destination $target -Force
        }
    } catch {
        foreach ($file in $installed) {
            $target = Join-Path $Stick $file
            $backupFile = Join-Path $backup $file
            if (Test-Path -LiteralPath $backupFile) {
                $rollback = Join-Path $Stick (".$file.rollback")
                Copy-Item -LiteralPath $backupFile -Destination $rollback -Force
                Move-Item -LiteralPath $rollback -Destination $target -Force
            } else {
                Remove-Item -LiteralPath $target -Force -ErrorAction SilentlyContinue
            }
            Remove-Item -LiteralPath (Join-Path $Stick (".$file.new")) -Force -ErrorAction SilentlyContinue
        }
        throw
    }

    Write-Host "Updated $Stick from the latest GitHub release."
    Write-Host 'Existing .env and .vibe files were preserved.'
} finally {
    Remove-Item -LiteralPath $Work -Recurse -Force -ErrorAction SilentlyContinue
}
