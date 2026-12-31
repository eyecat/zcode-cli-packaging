#Requires -Version 5.1
[CmdletBinding()]
param([string] $Version, [string] $AssetDirectory, [switch] $NoPathUpdate)
$ErrorActionPreference = 'Stop'
$repo = 'https://github.com/eyecat/zcode-cli-packaging'
if ($env:OS -ne 'Windows_NT') { throw 'Run install.ps1 on Windows.' }
# The PowerShell process can report AMD64 under emulation on a Windows ARM64 host.
$processor = Get-CimInstance -ClassName Win32_Processor -Property Architecture | Select-Object -First 1
$architecture = switch ($processor.Architecture) {
    9 { 'x64' }
    12 { 'arm64' }
    default { throw "Unsupported Windows processor architecture: $($processor.Architecture)" }
}
if (!$Version) {
    if ($AssetDirectory) { throw '-AssetDirectory requires -Version.' }
    $latest = & "$env:SystemRoot\System32\curl.exe" --disable --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --head --output NUL --write-out '%{url_effective}' "$repo/releases/latest"
    if ($LASTEXITCODE -ne 0 -or $latest -notmatch ('^' + [regex]::Escape($repo) + '/releases/tag/(v?\d+\.\d+\.\d+)$')) { throw 'Could not resolve the latest GitHub release.' }
    $Version = $Matches[1]
}
$tag = $Version
$Version = $tag -creplace '^v', ''
if ($Version -cnotmatch '^\d+\.\d+\.\d+$') { throw 'Expected a release version such as 4.2.0.' }
$asset = "zcode-v$Version-win32-$architecture.zip"
$installDir = if ($env:ZCODE_CLI_INSTALL_DIR) { $env:ZCODE_CLI_INSTALL_DIR } else { Join-Path $env:LOCALAPPDATA 'ZCode\CLI' }
$binDir = if ($env:ZCODE_CLI_BIN_DIR) { $env:ZCODE_CLI_BIN_DIR } else { Join-Path $env:LOCALAPPDATA 'ZCode\bin' }
foreach ($directory in @($installDir, $binDir)) {
    if ($directory -notmatch '^[a-zA-Z]:[\\/]') { throw 'Installation directories must be absolute local paths.' }
    [IO.Directory]::CreateDirectory($directory) | Out-Null
}
$installDir = [IO.Path]::GetFullPath($installDir)
$binDir = [IO.Path]::GetFullPath($binDir)
$launcher = Join-Path $binDir 'zcode.cmd'
$lock = Join-Path $installDir '.install-lock'
New-Item -ItemType Directory -Path $lock | Out-Null
$stage = Join-Path $installDir ('.stage-' + [guid]::NewGuid())
$shim = Join-Path $binDir ('.zcode-' + [guid]::NewGuid() + '.cmd')
try {
    if ((Test-Path -LiteralPath $launcher) -and (!(Test-Path -LiteralPath $launcher -PathType Leaf) -or
        !(Select-String -LiteralPath $launcher -Pattern '^rem zcode-cli-packaging launcher$' -Quiet))) {
        throw "Existing launcher preserved: $launcher"
    }
    New-Item -ItemType Directory -Path $stage | Out-Null
    $archive = Join-Path $stage $asset
    $checksumFile = "$archive.sha256"
    foreach ($file in @($asset, "$asset.sha256")) {
        $target = Join-Path $stage $file
        if ($AssetDirectory) { Copy-Item -LiteralPath (Join-Path $AssetDirectory $file) -Destination $target }
        else { Invoke-WebRequest -UseBasicParsing -Uri "$repo/releases/download/$tag/$file" -OutFile $target }
    }
    $expected = (Get-Content -LiteralPath $checksumFile -Raw).Trim()
    if ($expected -cnotmatch '^[0-9a-f]{64}$' -or (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant() -cne $expected) {
        throw 'Release checksum is invalid or does not match the archive.'
    }
    # Include the digest so a rebuilt package can coexist with an older copy of the same version.
    $destination = Join-Path $installDir "$Version-$expected"
    $candidate = $destination
    if (Test-Path -LiteralPath $destination) {
        $marker = Join-Path $destination '.release-sha256'
        if (!(Test-Path -LiteralPath $marker -PathType Leaf) -or (Get-Content -LiteralPath $marker -Raw).Trim() -cne $expected) {
            throw "Existing version directory preserved: $destination"
        }
    } else {
        Expand-Archive -LiteralPath $archive -DestinationPath $stage
        $candidate = Join-Path $stage 'zcode'
    }
    $candidateLauncher = Join-Path $candidate 'bin\zcode.cmd'
    if (!(Test-Path -LiteralPath $candidateLauncher -PathType Leaf) -or !(Test-Path -LiteralPath (Join-Path $candidate 'runtime\node.exe') -PathType Leaf)) {
        throw 'Archive is missing its bundled runtime or launcher.'
    }
    $installedVersion = & $candidateLauncher --version
    if ($LASTEXITCODE -ne 0 -or $installedVersion -ne $Version) { throw 'Installed launcher reported the wrong version.' }
    & $candidateLauncher --web --help | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Installed launcher could not start.' }
    if ($candidate -ne $destination) {
        [IO.File]::WriteAllText((Join-Path $candidate '.release-sha256'), $expected)
        [IO.Directory]::Move($candidate, $destination)
    }
    $targetLauncher = (Join-Path $destination 'bin\zcode.cmd').Replace('%', '%%')
    # Prefer a relative launcher path so the default works with non-ASCII Windows usernames.
    $rootUri = New-Object System.Uri ($binDir.TrimEnd('\') + '\')
    $targetUri = New-Object System.Uri (Join-Path $destination 'bin\zcode.cmd')
    $relative = [Uri]::UnescapeDataString($rootUri.MakeRelativeUri($targetUri).ToString()).Replace('/', '\')
    $command = if ($relative -match '^[a-zA-Z]:') { $targetLauncher } else { '%~dp0' + $relative.Replace('%', '%%') }
    $wrapper = "@echo off`r`nrem zcode-cli-packaging launcher`r`nsetlocal DisableDelayedExpansion`r`n`"$command`" %*`r`n"
    $encoding = [Text.Encoding]::Default
    [IO.File]::WriteAllText($shim, $wrapper, $encoding)
    if ([IO.File]::Exists($launcher)) { [IO.File]::Replace($shim, $launcher, $null) }
    else { [IO.File]::Move($shim, $launcher) }
    if (!$NoPathUpdate) {
        $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
        if ($binDir -notin ($userPath -split ';')) { [Environment]::SetEnvironmentVariable('Path', ((@($binDir, $userPath) | Where-Object { $_ }) -join ';'), 'User') }
        if ($binDir -notin ($env:Path -split ';')) { $env:Path = "$binDir;$env:Path" }
    }
    Write-Host "Installed ZCode $Version at $launcher"
} finally {
    if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
    if (Test-Path -LiteralPath $shim) { Remove-Item -LiteralPath $shim -Force }
    Remove-Item -LiteralPath $lock
}
