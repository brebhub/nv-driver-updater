<#
.SYNOPSIS
  Read-only ShadowPlay anti-disable health check. Run before and after every NVIDIA driver update.

.DESCRIPTION
  Verifies the Windhawk mod "shadowplay-do-not-disable" (Temm) is enabled, loaded into the
  ShadowPlay nvcontainer.exe, and that its nvd3dumx.dll byte patch still matches the driver.

  System is never changed: no services restarted, no replay toggled.
  Only writes inside DataDir (or this folder): shadowplay-check-history.jsonl and windhawk-mod\ (mod source backup).

.PARAMETER Preflight
  Check a downloaded driver installer BEFORE installing it. Extracts only nvd3dumx.dll with 7-Zip
  into %TEMP% and counts the patch patterns. Pass -InstallerPath or it uses the newest NVIDIA
  driver .exe in your Downloads folder.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\shadowplay-check.ps1
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File .\shadowplay-check.ps1 -Preflight -InstallerPath "$env:USERPROFILE\Downloads\620.10-desktop-win10-win11-64bit-international-dch-whql.exe"
#>
[CmdletBinding()]
param(
    [switch]$Preflight,
    [string]$InstallerPath,
    [string]$DataDir
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# ---------- constants ----------
$ModId       = 'shadowplay-do-not-disable'
$ModRegKey   = "HKLM:\SOFTWARE\Windhawk\Engine\Mods\$ModId"
$ModSource   = "C:\ProgramData\Windhawk\ModsSource\$ModId.wh.cpp"
$ModDllDir   = 'C:\ProgramData\Windhawk\Engine\Mods\64'
$WhProfile   = 'C:\ProgramData\Windhawk\userprofile.json'
$LogDir      = 'C:\ProgramData\NVIDIA Corporation\ShadowPlay'
$DisplayCls  = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}'
$OutRoot     = if ($DataDir) { $DataDir } else { $PSScriptRoot }
$HistoryFile = Join-Path $OutRoot 'shadowplay-check-history.jsonl'
$ModBackup   = Join-Path $OutRoot 'windhawk-mod'
$SevenZip    = @('C:\Program Files\7-Zip\7z.exe', 'C:\Program Files (x86)\7-Zip\7z.exe') | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $SevenZip) { $c7 = Get-Command 7z.exe -ErrorAction SilentlyContinue; if ($c7) { $SevenZip = $c7.Source } else { $SevenZip = 'C:\Program Files\7-Zip\7z.exe' } }

# Byte patterns from the mod source (v1.1). The mod patches only the FIRST match of each,
# so on disk each original must appear exactly once.
$Patterns = [ordered]@{
    Orig1  = [byte[]](0x44,0x8B,0x82,0x70,0x01,0x00,0x00,0x45,0x85,0xC0)
    Patch1 = [byte[]](0x45,0x31,0xC0,0x90,0x90,0x90,0x90,0x45,0x85,0xC0)
    Orig2  = [byte[]](0x8B,0x88,0x70,0x01,0x00,0x00,0x85,0xC9)
    Patch2 = [byte[]](0x31,0xC9,0x90,0x90,0x90,0x90,0x85,0xC9)
}

$BadLogMarkers = 'NVFBC_ERROR_PROTECTED_CONTENT|LogProtectedContentAppDetails|IsDVRDisableRequired\W*YES|preventing desktop capture'
$StateMarkers  = 'DVR Active\s*=|Starting DVR capture|Stopping DVR|IR_START|IR_STOP|IsDVRDisableRequired'

