#requires -Version 5.1
<#
.SYNOPSIS
Deploy CloudRedirect for local saves and enable its built-in Steam-startup updater.
.EXAMPLE
.\Deploy-Local.ps1 -WhatIf
.EXAMPLE
.\Deploy-Local.ps1 -SteamPath 'C:\Program Files (x86)\Steam'
.EXAMPLE
.\Deploy-Local.ps1 -Update
.NOTES
No scheduled task is installed. Future startup updates are performed by the DLL.
Existing local settings are preserved. Existing remote providers cause a preflight
error. -Update downloads a stable release and verifies its published SHA-256.
ConfigPath is optional, primarily for isolated testing or another user profile.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$SteamPath,
    [string]$DllPath,
    [string]$ConfigPath,
    [ValidateSet('Enable', 'Disable', 'Preserve')]
    [string]$AutoUpdate = 'Enable',
    [switch]$Update,
    [switch]$ReplaceDll,
    [switch]$PlanOnly
)

function Get-BytesHash {
    param([byte[]]$Bytes)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash($Bytes))).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
}

function Assert-NativeDll {
    param([byte[]]$Bytes)
    if ($Bytes.Length -lt 1024 -or $Bytes[0] -ne 77 -or $Bytes[1] -ne 90) {
        throw 'Payload bukan DLL PE yang valid.'
    }
    $pe = [BitConverter]::ToInt32($Bytes, 60)
    if ($pe -lt 64 -or $pe -gt ($Bytes.Length - 24) -or
        [BitConverter]::ToUInt32($Bytes, $pe) -ne 0x4550 -or
        [BitConverter]::ToUInt16($Bytes, $pe + 4) -ne 0x8664 -or
        ([BitConverter]::ToUInt16($Bytes, $pe + 22) -band 0x2000) -eq 0) {
        throw 'Payload harus berupa DLL Windows x64.'
    }
}

function Get-ReleasePayload {
    param([string]$InstalledHash)
    Add-Type -AssemblyName System.Net.Http
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $http = [Net.Http.HttpClient]::new()
    $http.Timeout = [TimeSpan]::FromSeconds(60)
    $http.MaxResponseContentBufferSize = 16MB
    $http.DefaultRequestHeaders.UserAgent.ParseAdd('CloudRedirect-Local-Deployer/1.0')
    try {
        $api = 'https://api.github.com/repos/madoiscool/CloudRedirect/releases'
        $json = $http.GetStringAsync($api).GetAwaiter().GetResult()
        $releases = ConvertFrom-Json -InputObject $json -ErrorAction Stop
        $release = $null
        foreach ($candidate in $releases) {
            if ($candidate.draft -or $candidate.prerelease -or $candidate.tag_name -notmatch '^v?\d+\.\d+\.\d+$') { continue }
            $dllAsset = @($candidate.assets | Where-Object { $_.name -ceq 'cloud_redirect.dll' })
            $hashAsset = @($candidate.assets | Where-Object { $_.name -ceq 'cloud_redirect.dll.sha256' })
            if ($dllAsset.Count -eq 1 -and $hashAsset.Count -eq 1) { $release = $candidate; break }
        }
        if ($null -eq $release) { throw 'Rilis stabil dengan DLL dan SHA-256 tidak ditemukan.' }
        foreach ($asset in @($dllAsset[0], $hashAsset[0])) {
            if ($asset.browser_download_url -notmatch '^https://github\.com/madoiscool/CloudRedirect/releases/download/') {
                throw 'URL asset bukan lokasi rilis CloudRedirect yang diharapkan.'
            }
        }
        $expected = $http.GetStringAsync([string]$hashAsset[0].browser_download_url).GetAwaiter().GetResult().Trim().ToLowerInvariant()
        if ($expected -notmatch '^[0-9a-f]{64}$') { throw 'File SHA-256 rilis tidak valid.' }
        if ($InstalledHash -ceq $expected) {
            return [pscustomobject]@{ Bytes = $null; Hash = $expected; Tag = $release.tag_name }
        }
        $bytes = $http.GetByteArrayAsync([string]$dllAsset[0].browser_download_url).GetAwaiter().GetResult()
        Assert-NativeDll $bytes
        if ((Get-BytesHash $bytes) -cne $expected) { throw 'SHA-256 unduhan tidak cocok. Deployment dibatalkan.' }
        return [pscustomobject]@{ Bytes = $bytes; Hash = $expected; Tag = $release.tag_name }
    }
    finally { $http.Dispose() }
}

