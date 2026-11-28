# Run elevated (same integrity as NVIDIA Profile Inspector, so input is allowed).
# Launches NPI with a .nip, answers the "Import Profiles" chooser with MERGE (keeps other values,
# overwrites only the settings in the .nip), screenshots each step, presses Enter on any
# follow-up message box, closes NPI. Exit 0 = Merge clicked, 1 = chooser not found.
param([int]$TimeoutSec = 60, [string]$Log, [string]$Npi, [string]$Nip, [string]$ShotPrefix)
Add-Type -AssemblyName System.Drawing
Add-Type @'
using System; using System.Text; using System.Runtime.InteropServices;
public class NpiDlg {
  public delegate bool EP(IntPtr h, IntPtr l);
  public struct R { public int L,T,Rt,B; }
  [DllImport("user32.dll")] public static extern bool EnumWindows(EP f, IntPtr l);
  [DllImport("user32.dll")] public static extern int GetWindowThreadProcessId(IntPtr h, out int p);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out R r);
  [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
  [DllImport("user32.dll")] public static extern void mouse_event(uint f, uint x, uint y, uint d, UIntPtr e);
  [DllImport("user32.dll")] public static extern void keybd_event(byte k, byte s, uint f, UIntPtr e);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  public struct P { public int X, Y; }
  [DllImport("user32.dll")] public static extern IntPtr WindowFromPoint(P p);
  [DllImport("user32.dll")] public static extern IntPtr GetAncestor(IntPtr h, uint f);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);
  [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr h);
  [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr a, int x, int y, int cx, int cy, uint f);
  [DllImport("user32.dll")] public static extern bool AllowSetForegroundWindow(int pid);
  // Foreground lock workaround: a synthetic Alt tap lets this process take the foreground.
  public static bool Force(IntPtr h) {
    keybd_event(0x12,0,0,UIntPtr.Zero); keybd_event(0x12,0,2,UIntPtr.Zero);
    SetWindowPos(h, new IntPtr(-1), 0,0,0,0, 0x3); // HWND_TOPMOST, no move/size
    ShowWindow(h, 5); BringWindowToTop(h); SetForegroundWindow(h);
    return GetForegroundWindow() == h; }
  public static int PidAt(int x, int y) { var p = new P(); p.X = x; p.Y = y;
    IntPtr w = WindowFromPoint(p); int pid; GetWindowThreadProcessId(w, out pid); return pid; }
  public static string Titles(int pid) { var sb=new StringBuilder();
    EnumWindows((h,l)=>{ int p; GetWindowThreadProcessId(h,out p); if (p==pid && IsWindowVisible(h)) { var s=new StringBuilder(256); GetWindowText(h,s,256); sb.Append(h+"='"+s+"' "); } return true; }, IntPtr.Zero);
    return sb.ToString(); }
  public static IntPtr Find(int pid, string title) { IntPtr f=IntPtr.Zero;
    EnumWindows((h,l)=>{ int p; GetWindowThreadProcessId(h,out p); if (p==pid && IsWindowVisible(h)) { var s=new StringBuilder(256); GetWindowText(h,s,256); if (s.ToString()==title) { f=h; return false; } } return true; }, IntPtr.Zero);
    return f; }
}
'@
function Write-Out($m) { Write-Host $m; if ($Log) { Add-Content -Path $Log -Value $m } }
function Save-Shot($h, $name) {
  if (-not $ShotPrefix) { return }
  $r = New-Object NpiDlg+R; [void][NpiDlg]::GetWindowRect($h, [ref]$r)
  $w = $r.Rt - $r.L; $hh = $r.B - $r.T; if ($w -le 0 -or $hh -le 0) { return }
  $bmp = New-Object System.Drawing.Bitmap $w, $hh
  $g = [System.Drawing.Graphics]::FromImage($bmp); $g.CopyFromScreen($r.L, $r.T, 0, 0, $bmp.Size)
  $bmp.Save("$ShotPrefix-$name.png"); $g.Dispose(); $bmp.Dispose()
}
Get-Process nvidiaProfileInspector -ErrorAction SilentlyContinue | Stop-Process -Force
Start-Sleep 1
$proc = Start-Process -FilePath $Npi -ArgumentList "`"$Nip`"" -PassThru
$deadline = (Get-Date).AddSeconds($TimeoutSec); $h = [IntPtr]::Zero
while ((Get-Date) -lt $deadline -and $h -eq [IntPtr]::Zero) { Start-Sleep -Milliseconds 500; $h = [NpiDlg]::Find($proc.Id, 'Import Profiles') }
if ($h -eq [IntPtr]::Zero) { Write-Out "Chooser not found. Windows: $([NpiDlg]::Titles($proc.Id))"; exit 1 }
$fgOk = $false
for ($i = 0; $i -lt 10 -and -not $fgOk; $i++) { $fgOk = [NpiDlg]::Force($h); Start-Sleep -Milliseconds 300 }
Start-Sleep -Milliseconds 500
Save-Shot $h '1-chooser'
$r = New-Object NpiDlg+R; [void][NpiDlg]::GetWindowRect($h, [ref]$r)
# Merge card is at ~50% width, ~74% height of the chooser (550x307 layout)
$x = [int]($r.L + ($r.Rt - $r.L) * 0.5); $y = [int]($r.T + ($r.B - $r.T) * 0.74)
# Safety: never click unless the chooser itself is under the cursor point.
$atPid = [NpiDlg]::PidAt($x, $y)
if ($atPid -ne $proc.Id) {
  $who = (Get-Process -Id $atPid -ErrorAction SilentlyContinue).ProcessName
  Write-Out "ABORT: window at $x,$y belongs to $who ($atPid), not NPI ($($proc.Id)); foreground ok=$fgOk. No click sent."
  Get-Process -Id $proc.Id -ErrorAction SilentlyContinue | Stop-Process -Force; exit 3
}
[void][NpiDlg]::SetCursorPos($x, $y); Start-Sleep -Milliseconds 200
# Hover first (the custom-drawn cards need mouse-move to track hover), then click; retry once if the chooser is still up.
for ($try = 1; $try -le 2; $try++) {
  if ([NpiDlg]::Find($proc.Id, 'Import Profiles') -eq [IntPtr]::Zero) { break }
  if ([NpiDlg]::PidAt($x, $y) -ne $proc.Id) { Write-Out "Retry $try skipped: point no longer NPI"; break }
  [void][NpiDlg]::Force($h)
  foreach ($dx in -30, -15, 0) { [void][NpiDlg]::SetCursorPos($x + $dx, $y); [NpiDlg]::mouse_event(0x1,0,0,0,[UIntPtr]::Zero); Start-Sleep -Milliseconds 120 }
  Start-Sleep -Milliseconds 300
  [NpiDlg]::mouse_event(0x2,0,0,0,[UIntPtr]::Zero); Start-Sleep -Milliseconds 80; [NpiDlg]::mouse_event(0x4,0,0,0,[UIntPtr]::Zero)
  Write-Out "Clicked Merge at $x,$y (try $try)"
  Start-Sleep 3
  if ([NpiDlg]::Find($proc.Id, 'Import') -ne [IntPtr]::Zero) { break }
}
$fg = [NpiDlg]::GetForegroundWindow()
Write-Out "After Merge, NPI windows: $([NpiDlg]::Titles($proc.Id))"
Save-Shot $fg '2-after-merge'
# Dismiss a follow-up message box if NPI owns the foreground window
$ok = [NpiDlg]::Find($proc.Id, 'Import')
if ($ok -ne [IntPtr]::Zero) {
  Save-Shot $ok '2-result'
  if ([NpiDlg]::Force($ok)) {
    Start-Sleep -Milliseconds 400
    [NpiDlg]::keybd_event(0x0D,0,0,[UIntPtr]::Zero); [NpiDlg]::keybd_event(0x0D,0,2,[UIntPtr]::Zero); Start-Sleep 1
    Write-Out "Pressed Enter on result dialog"
  } else { Write-Out "Result dialog not foreground; no Enter sent (NPI is closed anyway)" }
  $imported = $true
} else { $imported = $false; Write-Out "No 'Import' result dialog: import NOT confirmed" }
Write-Out "Before close, NPI windows: $([NpiDlg]::Titles($proc.Id))"
$main = Get-Process -Id $proc.Id -ErrorAction SilentlyContinue
if ($main) { Save-Shot $main.MainWindowHandle '3-main'; [void]$main.CloseMainWindow(); Start-Sleep 2 }
Get-Process -Id $proc.Id -ErrorAction SilentlyContinue | Stop-Process -Force
if ($imported) { exit 0 } else { exit 2 }
