# Single-UAC elevated runner: stops NVDisplay log writer, runs Backup, clean Install, and elevated Restore.
param(
    [string]$DataDir,
    [string]$ConfigPath
)

$ErrorActionPreference = 'Continue'
$EngineDir = $PSScriptRoot
if (-not $DataDir) { $DataDir = Join-Path $env:LOCALAPPDATA 'NvDriverUpdater' }
if (-not $ConfigPath) { $ConfigPath = Join-Path $DataDir 'config.json' }

$nvdu   = Join-Path $EngineDir 'nvdu.ps1'
$logDir = Join-Path $DataDir 'work\logs'
if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
$status = Join-Path $logDir 'oneshot-status.json'

Start-Transcript -Path (Join-Path $logDir ("oneshot-{0:yyyyMMdd-HHmmss}.log" -f (Get-Date))) | Out-Null
$st = [ordered]@{ started = (Get-Date).ToString('o'); stage = 'start' }
function Save-Status($stage, $extra = @{}) {
    $st.stage = $stage
    foreach ($k in $extra.Keys) { $st[$k] = $extra[$k] }
    $st.updated = (Get-Date).ToString('o')
    [pscustomobject]$st | ConvertTo-Json | Set-Content $status -Encoding utf8
}
Save-Status 'elevated'

'== Stop NVDisplay.ContainerLocalSystem and clear nvlog'
Stop-Service NVDisplay.ContainerLocalSystem -Force -ErrorAction SilentlyContinue
Remove-Item 'C:\ProgramData\NVIDIA Corporation\nvtopps\nct\nvlog.nvlgstg' -Force -ErrorAction SilentlyContinue
Save-Status 'writer-stopped'

'== Backup'
& powershell -NoProfile -ExecutionPolicy Bypass -File $nvdu -Step Backup -DataDir $DataDir -ConfigPath $ConfigPath -Elevated
$b = $LASTEXITCODE; Save-Status 'backup-done' @{ backupExit = $b }
if ($b -ne 0) { "Backup failed ($b); aborting before install."; Save-Status 'aborted-backup'; Stop-Transcript | Out-Null; exit 2 }

'== Install (clean, silent)'
& powershell -NoProfile -ExecutionPolicy Bypass -File $nvdu -Step Install -DataDir $DataDir -ConfigPath $ConfigPath -Elevated
$i = $LASTEXITCODE; Save-Status 'install-done' @{ installExit = $i }
if ($i -ne 0) { "Install failed ($i); not restoring."; Save-Status 'aborted-install'; Stop-Transcript | Out-Null; exit 2 }

'== Restore (elevated)'
& powershell -NoProfile -ExecutionPolicy Bypass -File $nvdu -Step Restore -DataDir $DataDir -ConfigPath $ConfigPath -Elevated
$r = $LASTEXITCODE; Save-Status 'done' @{ restoreExit = $r }
Stop-Transcript | Out-Null
exit 0
