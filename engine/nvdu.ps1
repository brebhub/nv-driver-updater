<#
.SYNOPSIS
  Portable NVIDIA driver clean-install workflow with automatic backup, restore, and safety checks.

.DESCRIPTION
  Works on any Windows 10/11 PC with an NVIDIA GPU (desktop or laptop).
  Auto-detects GPU model, NVIDIA lookup IDs, and desktop vs notebook driver track.
  All machine-specific settings live in config.json (in -DataDir).

  Steps:
    Detect   - Auto-detects GPU & connected displays and writes/updates config.json.
    Status   - Installed vs latest driver, soak/blocklist status, workflow phase. Read-only.
    Prepare  - Download + Authenticode signature check, optional preflight, settings snapshot, extract.
    Backup   - (admin) Windows restore point, HKLM NVIDIA registry export, DRS profile copy.
    Install  - (admin) Clean install with configured flags/components. No auto-reboot.
    Restore  - Control Panel (Store), display layout, (admin) ShadowPlay settings & optional 3D .nip merge.
    Verify   - Checks driver, Control Panel, ShadowPlay, displays, NVDisplay idle disk writes, optional hooks.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('Detect','Status','Prepare','Backup','Install','Restore','Verify')][string]$Step,
    [string]$DataDir,
    [string]$ConfigPath,
    [string]$Version,
    [switch]$DryRun,
    [switch]$Elevated,
    [switch]$UserOnly
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$EngineDir = $PSScriptRoot
if (-not $DataDir) { $DataDir = Join-Path $env:LOCALAPPDATA 'NvDriverUpdater' }
if (-not $ConfigPath) { $ConfigPath = Join-Path $DataDir 'config.json' }
$Work      = Join-Path $DataDir 'work'
$LogDir    = Join-Path $Work 'logs'
$SnapRoot  = Join-Path $DataDir 'snapshots'
$StateFile = Join-Path $DataDir 'state.json'
$SpKey     = 'HKCU:\Software\NVIDIA Corporation\Global\ShadowPlay\NVSPCAPS'

foreach ($d in $DataDir, $Work, $LogDir, $SnapRoot) {
    if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
}

# ---------------- helpers ----------------
function Say([string]$m, [string]$c = 'Gray') { Write-Host $m -ForegroundColor $c }

function Resolve-ConfigPath([string]$p) {
    if ([string]::IsNullOrWhiteSpace($p)) { return $null }
    if ([System.IO.Path]::IsPathRooted($p)) { return $p }
    return (Join-Path $DataDir $p)
}