function Resolve-SteamRoot {
    param([string]$RequestedPath)
    if ($RequestedPath) { $candidates = @($RequestedPath) }
    else {
        $candidates = @()
        foreach ($key in @('HKCU:\SOFTWARE\Valve\Steam', 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam', 'HKLM:\SOFTWARE\Valve\Steam')) {
            $item = Get-ItemProperty -LiteralPath $key -ErrorAction SilentlyContinue
            if ($item) { $candidates += $item.SteamPath; $candidates += $item.InstallPath }
        }
        $candidates += @('C:\Program Files (x86)\Steam', 'C:\Program Files\Steam', 'C:\Games\Steam', 'D:\Steam')
    }
    foreach ($candidate in $candidates) {
        if ($candidate -and [IO.File]::Exists((Join-Path $candidate 'steam.exe'))) {
            return [IO.Path]::GetFullPath($candidate).TrimEnd('\', '/')
        }
    }
    throw 'Folder Steam tidak ditemukan. Gunakan -SteamPath dengan folder yang berisi steam.exe.'
}

function Read-ConfigObject {
    param([string]$Path)
    $result = [ordered]@{}
    if ([IO.File]::Exists($Path)) {
        try { $parsed = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($Path)) -ErrorAction Stop }
        catch { throw "JSON tidak valid: $Path. File lama tidak ditimpa." }
        if ($parsed -isnot [pscustomobject]) { throw "Konfigurasi harus berupa JSON object: $Path" }
        foreach ($property in $parsed.PSObject.Properties) { $result[$property.Name] = $property.Value }
    }
    elseif (Test-Path -LiteralPath $Path) { throw "Lokasi konfigurasi bukan file: $Path" }
    return $result
}

function Assert-OpenSteamTool {
    param([string]$Root)
    if ([IO.File]::Exists((Join-Path $Root 'LumaCore.dll'))) { throw 'LumaCore/StealIdra terdeteksi; deployment diblokir.' }
    $compatible = $false
    foreach ($name in @('dwmapi.dll', 'xinput1_4.dll', 'dwrite.dll')) {
        $path = Join-Path $Root $name
        if (-not [IO.File]::Exists($path)) { continue }
        $bytes = [IO.File]::ReadAllBytes($path)
        if ($bytes.Length -lt 50KB) { continue }
        $text = [Text.Encoding]::ASCII.GetString($bytes)
        if ($text.IndexOf('LumaCore', [StringComparison]::OrdinalIgnoreCase) -ge 0) { throw 'LumaCore/StealIdra terdeteksi; deployment diblokir.' }
        if ($text.Contains('OpenSteamTool')) { $compatible = $true }
    }
    if (-not $compatible) { throw 'Proxy OpenSteamTool tidak terdeteksi di folder Steam. Pasang OST sebelum menjalankan script.' }
}

function Get-EnabledCloudToml {
    param([string]$Original)
    $newline = if ($Original.Contains("`r`n")) { "`r`n" } else { "`n" }
    $lines = [Collections.Generic.List[string]]::new()
    $lines.AddRange([string[]][regex]::Split($Original, '\r\n|\n|\r'))
    $headers = @()
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^\s*\[\s*cloud\s*\]\s*(?:#.*)?$') { $headers += $i }
    }
    if ($headers.Count -gt 1) { throw 'TOML memiliki lebih dari satu bagian [cloud].' }
    if ($headers.Count -eq 0) {
        if ($lines.Count -eq 1 -and $lines[0] -eq '') { $lines.Clear() }
        elseif ($lines[$lines.Count - 1] -ne '') { $lines.Add('') }
        $lines.Add('[cloud]'); $lines.Add('enabled = true'); $lines.Add('')
    }
    else {
        $header = $headers[0]
        $lines[$header] = [regex]::Replace($lines[$header], '(?i)\[\s*cloud\s*\]', '[cloud]')
        $end = $lines.Count
        for ($i = $header + 1; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match '^\s*(?:\[[^\[\]]+\]|\[\[[^\[\]]+\]\])\s*(?:#.*)?$') { $end = $i; break }
        }
        $enabled = @()
        for ($i = $header + 1; $i -lt $end; $i++) {
            if ($lines[$i] -match '^\s*enabled\s*=') {
                if ($lines[$i] -notmatch '^(?<indent>\s*)enabled(?<separator>\s*=\s*)(?:true|false)(?<suffix>\s*(?:#.*)?)$') {
                    throw 'Nilai [cloud].enabled harus berupa true atau false.'
                }
                $enabled += $i
            }
        }
        if ($enabled.Count -gt 1) { throw 'TOML memiliki pengaturan [cloud].enabled ganda.' }
        if ($enabled.Count -eq 0) { $lines.Insert($header + 1, 'enabled = true') }
        else {
            $index = $enabled[0]
            $lines[$index] = [regex]::Replace($lines[$index], '(?i)^(\s*)enabled(\s*=\s*)(?:true|false)(\s*(?:#.*)?)$', '${1}enabled${2}true${3}')
        }
    }
    return [string]::Join($newline, $lines)
}

