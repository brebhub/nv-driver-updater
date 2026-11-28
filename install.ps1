param(
    [string]$InstallDir = (Join-Path $env:LOCALAPPDATA 'NvDriverUpdater'),
    [switch]$NoLaunch,
    [switch]$NoDesktopShortcut
)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$source = Join-Path $root 'src\NvDriverUpdater.cs'
$engineSrc = Join-Path $root 'engine'
$iconPath = Join-Path $root 'assets\app.ico'
$makeIcon = Join-Path $root 'assets\make-icon.ps1'
$exe = Join-Path $InstallDir 'NvDriverUpdater.exe'
$engineDst = Join-Path $InstallDir 'engine'
$csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'

if (-not (Test-Path $csc)) { throw "C# compiler not found at $csc (.NET Framework 4.x required)." }
if (-not (Test-Path $iconPath) -and (Test-Path $makeIcon)) {
    & powershell -NoProfile -ExecutionPolicy Bypass -File $makeIcon | Out-Null
}

Get-Process NvDriverUpdater -ErrorAction SilentlyContinue | Stop-Process -Force
New-Item -ItemType Directory -Force $InstallDir | Out-Null
New-Item -ItemType Directory -Force $engineDst | Out-Null

$cscArgs = @(
    '-nologo', '-target:winexe', '-platform:x64', '-optimize',
    '-r:System.Windows.Forms.dll',
    '-r:System.Drawing.dll',
    '-r:System.ServiceProcess.dll',
    '-r:System.Web.Extensions.dll',
    "-out:$exe"
)
if (Test-Path $iconPath) { $cscArgs += "-win32icon:$iconPath" }
$cscArgs += $source

& $csc @cscArgs
if ($LASTEXITCODE -ne 0) { throw 'Compile failed.' }

Copy-Item (Join-Path $engineSrc '*') $engineDst -Force

$shell = New-Object -ComObject WScript.Shell
$shortcuts = @(Join-Path ([Environment]::GetFolderPath('Programs')) 'NVIDIA Driver Updater.lnk')
if (-not $NoDesktopShortcut) {
    $shortcuts += (Join-Path ([Environment]::GetFolderPath('Desktop')) 'NVIDIA Driver Updater.lnk')
}

foreach ($lnk in $shortcuts) {
    $sc = $shell.CreateShortcut($lnk)
    $sc.TargetPath = $exe
    $sc.WorkingDirectory = $InstallDir
    $sc.IconLocation = "$exe,0"
    $sc.Description = 'Check and clean-install NVIDIA drivers with auto-backup and restore'
    $sc.Save()
}

# Notify Explorer to refresh shortcut/exe icons immediately
Add-Type -TypeDefinition 'using System; using System.Runtime.InteropServices; public static class ShellRefresh { [DllImport("shell32.dll")] public static extern void SHChangeNotify(int e, int f, IntPtr i1, IntPtr i2); }' -ErrorAction SilentlyContinue
[ShellRefresh]::SHChangeNotify(0x08000000, 0x0000, [IntPtr]::Zero, [IntPtr]::Zero)

"Installed $exe"
"Engine: $engineDst"
foreach ($lnk in $shortcuts) { "Shortcut: $lnk" }
if (-not $NoLaunch) { Start-Process $exe -WorkingDirectory $InstallDir }
