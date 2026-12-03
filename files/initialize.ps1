#requires -Version 5.1
[CmdletBinding()]
param([ValidateSet('Exclusions','Apply')][string]$Phase='Apply',
      [string]$SteamPath,[string]$PayloadPath,[string]$StatePath,[string]$ConfigPath,[string]$ResultPath)

$script:NexaFiles=@('xinput1_4.dll','dwmapi.dll','OpenSteamTool.dll','dwmapi.exp','dwmapi.lib',
    'lua_static.lib','xinput1_4.exp','xinput1_4.lib','OpenSteamTool.exp','OpenSteamTool.lib')

function Assert-NexaPath([string]$Path) {
    $full=[IO.Path]::GetFullPath($Path)
    $item=$full
    while($item) {
        if(Test-Path -LiteralPath $item) {
            $attributes=(Get-Item -LiteralPath $item -Force -ErrorAction Stop).Attributes
            if($attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Lokasi tidak boleh berupa junction atau symbolic link: $item" }
        }
        $parent=[IO.Path]::GetDirectoryName($item)
        if($parent -eq $item) { break };$item=$parent
    }
    return $full
}
function Write-NexaJson([string]$Path,$Value) {
    $null=[IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
    $null=Assert-NexaPath $Path
    $temp=$Path+'.tmp';$null=Assert-NexaPath $temp
    [IO.File]::WriteAllText($temp,($Value|ConvertTo-Json -Depth 16 -Compress),[Text.UTF8Encoding]::new($false))
    if([IO.File]::Exists($Path)) { [IO.File]::Replace($temp,$Path,[NullString]::Value) }
    else { [IO.File]::Move($temp,$Path) }
}
function Resolve-NexaSteamRoot([string]$Path) {
    if([string]::IsNullOrWhiteSpace($Path)) {throw 'Steam tidak ditemukan. Pasang Steam lalu buka kembali NexaPlay.'}
    $root=(Assert-NexaPath $Path).TrimEnd('\','/')
    if($root -ieq [IO.Path]::GetPathRoot($root).TrimEnd('\','/') -or
       -not [IO.File]::Exists((Join-Path $root 'steam.exe'))) {
        throw 'Folder Steam tidak valid. Pilih folder pemasangan yang berisi steam.exe, bukan seluruh drive.'
    }
    return $root
}
function Get-NexaExclusionPaths([string]$Root,[string]$Payload,[string]$Config) {
    $Root=Resolve-NexaSteamRoot $Root
    $paths=@($Root)
    $paths+=@($script:NexaFiles|ForEach-Object {Join-Path $Root $_})
    $paths+=@('cloud_redirect.dll','opensteamtool.toml','cloud_redirect\config.json')|ForEach-Object {Join-Path $Root $_}
    $paths+=@($Config,(Join-Path $Payload 'initialize.ps1'),(Join-Path $Payload 'Deploy-Local.ps1'),
        (Join-Path $Payload 'dll\cloud_redirect.dll'))
    $paths+=@($script:NexaFiles|ForEach-Object {Join-Path $Payload $_})
    return @($paths|ForEach-Object {Assert-NexaPath $_}|Sort-Object -Unique)
}
function Set-NexaExclusions([string[]]$Paths) {
    if(-not(Get-Command Get-MpComputerStatus -ErrorAction SilentlyContinue)) {return 'unavailable'}
    $service=Get-Service -Name WinDefend -ErrorAction SilentlyContinue
    if(-not $service) {return 'unavailable'}
    if($service.Status -ne 'Running') {return 'inactive'}
    try { $status=Get-MpComputerStatus -ErrorAction Stop }
    catch { throw 'Status Microsoft Defender tidak dapat diperiksa. Periksa Windows Security dan izin Administrator, lalu coba kembali.' }
    if(-not $status.AMServiceEnabled -or -not $status.AntivirusEnabled -or
       ($status.PSObject.Properties['AMRunningMode'] -and $status.AMRunningMode -ne 'Normal')) {return 'inactive'}
    try {
        $existing=@((Get-MpPreference -ErrorAction Stop).ExclusionPath)
        $missing=@($Paths|Where-Object {$_ -notin $existing})
        if($missing.Count) { Add-MpPreference -ExclusionPath $missing -ErrorAction Stop }
        $actual=@((Get-MpPreference -ErrorAction Stop).ExclusionPath)
        if(@($Paths|Where-Object {$_ -notin $actual}).Count) {throw 'Pengecualian belum diterapkan.'}
    } catch { throw 'Pengecualian Microsoft Defender belum dapat diterapkan. Periksa izin Administrator atau kebijakan Windows Security, lalu coba kembali. Proteksi tidak dimatikan.' }
    return 'applied'
}
function Get-NexaSteamProcesses([string]$Root) {
    $prefix=$Root.TrimEnd('\','/')+'\';$known=@();$unknown=@()
    # SteamService is a separate Windows service (normally under Common Files),
    # not a client/overlay process holding these payloads. Match the native sync helper.
    foreach($process in @(Get-Process -Name steam,steamwebhelper,GameOverlayUI -ErrorAction SilentlyContinue)) {
        try {if($process.HasExited){continue}}catch{}
        $path=$null;try {$path=$process.Path}catch{}
        if(-not $path) {
            try {
                $metadata=Get-CimInstance Win32_Process -Filter ('ProcessId='+$process.Id) -OperationTimeoutSec 2 -ErrorAction Stop
                if($metadata -and $metadata.Name -ieq ($process.ProcessName+'.exe')) {$path=$metadata.ExecutablePath}
            }catch{}
        }
        if(-not $path) {
            try {if($process.HasExited){continue}}catch{}
            $unknown+=$process;continue
        }
        if($path.StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase)) {$known+=$process}
    }
    return @{known=@($known);unknown=@($unknown)}
}
function Stop-NexaSteam([string]$Root,[int]$TimeoutMilliseconds=30000) {
    $clock=[Diagnostics.Stopwatch]::StartNew();$quietSince=-1L;$shutdownSent=$false
    $grace=[Math]::Min(15000,[Math]::Max(0,$TimeoutMilliseconds-500))
    do {
        $scan=Get-NexaSteamProcesses $Root
        if(-not $scan.known.Count -and -not $scan.unknown.Count) {
            if($quietSince -lt 0){$quietSince=$clock.ElapsedMilliseconds}
            if($clock.ElapsedMilliseconds-$quietSince -ge 500){return}
        } else {
            $quietSince=-1L
            if(-not $shutdownSent -and $scan.known.Count) {
                try {$null=Start-Process -FilePath (Join-Path $Root 'steam.exe') -ArgumentList '-shutdown' -WindowStyle Hidden -PassThru}catch{}
                $shutdownSent=$true
            }
            if($clock.ElapsedMilliseconds -ge $grace) {
                foreach($process in $scan.known) {
                    if($clock.ElapsedMilliseconds -ge $TimeoutMilliseconds){break}
                    try {
                        if(-not $process.HasExited){Stop-Process -InputObject $process -Force -ErrorAction Stop}
                        $remaining=[Math]::Max(0,[Math]::Min(100,$TimeoutMilliseconds-$clock.ElapsedMilliseconds))
                        $null=$process.WaitForExit([int]$remaining)
                    }catch{} # Re-scan and retry until the bounded deadline.
                }
            }
        }
        $remaining=$TimeoutMilliseconds-$clock.ElapsedMilliseconds
        if($remaining -gt 0){Start-Sleep -Milliseconds ([Math]::Min(100,$remaining))}
    }while($clock.ElapsedMilliseconds -lt $TimeoutMilliseconds)
    if($scan.unknown.Count){throw 'Status proses Steam belum dapat dipastikan setelah dicoba kembali. Pastikan NexaPlay dibuka sebagai Administrator, keluar dari Steam lalu coba lagi.'}
    throw 'Steam belum berhenti sepenuhnya atau terus terbuka kembali. Tutup Steam dan game yang berjalan, lalu coba lagi.'
}
function Test-NexaSharingError([Exception]$Exception) {
    while($Exception) {
        if(($Exception.HResult -band 0xffff) -in @(32,33)){return $true}
        $Exception=$Exception.InnerException
    }
    return $false
}
function Get-NexaFileHash([string]$Path) {
    # Windows PowerShell's Get-FileHash can wrap a sharing violation in
    # WriteErrorException and discard its native error code. Keep the typed IO error.
    $stream=[IO.File]::Open($Path,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]::Read)
    $sha=[Security.Cryptography.SHA256]::Create()
    try {return ([BitConverter]::ToString($sha.ComputeHash($stream))).Replace('-','').ToLowerInvariant()}
    finally {$sha.Dispose();$stream.Dispose()}
}
function Invoke-NexaFileRetry([scriptblock]$Action,[int]$TimeoutMilliseconds=8000) {
    $clock=[Diagnostics.Stopwatch]::StartNew()
    while($true) {
        try {return (& $Action)}catch {
            $remaining=$TimeoutMilliseconds-$clock.ElapsedMilliseconds
            if(-not (Test-NexaSharingError $_.Exception) -or $remaining -le 0){throw}
            Start-Sleep -Milliseconds ([Math]::Min(100,$remaining))
        }
    }
}
function Invoke-NexaInitialization([string]$Root,[string]$Payload,[string]$State,[string]$Config,[scriptblock]$Progress) {
    $ErrorActionPreference='Stop'
    $Root=Resolve-NexaSteamRoot $Root
    $Payload=Assert-NexaPath $Payload;$null=Assert-NexaPath $Config;$null=Assert-NexaPath $State
    $manifest=ConvertFrom-Json ([IO.File]::ReadAllText((Join-Path $Payload 'manifest.json')))
    if(@($manifest.files.PSObject.Properties).Count -ne 10) {throw 'Paket inisialisasi tidak lengkap. Unduh ulang NexaPlay.'}
    . (Join-Path $Payload 'Deploy-Local.ps1')
    # The embedded deployer keeps a final shutdown guard. Use the same retrying
    # client-only implementation here so that guard cannot reintroduce the Path race.
    function Stop-TargetSteam([string]$Root) {Stop-NexaSteam $Root}
    # Validate existing user settings before publishing any component.
    $settings=Read-ConfigObject $Config
    if($settings.Contains('provider') -and $settings['provider'] -cnotin @('local','folder')) {
        throw 'Penyimpanan yang aktif bukan mode lokal. Pengaturan lama dipertahankan; hubungi admin sebelum melanjutkan.'
    }
    $previous=$null
    if([IO.File]::Exists($State)) {try {$previous=ConvertFrom-Json ([IO.File]::ReadAllText($State))}catch {}}
    $first=-not $previous -or -not $previous.ready -or $previous.fingerprint -cne $manifest.fingerprint -or $previous.steam -ine $Root
    $needed=@()
    foreach($name in $script:NexaFiles) {
        $source=Join-Path $Payload $name;$target=Join-Path $Root $name
        $null=Assert-NexaPath $target
        $expected=$manifest.files.$name
        if(-not $expected -or (Get-NexaFileHash $source) -ine $expected) {throw "Komponen aplikasi gagal diverifikasi: $name. Unduh ulang NexaPlay."}
        if(Test-Path -LiteralPath $target -PathType Container) {throw "Tujuan komponen berupa folder: $name. Hubungi admin."}
        $matches=$false
        if(-not $first -and [IO.File]::Exists($target)) {
            try {$matches=(Get-NexaFileHash $target) -ieq $expected}
            catch {
                if(-not (Test-NexaSharingError $_.Exception)){throw "Komponen '$name' tidak dapat diperiksa. Periksa izin Administrator lalu coba kembali."}
                # Defer a locked component to the stop-and-repair stage instead of failing before shutdown.
            }
        }
        if($first -or -not $matches) {$needed+= $name}
    }
    & $Progress 0.3
    if($needed.Count) {
        Stop-NexaSteam $Root
        foreach($name in $needed) {
            $target=Join-Path $Root $name;$temporary=$target+'.nexaplay.tmp';$null=Assert-NexaPath $temporary
            try {
                Invoke-NexaFileRetry {
                    [IO.File]::Copy((Join-Path $Payload $name),$temporary,$true)
                    if([IO.File]::Exists($target)) {[IO.File]::Replace($temporary,$target,[NullString]::Value)}else {[IO.File]::Move($temporary,$target)}
                }
            } catch {throw "Komponen '$name' sedang digunakan atau tidak dapat ditulis. Keluar dari Steam sepenuhnya lalu coba kembali."}
            finally {if([IO.File]::Exists($temporary)){try{[IO.File]::Delete($temporary)}catch{}}}
        }
    }
    & $Progress 0.6
    $arguments=@{SteamPath=$Root;DllPath=(Join-Path $Payload 'dll\cloud_redirect.dll');ConfigPath=$Config;AutoUpdate='Enable'}
    $plan=Invoke-NexaFileRetry {Invoke-LocalDeployment @arguments -PlanOnly}
    if($plan.NeedsChanges) {
        if(-not $needed.Count) {Stop-NexaSteam $Root}
        $null=Invoke-LocalDeployment @arguments
    }
    & $Progress 0.85
    $verified=Invoke-NexaFileRetry {Invoke-LocalDeployment @arguments -PlanOnly}
    if($verified.NeedsChanges) {throw 'Pengaturan inisialisasi belum lengkap. Keluar dari Steam lalu coba kembali.'}
    foreach($name in $script:NexaFiles) {
        $installedHash=Invoke-NexaFileRetry {Get-NexaFileHash (Join-Path $Root $name)}
        if($installedHash -ine $manifest.files.$name) {throw "Komponen belum lengkap: $name. Coba kembali."}
    }
    Write-NexaJson $State @{schema=1;steam=$Root;fingerprint=$manifest.fingerprint;ready=$true}
    & $Progress 1.0
    return @{changed=([bool]$needed.Count -or $plan.NeedsChanges);repaired=$needed.Count;script_changed=[bool]$plan.NeedsChanges}
}
if($MyInvocation.InvocationName -ne '.') {
    $ErrorActionPreference='Stop'
    try {
        if($Phase -eq 'Exclusions') {
            $null=Assert-NexaPath $SteamPath
            $status=Set-NexaExclusions (Get-NexaExclusionPaths $SteamPath $PayloadPath $ConfigPath)
            Write-NexaJson $ResultPath @{ok=$true;progress=0.15;defender=$status}
        } else {
            $result=Invoke-NexaInitialization $SteamPath $PayloadPath $StatePath $ConfigPath {
                param($value) Write-NexaJson $ResultPath @{ok=$true;progress=$value}
            }
            Write-NexaJson $ResultPath @{ok=$true;progress=1;result=$result}
        }
        exit 0
    } catch {
        Write-NexaJson $ResultPath @{ok=$false;error=$_.Exception.Message}
        exit 1
    }
}