function Write-AtomicBytes {
    param([string]$Path, [byte[]]$Bytes, [switch]$Backup)
    $parent = [IO.Path]::GetDirectoryName($Path)
    $null = [IO.Directory]::CreateDirectory($parent)
    if ($Backup -and [IO.File]::Exists($Path) -and -not [IO.File]::Exists($Path + '.cloudredirect.bak')) {
        Write-AtomicBytes -Path ($Path + '.cloudredirect.bak') -Bytes ([IO.File]::ReadAllBytes($Path))
    }
    $temporary = $Path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        $stream = [IO.FileStream]::new($temporary, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try { $stream.Write($Bytes, 0, $Bytes.Length); $stream.Flush($true) }
        finally { $stream.Dispose() }
        if ([IO.File]::Exists($Path)) { [IO.File]::Replace($temporary, $Path, [NullString]::Value) }
        else { [IO.File]::Move($temporary, $Path) }
    }
    finally { if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) } }
}

function Stop-TargetSteam {
    param([string]$Root)
    $exe = Join-Path $Root 'steam.exe'
    $running = @(Get-Process -Name steam -ErrorAction SilentlyContinue | Where-Object {
        if (-not $_.Path) { throw 'Tidak bisa memeriksa lokasi proses Steam. Tutup Steam secara manual.' }
        [string]::Equals($_.Path, $exe, [StringComparison]::OrdinalIgnoreCase)
    })
    if ($running.Count -eq 0) { return }
    Write-Host 'Menutup Steam...'
    $null = Start-Process -FilePath $exe -ArgumentList '-shutdown' -WindowStyle Hidden -PassThru
    $deadline = [DateTime]::UtcNow.AddSeconds(15)
    foreach ($process in $running) {
        $remaining = [Math]::Max(0, [int]($deadline - [DateTime]::UtcNow).TotalMilliseconds)
        if (-not $process.WaitForExit($remaining)) {
            Stop-Process -Id $process.Id -ErrorAction Stop
            if (-not $process.WaitForExit(5000)) { throw 'Steam masih berjalan; deployment dibatalkan.' }
        }
    }
    $remainingProcesses = @(Get-Process -Name steam -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $exe })
    if ($remainingProcesses.Count) { throw 'Steam berjalan kembali; tutup Steam lalu ulangi.' }
}

