using System;
using System.Collections;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Net;
using System.ServiceProcess;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
using System.Windows.Forms;
using Microsoft.Win32;

namespace NvDriverUpdater
{
    internal static class Program
    {
        [System.Runtime.InteropServices.DllImport("user32.dll")]
        private static extern bool SetProcessDPIAware();

        [STAThread]
        private static void Main(string[] args)
        {
            try { SetProcessDPIAware(); } catch { }
            ServicePointManager.SecurityProtocol = SecurityProtocolType.Tls12;
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);

            string exeDir = AppDomain.CurrentDomain.BaseDirectory;
            string engineDir = Path.Combine(exeDir, "engine");
            if (!File.Exists(Path.Combine(engineDir, "nvdu.ps1")))
            {
                string parentEngine = Path.GetFullPath(Path.Combine(exeDir, @"..\engine"));
                if (File.Exists(Path.Combine(parentEngine, "nvdu.ps1"))) engineDir = parentEngine;
            }

            string dataDir;
            if (args != null && args.Length > 0 && !string.IsNullOrWhiteSpace(args[0]))
            {
                dataDir = args[0];
            }
            else if (File.Exists(Path.Combine(exeDir, "portable.txt")))
            {
                dataDir = Path.Combine(exeDir, "data");
            }
            else
            {
                dataDir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "NvDriverUpdater");
            }