# ---------- native helper ----------
if (-not ('SpCheck.Native' -as [type])) {
Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
namespace SpCheck {
  public class ModuleInfo { public string Path; public long Base; public int Size; }
  public static class Native {
    [DllImport("kernel32.dll", SetLastError=true)] static extern IntPtr OpenProcess(uint a, bool i, int pid);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll", SetLastError=true)] static extern bool ReadProcessMemory(IntPtr h, IntPtr addr, byte[] buf, IntPtr size, out IntPtr read);
    [DllImport("psapi.dll", SetLastError=true)] static extern bool EnumProcessModulesEx(IntPtr h, [Out] IntPtr[] mods, int cb, out int needed, uint filter);
    [DllImport("psapi.dll", CharSet=CharSet.Unicode)] static extern int GetModuleFileNameExW(IntPtr h, IntPtr mod, StringBuilder sb, int size);
    [StructLayout(LayoutKind.Sequential)] struct MODINFO { public IntPtr Base; public int Size; public IntPtr Entry; }
    [DllImport("psapi.dll", SetLastError=true)] static extern bool GetModuleInformation(IntPtr h, IntPtr mod, out MODINFO mi, int cb);
    const uint QUERY = 0x0400, VMREAD = 0x0010;

    public static List<ModuleInfo> Modules(int pid) {
      IntPtr h = OpenProcess(QUERY | VMREAD, false, pid);
      if (h == IntPtr.Zero) throw new Exception("OpenProcess failed, Win32 error " + Marshal.GetLastWin32Error());
      try {
        IntPtr[] mods = new IntPtr[2048]; int needed;
        if (!EnumProcessModulesEx(h, mods, mods.Length * IntPtr.Size, out needed, 0x03))
          throw new Exception("EnumProcessModulesEx failed, Win32 error " + Marshal.GetLastWin32Error());
        var list = new List<ModuleInfo>();
        for (int i = 0; i < Math.Min(needed / IntPtr.Size, mods.Length); i++) {
          var sb = new StringBuilder(1024); GetModuleFileNameExW(h, mods[i], sb, sb.Capacity);
          MODINFO mi; GetModuleInformation(h, mods[i], out mi, Marshal.SizeOf(typeof(MODINFO)));
          list.Add(new ModuleInfo { Path = sb.ToString(), Base = mi.Base.ToInt64(), Size = mi.Size });
        }
        return list;
      } finally { CloseHandle(h); }
    }

    public static byte[] ReadModule(int pid, long baseAddr, int size) {
      IntPtr h = OpenProcess(QUERY | VMREAD, false, pid);
      if (h == IntPtr.Zero) throw new Exception("OpenProcess failed, Win32 error " + Marshal.GetLastWin32Error());
      try {
        byte[] all = new byte[size]; const int page = 4096;
        for (int off = 0; off < size; off += page) {   // page-by-page so unreadable pages are skipped
          int len = Math.Min(page, size - off); byte[] buf = new byte[len]; IntPtr got;
          if (ReadProcessMemory(h, new IntPtr(baseAddr + off), buf, new IntPtr(len), out got))
            Buffer.BlockCopy(buf, 0, all, off, got.ToInt32());
        }
        return all;
      } finally { CloseHandle(h); }
    }

    public static int Count(byte[] hay, byte[] needle) {
      int n = 0;
      for (int i = 0; i <= hay.Length - needle.Length; i++) {
        if (hay[i] != needle[0]) continue;
        int j = 1; while (j < needle.Length && hay[i + j] == needle[j]) j++;
        if (j == needle.Length) n++;
      }
      return n;
    }
  }
}
'@
}

# ---------- result helpers ----------
$Results = New-Object System.Collections.Generic.List[object]
function Add-Result([string]$Check, [ValidateSet('PASS','WARN','FAIL','INFO')][string]$Status, [string]$Detail, [string]$Fix = '') {
    $Results.Add([pscustomobject]@{ Check = $Check; Status = $Status; Detail = $Detail; Fix = $Fix })
}
function Get-PatternCounts([byte[]]$Bytes) {
    $o = [ordered]@{}
    foreach ($k in $Patterns.Keys) { $o[$k] = [SpCheck.Native]::Count($Bytes, $Patterns[$k]) }
    [pscustomobject]$o
}
function Format-Counts($c) { "orig $($c.Orig1),$($c.Orig2) / patched $($c.Patch1),$($c.Patch2)" }
function Convert-DriverVersion([string]$v) {
    # 32.0.16.1742 -> 617.42
    $p = $v.Split('.'); if ($p.Count -lt 4) { return $v }
    $s = ($p[2].Substring($p[2].Length - 1) + $p[3].PadLeft(4, '0'))
    '{0}.{1}' -f $s.Substring(0, 3), $s.Substring(3)
}