function Invoke-LocalDeployment {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [string]$SteamPath,
        [string]$DllPath,
        [string]$ConfigPath,
        [ValidateSet('Enable', 'Disable', 'Preserve')][string]$AutoUpdate = 'Enable',
        [switch]$Update,
        [switch]$ReplaceDll,
        [switch]$PlanOnly
    )
    $ErrorActionPreference = 'Stop'
    $root = Resolve-SteamRoot $SteamPath
    Assert-OpenSteamTool $root
    $ConfigPath = [IO.Path]::GetFullPath($ConfigPath)
    $config = Read-ConfigObject $ConfigPath
    $configChanged = $false
    if (-not $config.Contains('provider')) {
        $config['provider'] = 'folder'
        $config['sync_path'] = Join-Path $root 'localcloud'
        $configChanged = $true
    }
    if ($config['provider'] -cnotin @('local', 'folder')) {
        throw "Provider pengguna bukan lokal ($($config['provider'])). Tidak ada file yang diubah. Pilih penyimpanan lokal di aplikasi terlebih dahulu."
    }
    $syncPath = $null
    if ($config['provider'] -ceq 'folder') {
        if (-not $config.Contains('sync_path') -or [string]::IsNullOrWhiteSpace($config['sync_path'])) {
            $config['sync_path'] = Join-Path $root 'localcloud'; $configChanged = $true
        }
        $syncPath = [string]$config['sync_path']
        if ($syncPath -notmatch '^[A-Za-z]:[\\/]' -or $syncPath.Contains('::')) { throw 'sync_path harus berupa folder lokal absolut, bukan UNC/path relatif.' }
        $syncPath = [IO.Path]::GetFullPath($syncPath)
        $drive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($syncPath))
        if ($drive.DriveType -eq [IO.DriveType]::Network) { throw 'sync_path menunjuk drive jaringan. Script ini khusus penyimpanan lokal.' }
        if ([IO.File]::Exists($syncPath)) { throw 'sync_path menunjuk file, bukan folder.' }
    }
    if ($config.Contains('auto_update_dll') -and $config['auto_update_dll'] -isnot [bool]) { throw 'auto_update_dll harus berupa boolean JSON.' }
    $desiredAuto = if ($AutoUpdate -eq 'Preserve' -and $config.Contains('auto_update_dll')) { $config['auto_update_dll'] } else { $AutoUpdate -ne 'Disable' }
    if (-not $config.Contains('auto_update_dll') -or $config['auto_update_dll'] -ne $desiredAuto) { $config['auto_update_dll'] = $desiredAuto; $configChanged = $true }
    if (-not $config.Contains('auto_update_prompted')) { $config['auto_update_prompted'] = $true; $configChanged = $true }
    $desiredFlags = [ordered]@{
        sync_achievements = $true
        sync_playtime = $true
        sync_luas = $false
        show_non_steam_game = $true
        parental_ignore_playtime = $false
        parental_bypass_playtime = $false
    }
    foreach ($name in $desiredFlags.Keys) {
        if ($config.Contains($name) -and $config[$name] -isnot [bool]) { throw "$name harus berupa boolean JSON." }
        if (-not $config.Contains($name) -or $config[$name] -ne $desiredFlags[$name]) {
            $config[$name] = $desiredFlags[$name]
            $configChanged = $true
        }
    }

    $tomlPath = Join-Path $root 'opensteamtool.toml'
    $oldToml = if ([IO.File]::Exists($tomlPath)) { [IO.File]::ReadAllText($tomlPath) } else { '' }
    $newToml = Get-EnabledCloudToml $oldToml
    $tomlChanged = -not [IO.File]::Exists($tomlPath) -or $newToml -cne $oldToml
    $pinPath = Join-Path $root 'cloud_redirect\config.json'
    $pinChanged = $false
    if (Test-Path -LiteralPath $pinPath) {
        $pin = Read-ConfigObject $pinPath
        if ($pin.Contains('cloud_redirect')) {
            if ($pin['cloud_redirect'] -isnot [bool]) { throw 'Toggle cloud_redirect harus berupa boolean JSON.' }
            if (-not $pin['cloud_redirect']) { $pin['cloud_redirect'] = $true; $pinChanged = $true }
        }
    }
    $dest = Join-Path $root 'cloud_redirect.dll'
    $installedHash = if ([IO.File]::Exists($dest)) { Get-BytesHash ([IO.File]::ReadAllBytes($dest)) } else { '' }
    if ($Update) { Write-Host 'Memeriksa rilis stabil CloudRedirect di GitHub...'; $payload = Get-ReleasePayload -InstalledHash $installedHash }
    else {
        $bytes = [IO.File]::ReadAllBytes([IO.Path]::GetFullPath($DllPath))
        Assert-NativeDll $bytes
        $hash = Get-BytesHash $bytes
        if ([IO.File]::Exists($DllPath + '.sha256')) {
            $expected = [IO.File]::ReadAllText($DllPath + '.sha256').Trim().ToLowerInvariant()
            if ($hash -cne $expected) { throw 'SHA-256 DLL project tidak cocok dengan file .sha256.' }
        }
        $payload = [pscustomobject]@{ Bytes = $bytes; Hash = $hash; Tag = 'bundled' }
    }
    $dllChanged = -not [IO.File]::Exists($dest)
    if (-not $dllChanged) {
        $installed = [IO.File]::ReadAllBytes($dest)
        if ((Get-BytesHash $installed) -cne $payload.Hash) {
            if ($Update -or $ReplaceDll) { $dllChanged = $true }
            else { Assert-NativeDll $installed; Write-Warning 'DLL terpasang berbeda dari DLL project dan dipertahankan. Gunakan -Update atau -ReplaceDll untuk menggantinya.' }
        }
    }
    if ($dllChanged -and ($null -eq $payload.Bytes -or $payload.Bytes.Length -eq 0)) {
        throw 'DLL terpasang berubah selama pemeriksaan update. Jalankan ulang; tidak ada file yang ditulis.'
    }
    $folderChanged = $syncPath -and -not [IO.Directory]::Exists($syncPath)
    $changed = $dllChanged -or $tomlChanged -or $configChanged -or $pinChanged -or $folderChanged
    $result = [pscustomobject]@{ Changed = $false; NeedsChanges = [bool]$changed; SteamPath = $root; ConfigPath = $ConfigPath; Provider = $config['provider']; SyncPath = $syncPath; AutoUpdate = $desiredAuto; PayloadTag = $payload.Tag }
    if ($PlanOnly) { return $result }
    if (-not $changed) { Write-Host 'Semua pengaturan sudah sesuai; tidak ada file yang ditulis ulang.'; return $result }
    Write-Host "Rencana: DLL=$dllChanged; TOML=$tomlChanged; config=$configChanged; toggle=$pinChanged; folder=$([bool]$folderChanged)"
    if (-not $PSCmdlet.ShouldProcess($root, 'Deploy DLL, aktifkan OST, dan siapkan penyimpanan lokal')) { return $result }
    $stage = 'menutup Steam'
    $dllPublished = $false
    try {
        Stop-TargetSteam $root
        $stage = 'memasang DLL'
        if ($dllChanged) {
            Write-AtomicBytes -Path $dest -Bytes $payload.Bytes -Backup
            $dllPublished = $true
            if ((Get-BytesHash ([IO.File]::ReadAllBytes($dest))) -cne $payload.Hash) { throw 'Verifikasi DLL setelah penulisan gagal.' }
            Write-Host "DLL terpasang ($($payload.Tag))."
        }
        $stage = 'mengaktifkan opensteamtool.toml'
        $utf8 = [Text.UTF8Encoding]::new($false)
        if ($tomlChanged) { Write-AtomicBytes -Path $tomlPath -Bytes ($utf8.GetBytes($newToml)) -Backup }
        $stage = 'menyiapkan penyimpanan lokal'
        if ($folderChanged) { $null = [IO.Directory]::CreateDirectory($syncPath) }
        if ($configChanged) { Write-AtomicBytes -Path $ConfigPath -Bytes ($utf8.GetBytes(($config | ConvertTo-Json -Depth 64))) -Backup }
        if ($pinChanged) { Write-AtomicBytes -Path $pinPath -Bytes ($utf8.GetBytes(($pin | ConvertTo-Json -Depth 64))) -Backup }
    }
    catch {
        $partial = if ($dllPublished) { ' DLL sudah terpasang; konfigurasi mungkin belum selesai. Backup .cloudredirect.bak dipertahankan. Perbaiki masalah lalu jalankan ulang.' } else { '' }
        throw "Tahap '$stage' gagal: $($_.Exception.Message).$partial"
    }
    $result.Changed = $true
    Write-Host 'Selesai. Buka Steam untuk menggunakan DLL. Tidak ada save yang dihapus.'
    return $result
}

if ($MyInvocation.InvocationName -ne '.') {
    if (-not $DllPath) { $DllPath = Join-Path $PSScriptRoot 'dll\cloud_redirect.dll' }
    if (-not $ConfigPath) { $ConfigPath = Join-Path $env:APPDATA 'CloudRedirect\config.json' }
    Invoke-LocalDeployment -SteamPath $SteamPath -DllPath $DllPath -ConfigPath $ConfigPath -AutoUpdate $AutoUpdate -Update:$Update -ReplaceDll:$ReplaceDll -PlanOnly:$PlanOnly
}
