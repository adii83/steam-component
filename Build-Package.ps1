#requires -Version 5.1
[CmdletBinding()]
param(
    [string]$Version,
    [string]$SourceDirectory,
    [string]$OutputDirectory
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression
if ([string]::IsNullOrWhiteSpace($SourceDirectory)) { $SourceDirectory = Join-Path $PSScriptRoot 'files' }
if ([string]::IsNullOrWhiteSpace($OutputDirectory)) { $OutputDirectory = Join-Path $PSScriptRoot 'release' }

$managedNames = @('dwmapi.dll', 'dwmapi.exp', 'dwmapi.lib', 'lua_static.lib',
    'OpenSteamTool.dll', 'OpenSteamTool.exp', 'OpenSteamTool.lib',
    'xinput1_4.dll', 'xinput1_4.exp', 'xinput1_4.lib')
$bootstrapNames = @('initialize.ps1', 'Deploy-Local.ps1', 'dll/cloud_redirect.dll', 'dll/cloud_redirect.dll.sha256')
$expectedNames = @($managedNames) + @($bootstrapNames)
$assetNames = @('steam-components.zip', 'components-manifest.json')

function Assert-SafePath([string]$Path) {
    $full = [IO.Path]::GetFullPath($Path).TrimEnd('\', '/')
    if ($full -eq [IO.Path]::GetPathRoot($full).TrimEnd('\', '/')) { throw 'A drive root cannot be used.' }
    $ancestor = $full
    while ($ancestor) {
        if (Test-Path -LiteralPath $ancestor) {
            if ((Get-Item -LiteralPath $ancestor -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw "Junctions/symbolic links are not allowed: $ancestor"
            }
        }
        $ancestor = [IO.Path]::GetDirectoryName($ancestor)
    }
    return $full
}

function Get-Sha256([IO.Stream]$Stream) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash($Stream))).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
}

if ([string]::IsNullOrWhiteSpace($Version)) {
    $Version = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'version.txt')).Trim()
}
if ($Version -notmatch '^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$') {
    throw 'Use a package version such as 1.0.0 in version.txt or -Version.'
}
$sourceRoot = Assert-SafePath $SourceDirectory
$outputRoot = Assert-SafePath $OutputDirectory
if (-not [IO.Directory]::Exists($sourceRoot)) { throw "Source folder not found: $sourceRoot" }
$sourcePrefix = $sourceRoot + [IO.Path]::DirectorySeparatorChar
$outputPrefix = $outputRoot + [IO.Path]::DirectorySeparatorChar
if ($sourceRoot -ieq $outputRoot -or $outputRoot.StartsWith($sourcePrefix, [StringComparison]::OrdinalIgnoreCase) -or
    $sourceRoot.StartsWith($outputPrefix, [StringComparison]::OrdinalIgnoreCase)) {
    throw 'Source and release folders must be separate, not nested.'
}
[IO.Directory]::CreateDirectory($outputRoot) | Out-Null
$lock = [IO.File]::Open((Join-Path $PSScriptRoot '.package-build.lock'),
    [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
$stage = $null
$keepStage = $false
try {
    # Walk without following directory links; only the approved fourteen files may ship.
    $pending = New-Object 'System.Collections.Generic.Queue[string]'
    $pending.Enqueue($sourceRoot)
    $found = @{}
    while ($pending.Count) {
        foreach ($item in Get-ChildItem -LiteralPath $pending.Dequeue() -Force) {
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Linked source is not allowed: $($item.FullName)" }
            if ($item.PSIsContainer) { $pending.Enqueue($item.FullName); continue }
            $relative = $item.FullName.Substring($sourcePrefix.Length).Replace('\', '/')
            if ($relative -notin $expectedNames) { throw "Unexpected file in files folder: $relative (UnRAR is excluded)." }
            $found[$relative] = $item.FullName
        }
    }
    foreach ($relative in $expectedNames) {
        if (-not $found.ContainsKey($relative)) { throw "Required source file is missing: $relative. Existing release kept." }
    }
    foreach ($name in $assetNames) {
        $destination = Assert-SafePath (Join-Path $outputRoot $name)
        if (Test-Path -LiteralPath $destination) {
            if (-not [IO.File]::Exists($destination)) { throw "Release destination is not a file: $name" }
            if ([IO.File]::GetAttributes($destination) -band [IO.FileAttributes]::ReadOnly) { throw "Release destination is read-only: $name" }
        }
    }
    $stage = Join-Path $outputRoot ('.build-' + [guid]::NewGuid().ToString('N'))
    [IO.Directory]::CreateDirectory($stage) | Out-Null
    $zipPath = Join-Path $stage $assetNames[0]
    $managedHashes = [ordered]@{}
    $bootstrapHashes = [ordered]@{}
    $zipFile = [IO.File]::Open($zipPath, [IO.FileMode]::CreateNew, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    try {
        $zip = [IO.Compression.ZipArchive]::new($zipFile, [IO.Compression.ZipArchiveMode]::Create, $true)
        try {
            foreach ($relative in $expectedNames) {
                # One locked read handle supplies both the hash and ZIP entry bytes.
                $inputFile = [IO.File]::Open($found[$relative], [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
                try {
                    if ($inputFile.Length -eq 0) { throw "Source file is empty: $relative" }
                    $hash = Get-Sha256 $inputFile
                    $inputFile.Position = 0
                    $entry = $zip.CreateEntry($relative, [IO.Compression.CompressionLevel]::Optimal)
                    $stamp = [IO.File]::GetLastWriteTimeUtc($found[$relative])
                    if ($stamp.Year -lt 1980 -or $stamp.Year -gt 2107) { $stamp = [datetime]::new(1980, 1, 1, 0, 0, 0, [DateTimeKind]::Utc) }
                    $entry.LastWriteTime = [DateTimeOffset]::new($stamp)
                    $entryStream = $entry.Open()
                    try { $inputFile.CopyTo($entryStream, 81920) } finally { $entryStream.Dispose() }
                    if ($relative -in $managedNames) { $managedHashes[$relative] = $hash }
                    else { $bootstrapHashes[$relative] = $hash }
                }
                finally { $inputFile.Dispose() }
            }
        }
        finally { $zip.Dispose() }
        $zipFile.Position = 0
        $zipHash = Get-Sha256 $zipFile
        # Validate the CloudRedirect checksum from the exact bytes captured in this ZIP.
        $zipFile.Position = 0
        $checkZip = [IO.Compression.ZipArchive]::new($zipFile, [IO.Compression.ZipArchiveMode]::Read, $true)
        try {
            $checksumReader = [IO.StreamReader]::new($checkZip.GetEntry('dll/cloud_redirect.dll.sha256').Open())
            try { $expectedCloudHash = $checksumReader.ReadToEnd().Trim().ToLowerInvariant() }
            finally { $checksumReader.Dispose() }
            if ($expectedCloudHash -notmatch '^[0-9a-f]{64}$' -or $expectedCloudHash -cne $bootstrapHashes['dll/cloud_redirect.dll']) {
                throw 'CloudRedirect DLL does not match its .sha256 file. Existing release kept.'
            }
        }
        finally { $checkZip.Dispose() }
    }
    finally { $zipFile.Dispose() }
    $manifest = [ordered]@{
        schema = 1
        version = $Version
        package = [ordered]@{ asset = $assetNames[0]; sha256 = $zipHash }
        managed_files = $managedHashes
        bootstrap_files = $bootstrapHashes
    }
    [IO.File]::WriteAllText((Join-Path $stage $assetNames[1]), ($manifest | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
    # Publish only after both assets are complete; restore the old pair on a publish error.
    $published = New-Object 'System.Collections.Generic.List[string]'
    try {
        foreach ($name in $assetNames) {
            $destination = Join-Path $outputRoot $name
            $backup = Join-Path $stage ($name + '.previous')
            if ([IO.File]::Exists($destination)) { [IO.File]::Replace((Join-Path $stage $name), $destination, $backup) }
            else { [IO.File]::Move((Join-Path $stage $name), $destination) }
            $published.Add($name)
        }
    }
    catch {
        for ($index = $published.Count - 1; $index -ge 0; $index--) {
            $name = $published[$index]
            try {
                $destination = Join-Path $outputRoot $name
                $backup = Join-Path $stage ($name + '.previous')
                if ([IO.File]::Exists($backup)) {
                    if ([IO.File]::Exists($destination)) { [IO.File]::Replace($backup, $destination, [NullString]::Value) }
                    else { [IO.File]::Move($backup, $destination) }
                }
                else { [IO.File]::Delete($destination) }
            }
            catch { $keepStage = $true; Write-Warning "Restore failed; recovery files retained at $stage" }
        }
        throw
    }
    Write-Output "Package ready: $Version (10 managed + 4 bootstrap files; no UnRAR)."
    Write-Output (Join-Path $outputRoot $assetNames[0])
    Write-Output (Join-Path $outputRoot $assetNames[1])
}
finally {
    if ($stage -and -not $keepStage) {
        # No recursive deletion: staging contains only these known temporary files.
        foreach ($name in $assetNames) {
            foreach ($temporaryName in @($name, ($name + '.previous'))) {
                $temporaryPath = Join-Path $stage $temporaryName
                if ([IO.File]::Exists($temporaryPath)) { [IO.File]::Delete($temporaryPath) }
            }
        }
        if ([IO.Directory]::Exists($stage)) { [IO.Directory]::Delete($stage) }
    }
    $lock.Dispose()
}