# ---------- PREFLIGHT: check a downloaded installer ----------
if ($Preflight) {
    if (-not $InstallerPath) {
        $InstallerPath = Get-ChildItem "$env:USERPROFILE\Downloads" -Filter '*win1*-64bit*.exe' -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1 -ExpandProperty FullName
        if (-not $InstallerPath) { throw 'No NVIDIA driver installer found in Downloads. Pass -InstallerPath.' }
    }
    if (-not (Test-Path -LiteralPath $SevenZip)) { throw "7-Zip not found at $SevenZip" }
    $sig = Get-AuthenticodeSignature -LiteralPath $InstallerPath
    Write-Host "Installer: $InstallerPath"
    Write-Host ("Signature: {0} ({1})" -f $sig.Status, $sig.SignerCertificate.Subject)
    if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'NVIDIA') { throw 'Installer is not validly signed by NVIDIA. Stop.' }

    $tmp = Join-Path $env:TEMP ("sp-preflight-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmp | Out-Null
    try {
        & $SevenZip e $InstallerPath "-o$tmp" 'Display.Driver\nvd3dumx.dll' -r -y | Out-Null
        $dll = Get-ChildItem $tmp -Filter 'nvd3dumx.dll' -Recurse | Select-Object -First 1
        if (-not $dll) { throw 'nvd3dumx.dll not found in installer (package layout changed?).' }
        $c = Get-PatternCounts ([IO.File]::ReadAllBytes($dll.FullName))
        Write-Host "New driver nvd3dumx.dll: $(Format-Counts $c)"
        if ($c.Orig1 -eq 1 -and $c.Orig2 -eq 1) {
            Write-Host 'PREFLIGHT PASS: mod DRM patch should still apply on this driver. Safe to install.' -ForegroundColor Green; exit 0
        } else {
            Write-Host 'PREFLIGHT FAIL: patterns not found exactly once. DRM byte patch will NOT apply on this driver.' -ForegroundColor Red
            Write-Host 'Options: wait for a mod update (Windhawk / github.com/leumasme), or install anyway (window-affinity fix still works, DRM pages may still stop replay).'
            exit 2
        }
    } finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}

# ---------- 1. driver ----------
$gpu = Get-CimInstance Win32_VideoController | Where-Object Name -match 'NVIDIA' | Select-Object -First 1
$driver = if ($gpu) { Convert-DriverVersion $gpu.DriverVersion } else { 'unknown' }
$drvFolder = $null
Get-ChildItem $DisplayCls -ErrorAction SilentlyContinue | ForEach-Object {
    $p = Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue
    if ($p.DriverDesc -match 'NVIDIA' -and $p.UserModeDriverName) { $drvFolder = Split-Path ($p.UserModeDriverName | Select-Object -First 1) }
}
$installTime = if ($drvFolder) { (Get-Item -LiteralPath $drvFolder).CreationTime } else { $null }

$last = $null
if (Test-Path -LiteralPath $HistoryFile) {
    $last = Get-Content -LiteralPath $HistoryFile | Where-Object { $_ } | Select-Object -Last 1 | ConvertFrom-Json
}
$driverChanged = $last -and $last.Driver -ne $driver
Add-Result 'Driver' 'INFO' ("$driver ($($gpu.Name)), installed $installTime" + $(if ($driverChanged) { "; CHANGED from $($last.Driver) since last check" } elseif ($last) { '; same as last check' } else { '; first recorded check' }))