function Find-SevenZip {
    $candidates = @(
        'C:\Program Files\7-Zip\7z.exe',
        'C:\Program Files (x86)\7-Zip\7z.exe'
    )
    foreach ($c in $candidates) { if (Test-Path $c) { return $c } }
    $cmd = Get-Command 7z.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

function Get-State {
    if (Test-Path $StateFile) { Get-Content $StateFile -Raw | ConvertFrom-Json }
    else { [pscustomobject]@{ phase = 'Idle' } }
}

function Set-State([hashtable]$h) {
    $s = Get-State; $o = [ordered]@{}
    foreach ($p in $s.PSObject.Properties) { $o[$p.Name] = $p.Value }
    foreach ($k in $h.Keys) { $o[$k] = $h[$k] }
    $o['updated'] = (Get-Date).ToString('o')
    [pscustomobject]$o | ConvertTo-Json -Depth 6 | Set-Content $StateFile -Encoding utf8
}

function Test-Admin {
    ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Invoke-ElevatedSelf([string]$S, [string]$Extra = '') {
    if (Test-Admin) { return $false }
    Say "Requesting admin (UAC prompt) for step $S ..." Yellow
    $argList = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Step $S -DataDir `"$DataDir`" -ConfigPath `"$ConfigPath`" -Elevated $Extra"
    $p = Start-Process powershell.exe -Verb RunAs -ArgumentList $argList -Wait -PassThru
    $log = Get-ChildItem $LogDir -Filter "$S-*.log" | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($log) {
        Get-Content $log.FullName | Where-Object {
            $_ -notmatch '^\*{10}|^(Start|End) time|^Username|^RunAs|^Configuration|^Machine|^Host Application|^Process ID|^PS(Version|Edition|Compatible|Remoting)|^BuildVersion|^CLRVersion|^WSManStack|^SerializationVersion|^Transcript started'
        }
    }
    if ($p.ExitCode -ne 0) { throw "Elevated step $S failed (exit $($p.ExitCode)). Log: $($log.FullName)" }
    return $true
}

function Start-StepLog([string]$S) {
    if ($Elevated) {
        Start-Transcript -Path (Join-Path $LogDir ("$S-{0:yyyyMMdd-HHmmss}.log" -f (Get-Date))) | Out-Null
    }
}

function Get-InstalledDriver {
    $k = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue |
        Where-Object { $_.PSChildName -like '*_Display.Driver' } | Select-Object -First 1
    if ($k -and $k.DisplayVersion) { return $k.DisplayVersion }

    # Fallback: parse from Win32_VideoController (e.g. 32.0.15.6174 -> 561.74)
    $gpu = Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match 'NVIDIA' } | Select-Object -First 1
    if ($gpu -and $gpu.DriverVersion) {
        $digits = ($gpu.DriverVersion -replace '\.', '')
        if ($digits.Length -ge 5) {
            $tail = $digits.Substring($digits.Length - 5)
            return "$($tail.Substring(0,3)).$($tail.Substring(3,2))"
        }
    }
    return $null
}

function Resolve-GpuInfo {
    $gpu = Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match 'NVIDIA' } | Select-Object -First 1
    if (-not $gpu) { throw 'No NVIDIA GPU detected on this PC.' }
    $rawName = $gpu.Name.Trim()
    $norm = ($rawName -replace '^NVIDIA\s+', '').Trim()
    $isNotebook = ($rawName -match 'Laptop|Mobile|Notebook|Max-Q')

    $r = Invoke-RestMethod 'https://www.nvidia.com/Download/API/lookupValueSearch.aspx?TypeID=3' -UserAgent 'nvdu-driver-check'
    $xml = [xml]$r
    $items = @($xml.LookupValueSearch.LookupValues.LookupValue)

    $match = $items | Where-Object { (($_.Name -replace '^NVIDIA\s+', '').Trim()) -ieq $norm } | Select-Object -First 1
    if (-not $match) {
        $match = $items | Where-Object { $_.Name -ieq $rawName } | Select-Object -First 1
    }
    if (-not $match) {
        $match = $items | Where-Object { (($_.Name -replace '^NVIDIA\s+', '').Trim()) -like "*$norm*" } | Select-Object -First 1
    }
    if (-not $match) {
        throw "Could not map GPU '$rawName' to NVIDIA lookup IDs. Set gpu.psid and gpu.pfid manually in config.json."
    }

    $osBuild = [Environment]::OSVersion.Version.Build
    $osID = 57 # Windows 10/11 64-bit
    [pscustomobject]@{
        autoDetect = $true
        name       = $rawName
        psid       = [int]$match.ParentID
        pfid       = [int]$match.Value
        osID       = $osID
        dch        = 1
        upCRD      = 0
        notebook   = [bool]$isNotebook
    }
}

function New-DefaultConfig($gpuObj) {
    [ordered]@{
        schemaVersion = 1
        notes         = 'Machine config for NVIDIA Driver Updater. Safe to export/import across PCs.'
        gpu           = $gpuObj
        install       = [ordered]@{
            flags             = @('-s', '-clean', '-noreboot', '-noeula')
            excludeComponents = @()
            minAgeDays        = 14
            blockedVersions   = @('621.14', '621.24')
            blockedReason     = 'NVDisplay.Container idle SSD write bug (nvtopps\nct\nvlog.nvlgstg)'
        }
        restore       = [ordered]@{
            controlPanel      = $true
            displayLayout     = $true
            shadowPlay        = $true
            nvidiaAppSettings = $true
            profile3d         = $null
            profileInspector  = $null
        }
        checks        = [ordered]@{
            nvDisplayWrites         = $true
            autoDetectShadowplayMod = $true
            shadowplayScript        = $null
            audioAuditScript        = $null
            mic                     = $null
        }
        colors        = @()
    }
}

function Load-Config {
    if (-not (Test-Path $ConfigPath)) {
        Say 'No config.json found; auto-detecting this PC ...' Yellow
        $g = Resolve-GpuInfo
        $def = New-DefaultConfig $g
        $def | ConvertTo-Json -Depth 8 | Set-Content $ConfigPath -Encoding utf8
        Say "Created $ConfigPath for $($g.name) (psid=$($g.psid), pfid=$($g.pfid), notebook=$($g.notebook))." Green
    }
    $c = Get-Content $ConfigPath -Raw | ConvertFrom-Json
    # If gpu psid/pfid missing, auto-fill
    if (-not $c.gpu -or -not $c.gpu.psid -or -not $c.gpu.pfid) {
        $g = Resolve-GpuInfo
        $c | Add-Member -NotePropertyName gpu -NotePropertyValue $g -Force
        $c | ConvertTo-Json -Depth 8 | Set-Content $ConfigPath -Encoding utf8
    }
    return $c
}

function Get-LatestDriver($Cfg) {
    $g = $Cfg.gpu
    $upCRD = if ($null -ne $g.upCRD) { [int]$g.upCRD } else { 0 }
    $dch = if ($null -ne $g.dch) { [int]$g.dch } else { 1 }
    $osID = if ($g.osID) { [int]$g.osID } else { 57 }
    $u = "https://gfwsl.geforce.com/services_toolkit/services/com/nvidia/services/AjaxDriverService.php?func=DriverManualLookup&psid=$($g.psid)&pfid=$($g.pfid)&osID=$osID&languageCode=1033&beta=0&isWHQL=1&dltype=-1&dch=$dch&upCRD=$upCRD&qnf=0&sort1=1&numberOfResults=1"
    $r = Invoke-RestMethod $u -UserAgent 'nvdu-driver-check'
    $d = $r.IDS[0].downloadInfo
    [pscustomobject]@{
        Version  = $d.Version
        Url      = $d.DownloadURL
        Released = $d.ReleaseDateTime
        Size     = $d.DownloadURLFileSize
        Notes    = $d.ReleaseNotes
    }
}

function Get-DriverUrl([string]$v, $Cfg) {
    $kind = if ($Cfg.gpu -and $Cfg.gpu.notebook) { 'notebook' } else { 'desktop' }
    "https://us.download.nvidia.com/Windows/$v/$v-$kind-win10-win11-64bit-international-dch-whql.exe"
}

function Get-SnapshotDir {
    $s = Get-State
    if (-not $s.snapshot -or -not (Test-Path $s.snapshot)) {
        throw 'No snapshot recorded yet. Run Prepare/Update first.'
    }
    $s.snapshot
}

# ---- display layout (Win32 EnumDisplaySettings / ChangeDisplaySettingsEx) ----
if (-not ('Nvdu.Display' -as [type])) {
Add-Type -TypeDefinition @'
using System; using System.Collections.Generic; using System.Runtime.InteropServices;
namespace Nvdu {
  [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
  public struct DISPLAY_DEVICE { public int cb; [MarshalAs(UnmanagedType.ByValTStr, SizeConst=32)] public string DeviceName;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst=128)] public string DeviceString; public int StateFlags;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst=128)] public string DeviceID; [MarshalAs(UnmanagedType.ByValTStr, SizeConst=128)] public string DeviceKey; }
  [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
  public struct DEVMODE { [MarshalAs(UnmanagedType.ByValTStr, SizeConst=32)] public string dmDeviceName; public short dmSpecVersion, dmDriverVersion, dmSize, dmDriverExtra;
    public int dmFields; public int dmPositionX, dmPositionY; public int dmDisplayOrientation, dmDisplayFixedOutput;
    public short dmColor, dmDuplex, dmYResolution, dmTTOption, dmCollate; [MarshalAs(UnmanagedType.ByValTStr, SizeConst=32)] public string dmFormName;
    public short dmLogPixels; public int dmBitsPerPel, dmPelsWidth, dmPelsHeight, dmDisplayFlags, dmDisplayFrequency,
    dmICMMethod, dmICMIntent, dmMediaType, dmDitherType, dmReserved1, dmReserved2, dmPanningWidth, dmPanningHeight; }
  public class Mode { public string Device, Monitor, MonitorId; public int Width, Height, Hz, Bpp, X, Y; public bool Primary; }
  public static class Display {
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern bool EnumDisplayDevices(string dev, int i, ref DISPLAY_DEVICE dd, int flags);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern bool EnumDisplaySettings(string dev, int mode, ref DEVMODE dm);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern int ChangeDisplaySettingsEx(string dev, ref DEVMODE dm, IntPtr hwnd, int flags, IntPtr p);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern int ChangeDisplaySettingsEx(string dev, IntPtr dm, IntPtr hwnd, int flags, IntPtr p);
    public static List<Mode> Current() {
      var list = new List<Mode>();
      for (int i = 0; ; i++) {
        var a = new DISPLAY_DEVICE(); a.cb = Marshal.SizeOf(a);
        if (!EnumDisplayDevices(null, i, ref a, 0)) break;
        if ((a.StateFlags & 1) == 0) continue;
        var m = new DISPLAY_DEVICE(); m.cb = Marshal.SizeOf(m);
        EnumDisplayDevices(a.DeviceName, 0, ref m, 1);
        var dm = new DEVMODE(); dm.dmSize = (short)Marshal.SizeOf(dm);
        if (!EnumDisplaySettings(a.DeviceName, -1, ref dm)) continue;
        string id = m.DeviceID ?? ""; var parts = id.Split('#'); if (parts.Length > 1) id = parts[1];
        list.Add(new Mode { Device = a.DeviceName, Monitor = m.DeviceString, MonitorId = id, Width = dm.dmPelsWidth, Height = dm.dmPelsHeight,
          Hz = dm.dmDisplayFrequency, Bpp = dm.dmBitsPerPel, X = dm.dmPositionX, Y = dm.dmPositionY, Primary = (a.StateFlags & 4) != 0 });
      }
      return list;
    }
    public static bool Supports(string dev, int w, int h, int hz) {
      var dm = new DEVMODE(); dm.dmSize = (short)Marshal.SizeOf(dm);
      for (int i = 0; EnumDisplaySettings(dev, i, ref dm); i++) if (dm.dmPelsWidth == w && dm.dmPelsHeight == h && dm.dmDisplayFrequency == hz) return true;
      return false;
    }
    public static int Stage(string dev, int w, int h, int hz, int x, int y, bool primary) {
      var dm = new DEVMODE(); dm.dmSize = (short)Marshal.SizeOf(dm);
      EnumDisplaySettings(dev, -1, ref dm);
      dm.dmPelsWidth = w; dm.dmPelsHeight = h; dm.dmDisplayFrequency = hz; dm.dmPositionX = x; dm.dmPositionY = y;
      dm.dmFields = 0x80000 | 0x100000 | 0x400000 | 0x20;
      int flags = 0x01 | 0x10000000 | (primary ? 0x10 : 0);
      return ChangeDisplaySettingsEx(dev, ref dm, IntPtr.Zero, flags, IntPtr.Zero);
    }
    public static int Apply() { return ChangeDisplaySettingsEx(null, IntPtr.Zero, IntPtr.Zero, 0, IntPtr.Zero); }
  }
}
'@
}

function Get-DisplayLayout {
    [Nvdu.Display]::Current() | ForEach-Object {
        [pscustomobject]@{
            Device = $_.Device; Monitor = $_.Monitor; MonitorId = $_.MonitorId
            Width = $_.Width; Height = $_.Height; Hz = $_.Hz; Bpp = $_.Bpp
            X = $_.X; Y = $_.Y; Primary = $_.Primary
        }
    }
}

# ---- ShadowPlay registry (HKCU NVSPCAPS) ----
function Export-SpValues {
    $k = Get-Item $SpKey -ErrorAction SilentlyContinue
    if (-not $k) { return @() }
    foreach ($n in $k.GetValueNames()) {
        $v = $k.GetValue($n, $null, 'DoNotExpandEnvironmentNames')
        $t = $k.GetValueKind($n).ToString()
        $data = if ($v -is [byte[]]) { [Convert]::ToBase64String($v) } elseif ($v -is [array]) { ($v -join "`n") } else { "$v" }
        [pscustomobject]@{ Name = $n; Kind = $t; Data = $data }
    }
}

function Compare-SpValues($saved) {
    $now = @{}; foreach ($x in Export-SpValues) { $now[$x.Name] = $x }
    foreach ($s in $saved) {
        $c = $now[$s.Name]
        if (-not $c) { [pscustomobject]@{ Name = $s.Name; Change = 'missing'; Saved = $s; Current = $null } }
        elseif ($c.Data -ne $s.Data -or $c.Kind -ne $s.Kind) { [pscustomobject]@{ Name = $s.Name; Change = 'differs'; Saved = $s; Current = $c } }
    }
}

function Get-AudioState($AudioAuditScript, $MicName) {
    if (-not $AudioAuditScript -or -not (Test-Path $AudioAuditScript)) { return $null }
    $lines = & powershell -NoProfile -ExecutionPolicy Bypass -File $AudioAuditScript 2>$null |
        Where-Object { $_ -match '^\{' } | ForEach-Object { $_ | ConvertFrom-Json }
    [pscustomobject]@{
        Defaults = @($lines | Where-Object Type -eq 'Default' | Select-Object Flow, Role, Endpoint)
        Mic      = if ($MicName) { @($lines | Where-Object { $_.Name -eq $MicName }) } else { @() }
    }
}

function Get-BoolOption($obj, [string]$prop, [bool]$defaultVal) {
    if ($null -eq $obj) { return $defaultVal }
    $p = $obj.PSObject.Properties[$prop]
    if ($null -eq $p -or $null -eq $p.Value) { return $defaultVal }
    return [bool]$p.Value
}

function Test-ShadowPlayModInstalled {
    (Test-Path 'HKLM:\SOFTWARE\Windhawk\Engine\Mods\shadowplay-do-not-disable') -or
    (Test-Path 'C:\ProgramData\Windhawk\ModsSource\shadowplay-do-not-disable.wh.cpp')
}

# =====================================================================
if ($Step -eq 'Detect') {
    $g = Resolve-GpuInfo
    if (Test-Path $ConfigPath) {
        $existing = Get-Content $ConfigPath -Raw | ConvertFrom-Json
        $existing | Add-Member -NotePropertyName gpu -NotePropertyValue $g -Force
        $existing | ConvertTo-Json -Depth 8 | Set-Content $ConfigPath -Encoding utf8
        Say "Updated GPU in $ConfigPath -> $($g.name) (psid=$($g.psid), pfid=$($g.pfid), notebook=$($g.notebook))" Green
    } else {
        $def = New-DefaultConfig $g
        $def | ConvertTo-Json -Depth 8 | Set-Content $ConfigPath -Encoding utf8
        Say "Created $ConfigPath for $($g.name) (psid=$($g.psid), pfid=$($g.pfid), notebook=$($g.notebook))" Green
    }
    if (Test-ShadowPlayModInstalled) {
        Say 'Windhawk mod shadowplay-do-not-disable detected (auto-preflight & verify enabled).' Green
    } else {
        Say 'Windhawk ShadowPlay mod not detected (skipped automatically).' Gray
    }
    $displays = @(Get-DisplayLayout)
    Say ("Detected {0} display(s):" -f $displays.Count)
    foreach ($d in $displays) {
        Say ("  - {0}: {1}x{2} @ {3} Hz ({4},{5}){6}" -f $d.MonitorId, $d.Width, $d.Height, $d.Hz, $d.X, $d.Y, $(if ($d.Primary) { ' [Primary]' } else { '' }))
    }
    exit 0
}

$Cfg = Load-Config
$SevenZip = Find-SevenZip
$BundledSpCheck = Join-Path $EngineDir 'shadowplay-check.ps1'
$SpCheckScript = $null
$SpCheckIsBundled = $false
if ($Cfg.checks -and $Cfg.checks.shadowplayScript) {
    $SpCheckScript = Resolve-ConfigPath $Cfg.checks.shadowplayScript
} elseif ((Get-BoolOption $Cfg.checks 'autoDetectShadowplayMod' $true) -and (Test-ShadowPlayModInstalled) -and (Test-Path $BundledSpCheck)) {
    $SpCheckScript = $BundledSpCheck
    $SpCheckIsBundled = $true
}
$AudioAuditScript = if ($Cfg.checks -and $Cfg.checks.audioAuditScript) { Resolve-ConfigPath $Cfg.checks.audioAuditScript } else { $null }

switch ($Step) {

'Status' {
    $s = Get-State; $cur = Get-InstalledDriver; $lat = Get-LatestDriver $Cfg
    Say "GPU              : $($Cfg.gpu.name) ($(if ($Cfg.gpu.notebook) { 'Notebook' } else { 'Desktop' }))"
    Say "Installed driver : $cur"
    Say "Latest driver    : $($lat.Version) ($($lat.Released), $($lat.Size))"
    Say "Workflow phase   : $($s.phase)$(if ($s.target) { " (target $($s.target))" })"
    if ($cur -and [version]$lat.Version -gt [version]$cur) { Say 'Update available.' Yellow } else { Say 'Up to date.' Green }
}

'Prepare' {
    if ($Version) { $target = $Version; $url = Get-DriverUrl $Version $Cfg }
    else { $l = Get-LatestDriver $Cfg; $target = $l.Version; $url = $l.Url }

    $minAge = if ($Cfg.install -and $null -ne $Cfg.install.minAgeDays) { [int]$Cfg.install.minAgeDays } else { 14 }
    if (-not $Version -and $l.Released) {
        $age = ((Get-Date) - [datetime]$l.Released).TotalDays
        if ($age -lt $minAge) {
            Say ("Latest driver $target is only {0:N0} days old (soak rule: $minAge days). Stop: wait or specify -Version to override." -f $age) Red
            exit 4
        }
    }
    if ($Cfg.install -and $Cfg.install.blockedVersions -and $target -in @($Cfg.install.blockedVersions)) {
        Say "Driver $target is on the blocked list in config.json ($($Cfg.install.blockedReason)). Stop." Red
        exit 4
    }

    $cur = Get-InstalledDriver
    Say "GPU: $($Cfg.gpu.name) | Installed $cur -> target $target"
    $dl = Join-Path $Work "$target"
    if (-not (Test-Path $dl)) { New-Item -ItemType Directory $dl -Force | Out-Null }
    $exe = Join-Path $dl (Split-Path $url -Leaf)

    if (-not (Test-Path $exe)) {
        Say "Downloading $url ..."
        & curl.exe -L --fail --retry 3 -o "$exe.part" $url
        if ($LASTEXITCODE -ne 0) { throw "Download failed (curl exit $LASTEXITCODE)" }
        Move-Item "$exe.part" $exe -Force
    } else {
        Say "Using cached installer: $exe"
    }

    $sig = Get-AuthenticodeSignature $exe
    if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'O=NVIDIA Corporation') {
        Remove-Item $exe -Force
        throw "Bad signature: $($sig.Status) $($sig.SignerCertificate.Subject). Deleted."
    }
    Say "Signature valid: $($sig.SignerCertificate.Subject)" Green

    $pre = 0; $base = 0
    if ($SpCheckScript -and (Test-Path $SpCheckScript)) {
        Say 'Running ShadowPlay mod preflight on new driver package:'
        if ($SpCheckIsBundled) {
            & powershell -NoProfile -ExecutionPolicy Bypass -File $SpCheckScript -Preflight -InstallerPath $exe -DataDir $DataDir
            $pre = $LASTEXITCODE
            Say 'Running ShadowPlay mod baseline on current driver:'
            & powershell -NoProfile -ExecutionPolicy Bypass -File $SpCheckScript -DataDir $DataDir | Select-String -Pattern 'OVERALL|FAIL|WARN'
            $base = $LASTEXITCODE
        } else {
            & powershell -NoProfile -ExecutionPolicy Bypass -File $SpCheckScript -Preflight -InstallerPath $exe
            $pre = $LASTEXITCODE
            Say 'Running ShadowPlay mod baseline on current driver:'
            & powershell -NoProfile -ExecutionPolicy Bypass -File $SpCheckScript | Select-String -Pattern 'OVERALL|FAIL|WARN'
            $base = $LASTEXITCODE
        }
    }

    $snap = Join-Path $SnapRoot ("{0:yyyyMMdd-HHmmss}-from-$cur" -f (Get-Date))
    New-Item -ItemType Directory $snap -Force | Out-Null

    if (Get-BoolOption $Cfg.restore 'shadowPlay' $true) {
        Export-SpValues | ConvertTo-Json -Depth 3 | Set-Content (Join-Path $snap 'shadowplay-nvspcaps.json') -Encoding utf8
        if (Test-Path 'HKCU:\Software\NVIDIA Corporation') {
            & reg.exe export 'HKCU\Software\NVIDIA Corporation' (Join-Path $snap 'hkcu-nvidia.reg') /y | Out-Null
        }
    }
    if (Get-BoolOption $Cfg.restore 'displayLayout' $true) {
        Get-DisplayLayout | ConvertTo-Json | Set-Content (Join-Path $snap 'display-layout.json') -Encoding utf8
    }
    if ($AudioAuditScript -and (Test-Path $AudioAuditScript)) {
        $micName = if ($Cfg.checks -and $Cfg.checks.mic) { $Cfg.checks.mic.name } else { $null }
        Get-AudioState $AudioAuditScript $micName | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $snap 'audio.json') -Encoding utf8
    }
    if (Get-BoolOption $Cfg.restore 'nvidiaAppSettings' $true) {
        $app = Join-Path $env:LOCALAPPDATA 'NVIDIA Corporation\NVIDIA app'
        if (Test-Path $app) {
            & robocopy.exe $app (Join-Path $snap 'nvidia-app-localappdata') /E /XD Cache 'Code Cache' GPUCache DawnCache DawnGraphiteCache DawnWebGPUCache GrShaderCache ShaderCache CrashDumps logs /XF *.log /R:0 /W:0 /NFL /NDL /NJH /NJS /NP | Out-Null
        }
    }
    Get-AppxPackage *NVIDIAControlPanel* -ErrorAction SilentlyContinue | Select-Object Name, Version | ConvertTo-Json | Set-Content (Join-Path $snap 'nvcpl.json') -Encoding utf8
    Say "Snapshot saved: $snap" Green

    $pkg = Join-Path $dl 'pkg'
    $excludes = @(); if ($Cfg.install -and $Cfg.install.excludeComponents) { $excludes = @($Cfg.install.excludeComponents) }
    if ($SevenZip) {
        if (-not (Test-Path (Join-Path $pkg 'setup.exe'))) {
            Say 'Extracting package with 7-Zip ...'
            & $SevenZip x $exe "-o$pkg" -y | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "7-Zip extract failed ($LASTEXITCODE)" }
        }
        $comps = (Get-ChildItem $pkg -Directory).Name
        Say ("Package components: " + ($comps -join ', '))
    } elseif ($excludes.Count -gt 0) {
        throw '7-Zip is required when install.excludeComponents is non-empty. Install 7-Zip or clear excludeComponents.'
    } else {
        Say '7-Zip not found; will run the signed NVIDIA installer directly.' Yellow
        $pkg = $null
    }

    Set-State @{ phase = 'Prepared'; from = $cur; target = $target; installer = $exe; pkg = $pkg; snapshot = $snap; preflight = $pre; baseline = $base }
    if ($pre -ne 0) {
        Say 'PREFLIGHT NOT PASS: configured preflight script returned non-zero. Review before installing.' Red
        exit 3
    }
    Say 'Prepared and snapshotted.' Green
}

