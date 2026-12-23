@echo off
setlocal DisableDelayedExpansion
set "VIBE_PORTABLE_SCRIPT=%~f0"
set "VIBE_PORTABLE_STICK=%~dp0"
powershell -NoLogo -NoProfile -Command "$s=[IO.File]::ReadAllText($env:VIBE_PORTABLE_SCRIPT);$a=$s.LastIndexOf('#PS-BEGIN');$b=$s.LastIndexOf('#PS-END');if($a-lt 0 -or $b-lt $a){throw 'Invalid update.cmd'};$s=$s.Substring($a+9,$b-$a-9);Invoke-Expression $s"
exit /b %errorlevel%
goto :eof

#PS-BEGIN
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$Stick = $env:VIBE_PORTABLE_STICK
if ([string]::IsNullOrEmpty($Stick) -or $Stick.Trim().Length -eq 0) { throw 'Stick path is missing.' }
$Base = $env:VIBE_PORTABLE_UPDATE_BASE
if ([string]::IsNullOrEmpty($Base)) { $Base = 'https://github.com/devilAPI/portable-vibe-cli/releases/download' }
while ($Base.EndsWith('/')) { $Base = $Base.Substring(0, $Base.Length - 1) }
$VersionUrl = $env:VIBE_PORTABLE_VERSION_URL
if ([string]::IsNullOrEmpty($VersionUrl)) { $VersionUrl = 'https://raw.githubusercontent.com/devilAPI/portable-vibe-cli/refs/heads/main/VERSION' }
$Work = Join-Path ([IO.Path]::GetTempPath()) ('portable-vibe-update-' + [guid]::NewGuid().ToString())
New-Item -ItemType Directory -Path $Work -Force | Out-Null