# ---------- 2. Windhawk + mod ----------
$svc = Get-Service -Name Windhawk -ErrorAction SilentlyContinue
if ($svc -and $svc.Status -eq 'Running' -and $svc.StartType -eq 'Automatic') { Add-Result 'Windhawk service' 'PASS' 'Running, Automatic' }
else { Add-Result 'Windhawk service' 'FAIL' "Status=$($svc.Status) StartType=$($svc.StartType)" 'Open Windhawk and verify the Windhawk service is running.' }

$mod = Get-ItemProperty -LiteralPath $ModRegKey -ErrorAction SilentlyContinue
if (-not $mod) { Add-Result 'Mod installed' 'FAIL' 'Registry key missing' 'Reinstall from Windhawk, or restore from your windhawk-mod\ backup.' }
elseif ($mod.Disabled -ne 0) { Add-Result 'Mod enabled' 'FAIL' "Disabled=$($mod.Disabled)" 'Enable the mod in Windhawk.' }
else { Add-Result 'Mod enabled' 'PASS' "Disabled=0, version $($mod.Version), $($mod.LibraryFileName)" }

if ($mod -and -not (Test-Path -LiteralPath (Join-Path $ModDllDir $mod.LibraryFileName))) {
    Add-Result 'Mod DLL file' 'FAIL' "Missing $($mod.LibraryFileName)" 'Recompile or reinstall the mod in Windhawk.'
}

if (Test-Path -LiteralPath $WhProfile) {
    $prof = Get-Content -LiteralPath $WhProfile -Raw | ConvertFrom-Json
    $m = $prof.mods.$ModId
    if ($m -and $m.latestVersion -and $m.latestVersion -ne $m.version) {
        Add-Result 'Mod update' 'WARN' "Installed $($m.version), latest known $($m.latestVersion)" 'Review changelog, then ask user before updating in Windhawk.'
    } else { Add-Result 'Mod update' 'PASS' "Installed $($m.version), latest known $($m.latestVersion) (Windhawk $($prof.app.version))" }
}

# Back up the mod source so the fix survives the mod being pulled or overwritten.
if (Test-Path -LiteralPath $ModSource) {
    if (-not (Test-Path -LiteralPath $ModBackup)) { New-Item -ItemType Directory -Path $ModBackup | Out-Null }
    $hash = (Get-FileHash -LiteralPath $ModSource -Algorithm SHA256).Hash
    $ver = if ($mod) { $mod.Version } else { 'unknown' }
    $dest = Join-Path $ModBackup ("$ModId-$ver-" + $hash.Substring(0, 8) + '.wh.cpp')
    if (-not (Test-Path -LiteralPath $dest)) {
        Copy-Item -LiteralPath $ModSource -Destination $dest
        $prior = @(Get-ChildItem $ModBackup -Filter '*.wh.cpp' | Where-Object FullName -ne $dest)
        if ($prior.Count) { Add-Result 'Mod source' 'WARN' "Source changed; new copy saved as $(Split-Path $dest -Leaf)" 'Mod was updated or edited. Confirm the byte patterns below still match the new source.' }
        else { Add-Result 'Mod source' 'PASS' "Backed up to windhawk-mod\$(Split-Path $dest -Leaf)" }
    } else { Add-Result 'Mod source' 'PASS' "Unchanged (SHA256 $($hash.Substring(0,8)))" }
    $src = Get-Content -LiteralPath $ModSource -Raw
    if ($src -notmatch '0x44,\s*0x8B,\s*0x82,\s*0x70' -or $src -notmatch '0x8B,\s*0x88,\s*0x70') {
        Add-Result 'Mod patterns' 'WARN' 'Mod source no longer contains the v1.1 patterns this script checks' 'Update $Patterns in this script from the new mod source.'
    }
} else { Add-Result 'Mod source' 'WARN' "Not found: $ModSource" }