'Backup' {
    if (Invoke-ElevatedSelf 'Backup') { break }
    Start-StepLog 'Backup'
    try {
        $snap = Get-SnapshotDir
        try {
            Checkpoint-Computer -Description "Before NVIDIA driver $((Get-State).target)" -RestorePointType DEVICE_DRIVER_INSTALL
            'Restore point created.'
        } catch {
            "WARN restore point not created: $($_.Exception.Message)"
        }
        if (Test-Path 'HKLM:\SOFTWARE\NVIDIA Corporation') {
            & reg.exe export 'HKLM\SOFTWARE\NVIDIA Corporation' (Join-Path $snap 'hklm-nvidia.reg') /y | Out-Null
        }
        if (Test-Path 'HKLM:\SYSTEM\CurrentControlSet\Services\nvlddmkm') {
            & reg.exe export 'HKLM\SYSTEM\CurrentControlSet\Services\nvlddmkm' (Join-Path $snap 'hklm-nvlddmkm.reg') /y | Out-Null
        }
        if (Test-Path 'C:\ProgramData\NVIDIA Corporation\Drs') {
            $drs = Join-Path $snap 'drs'; New-Item -ItemType Directory $drs -Force | Out-Null
            Copy-Item 'C:\ProgramData\NVIDIA Corporation\Drs\*' $drs -Recurse -Force -ErrorAction SilentlyContinue
        }
        Set-State @{ phase = 'BackedUp' }
        "Backup complete: $snap"
    } finally { if ($Elevated) { Stop-Transcript | Out-Null } }
}