function Expand-ReleaseZip {
  param($ZipPath, $Destination)

  # Use safe .NET extraction when available (.NET 4.5+). Windows 7 systems
  # without it use the built-in Shell zip handler below.
  try { [Reflection.Assembly]::LoadWithPartialName('System.IO.Compression.FileSystem') | Out-Null } catch {}
  $zipFileType = [type]::GetType('System.IO.Compression.ZipFile, System.IO.Compression.FileSystem')
  if ($zipFileType -ne $null) {
    $archive = $zipFileType::OpenRead($ZipPath)
    try {
      $root = [IO.Path]::GetFullPath($Destination) + [IO.Path]::DirectorySeparatorChar
      foreach ($entry in $archive.Entries) {
        $normalized = $entry.FullName.Replace('\', '/')
        $parts = $normalized.Split([char[]]'/')
        if ([IO.Path]::IsPathRooted($normalized) -or $normalized.StartsWith('/') -or $parts -contains '..') {
          throw "Unsafe ZIP entry: $($entry.FullName)"
        }
        $target = [IO.Path]::GetFullPath((Join-Path $Destination $normalized))
        if (-not $target.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) {
          throw "Unsafe ZIP entry: $($entry.FullName)"
        }
        if ($normalized.EndsWith('/')) {
          New-Item -ItemType Directory -Path $target -Force | Out-Null
          continue
        }
        $parent = [IO.Path]::GetDirectoryName($target)
        [void][IO.Directory]::CreateDirectory($parent)
        $input = $entry.Open()
        $output = [IO.File]::Create($target)
        try {
          $input.CopyTo($output)
        } finally {
          $output.Close()
          $input.Close()
        }
      }
    } finally {
      $archive.Dispose()
    }
    return
  }

  # Shell.Application can extract ZIP files on Windows 7 without Expand-Archive.
  $shell = New-Object -ComObject Shell.Application
  $zipNamespace = $shell.NameSpace($ZipPath)
  if ($zipNamespace -eq $null) { throw 'Could not open the release ZIP.' }
  $extractNamespace = $shell.NameSpace($Destination)
  $extractNamespace.CopyHere($zipNamespace.Items(), 20)
}

try {
  # GitHub requires TLS 1.2. Newer Windows versions enable it automatically;
  # this also covers patched Windows 7 installations that support TLS 1.2.
  try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]3072
  } catch {
    # Keep the system default on installations without TLS 1.2 support.
  }

  $versionFile = Join-Path $Work 'VERSION'
  $client = New-Object System.Net.WebClient
  $client.Headers.Add('User-Agent', 'portable-vibe-cli-update')
  try {
    $client.DownloadFile($VersionUrl, $versionFile)
    $version = ([IO.File]::ReadAllText($versionFile)).Trim()
    if ($version.StartsWith('v')) { $version = $version.Substring(1) }
    if ($version -notmatch '^[0-9]+(\.[0-9]+)+$') { throw "Invalid version in $VersionUrl." }
    $zipName = "portable-vibe-cli-$version.zip"
    $releaseBase = "$Base/v$version"
    $zip = Join-Path $Work 'release.zip'
    $shaFile = Join-Path $Work 'release.sha256'
    $client.DownloadFile("$releaseBase/$zipName", $zip)
    $client.DownloadFile("$releaseBase/$zipName.sha256", $shaFile)
  } finally {
    $client.Dispose()
  }

  $expected = ([regex]::Match([IO.File]::ReadAllText($shaFile), '[0-9a-fA-F]{64}')).Value.ToLowerInvariant()
  $sha = New-Object System.Security.Cryptography.SHA256Managed
  $stream = [IO.File]::OpenRead($zip)
  try {
    $hash = $sha.ComputeHash($stream)
  } finally {
    $stream.Close()
    $sha.Dispose()
  }
  $actual = ([BitConverter]::ToString($hash)).Replace('-', '').ToLowerInvariant()
  if ($expected.Length -ne 64 -or $actual -ne $expected) { throw 'Release ZIP checksum mismatch.' }

  $extract = Join-Path $Work 'extract'
  New-Item -ItemType Directory -Path $extract -Force | Out-Null
  Expand-ReleaseZip -ZipPath $zip -Destination $extract

  $required = @('vibe-cli.exe', 'vibe-cli-linux-amd64', 'update.sh', 'update.cmd')
  $ready = $false
  for ($i = 0; $i -lt 300; $i++) {
    $ready = $true
    foreach ($file in $required) {
      if (-not (Test-Path -LiteralPath (Join-Path $extract $file) -PathType Leaf)) {
        $ready = $false
      }
    }
    if ($ready) { break }
    [Threading.Thread]::Sleep(500)
  }
  if (-not $ready) {
    foreach ($file in $required) {
      if (-not (Test-Path -LiteralPath (Join-Path $extract $file) -PathType Leaf)) {
        throw "Release ZIP is missing $file."
      }
    }
    throw 'Timed out extracting the release ZIP.'
  }

  $files = @('vibe-cli.exe', 'vibe-cli-linux-amd64', 'cleanup-credentials.exe', 'cleanup-credentials.sh', 'README.md', 'GITHUB.url', 'update.sh', 'update.cmd', '.env')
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
      $temp = Join-Path $Stick ('.' + $file + '.new')
      Copy-Item -LiteralPath $source -Destination $temp -Force
      Move-Item -LiteralPath $temp -Destination $target -Force
    }
  } catch {
    foreach ($file in $installed) {
      $target = Join-Path $Stick $file
      $backupFile = Join-Path $backup $file
      if (Test-Path -LiteralPath $backupFile) {
        $rollback = Join-Path $Stick ('.' + $file + '.rollback')
        Copy-Item -LiteralPath $backupFile -Destination $rollback -Force
        Move-Item -LiteralPath $rollback -Destination $target -Force
      } else {
        Remove-Item -LiteralPath $target -Force -ErrorAction SilentlyContinue
      }
      Remove-Item -LiteralPath (Join-Path $Stick ('.' + $file + '.new')) -Force -ErrorAction SilentlyContinue
    }
    throw
  }

  Write-Host "Updated $Stick from portable-vibe-cli $version."
  Write-Host 'Existing .env and .vibe files were preserved.'
} finally {
  Remove-Item -LiteralPath $Work -Recurse -Force -ErrorAction SilentlyContinue
}
exit 0
#PS-END