# ---------- 3. nvd3dumx on disk (does the driver still contain the patch targets?) ----------
$diskDll = if ($drvFolder) { Join-Path $drvFolder 'nvd3dumx.dll' } else { $null }
$disk = $null
if ($diskDll -and (Test-Path -LiteralPath $diskDll)) {
    $disk = Get-PatternCounts ([IO.File]::ReadAllBytes($diskDll))
    if ($disk.Orig1 -eq 1 -and $disk.Orig2 -eq 1) { Add-Result 'Patch targets on disk' 'PASS' (Format-Counts $disk) }
    elseif ($disk.Orig1 -eq 0 -or $disk.Orig2 -eq 0) { Add-Result 'Patch targets on disk' 'FAIL' ((Format-Counts $disk) + ' - driver code changed') 'Check Windhawk / github.com/leumasme for a mod update. Do not hand-edit patterns without asking. Window-affinity part still works.' }
    else { Add-Result 'Patch targets on disk' 'WARN' ((Format-Counts $disk) + ' - multiple matches, mod patches only the first') 'Mod may patch the wrong spot. Check for a mod update.' }
} else { Add-Result 'Patch targets on disk' 'FAIL' "nvd3dumx.dll not found in active driver folder $drvFolder" }

# ---------- 4. ShadowPlay nvcontainer: mod loaded + live patch ----------
$sp = Get-CimInstance Win32_Process -Filter "Name='nvcontainer.exe'" | Where-Object CommandLine -match 'plugins\\SPUser' | Select-Object -First 1
if (-not $sp) {
    Add-Result 'SPUser nvcontainer' 'FAIL' 'No nvcontainer.exe with plugins\SPUser running' 'ShadowPlay not running. Ask user to open NVIDIA App overlay (Alt+Z) or reboot.'
} else {
    Add-Result 'SPUser nvcontainer' 'PASS' "PID $($sp.ProcessId)"
    try {
        $mods = [SpCheck.Native]::Modules([int]$sp.ProcessId)
        $wh = $mods | Where-Object { (Split-Path $_.Path -Leaf) -like "$ModId*.dll" }
        if ($wh) { Add-Result 'Mod loaded' 'PASS' (Split-Path $wh[0].Path -Leaf) }
        else { Add-Result 'Mod loaded' 'FAIL' 'Mod DLL not in module list' 'Confirm enabled in Windhawk. Ask before restarting NVIDIA services; or have user reboot.' }

        $nvd = $mods | Where-Object { (Split-Path $_.Path -Leaf) -ieq 'nvd3dumx.dll' } | Select-Object -First 1
        if (-not $nvd) {
            Add-Result 'Live patch' 'WARN' 'nvd3dumx.dll not loaded (Instant Replay probably off). Disk check above is the fallback.' 'Ask user to turn Instant Replay on (Alt+Z), then re-run.'
        } else {
            if ($drvFolder -and $nvd.Path -notlike "$drvFolder*") { Add-Result 'Live module path' 'WARN' "Loaded from $($nvd.Path), active driver is $drvFolder" 'Stale module from old driver. Reboot.' }
            $mem = Get-PatternCounts ([SpCheck.Native]::ReadModule([int]$sp.ProcessId, $nvd.Base, $nvd.Size))
            if ($mem.Orig1 -eq 0 -and $mem.Orig2 -eq 0 -and $mem.Patch1 -ge 1 -and $mem.Patch2 -ge 1) { Add-Result 'Live patch' 'PASS' (Format-Counts $mem) }
            elseif ($mem.Orig1 -ge 1 -or $mem.Orig2 -ge 1) { Add-Result 'Live patch' 'FAIL' ((Format-Counts $mem) + ' - unpatched in memory') 'If disk PASS: DLL loaded before mod. Ask user to toggle Instant Replay off/on (mod patches on load).' }
            else { Add-Result 'Live patch' 'WARN' ((Format-Counts $mem) + ' - neither pattern found') 'Driver code changed. See disk check.' }
        }
    } catch {
        Add-Result 'Mod loaded / Live patch' 'WARN' "Could not read process: $($_.Exception.Message)" 'Re-run from an elevated PowerShell.'
    }
}