'Install' {
    $s = Get-State
    if ($s.phase -notin 'Prepared','BackedUp') { throw "Phase is $($s.phase). Run Prepare and Backup first." }
    if (-not $DryRun -and $s.phase -ne 'BackedUp') { throw 'Run Backup first.' }

    $useExtracted = ($s.pkg -and (Test-Path (Join-Path $s.pkg 'setup.exe')))
    $installerBin = if ($useExtracted) { Join-Path $s.pkg 'setup.exe' } else { $s.installer }
    $flags = if ($Cfg.install -and $Cfg.install.flags) { @($Cfg.install.flags) } else { @('-s','-clean','-noreboot','-noeula') }
    $cmd = "`"$installerBin`" " + ($flags -join ' ')

    if ($DryRun) {
        Say "DRY RUN. Would run: $cmd"
        break
    }
    if (Invoke-ElevatedSelf 'Install') {
        if ((Get-State).phase -ne 'InstalledPendingReboot') { exit 2 }
        Say 'Installed. Reboot recommended when ready.' Green
        break
    }
    Start-StepLog 'Install'
    try {
        if ($useExtracted -and $Cfg.install -and $Cfg.install.excludeComponents) {
            foreach ($c in @($Cfg.install.excludeComponents)) {
                if ($c -in 'NvApp','ShadowPlay','Display.Driver') { "Refusing to drop required component $c"; continue }
                $p = Join-Path $s.pkg $c
                if (Test-Path $p) { Remove-Item $p -Recurse -Force; "Removed component $c" }
            }
        }
        "Running: $cmd"
        $p = Start-Process $installerBin -ArgumentList $flags -Wait -PassThru
        "Installer exit code: $($p.ExitCode)"
        $logs = Join-Path $env:ProgramData 'NVIDIA Corporation\Installer2'
        if (Test-Path $logs) { Copy-Item $logs (Join-Path (Get-SnapshotDir) 'installer-logs') -Recurse -Force -ErrorAction SilentlyContinue }
        $now = Get-InstalledDriver
        "Installed driver now reads: $now"
        if ($now -eq $s.target) {
            Set-State @{ phase = 'InstalledPendingReboot'; installedAt = (Get-Date).ToString('o'); setupExit = $p.ExitCode }
        } else {
            "FAIL: expected $($s.target)"
            Set-State @{ phase = 'InstallFailed'; setupExit = $p.ExitCode }
            exit 2
        }
    } finally { if ($Elevated) { Stop-Transcript | Out-Null } }
}

'Restore' {
    $snap = Get-SnapshotDir
    if (-not $Elevated) {
        if (Get-BoolOption $Cfg.restore 'controlPanel' $true) {
            if (-not (Get-AppxPackage *NVIDIAControlPanel* -ErrorAction SilentlyContinue)) {
                Say 'Installing NVIDIA Control Panel from Microsoft Store ...'
                & winget install --id 9NF8H0H7WMLT --source msstore --accept-package-agreements --accept-source-agreements --silent --disable-interactivity
            } else { Say 'NVIDIA Control Panel present.' Green }
        }

        $dispFile = Join-Path $snap 'display-layout.json'
        if ((Get-BoolOption $Cfg.restore 'displayLayout' $true) -and (Test-Path $dispFile)) {
            $want = @(Get-Content $dispFile -Raw | ConvertFrom-Json)
            $now = @(Get-DisplayLayout); $staged = 0
            foreach ($w in $want) {
                $n = $now | Where-Object MonitorId -eq $w.MonitorId | Select-Object -First 1
                if (-not $n) { Say "Display $($w.MonitorId) not found now." Yellow; continue }
                if ($n.Width -ne $w.Width -or $n.Height -ne $w.Height -or $n.Hz -ne $w.Hz -or $n.X -ne $w.X -or $n.Y -ne $w.Y -or $n.Primary -ne $w.Primary) {
                    if (-not [Nvdu.Display]::Supports($n.Device, $w.Width, $w.Height, $w.Hz)) {
                        Say "Mode $($w.Width)x$($w.Height)@$($w.Hz) not offered on $($w.MonitorId); skipped." Yellow; continue
                    }
                    $r = [Nvdu.Display]::Stage($n.Device, $w.Width, $w.Height, $w.Hz, $w.X, $w.Y, [bool]$w.Primary)
                    Say "Staged $($w.MonitorId): $($n.Width)x$($n.Height)@$($n.Hz) -> $($w.Width)x$($w.Height)@$($w.Hz) at $($w.X),$($w.Y) (result $r)"; $staged++
                }
            }
            if ($staged) { $r = [Nvdu.Display]::Apply(); Say "Display layout applied (result $r)." Green }
            else { Say 'Display layout already matches.' Green }
        }

        if ($UserOnly) { Say 'User-level restore complete.' Green }
        elseif (-not (Invoke-ElevatedSelf 'Restore')) { & $PSCommandPath -Step Restore -DataDir $DataDir -ConfigPath $ConfigPath -Elevated }
        Set-State @{ phase = 'Restored' }
        break
    }

    # --- elevated part ---
    Start-StepLog 'Restore'
    try {
        $spFile = Join-Path $snap 'shadowplay-nvspcaps.json'
        if ((Get-BoolOption $Cfg.restore 'shadowPlay' $true) -and (Test-Path $spFile)) {
            $saved = @(Get-Content $spFile -Raw | ConvertFrom-Json)
            if ($saved.Count -gt 0) {
                $diff = @(Compare-SpValues $saved)
                if ($diff.Count) {
                    "ShadowPlay settings differ from snapshot ($($diff.Count) values). Restoring..."
                    if (Test-Path 'HKCU:\Software\NVIDIA Corporation\Global\ShadowPlay') {
                        & reg.exe export 'HKCU\Software\NVIDIA Corporation\Global\ShadowPlay' (Join-Path $snap ("shadowplay-after-install-{0:HHmmss}.reg" -f (Get-Date))) /y | Out-Null
                    }
                    Stop-Service NvContainerLocalSystem -Force -ErrorAction SilentlyContinue
                    Get-Process nvcontainer -ErrorAction SilentlyContinue | Where-Object { $_.SessionId -ne 0 } | Stop-Process -Force -ErrorAction SilentlyContinue
                    Start-Sleep -Seconds 2
                    if (-not (Test-Path $SpKey)) { New-Item $SpKey -Force | Out-Null }
                    foreach ($d in $diff) {
                        $v = $d.Saved
                        $data = switch ($v.Kind) { 'Binary' { [Convert]::FromBase64String($v.Data) } 'DWord' { [int]$v.Data } 'QWord' { [long]$v.Data } 'MultiString' { $v.Data -split "`n" } default { $v.Data } }
                        New-ItemProperty -Path $SpKey -Name $v.Name -PropertyType $v.Kind -Value $data -Force | Out-Null
                        "  restored $($v.Name) ($($d.Change))"
                    }
                    Start-Service NvContainerLocalSystem -ErrorAction SilentlyContinue
                    'NVIDIA LocalSystem Container restarted.'
                } else { 'ShadowPlay settings already match snapshot.' }
            }
        }

        $nipPath = if ($Cfg.restore -and $Cfg.restore.profile3d) { Resolve-ConfigPath $Cfg.restore.profile3d } else { $null }
        $npiPath = if ($Cfg.restore -and $Cfg.restore.profileInspector) { Resolve-ConfigPath $Cfg.restore.profileInspector } else { $null }
        if ($nipPath -and $npiPath -and (Test-Path $nipPath) -and (Test-Path $npiPath)) {
            "Importing 3D profile $nipPath with Merge via npi-dialog.ps1 ..."
            $sp = Join-Path $LogDir ("npi-" + (Get-Date -f yyyyMMdd-HHmmss))
            $drsBefore = (Get-Item 'C:\ProgramData\NVIDIA Corporation\Drs\nvdrsdb0.bin' -ErrorAction SilentlyContinue).LastWriteTime
            & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $EngineDir 'npi-dialog.ps1') -TimeoutSec 60 -Npi $npiPath -Nip $nipPath -ShotPrefix $sp
            $npiExit = $LASTEXITCODE
            $drsAfter = (Get-Item 'C:\ProgramData\NVIDIA Corporation\Drs\nvdrsdb0.bin' -ErrorAction SilentlyContinue).LastWriteTime
            if ($npiExit -eq 0 -and $drsAfter -gt $drsBefore) { "3D profile import saved (DRS written $drsAfter)." }
            elseif ($npiExit -ne 0) { "WARN: 3D profile import not confirmed (npi-dialog exit $npiExit); check $sp-*.png" }
            else { "WARN: DRS not written; check $sp-*.png and import manually (Merge)." }
        } else {
            'No 3D .nip profile / NVIDIA Profile Inspector configured; skipping 3D profile import.'
        }
    } finally { if ($Elevated) { Stop-Transcript | Out-Null } }
}