            Application.Run(new MainForm(engineDir, dataDir));
        }
    }

    internal sealed class MainForm : Form
    {
        private readonly string _engineDir;
        private readonly string _dataDir;
        private readonly string _nvduPath;
        private readonly string _oneshotPath;
        private readonly string _configPath;
        private readonly string _statePath;
        private readonly string _oneshotStatusPath;

        private readonly Label _lblGpuVal = new Label();
        private readonly Label _lblInstalledVal = new Label();
        private readonly Label _lblLatestVal = new Label();
        private readonly LinkLabel _lnkNotes = new LinkLabel();
        private readonly Label _lblRuleVal = new Label();
        private readonly Label _lblStatusVal = new Label();

        private readonly TextBox _txtVersion = new TextBox();
        private readonly Button _btnCheck = new Button();
        private readonly Button _btnUpdate = new Button();
        private readonly Button _btnVerify = new Button();

        private readonly Button _btnConfig = new Button();
        private readonly ContextMenuStrip _cfgMenu = new ContextMenuStrip();
        private readonly Button _btnRestore = new Button();
        private readonly Button _btnNvApp = new Button();
        private readonly Button _btnNvCpl = new Button();
        private readonly Button _btnColors = new Button();
        private readonly Button _btnClearLog = new Button();

        private readonly TextBox _txtLog = new TextBox();
        private readonly Label _lblFooter = new Label();

        private readonly JavaScriptSerializer _json = new JavaScriptSerializer();

        private bool _busy;
        private string _gpuName = "Detecting...";
        private bool _isNotebook;
        private string _latestVersion;
        private DateTime? _latestReleaseDate;
        private string _latestNotesUrl;
        private string _installedVersion;
        private string _currentPhase = "Idle";
        private string _currentTarget;
        private int _minAgeDays = 14;
        private readonly List<string> _blockedVersions = new List<string>();
        private string _blockedReason = "";
        private Dictionary<string, object> _configData;

        public MainForm(string engineDir, string dataDir)
        {
            _engineDir = engineDir;
            _dataDir = dataDir;
            _nvduPath = Path.Combine(_engineDir, "nvdu.ps1");
            _oneshotPath = Path.Combine(_engineDir, "oneshot-elevated.ps1");
            _configPath = Path.Combine(_dataDir, "config.json");
            _statePath = Path.Combine(_dataDir, "state.json");
            _oneshotStatusPath = Path.Combine(_dataDir, @"work\logs\oneshot-status.json");

            if (!Directory.Exists(_dataDir)) Directory.CreateDirectory(_dataDir);

            Text = "NVIDIA Driver Updater";
            try { Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath); } catch { }
            StartPosition = FormStartPosition.CenterScreen;
            Size = new Size(760, 560);
            MinimumSize = new Size(680, 460);
            Font = new Font("Segoe UI", 9.5f);
            BackColor = Color.FromArgb(24, 24, 27);
            ForeColor = Color.FromArgb(244, 244, 245);

            BuildLayout();

            Shown += async (s, e) =>
            {
                if (!File.Exists(_nvduPath))
                {
                    AppendLog("ERROR: Engine script not found at: " + _nvduPath);
                    SetFooter("Missing engine\\nvdu.ps1");
                    return;
                }
                if (!File.Exists(_configPath))
                {
                    AppendLog("First run on this PC: auto-detecting NVIDIA GPU and creating config.json...");
                    await RunNvduStepAsync("Detect", "");
                }
                await RefreshStatusAsync(true);
            };
        }

        private void BuildLayout()
        {
            var root = new TableLayoutPanel
            {
                Dock = DockStyle.Fill,
                Padding = new Padding(14),
                ColumnCount = 1,
                RowCount = 5
            };
            root.RowStyles.Add(new RowStyle(SizeType.AutoSize));
            root.RowStyles.Add(new RowStyle(SizeType.AutoSize));
            root.RowStyles.Add(new RowStyle(SizeType.AutoSize));
            root.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
            root.RowStyles.Add(new RowStyle(SizeType.AutoSize));
            Controls.Add(root);

            // --- Status Card ---
            var card = new TableLayoutPanel
            {
                Dock = DockStyle.Top,
                AutoSize = true,
                BackColor = Color.FromArgb(34, 34, 38),
                Padding = new Padding(12, 10, 12, 10),
                ColumnCount = 3,
                RowCount = 5,
                Margin = new Padding(0, 0, 0, 10)
            };
            card.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 96));
            card.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
            card.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));

            AddStatusRow(card, 0, "GPU:", _lblGpuVal, null);
            AddStatusRow(card, 1, "Installed:", _lblInstalledVal, null);

            _lnkNotes.Text = "Release Notes";
            _lnkNotes.AutoSize = true;
            _lnkNotes.LinkColor = Color.FromArgb(96, 165, 250);
            _lnkNotes.ActiveLinkColor = Color.FromArgb(147, 197, 253);
            _lnkNotes.Visible = false;
            _lnkNotes.Margin = new Padding(8, 3, 0, 3);
            _lnkNotes.LinkClicked += (s, e) =>
            {
                if (!string.IsNullOrWhiteSpace(_latestNotesUrl))
                {
                    try { Process.Start(new ProcessStartInfo(_latestNotesUrl) { UseShellExecute = true }); } catch { }
                }
            };
            AddStatusRow(card, 2, "Latest:", _lblLatestVal, _lnkNotes);
            AddStatusRow(card, 3, "Rule Check:", _lblRuleVal, null);
            AddStatusRow(card, 4, "Status:", _lblStatusVal, null);

            root.Controls.Add(card, 0, 0);

            // --- Primary Actions Row ---
            var primaryPanel = new FlowLayoutPanel
            {
                Dock = DockStyle.Top,
                AutoSize = true,
                WrapContents = true,
                Margin = new Padding(0, 0, 0, 6)
            };

            StyleButton(_btnCheck, "Check Updates", Color.FromArgb(55, 65, 81), 120);
            StyleButton(_btnUpdate, "Update / Install Driver", Color.FromArgb(22, 163, 74), 185);
            StyleButton(_btnVerify, "Verify", Color.FromArgb(124, 58, 237), 90);

            var lblVer = new Label
            {
                Text = "Target Ver:",
                AutoSize = true,
                ForeColor = Color.FromArgb(161, 161, 170),
                Margin = new Padding(12, 9, 4, 0)
            };
            _txtVersion.Width = 82;
            _txtVersion.BackColor = Color.FromArgb(39, 39, 42);
            _txtVersion.ForeColor = Color.White;
            _txtVersion.BorderStyle = BorderStyle.FixedSingle;
            _txtVersion.Margin = new Padding(0, 6, 0, 0);

            var tt = new ToolTip();
            tt.SetToolTip(_txtVersion, "Optional. Leave blank for latest driver. Enter a version (e.g. 617.42) to rollback or override the soak rule.");

            _btnCheck.Click += async (s, e) => await RefreshStatusAsync(true);
            _btnUpdate.Click += async (s, e) => await RunFullUpdateFlowAsync();
            _btnVerify.Click += async (s, e) => await RunNvduStepAsync("Verify", "");

            primaryPanel.Controls.AddRange(new Control[] { _btnCheck, _btnUpdate, _btnVerify, lblVer, _txtVersion });
            root.Controls.Add(primaryPanel, 0, 1);

            // --- Utility Row ---
            var utilPanel = new FlowLayoutPanel
            {
                Dock = DockStyle.Top,
                AutoSize = true,
                WrapContents = true,
                Margin = new Padding(0, 0, 0, 8)
            };

            BuildConfigMenu();
            StyleSmallButton(_btnConfig, "Config...");
            StyleSmallButton(_btnRestore, "Restore Only");
            StyleSmallButton(_btnNvApp, "NVIDIA App");
            StyleSmallButton(_btnNvCpl, "Control Panel");
            StyleSmallButton(_btnColors, "Saved Colors");
            StyleSmallButton(_btnClearLog, "Clear Log");

            _btnConfig.Click += (s, e) => _cfgMenu.Show(_btnConfig, new Point(0, _btnConfig.Height));
            _btnRestore.Click += async (s, e) => await RunNvduStepAsync("Restore", "");
            _btnNvApp.Click += (s, e) => OpenNvidiaApp();
            _btnNvCpl.Click += (s, e) => OpenNvidiaControlPanel();
            _btnColors.Click += (s, e) => ShowSavedSettingsSummary();
            _btnClearLog.Click += (s, e) => _txtLog.Clear();

            utilPanel.Controls.AddRange(new Control[] { _btnConfig, _btnRestore, _btnNvApp, _btnNvCpl, _btnColors, _btnClearLog });
            root.Controls.Add(utilPanel, 0, 2);

            // --- Output Log ---
            _txtLog.Dock = DockStyle.Fill;
            _txtLog.Multiline = true;
            _txtLog.ReadOnly = true;
            _txtLog.ScrollBars = ScrollBars.Vertical;
            _txtLog.BackColor = Color.FromArgb(15, 15, 18);
            _txtLog.ForeColor = Color.FromArgb(228, 228, 231);
            _txtLog.Font = new Font("Consolas", 9.5f);
            _txtLog.BorderStyle = BorderStyle.FixedSingle;
            root.Controls.Add(_txtLog, 0, 3);

            // --- Footer ---
            _lblFooter.Dock = DockStyle.Fill;
            _lblFooter.AutoSize = true;
            _lblFooter.ForeColor = Color.FromArgb(161, 161, 170);
            _lblFooter.Margin = new Padding(0, 6, 0, 0);
            _lblFooter.Text = "Ready.";
            root.Controls.Add(_lblFooter, 0, 4);
        }

        private void BuildConfigMenu()
        {
            _cfgMenu.Items.Add("Import Config (.json)...", null, async (s, e) => await ImportConfigAsync());
            _cfgMenu.Items.Add("Export Config (.json)...", null, (s, e) => ExportConfig());
            _cfgMenu.Items.Add(new ToolStripSeparator());
            _cfgMenu.Items.Add("Auto-Detect This PC", null, async (s, e) =>
            {
                await RunNvduStepAsync("Detect", "");
                await RefreshStatusAsync(true);
            });
            _cfgMenu.Items.Add("Edit config.json", null, (s, e) =>
            {
                try { Process.Start(new ProcessStartInfo("notepad.exe", "\"" + _configPath + "\"") { UseShellExecute = true }); }
                catch (Exception ex) { AppendLog("Could not open config.json: " + ex.Message); }
            });
            _cfgMenu.Items.Add("Open Data Folder", null, (s, e) =>
            {
                try { Process.Start("explorer.exe", _dataDir); }
                catch (Exception ex) { AppendLog("Could not open folder: " + ex.Message); }
            });
        }

        private async Task ImportConfigAsync()
        {
            if (_busy) return;
            using (var dlg = new OpenFileDialog
            {
                Title = "Import NVIDIA Driver Updater Config",
                Filter = "JSON files (*.json)|*.json|All files (*.*)|*.*",
                CheckFileExists = true
            })
            {
                if (dlg.ShowDialog(this) != DialogResult.OK) return;
                try
                {
                    string raw = File.ReadAllText(dlg.FileName, Encoding.UTF8);
                    var parsed = _json.Deserialize<Dictionary<string, object>>(raw);
                    if (parsed == null) throw new Exception("Invalid JSON object.");
                    File.WriteAllText(_configPath, raw, Encoding.UTF8);
                    AppendLog("Imported config from: " + dlg.FileName);

                    var gpu = GetDict(parsed, "gpu");
                    bool needsDetect = (gpu == null || !gpu.ContainsKey("psid") || gpu["psid"] == null || !gpu.ContainsKey("pfid") || gpu["pfid"] == null);
                    if (needsDetect)
                    {
                        AppendLog("Imported config has no GPU IDs; auto-detecting this PC's GPU...");
                        await RunNvduStepAsync("Detect", "");
                    }
                    await RefreshStatusAsync(true);
                }
                catch (Exception ex)
                {
                    MessageBox.Show(this, "Could not import config:\n" + ex.Message, "Import Error", MessageBoxButtons.OK, MessageBoxIcon.Error);
                }
            }
        }

        private void ExportConfig()
        {
            if (!File.Exists(_configPath))
            {
                MessageBox.Show(this, "No config.json exists yet.", "Export Config", MessageBoxButtons.OK, MessageBoxIcon.Information);
                return;
            }
            using (var dlg = new SaveFileDialog
            {
                Title = "Export NVIDIA Driver Updater Config",
                Filter = "JSON files (*.json)|*.json",
                FileName = Environment.MachineName.ToLowerInvariant() + "-nvdu-config.json"
            })
            {
                if (dlg.ShowDialog(this) != DialogResult.OK) return;
                try
                {
                    File.Copy(_configPath, dlg.FileName, true);
                    AppendLog("Exported config to: " + dlg.FileName);
                }
                catch (Exception ex)
                {
                    MessageBox.Show(this, "Could not export config:\n" + ex.Message, "Export Error", MessageBoxButtons.OK, MessageBoxIcon.Error);
                }
            }
        }

        private void AddStatusRow(TableLayoutPanel panel, int row, string key, Label valLabel, Control extra)
        {
            var k = new Label
            {
                Text = key,
                AutoSize = true,
                ForeColor = Color.FromArgb(161, 161, 170),
                Font = new Font("Segoe UI", 9.5f, FontStyle.Bold),
                Margin = new Padding(0, 3, 6, 3)
            };
            valLabel.Text = "...";
            valLabel.AutoSize = true;
            valLabel.Margin = new Padding(0, 3, 0, 3);
            panel.Controls.Add(k, 0, row);
            panel.Controls.Add(valLabel, 1, row);
            if (extra != null) panel.Controls.Add(extra, 2, row);
        }

        private void StyleButton(Button b, string text, Color bg, int width)
        {
            b.Text = text;
            b.Width = width;
            b.Height = 34;
            b.FlatStyle = FlatStyle.Flat;
            b.FlatAppearance.BorderSize = 0;
            b.BackColor = bg;
            b.ForeColor = Color.White;
            b.Font = new Font("Segoe UI", 9.5f, FontStyle.Bold);
            b.Cursor = Cursors.Hand;
            b.Margin = new Padding(0, 0, 8, 4);
        }

        private void StyleSmallButton(Button b, string text)
        {
            b.Text = text;
            b.AutoSize = true;
            b.Height = 28;
            b.Padding = new Padding(7, 0, 7, 0);
            b.FlatStyle = FlatStyle.Flat;
            b.FlatAppearance.BorderColor = Color.FromArgb(63, 63, 70);
            b.FlatAppearance.BorderSize = 1;
            b.BackColor = Color.FromArgb(39, 39, 42);
            b.ForeColor = Color.FromArgb(228, 228, 231);
            b.Font = new Font("Segoe UI", 8.5f);
            b.Cursor = Cursors.Hand;
            b.Margin = new Padding(0, 0, 6, 4);
        }

        private void SetBusy(bool busy, string statusText = null)
        {
            _busy = busy;
            _btnCheck.Enabled = !busy;
            _btnUpdate.Enabled = !busy;
            _btnVerify.Enabled = !busy;
            _btnConfig.Enabled = !busy;
            _btnRestore.Enabled = !busy;
            _txtVersion.Enabled = !busy;
            if (statusText != null) SetFooter(statusText);
        }

        private void SetFooter(string text)
        {
            if (InvokeRequired) { BeginInvoke(new Action<string>(SetFooter), text); return; }
            _lblFooter.Text = text;
        }

        private void AppendLog(string line)
        {
            if (InvokeRequired) { BeginInvoke(new Action<string>(AppendLog), line); return; }
            if (_txtLog.TextLength > 0) _txtLog.AppendText(Environment.NewLine);
            _txtLog.AppendText(line);
        }

        private void LoadConfigAndState()
        {
            _blockedVersions.Clear();
            _minAgeDays = 14;
            _blockedReason = "";
            _configData = null;
            _gpuName = "Unknown";
            _isNotebook = false;

            if (File.Exists(_configPath))
            {
                try
                {
                    _configData = _json.Deserialize<Dictionary<string, object>>(File.ReadAllText(_configPath, Encoding.UTF8));
                    var gpu = GetDict(_configData, "gpu");
                    if (gpu != null)
                    {
                        if (gpu.ContainsKey("name") && gpu["name"] != null) _gpuName = gpu["name"].ToString();
                        if (gpu.ContainsKey("notebook") && gpu["notebook"] != null) _isNotebook = Convert.ToBoolean(gpu["notebook"]);
                    }
                    var inst = GetDict(_configData, "install");
                    if (inst != null)
                    {
                        if (inst.ContainsKey("minAgeDays") && inst["minAgeDays"] != null)
                            _minAgeDays = Convert.ToInt32(inst["minAgeDays"]);
                        if (inst.ContainsKey("blockedReason") && inst["blockedReason"] != null)
                            _blockedReason = inst["blockedReason"].ToString();
                        var bv = inst.ContainsKey("blockedVersions") ? inst["blockedVersions"] as ArrayList : null;
                        if (bv != null)
                        {
                            foreach (var item in bv)
                                if (item != null) _blockedVersions.Add(item.ToString());
                        }
                    }
                }
                catch (Exception ex)
                {
                    AppendLog("WARN: Could not read config.json: " + ex.Message);
                }
            }

            _currentPhase = "Idle";
            _currentTarget = null;
            if (File.Exists(_statePath))
            {
                try
                {
                    var st = _json.Deserialize<Dictionary<string, object>>(File.ReadAllText(_statePath, Encoding.UTF8));
                    if (st != null)
                    {
                        if (st.ContainsKey("phase") && st["phase"] != null) _currentPhase = st["phase"].ToString();
                        if (st.ContainsKey("target") && st["target"] != null) _currentTarget = st["target"].ToString();
                    }
                }
                catch { }
            }
        }

        private static Dictionary<string, object> GetDict(Dictionary<string, object> d, string key)
        {
            if (d == null || !d.ContainsKey(key)) return null;
            return d[key] as Dictionary<string, object>;
        }

        private static string GetInstalledDriverVersion()
        {
            try
            {
                using (var key = Registry.LocalMachine.OpenSubKey(@"SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall"))
                {
                    if (key != null)
                    {
                        foreach (var subName in key.GetSubKeyNames())
                        {
                            if (!subName.EndsWith("_Display.Driver", StringComparison.OrdinalIgnoreCase)) continue;
                            using (var sub = key.OpenSubKey(subName))
                            {
                                var val = sub == null ? null : sub.GetValue("DisplayVersion") as string;
                                if (!string.IsNullOrWhiteSpace(val)) return val.Trim();
                            }
                        }
                    }
                }
            }
            catch { }
            return null;
        }

        private static string GetNvDisplayHealthSummary()
        {
            string svcState = "Unknown";
            try
            {
                using (var sc = new ServiceController("NVDisplay.ContainerLocalSystem"))
                {
                    svcState = sc.Status.ToString();
                }
            }
            catch
            {
                svcState = "Not found";
            }

            string logInfo = "nvlog 0.0 MB";
            string nvlog = @"C:\ProgramData\NVIDIA Corporation\nvtopps\nct\nvlog.nvlgstg";
            if (File.Exists(nvlog))
            {
                try
                {
                    var fi = new FileInfo(nvlog);
                    double mb = fi.Length / (1024.0 * 1024.0);
                    logInfo = string.Format("nvlog {0:0.0} MB", mb);
                }
                catch { }
            }
            return string.Format("NVDisplay {0} ({1})", svcState, logInfo);
        }

        private async Task RefreshStatusAsync(bool fetchOnline)
        {
            if (_busy) return;
            SetBusy(true, fetchOnline ? "Checking NVIDIA for latest driver..." : "Refreshing local state...");

            try
            {
                LoadConfigAndState();
                _installedVersion = GetInstalledDriverVersion() ?? "Unknown";
                string health = GetNvDisplayHealthSummary();

                string latestSummary = _lblLatestVal.Text;
                if (fetchOnline)
                {
                    var info = await Task.Run(() => FetchLatestDriverFromNvidia());
                    if (info != null)
                    {
                        _latestVersion = info.Version;
                        _latestReleaseDate = info.ReleaseDate;
                        _latestNotesUrl = info.NotesUrl;
                        string agePart = info.ReleaseDate.HasValue
                            ? string.Format("  ({0:MMM d, yyyy} - {1}d old, {2})", info.ReleaseDate.Value, Math.Max(0, (int)Math.Floor((DateTime.Now - info.ReleaseDate.Value).TotalDays)), info.Size)
                            : string.Format("  ({0}, {1})", info.ReleasedRaw, info.Size);
                        latestSummary = info.Version + agePart;
                        _lnkNotes.Visible = !string.IsNullOrWhiteSpace(_latestNotesUrl);
                    }
                    else
                    {
                        latestSummary = "Could not reach NVIDIA lookup service";
                        _lnkNotes.Visible = false;
                    }
                }

                _lblGpuVal.Text = string.Format("{0}  ({1})", _gpuName, _isNotebook ? "Notebook" : "Desktop");
                _lblInstalledVal.Text = _installedVersion;
                _lblLatestVal.Text = latestSummary;
                string phaseText = string.IsNullOrWhiteSpace(_currentTarget)
                    ? _currentPhase
                    : string.Format("{0} ({1})", _currentPhase, _currentTarget);
                _lblStatusVal.Text = phaseText + "  |  " + health;

                UpdateRuleLabel();
                if (fetchOnline && !string.IsNullOrWhiteSpace(_latestVersion))
                {
                    AppendLog(string.Format("[{0:HH:mm:ss}] {1} | Installed {2} | Latest {3} | Phase {4}",
                        DateTime.Now, _gpuName, _installedVersion, _latestVersion, _currentPhase));
                }
            }
            catch (Exception ex)
            {
                AppendLog("Status check error: " + ex.Message);
            }
            finally
            {
                SetBusy(false, "Ready.");
            }
        }

        private void UpdateRuleLabel()
        {
            if (string.IsNullOrWhiteSpace(_latestVersion))
            {
                _lblRuleVal.Text = "Offline / unknown";
                _lblRuleVal.ForeColor = Color.FromArgb(161, 161, 170);
                return;
            }

            if (_blockedVersions.Contains(_latestVersion))
            {
                _lblRuleVal.Text = string.Format("BLOCKED ({0}: {1})", _latestVersion, string.IsNullOrEmpty(_blockedReason) ? "blocklisted" : _blockedReason);
                _lblRuleVal.ForeColor = Color.FromArgb(248, 113, 113);
                return;
            }

            Version vCur, vLat;
            if (Version.TryParse(_installedVersion, out vCur) && Version.TryParse(_latestVersion, out vLat) && vLat <= vCur)
            {
                _lblRuleVal.Text = "Up to date";
                _lblRuleVal.ForeColor = Color.FromArgb(74, 222, 128);
                return;
            }

            if (_latestReleaseDate.HasValue && _minAgeDays > 0)
            {
                double ageDays = (DateTime.Now - _latestReleaseDate.Value).TotalDays;
                if (ageDays < _minAgeDays)
                {
                    int waitDays = (int)Math.Ceiling(_minAgeDays - ageDays);
                    DateTime eligible = _latestReleaseDate.Value.AddDays(_minAgeDays);
                    _lblRuleVal.Text = string.Format("Wait ~{0} more day(s)  (soak rule: {1}d, eligible {2:MMM d})", waitDays, _minAgeDays, eligible);
                    _lblRuleVal.ForeColor = Color.FromArgb(251, 191, 36);
                    return;
                }
                _lblRuleVal.Text = string.Format("Update eligible ({0:0}d old >= {1}d soak)", ageDays, _minAgeDays);
                _lblRuleVal.ForeColor = Color.FromArgb(74, 222, 128);
            }
            else
            {
                _lblRuleVal.Text = "Update available";
                _lblRuleVal.ForeColor = Color.FromArgb(96, 165, 250);
            }
        }

        private sealed class NvidiaDriverInfo
        {
            public string Version;
            public string ReleasedRaw;
            public DateTime? ReleaseDate;
            public string Size;
            public string NotesUrl;
        }

        private NvidiaDriverInfo FetchLatestDriverFromNvidia()
        {
            var gpu = GetDict(_configData, "gpu");
            if (gpu == null || !gpu.ContainsKey("psid") || gpu["psid"] == null || !gpu.ContainsKey("pfid") || gpu["pfid"] == null)
                return null;

            int psid = Convert.ToInt32(gpu["psid"]);
            int pfid = Convert.ToInt32(gpu["pfid"]);
            int osID = gpu.ContainsKey("osID") && gpu["osID"] != null ? Convert.ToInt32(gpu["osID"]) : 57;
            int dch = gpu.ContainsKey("dch") && gpu["dch"] != null ? Convert.ToInt32(gpu["dch"]) : 1;
            int upCRD = gpu.ContainsKey("upCRD") && gpu["upCRD"] != null ? Convert.ToInt32(gpu["upCRD"]) : 0;

            string url = string.Format(
                "https://gfwsl.geforce.com/services_toolkit/services/com/nvidia/services/AjaxDriverService.php?func=DriverManualLookup&psid={0}&pfid={1}&osID={2}&languageCode=1033&beta=0&isWHQL=1&dltype=-1&dch={3}&upCRD={4}&qnf=0&sort1=1&numberOfResults=1",
                psid, pfid, osID, dch, upCRD);

            using (var wc = new WebClient())
            {
                wc.Headers.Add("User-Agent", "nvdu-driver-check");
                string raw = wc.DownloadString(url);
                var root = _json.Deserialize<Dictionary<string, object>>(raw);
                var ids = root != null && root.ContainsKey("IDS") ? root["IDS"] as ArrayList : null;
                if (ids == null || ids.Count == 0) return null;
                var first = ids[0] as Dictionary<string, object>;
                var info = first != null && first.ContainsKey("downloadInfo") ? first["downloadInfo"] as Dictionary<string, object> : null;
                if (info == null) return null;

                var res = new NvidiaDriverInfo
                {
                    Version = info.ContainsKey("Version") ? Convert.ToString(info["Version"]) : "",
                    ReleasedRaw = info.ContainsKey("ReleaseDateTime") ? Convert.ToString(info["ReleaseDateTime"]) : "",
                    Size = info.ContainsKey("DownloadURLFileSize") ? Convert.ToString(info["DownloadURLFileSize"]) : "",
                    NotesUrl = info.ContainsKey("ReleaseNotes") ? Convert.ToString(info["ReleaseNotes"]) : ""
                };
                DateTime dt;
                if (DateTime.TryParse(res.ReleasedRaw, out dt)) res.ReleaseDate = dt;
                return res;
            }
        }

        // Merged one-click flow: Prepare (download + verify sig + snapshot + preflight) -> Confirm -> 1-UAC Backup/Install/Restore -> User Restore
        private async Task RunFullUpdateFlowAsync()
        {
            if (_busy) return;
            LoadConfigAndState();

            string ver = _txtVersion.Text.Trim();
            string effectiveTarget = string.IsNullOrEmpty(ver) ? _latestVersion : ver;

            if (!string.IsNullOrEmpty(effectiveTarget) && _blockedVersions.Contains(effectiveTarget))
            {
                MessageBox.Show(this,
                    string.Format("Driver {0} is on the blocklist in config.json.\n\nReason: {1}", effectiveTarget, _blockedReason),
                    "Blocked Driver", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                return;
            }

            if (string.IsNullOrEmpty(ver) && _latestReleaseDate.HasValue && _minAgeDays > 0)
            {
                double ageDays = (DateTime.Now - _latestReleaseDate.Value).TotalDays;
                if (ageDays < _minAgeDays)
                {
                    int waitDays = (int)Math.Ceiling(_minAgeDays - ageDays);
                    MessageBox.Show(this,
                        string.Format("Driver {0} is only {1:0} day(s) old (soak rule: {2} days; wait ~{3} more day(s)).\n\nTo install anyway as an explicit override, type {0} into 'Target Ver' and click Update / Install Driver.",
                            _latestVersion, ageDays, _minAgeDays, waitDays),
                        "Soak Rule Active", MessageBoxButtons.OK, MessageBoxIcon.Information);
                    return;
                }
            }
            else if (!string.IsNullOrEmpty(ver) && ver == _latestVersion && _latestReleaseDate.HasValue && (DateTime.Now - _latestReleaseDate.Value).TotalDays < _minAgeDays)
            {
                if (MessageBox.Show(this,
                    string.Format("Driver {0} is newer than your {1}-day soak rule.\nOverride the soak rule and proceed?", ver, _minAgeDays),
                    "Soak Rule Override", MessageBoxButtons.YesNo, MessageBoxIcon.Question) != DialogResult.Yes)
                {
                    return;
                }
            }

            // Step 1: Prepare (download, verify signature, preflight, snapshot, extract)
            string extra = string.IsNullOrEmpty(ver) ? "" : ("-Version " + ver);
            int prepCode = await RunNvduStepAsync("Prepare", extra);

            if (prepCode == 4)
            {
                MessageBox.Show(this, "Stopped by safety rule (soak window or blocked version). See log.", "Stopped", MessageBoxButtons.OK, MessageBoxIcon.Information);
                return;
            }
            if (prepCode == 3)
            {
                var ans = MessageBox.Show(this,
                    "Configured preflight check did NOT pass on this driver (e.g. ShadowPlay mod patch).\nDo you still want to clean-install this driver anyway?",
                    "Preflight Warning", MessageBoxButtons.YesNo, MessageBoxIcon.Warning);
                if (ans != DialogResult.Yes) return;
            }
            else if (prepCode != 0)
            {
                MessageBox.Show(this, "Prepare failed (exit " + prepCode + "). Check the log above.", "Prepare Failed", MessageBoxButtons.OK, MessageBoxIcon.Error);
                return;
            }

            // Step 2: Confirm before elevated Backup + Clean Install + Restore
            LoadConfigAndState();
            string msg = string.Format(
                "Driver {0} is verified and your current settings are snapshotted.\n\n" +
                "Ready to run Clean Install + Auto-Restore?\n" +
                "- 1 UAC prompt (Restore Point + Backup + Clean Install + Restore)\n" +
                "- Screens will flash/go black for a few seconds\n" +
                "- Keep your PC unlocked while restoring\n" +
                "- PC will NOT reboot automatically",
                _currentTarget ?? effectiveTarget ?? "target");

            if (MessageBox.Show(this, msg, "Install Driver & Restore Settings", MessageBoxButtons.YesNo, MessageBoxIcon.Question) != DialogResult.Yes)
            {
                AppendLog("Install paused by user. Snapshot is saved; click 'Update / Install Driver' when ready.");
                return;
            }

            SetBusy(true, "Running elevated Backup + Clean Install + Restore (1 UAC)...");
            AppendLog("");
            AppendLog("=== Starting elevated Backup -> Clean Install -> Restore ===");

            int elevatedExit = -1;
            try
            {
                DateTime startTime = DateTime.Now;
                var psi = new ProcessStartInfo
                {
                    FileName = "powershell.exe",
                    Arguments = string.Format("-NoProfile -ExecutionPolicy Bypass -File \"{0}\" -DataDir \"{1}\" -ConfigPath \"{2}\"",
                        _oneshotPath, _dataDir, _configPath),
                    UseShellExecute = true,
                    Verb = "runas",
                    WorkingDirectory = _engineDir
                };

                Process proc;
                try
                {
                    proc = Process.Start(psi);
                }
                catch (Win32Exception wex)
                {
                    if (wex.NativeErrorCode == 1223)
                    {
                        AppendLog("UAC prompt cancelled by user.");
                        return;
                    }
                    throw;
                }

                string lastStage = "";
                await Task.Run(() =>
                {
                    while (!proc.HasExited)
                    {
                        Thread.Sleep(1500);
                        string stage = ReadOneshotStage(startTime);
                        if (!string.IsNullOrEmpty(stage) && stage != lastStage)
                        {
                            lastStage = stage;
                            SetFooter("Elevated stage: " + stage + "...");
                            AppendLog("  [stage] " + stage);
                        }
                    }
                    elevatedExit = proc.ExitCode;
                });

                AppendLog("Elevated runner finished (exit code " + elevatedExit + ").");
                if (elevatedExit != 0)
                {
                    AppendLog("See logs in: " + Path.Combine(_dataDir, @"work\logs"));
                    MessageBox.Show(this, "Elevated install/restore exited with code " + elevatedExit + ". Check logs.", "Install Issue", MessageBoxButtons.OK, MessageBoxIcon.Error);
                    return;
                }
            }
            catch (Exception ex)
            {
                AppendLog("ERROR: " + ex.Message);
                return;
            }
            finally
            {
                SetBusy(false, "Ready.");
            }

            // Step 3: User-level restore (Control Panel + Display Layout)
            await RunNvduStepAsync("Restore", "-UserOnly");

            AppendLog("");
            AppendLog("Done! Recommended next steps:");
            AppendLog("  1. Check 'Saved Colors' if you use custom NVIDIA Control Panel color/output settings.");
            AppendLog("  2. Click 'Verify' now, reboot when ready, then click 'Verify' once more after reboot.");

            var colors = _configData != null && _configData.ContainsKey("colors") ? _configData["colors"] as ArrayList : null;
            if (colors != null && colors.Count > 0) ShowSavedSettingsSummary();
        }

        private string ReadOneshotStage(DateTime startedAfter)
        {
            try
            {
                if (!File.Exists(_oneshotStatusPath)) return null;
                if (File.GetLastWriteTime(_oneshotStatusPath) < startedAfter.AddSeconds(-2)) return null;
                var d = _json.Deserialize<Dictionary<string, object>>(File.ReadAllText(_oneshotStatusPath, Encoding.UTF8));
                if (d != null && d.ContainsKey("stage") && d["stage"] != null) return d["stage"].ToString();
            }
            catch { }
            return null;
        }

        private async Task<int> RunNvduStepAsync(string step, string extraArgs)
        {
            if (_busy) return -1;
            SetBusy(true, "Running " + step + "...");
            AppendLog("");
            AppendLog(string.Format("=== {0} {1} ===", step, extraArgs).Trim());

            int exitCode = -1;
            try
            {
                string args = string.Format("-NoProfile -ExecutionPolicy Bypass -File \"{0}\" -Step {1} -DataDir \"{2}\" -ConfigPath \"{3}\" {4}",
                    _nvduPath, step, _dataDir, _configPath, extraArgs).Trim();
                var psi = new ProcessStartInfo
                {
                    FileName = "powershell.exe",
                    Arguments = args,
                    WorkingDirectory = _engineDir,
                    UseShellExecute = false,
                    CreateNoWindow = true,
                    RedirectStandardOutput = true,
                    RedirectStandardError = true
                };

                await Task.Run(() =>
                {
                    using (var p = new Process { StartInfo = psi })
                    {
                        p.OutputDataReceived += (s, e) => { if (e.Data != null) AppendLog(e.Data); };
                        p.ErrorDataReceived += (s, e) => { if (e.Data != null) AppendLog("[err] " + e.Data); };
                        p.Start();
                        p.BeginOutputReadLine();
                        p.BeginErrorReadLine();
                        p.WaitForExit();
                        exitCode = p.ExitCode;
                    }
                });

                AppendLog(string.Format("=== {0} exited with code {1} ===", step, exitCode));
            }
            catch (Exception ex)
            {
                AppendLog("ERROR running " + step + ": " + ex.Message);
            }
            finally
            {
                SetBusy(false, "Ready.");
            }
            await RefreshStatusAsync(false);
            return exitCode;
        }

        private void OpenNvidiaApp()
        {
            string[] candidates =
            {
                @"C:\Program Files\NVIDIA Corporation\NVIDIA App\CEF\NVIDIA App.exe",
                @"C:\Program Files\NVIDIA Corporation\NVIDIA app\CEF\NVIDIA app.exe"
            };
            foreach (var p in candidates)
            {
                if (File.Exists(p))
                {
                    try { Process.Start(new ProcessStartInfo(p) { UseShellExecute = true }); return; } catch { }
                }
            }
            AppendLog("NVIDIA App not found at default path.");
        }

        private void OpenNvidiaControlPanel()
        {
            try
            {
                Process.Start(new ProcessStartInfo("explorer.exe", "shell:AppsFolder\\NVIDIACorp.NVIDIAControlPanel_56jybvy8sckqj!NVIDIACorp.NVIDIAControlPanel") { UseShellExecute = true });
            }
            catch (Exception ex)
            {
                AppendLog("Could not open NVIDIA Control Panel: " + ex.Message);
            }
        }

        private void ShowSavedSettingsSummary()
        {
            LoadConfigAndState();
            var sb = new StringBuilder();
            var colors = _configData != null && _configData.ContainsKey("colors") ? _configData["colors"] as ArrayList : null;
            if (colors != null && colors.Count > 0)
            {
                sb.AppendLine("Saved Display Colors & Output (from config.json):");
                sb.AppendLine();
                foreach (Dictionary<string, object> c in colors)
                {
                    if (c == null) continue;
                    sb.AppendFormat("{0}\n  Brightness {1}, Contrast {2}, Gamma {3}, Vibrance {4}, Hue {5}\n  Output: {6}\n\n",
                        c["display"], c["brightness"], c["contrast"], c["gamma"], c["vibrance"], c["hue"], c["output"]);
                }
            }
            else
            {
                sb.AppendLine("No monitor color presets saved in config.json for this PC.");
                sb.AppendLine("You can add entries under \"colors\" via Config... -> Edit config.json.");
                sb.AppendLine();
            }

            sb.AppendLine("Post-install checklist:");
            sb.AppendLine("1. Confirm color / output settings in NVIDIA Control Panel.");
            sb.AppendLine("2. Re-enable Instant Replay if used (Alt+Z).");
            sb.AppendLine("3. Reboot when ready, then click 'Verify' again.");

            MessageBox.Show(this, sb.ToString().TrimEnd(), "Saved Settings Checklist", MessageBoxButtons.OK, MessageBoxIcon.Information);
        }
    }
}