# ---------- 5. CaptureCore.log ----------
$logs = @('CaptureCore.old', 'CaptureCore.log') | ForEach-Object { Join-Path $LogDir $_ } | Where-Object { Test-Path -LiteralPath $_ }
if (-not $logs) { Add-Result 'CaptureCore.log' 'WARN' "No logs in $LogDir" }
else {
    $bad = @(); $state = $null; $saves = 0
    foreach ($f in $logs) {
        $bad += @(Select-String -LiteralPath $f -Pattern $BadLogMarkers | ForEach-Object { "$(Split-Path $f -Leaf): $($_.Line.Trim())" })
        $s = Select-String -LiteralPath $f -Pattern $StateMarkers | Select-Object -Last 1
        if ($s) { $state = $s.Line.Trim() }
        $saves += @(Select-String -LiteralPath $f -Pattern 'Final output filename:.*\.DVR\.mp4').Count
    }
    $logStart = (Get-Content -LiteralPath $logs[0] -TotalCount 1)
    # err(104:505) = frame provider lost (driver install/reset tears down NvFBC), not protected content.
    $reset = @($bad | Where-Object { $_ -match 'IsDVRDisableRequired\W*YES\s*:\s*err\(104:505\)' })
    $bad = @($bad | Where-Object { $_ -notmatch 'IsDVRDisableRequired\W*YES\s*:\s*err\(104:505\)' })
    if ($reset.Count) { Add-Result 'Driver-reset stops' 'INFO' "$($reset.Count) replay stop(s) from err 104:505 (frame provider lost during driver install/reset; not protected content). Latest: $($reset[-1].Substring(0, [Math]::Min(120, $reset[-1].Length)))" }
    if ($bad.Count) {
        Add-Result 'Protected-content events' 'FAIL' ("$($bad.Count) found. Latest: " + $bad[-1].Substring(0, [Math]::Min(220, $bad[-1].Length))) 'LogProtectedContentAppDetails names the app. A check got past the mod; compare with disk/live patch results.'
    } else { Add-Result 'Protected-content events' 'PASS' "None in current+old logs (log begins $($logStart.Substring(0, [Math]::Min(18, $logStart.Length))))" }
    if ($state) {
        $ok = $state -match 'DVR Active\s*=\s*true|Starting DVR capture\. IR\(1\)|IR_START'
        Add-Result 'Latest replay state' $(if ($ok) { 'PASS' } else { 'WARN' }) $state.Substring(0, [Math]::Min(200, $state.Length))
    } else { Add-Result 'Latest replay state' 'WARN' 'No DVR state line found' }
    Add-Result 'Replay saves in logs' 'INFO' "$saves clips saved"
}

# ---------- report ----------
$Results | Format-Table Status, Check, Detail -AutoSize -Wrap
$fixes = $Results | Where-Object { $_.Fix -and $_.Status -in 'FAIL','WARN' }
if ($fixes) { Write-Host 'Next steps:' -ForegroundColor Yellow; $fixes | ForEach-Object { Write-Host " - [$($_.Check)] $($_.Fix)" } }

$overall = if ($Results.Status -contains 'FAIL') { 'FAIL' } elseif ($Results.Status -contains 'WARN') { 'WARN' } else { 'PASS' }
$color = @{ PASS = 'Green'; WARN = 'Yellow'; FAIL = 'Red' }[$overall]
Write-Host "OVERALL: $overall" -ForegroundColor $color

[pscustomobject]@{
    Time = (Get-Date).ToString('o'); Driver = $driver; DriverFolder = $drvFolder; Overall = $overall
    Disk = if ($disk) { Format-Counts $disk } else { $null }
    Results = $Results | Select-Object Check, Status, Detail
} | ConvertTo-Json -Compress -Depth 4 | Add-Content -LiteralPath $HistoryFile

exit @{ PASS = 0; WARN = 1; FAIL = 2 }[$overall]