'Verify' {
    $s = Get-State; $snap = if ($s.snapshot -and (Test-Path $s.snapshot)) { $s.snapshot } else { $null }
    $fail = 0; $warn = 0
    function Out-Check([string]$st, [string]$name, [string]$detail) {
        $c = @{ PASS = 'Green'; WARN = 'Yellow'; FAIL = 'Red' }[$st]
        Write-Host ("{0,-4} {1,-24} {2}" -f $st, $name, $detail) -ForegroundColor $c
        if ($st -eq 'FAIL') { $script:fail++ } elseif ($st -eq 'WARN') { $script:warn++ }
    }

    $cur = Get-InstalledDriver
    if ($s.target) {
        if ($cur -eq $s.target) { Out-Check PASS 'Driver' $cur } else { Out-Check FAIL 'Driver' "$cur, expected $($s.target)" }
    } else {
        if ($cur) { Out-Check PASS 'Driver' $cur } else { Out-Check FAIL 'Driver' 'not detected' }
    }

    if (Get-BoolOption $Cfg.restore 'controlPanel' $true) {
        if (Get-AppxPackage *NVIDIAControlPanel* -ErrorAction SilentlyContinue) { Out-Check PASS 'NVIDIA Control Panel' 'installed' }
        else { Out-Check FAIL 'NVIDIA Control Panel' 'missing' }
    }

    if ($snap) {
        $spFile = Join-Path $snap 'shadowplay-nvspcaps.json'
        if ((Get-BoolOption $Cfg.restore 'shadowPlay' $true) -and (Test-Path $spFile)) {
            $savedSp = @(Get-Content $spFile -Raw | ConvertFrom-Json)
            if ($savedSp.Count -gt 0) {
                $diff = @(Compare-SpValues $savedSp)
                if (-not $diff.Count) { Out-Check PASS 'ShadowPlay settings' 'match snapshot' }
                else { Out-Check WARN 'ShadowPlay settings' ("$($diff.Count) differ: " + (($diff.Name | Select-Object -First 8) -join ', ')) }
            }
        }

        $dispFile = Join-Path $snap 'display-layout.json'
        if ((Get-BoolOption $Cfg.restore 'displayLayout' $true) -and (Test-Path $dispFile)) {
            $want = @(Get-Content $dispFile -Raw | ConvertFrom-Json); $now = @(Get-DisplayLayout)
            foreach ($w in $want) {
                $n = $now | Where-Object MonitorId -eq $w.MonitorId | Select-Object -First 1
                $d = "$($w.MonitorId) $($w.Width)x$($w.Height)@$($w.Hz) at $($w.X),$($w.Y)$(if ($w.Primary) { ' primary' })"
                if ($n -and $n.Width -eq $w.Width -and $n.Height -eq $w.Height -and $n.Hz -eq $w.Hz -and $n.X -eq $w.X -and $n.Y -eq $w.Y -and $n.Primary -eq $w.Primary) {
                    Out-Check PASS 'Display' $d
                } else {
                    Out-Check FAIL 'Display' "$d; now $(if ($n) { "$($n.Width)x$($n.Height)@$($n.Hz) at $($n.X),$($n.Y)" } else { 'missing' })"
                }
            }
        }

        $audFile = Join-Path $snap 'audio.json'
        if ($AudioAuditScript -and (Test-Path $AudioAuditScript) -and (Test-Path $audFile)) {
            $mc = if ($Cfg.checks) { $Cfg.checks.mic } else { $null }
            $a0 = Get-Content $audFile -Raw | ConvertFrom-Json
            $a1 = Get-AudioState $AudioAuditScript $(if ($mc) { $mc.name } else { $null })
            $dd = @(Compare-Object @($a0.Defaults | ForEach-Object { "$($_.Flow)/$($_.Role)=$($_.Endpoint)" }) @($a1.Defaults | ForEach-Object { "$($_.Flow)/$($_.Role)=$($_.Endpoint)" }))
            if (-not $dd.Count) { Out-Check PASS 'Default audio devices' 'unchanged' }
            else { Out-Check FAIL 'Default audio devices' 'changed (reset in Windows Sound settings)' }

            if ($mc) {
                $m = $a1.Mic | Select-Object -First 1
                if ($m -and $m.Level -match "Windows=$($mc.levelPercent)\.0%" -and $m.Level -match "Gain=$($mc.gainDb)\.00dB" -and $m.SampleRate -eq $mc.sampleRate -and $m.Bits -eq $mc.bits -and $m.Level -match 'Muted=False') {
                    Out-Check PASS 'Configured mic' "$($m.Level -replace ' Range.*','') $($m.Bits)-bit/$($m.SampleRate)"
                } else {
                    Out-Check FAIL 'Configured mic' "$(if ($m) { "$($m.Level) $($m.Bits)-bit/$($m.SampleRate)" } else { 'not found' })"
                }
                if ($mc.guardProcess) {
                    if (Get-Process $mc.guardProcess -ErrorAction SilentlyContinue) { Out-Check PASS 'Mic gain guard' 'running' }
                    else { Out-Check FAIL 'Mic gain guard' 'not running' }
                }
                if ($mc.eqApoInclude) {
                    $eq = (Get-ItemProperty 'HKLM:\SOFTWARE\EqualizerAPO' -ErrorAction SilentlyContinue).ConfigPath
                    if ($eq -and (Select-String -Path (Join-Path $eq 'config.txt') -Pattern ([regex]::Escape("Include: $($mc.eqApoInclude)")) -Quiet)) {
                        Out-Check PASS 'Equalizer APO' "include $($mc.eqApoInclude) present"
                    } else { Out-Check WARN 'Equalizer APO' 'include not found' }
                }
            }
        }
    }

    if (Get-BoolOption $Cfg.checks 'nvDisplayWrites' $true) {
        $svcPid = (Get-CimInstance Win32_Service -Filter "Name='NVDisplay.ContainerLocalSystem'" -ErrorAction SilentlyContinue).ProcessId
        if ($svcPid) {
            $w1 = (Get-CimInstance Win32_Process -Filter "ProcessId=$svcPid").WriteTransferCount
            Start-Sleep 15
            $pr = Get-CimInstance Win32_Process -Filter "ProcessId=$svcPid"
            $rate = ($pr.WriteTransferCount - $w1) / 1MB / 15
            $hours = [math]::Max(((Get-Date) - $pr.CreationDate).TotalHours, 0.1)
            $perHour = $pr.WriteTransferCount / 1MB / $hours
            $nvlog = Get-Item 'C:\ProgramData\NVIDIA Corporation\nvtopps\nct\nvlog.nvlgstg' -ErrorAction SilentlyContinue
            $d = "now {0:N2} MB/s, avg {1:N0} MB/h over {2:N1} h, nvlog {3:N1} MB" -f $rate, $perHour, $hours, $(if ($nvlog) { $nvlog.Length / 1MB } else { 0 })
            if ($rate -gt 1 -or $perHour -gt 1024) { Out-Check FAIL 'NVDisplay disk writes' "$d (excessive SSD write bug!)" }
            elseif ($rate -gt 0.2 -or $perHour -gt 200) { Out-Check WARN 'NVDisplay disk writes' $d }
            else { Out-Check PASS 'NVDisplay disk writes' $d }
        } else {
            Out-Check WARN 'NVDisplay disk writes' 'NVDisplay.ContainerLocalSystem not running'
        }
    }

    if ($SpCheckScript -and (Test-Path $SpCheckScript)) {
        Write-Host '--- ShadowPlay anti-disable mod check ---'
        if ($SpCheckIsBundled) {
            & powershell -NoProfile -ExecutionPolicy Bypass -File $SpCheckScript -DataDir $DataDir
        } else {
            & powershell -NoProfile -ExecutionPolicy Bypass -File $SpCheckScript
        }
        $sp = $LASTEXITCODE
        if ($sp -eq 2) { $fail++ } elseif ($sp -eq 1) { $warn++ }
    }

    $overall = if ($fail) { 'FAIL' } elseif ($warn) { 'WARN' } else { 'PASS' }
    Write-Host "DRIVER UPDATE VERIFY: $overall ($fail fail, $warn warn)" -ForegroundColor (@{ PASS = 'Green'; WARN = 'Yellow'; FAIL = 'Red' }[$overall])
    Set-State @{ phase = $(if ($overall -eq 'FAIL') { 'VerifyFailed' } else { 'Verified' }); verify = $overall }
    exit @{ PASS = 0; WARN = 1; FAIL = 2 }[$overall]
}
}
