using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Forms;

namespace DeadLoad.Tray.Ui
{
    /// <summary>The sample JSON files embedded in the exe (src/tray/Samples; marked as samples inside).</summary>
    internal static class Samples
    {
        public static string Read(string name)
        {
            using (Stream stream = typeof(Samples).Assembly.GetManifestResourceStream("Samples." + name))
            {
                if (stream == null) { throw new FileNotFoundException("Embedded sample not found: " + name); }
                using (var reader = new StreamReader(stream, Encoding.UTF8, true))
                {
                    return reader.ReadToEnd();
                }
            }
        }
    }

    /// <summary>
    /// Backend of the render harness: sample reports only. It never starts a user action, the
    /// on-demand task or a browser; every such call throws or does nothing.
    /// </summary>
    internal sealed class SampleBackend : IWindowBackend
    {
        public bool IsSample { get { return true; } }
        public bool AllowClean { get { return Tray.AllowCleanTemp; } }
        public bool AllowRequestCleanup { get { return true; } }
        public string EngineVersion { get { return "0.1.0"; } }

        /// <summary>The tray settings the harness shows (defaults; a variant changes them).</summary>
        public TraySettings Tray = new TraySettings();

        /// <summary>The registry mode shown before a configuration snapshot is published.</summary>
        public MachineMode Mode = new MachineMode { ReportOnly = true, ReportOnlySource = "Local" };

        public bool Dismissed;

        /// <summary>Last run report the harness shows; null reads the embedded sample.</summary>
        public LastRunReport LastRun;

        /// <summary>Free space the harness shows; null reads the sample analysis' volume.</summary>
        public DiskStatus Disk;

        public TraySettings ReadTraySettings() { return Tray; }
        public MachineMode ReadMachineMode() { return Mode; }
        public bool FirstRunDismissed { get { return Dismissed; } }
        public void DismissFirstRun() { Dismissed = true; }
        public void OpenLink(string url) { }

        public event EventHandler MachineReportChanged
        {
            add { }
            remove { }
        }

        public DiskStatus ReadDisk()
        {
            if (Disk != null) { return Disk; }
            AnalysisDocument sample = AnalysisDocument.Parse(Samples.Read("analysis.json"));
            return new DiskStatus { Drive = sample.Drive, SizeBytes = sample.SizeBytes ?? 0, FreeBytes = sample.FreeBytes ?? 0 };
        }

        public Task<UserActionResult> AnalyzeAsync(CancellationToken token) { throw Refuse(); }
        public Task<UserActionResult> CleanAsync(IList<string> categories, string analysisId) { throw Refuse(); }
        public Task<UserActionResult> ConfigurationAsync() { throw Refuse(); }
        public Task<ApplySettingsResult> ApplySettingsAsync(IList<SettingChange> changes, IntPtr owner) { throw Refuse(); }
        public AnalysisDocument LoadAnalysis(string path) { throw Refuse(); }
        public CleanupReport LoadCleanup(string path) { throw Refuse(); }
        public ConfigurationSnapshot LoadConfiguration(string path) { throw Refuse(); }

        public CleanupReport LoadLastCleanup(out string error)
        {
            error = null;
            return CleanupReport.Parse(Samples.Read("last-cleanup.json"));
        }

        public LastRunReport LoadLastRun(out string error)
        {
            error = null;
            return LastRun ?? LastRunReport.Parse(Samples.Read("last-run.json"));
        }

        public Task<HistoryLoad> LoadHistoryAsync()
        {
            return Task.FromResult(SampleHistory());
        }

        public static HistoryLoad SampleHistory()
        {
            var load = new HistoryLoad();
            LastRunReport run = LastRunReport.Parse(Samples.Read("last-run.json"));
            CleanupReport cleanup = CleanupReport.Parse(Samples.Read("last-cleanup.json"));
            load.Entries.Add(new HistoryEntry { EndUtc = cleanup.EndUtc, Who = "You", Mode = "Cleanup review", Result = cleanup.Result, FreedBytes = cleanup.FreedBytes, DeletedCount = cleanup.DeletedCount, SkippedCount = cleanup.SkippedCount });
            load.Entries.Add(new HistoryEntry { EndUtc = cleanup.StartUtc.Value.AddSeconds(-3), Who = "You", Mode = "User", Result = "Measured", FreedBytes = 0, DeletedCount = 0, SkippedCount = 0, ReportOnly = true, CandidateBytes = 8396800 });
            load.Entries.Add(HistoryReader.FromRun(run, "This computer"));
            // Invented earlier runs (sample data): a quiet week of scheduled maintenance.
            for (int day = 1; day <= 6; day++)
            {
                load.Entries.Add(new HistoryEntry
                {
                    EndUtc = run.EndTimeUtc.Value.AddDays(-day),
                    Who = "This computer",
                    Mode = day == 3 ? "PressureCheck" : "Maintenance",
                    Result = day == 5 ? "Skipped" : "Success",
                    FreedBytes = day == 5 ? 0 : 52428800L * day,
                    DeletedCount = day == 5 ? 0 : 20 + day,
                    SkippedCount = day % 2,
                });
            }
            load.Unreadable = 1;
            return load;
        }

        public string RequestCleanup()
        {
            return "Samples never start the cleanup task.";
        }

        private static InvalidOperationException Refuse()
        {
            return new InvalidOperationException("The render harness never runs an action or reads a real file.");
        }
    }

    /// <summary>
    /// --render-samples &lt;outdir&gt;: builds every view and state from the embedded samples in
    /// light and dark (plus the high contrast code path), at 100 and 150 percent, and saves PNGs
    /// with DrawToBitmap. 150 percent is the window's own scale factor at 1.5 (what a 144 DPI
    /// monitor gives it), applied at 96 DPI. Nothing is analyzed or cleaned.
    /// </summary>
    internal static class RenderHarness
    {
        private const int Width96 = 1000;
        private const int Height96 = 700;

        public static int Run(string outDir)
        {
            Directory.CreateDirectory(outDir);
            Format.FixedNowUtc = new DateTime(2026, 11, 4, 17, 0, 0, DateTimeKind.Utc);
            ThemeManager.ForceReducedMotion = true;
            var written = new List<string>();
            // The first-run card has its own set below; the page renders show the page itself.
            var backend = new SampleBackend { Dismissed = true };
            foreach (ThemeMode mode in new[] { ThemeMode.Light, ThemeMode.Dark })
            {
                foreach (float scale in new[] { 1f, 1.5f })
                {
                    RenderSet(backend, mode, scale, outDir, written, false);
                }
            }
            // The high contrast path (system colors, standard buttons). With high contrast off the
            // system colors are the ordinary ones, so this shows the layout, not a contrast theme.
            RenderSet(backend, ThemeMode.HighContrast, 1f, outDir, written, true);
            // The Settings editor's states (docs/design/UI-NOTES.md UI-31 to UI-36) in their own folder.
            string settingsDir = Path.Combine(outDir, "settings");
            Directory.CreateDirectory(settingsDir);
            foreach (ThemeMode mode in new[] { ThemeMode.Light, ThemeMode.Dark, ThemeMode.HighContrast })
            {
                RenderSettingsSet(backend, mode, settingsDir, written);
            }
            // The first-run card, "This computer" in report-only mode, the read-only editor, the
            // tray menu and the notification texts (issues 5 and 15) in their own folder.
            string statusDir = Path.Combine(outDir, "status");
            Directory.CreateDirectory(statusDir);
            foreach (ThemeMode mode in new[] { ThemeMode.Light, ThemeMode.Dark, ThemeMode.HighContrast })
            {
                RenderStatusSet(mode, statusDir, written);
                RenderTraySet(mode, statusDir, written);
            }
            File.WriteAllLines(Path.Combine(outDir, "index.txt"), written.ToArray());
            return 0;
        }

        private static void RenderSet(SampleBackend backend, ThemeMode mode, float scale, string outDir, List<string> written, bool subset)
        {
            ThemeManager.ForcedMode = mode;
            ThemeManager.RenderScale = scale;
            string suffix = "-" + mode.ToString().ToLowerInvariant() + "-" + (int)Math.Round(scale * 100);
            var analysis = AnalysisDocument.Parse(Samples.Read("analysis.json"));
            var cleanup = CleanupReport.Parse(Samples.Read("last-cleanup.json"));
            var configuration = ConfigurationSnapshot.Parse(Samples.Read("configuration.json"));
            using (var window = new MainWindow(backend, 96))
            {
                window.StartPosition = FormStartPosition.Manual;
                window.Location = new Point(-30000, -30000);
                window.ShowInTaskbar = false;
                window.ClientSize = new Size(ThemeManager.S(Width96), ThemeManager.S(Height96));
                window.Show();
                Pump();
                window.PublishConfiguration(configuration);
                CleanupPage page = window.Cleanup;

                window.ShowPage(PageId.Cleanup);
                page.ShowPhase(CleanupPhase.Idle);
                Save(window, outDir, "01-cleanup-idle" + suffix, written);
                page.ShowPhase(CleanupPhase.Analyzing);
                Save(window, outDir, "02-cleanup-analyzing" + suffix, written);
                page.ShowResults(analysis, TimeSpan.FromSeconds(3));
                Save(window, outDir, "03-cleanup-results" + suffix, written);
                if (!subset)
                {
                    page.ExpandForPreview("user.temp");
                    Save(window, outDir, "04-cleanup-results-expanded" + suffix, written);
                    page.ShowResults(GuardedVariant(), TimeSpan.FromSeconds(41));
                    Save(window, outDir, "05-cleanup-results-partial-guarded" + suffix, written);
                    page.ShowResults(EmptyVariant(), TimeSpan.FromSeconds(2));
                    Save(window, outDir, "06-cleanup-results-empty" + suffix, written);
                }
                page.ShowResults(analysis, TimeSpan.FromSeconds(3));
                page.ShowReview();
                Save(window, outDir, "07-cleanup-review" + suffix, written);
                // Totals of the sample's preselected rows: user.temp (3 files) and autodesk.cer (one folder, 2 files).
                SaveDialog(new ConfirmCleanDialog(5, 2, 6299648), outDir, "08-confirm-dialog" + suffix, written);
                page.ShowPhase(CleanupPhase.Cleaning);
                Save(window, outDir, "09-cleanup-cleaning" + suffix, written);
                page.ShowComplete(cleanup);
                Save(window, outDir, "10-cleanup-complete" + suffix, written);
                if (!subset)
                {
                    UserActionResult refused = UserActionRunner.Parse("Clean", Samples.Read("clean-refused-changed.json"));
                    page.ShowProblem("Nothing was deleted.", CleanupPage.WithoutPrefix(refused.Message, "Nothing was deleted: "), null, false);
                    Save(window, outDir, "11-cleanup-refused" + suffix, written);
                    page.ShowPhase(CleanupPhase.Disabled);
                    Save(window, outDir, "12-cleanup-disabled" + suffix, written);
                }
                window.Details.UserFirst = false;
                window.ShowPage(PageId.Details);
                Save(window, outDir, "13-details" + suffix, written);
                if (!subset)
                {
                    window.Details.SetRawVisible(true, false);
                    window.ShowPage(PageId.Cleanup);
                    window.ShowPage(PageId.Details);
                    Save(window, outDir, "13b-details-raw" + suffix, written);
                    window.Details.SetRawVisible(false, false);
                }
                window.ShowPage(PageId.History);
                Save(window, outDir, "14-history" + suffix, written);
                window.SettingsView.SetSnapshot(configuration);
                window.ShowPage(PageId.Settings);
                Save(window, outDir, "15-settings" + suffix, written);
                window.ShowPage(PageId.About);
                Save(window, outDir, "16-about" + suffix, written);

                if (!subset && scale == 1f)
                {
                    window.ShowPage(PageId.Cleanup);
                    page.ShowResults(analysis, TimeSpan.FromSeconds(3));
                    window.ClientSize = new Size(ThemeManager.S(760), ThemeManager.S(Height96));
                    Pump();
                    Save(window, outDir, "17-cleanup-results-narrow" + suffix, written);
                }
                window.Close();
            }
        }

        /// <summary>
        /// The Settings editor from the sample configuration (report-only on, the maintenance time
        /// and pressure floor set by policy): as read, edited with invalid values, the MOVEBAK
        /// confirmation, a partly refused Save, a canceled approval, and the full table.
        /// </summary>
        private static void RenderSettingsSet(SampleBackend backend, ThemeMode mode, string outDir, List<string> written)
        {
            ThemeManager.ForcedMode = mode;
            ThemeManager.RenderScale = 1f;
            string suffix = "-" + mode.ToString().ToLowerInvariant();
            ConfigurationSnapshot configuration = ConfigurationSnapshot.Parse(Samples.Read("configuration.json"));
            using (var window = new MainWindow(backend, 96))
            {
                window.StartPosition = FormStartPosition.Manual;
                window.Location = new Point(-30000, -30000);
                window.ShowInTaskbar = false;
                window.ClientSize = new Size(ThemeManager.S(Width96), ThemeManager.S(Height96));
                window.Show();
                Pump();
                SettingsPage page = window.SettingsView;
                page.SetSnapshot(configuration);
                window.ShowPage(PageId.Settings);
                Save(window, outDir, "settings-01-editor" + suffix, written);

                // A category row focused from the keyboard (Tab or an arrow key): its whole ring,
                // top edge included, beside the rows above and below it. A click shows no ring.
                Control row = page.CategoryToggle("autocad.movebak");
                if (row != null)
                {
                    FocusCues.Keyboard = true;
                    try
                    {
                        window.Activate();
                        row.Focus();
                        Save(window, outDir, "settings-08-category-keyboard-focus" + suffix, written);
                    }
                    finally
                    {
                        FocusCues.Keyboard = false;
                    }
                }

                // "Clean up on schedule", two days, and three values the page refuses to send.
                page.SetEdit(@"General\ReportOnly", "0");
                page.SetEdit(@"Schedule\MaintenanceDays", "Monday,Thursday");
                page.SetEdit(@"Schedule\PressureCheckTime", "25:00");
                page.SetEdit(@"Pressure\FloorPercent", "95");
                page.SetEdit(@"Categories\autocad.movebak\Folders", @"\\server\backups");
                page.Rebuild();
                Save(window, outDir, "settings-02-edited-invalid" + suffix, written);

                CategoryInfo movebak = configuration.Categories.Find(c => c.Id == "autocad.movebak");
                SaveDialog(SettingsPage.CreateCategoryConfirm(movebak), outDir, "settings-03-movebak-confirm" + suffix, written);

                // The edits the sample result answers: three saved, the floor percent refused.
                page.DiscardEdits();
                page.SetEdit(@"General\ReportOnly", "0");
                page.SetEdit(@"Schedule\PressureCheckTime", "13:15");
                page.SetEdit(@"Categories\autocad.movebak\Enabled", "1");
                page.SetEdit(@"Pressure\FloorPercent", "12");
                page.ShowSaveResult(ApplySettingsResult.Parse(Samples.Read("apply-settings-result.json")));
                Save(window, outDir, "settings-04-saved-partial" + suffix, written);

                page.DiscardEdits();
                page.SetEdit(@"Tray\NotifyOnCompletion", "1");
                page.ShowSaveResult(ApplySettingsResult.Canceled());
                Save(window, outDir, "settings-05-not-saved-canceled" + suffix, written);

                if (mode == ThemeMode.Light)
                {
                    page.DiscardEdits();
                    page.SetShowAll(true);
                    page.Rebuild();
                    Save(window, outDir, "settings-06-all-settings" + suffix, written);
                    page.SetShowAll(false);
                    window.ClientSize = new Size(ThemeManager.S(760), ThemeManager.S(Height96));
                    page.Rebuild();
                    Save(window, outDir, "settings-07-narrow" + suffix, written);
                }
                window.Close();
            }
        }

        /// <summary>A copy of the sample configuration with some values replaced (name, value, source).</summary>
        private static ConfigurationSnapshot ConfigurationVariant(params string[] changes)
        {
            ConfigurationSnapshot snapshot = ConfigurationSnapshot.Parse(Samples.Read("configuration.json"));
            for (int i = 0; i + 2 < changes.Length; i += 3)
            {
                foreach (ConfigurationSetting s in snapshot.Settings)
                {
                    if (!s.Ignored && string.Equals(s.Name, changes[i], StringComparison.OrdinalIgnoreCase))
                    {
                        s.Value = changes[i + 1];
                        s.Source = changes[i + 2];
                    }
                }
            }
            return snapshot;
        }

        /// <summary>Sample variant: the last machine run was report-only (it measured 2.3 GB in 512 items).</summary>
        private static LastRunReport ReportOnlyRun()
        {
            LastRunReport run = LastRunReport.Parse(Samples.Read("last-run.json"));
            run.ReportOnly = true;
            run.Result = "Success";
            run.FreedBytes = 0;
            run.DeletedCount = 0;
            run.CandidateBytes = 2469606195L;
            run.CandidateCount = 512;
            foreach (RunCategory c in run.Categories)
            {
                c.CandidateBytes = c.CandidateBytes > 0 ? c.CandidateBytes : c.FreedBytes;
                c.FreedBytes = 0;
                c.ActedCount = 0;
            }
            return run;
        }

        private static MainWindow OpenSampleWindow(SampleBackend backend)
        {
            var window = new MainWindow(backend, 96);
            window.StartPosition = FormStartPosition.Manual;
            window.Location = new Point(-30000, -30000);
            window.ShowInTaskbar = false;
            window.ClientSize = new Size(ThemeManager.S(Width96), ThemeManager.S(Height96));
            window.Show();
            Pump();
            return window;
        }

        /// <summary>
        /// The first-run card in every state (report-only from this computer's settings, clean,
        /// locked by Group Policy, changes turned off, off, switched, canceled), "This computer"
        /// with a report-only run under disk pressure, the results, Details and History of that
        /// run, the About page's help links, and the Settings page with changes turned off.
        /// </summary>
        private static void RenderStatusSet(ThemeMode mode, string outDir, List<string> written)
        {
            ThemeManager.ForcedMode = mode;
            ThemeManager.RenderScale = 1f;
            string suffix = "-" + mode.ToString().ToLowerInvariant();
            var variants = new List<KeyValuePair<string, ConfigurationSnapshot>>
            {
                new KeyValuePair<string, ConfigurationSnapshot>("first-run-01-report-only", ConfigurationVariant()),
                new KeyValuePair<string, ConfigurationSnapshot>("first-run-02-clean", ConfigurationVariant("ReportOnly", "0", "Default")),
                new KeyValuePair<string, ConfigurationSnapshot>("first-run-03-policy-locked", ConfigurationVariant("ReportOnly", "1", "Policy")),
                new KeyValuePair<string, ConfigurationSnapshot>("first-run-04-changes-forbidden", ConfigurationVariant()),
                new KeyValuePair<string, ConfigurationSnapshot>("first-run-05-off", ConfigurationVariant("Enabled", "0", "Local")),
            };
            foreach (KeyValuePair<string, ConfigurationSnapshot> variant in variants)
            {
                var backend = new SampleBackend();
                bool forbidden = variant.Key.EndsWith("changes-forbidden", StringComparison.Ordinal);
                if (forbidden)
                {
                    backend.Tray.AllowChangeSettings = false;
                    backend.Tray.Sources["AllowChangeSettings"] = "Policy";
                }
                using (MainWindow window = OpenSampleWindow(backend))
                {
                    window.PublishConfiguration(variant.Value);
                    window.ShowPage(PageId.Cleanup);
                    window.Cleanup.ShowPhase(CleanupPhase.Idle);
                    Save(window, outDir, variant.Key + suffix, written);
                    if (variant.Key.EndsWith("report-only", StringComparison.Ordinal))
                    {
                        MachineMode before = MachineMode.FromConfiguration(variant.Value, backend.Mode);
                        // As live: the save succeeded, then the configuration read again says Clean.
                        window.Cleanup.ShowSwitchResult(new ApplySettingsResult { Result = "Success" }, before);
                        window.PublishConfiguration(ConfigurationVariant("ReportOnly", "0", "Local"));
                        Save(window, outDir, "first-run-06-switched" + suffix, written);
                        window.PublishConfiguration(variant.Value);
                        window.Cleanup.ShowSwitchResult(ApplySettingsResult.Canceled(), before);
                        Save(window, outDir, "first-run-07-switch-canceled" + suffix, written);
                    }
                    if (forbidden)
                    {
                        window.SettingsView.ReloadTraySettings();
                        window.SettingsView.SetSnapshot(variant.Value);
                        window.ShowPage(PageId.Settings);
                        Save(window, outDir, "settings-09-changes-forbidden" + suffix, written);
                    }
                    window.Close();
                }
            }

            // "This computer" (FR-15): report-only, a report-only last run, below the pressure floor.
            var status = new SampleBackend { Dismissed = true, LastRun = ReportOnlyRun() };
            status.Disk = new DiskStatus { Drive = "C:", SizeBytes = 511101235200L, FreeBytes = 21474836480L };
            using (MainWindow window = OpenSampleWindow(status))
            {
                window.PublishConfiguration(ConfigurationVariant());
                window.ShowPage(PageId.Cleanup);
                window.Cleanup.ShowPhase(CleanupPhase.Idle);
                Save(window, outDir, "status-01-this-computer-report-only" + suffix, written);
                window.Cleanup.ShowResults(AnalysisDocument.Parse(Samples.Read("analysis.json")), TimeSpan.FromSeconds(3));
                Save(window, outDir, "status-02-results-report-only" + suffix, written);
                window.Details.UserFirst = false;
                window.ShowPage(PageId.Details);
                Save(window, outDir, "status-03-details-report-only" + suffix, written);
                HistoryLoad history = SampleBackend.SampleHistory();
                HistoryEntry latest = HistoryReader.FromRun(status.LastRun, "This computer");
                latest.EndUtc = Format.FixedNowUtc.Value.AddHours(-1);
                history.Entries.Insert(0, latest);
                var historyPage = (HistoryPage)window.PageOf(PageId.History);
                window.ShowPage(PageId.History);
                historyPage.SetLoaded(history);
                window.RenderPage(historyPage, false);
                Save(window, outDir, "status-04-history-report-only" + suffix, written);
                window.ShowPage(PageId.About);
                Save(window, outDir, "status-05-about-help" + suffix, written);
                window.Close();
            }
        }

        /// <summary>
        /// The tray menu with Help and feedback open, and every notification and tooltip text in
        /// report-only mode (Windows draws the real balloons and tooltip, so the words are shown
        /// on a sheet; the same strings are written to tray-text-*.txt).
        /// </summary>
        private static void RenderTraySet(ThemeMode mode, string outDir, List<string> written)
        {
            ThemeManager.ForcedMode = mode;
            ThemeManager.RenderScale = 1f;
            ThemeManager.Apply(mode, 96);
            string suffix = "-" + mode.ToString().ToLowerInvariant();

            // The same items, in the same order, as TrayContext builds.
            using (var menu = new ContextMenuStrip())
            {
                var open = new ToolStripMenuItem("Open DeadLoad");
                open.Font = new Font(menu.Font, FontStyle.Bold);
                menu.Items.Add(open);
                menu.Items.Add(new ToolStripSeparator());
                menu.Items.Add(new ToolStripMenuItem("Clean my temp files"));
                menu.Items.Add(new ToolStripMenuItem("Request a cleanup"));
                menu.Items.Add(new ToolStripMenuItem("Collect my logs for support"));
                menu.Items.Add(new ToolStripSeparator());
                menu.Items.Add(new ToolStripMenuItem("Open my journals folder"));
                menu.Items.Add(new ToolStripMenuItem("View last report"));
                ToolStripMenuItem help = TrayContext.BuildHelpMenu();
                menu.Items.Add(help);
                menu.Items.Add(new ToolStripSeparator());
                menu.Items.Add(new ToolStripMenuItem("Exit"));
                ToolStripDropDown sub = help.DropDown;
                foreach (ToolStrip strip in new ToolStrip[] { menu, sub })
                {
                    strip.CreateControl();
                    strip.PerformLayout();
                    strip.Size = strip.GetPreferredSize(Size.Empty);
                }
                int gap = 4;
                using (var bitmap = new Bitmap(menu.Width + gap + sub.Width, Math.Max(menu.Height, sub.Height), PixelFormat.Format32bppArgb))
                {
                    using (Graphics g = Graphics.FromImage(bitmap)) { g.Clear(ThemeManager.Palette.Canvas); }
                    menu.DrawToBitmap(bitmap, new Rectangle(0, 0, menu.Width, menu.Height));
                    sub.DrawToBitmap(bitmap, new Rectangle(menu.Width + gap, 0, sub.Width, sub.Height));
                    bitmap.Save(Path.Combine(outDir, "tray-01-menu-help" + suffix + ".png"), ImageFormat.Png);
                    written.Add("tray-01-menu-help" + suffix + ".png " + bitmap.Width + "x" + bitmap.Height);
                }
            }

            var reportOnly = new MachineMode { ReportOnly = true, ReportOnlySource = "Local" };
            var clean = new MachineMode();
            var off = new MachineMode { Enabled = false, EnabledSource = "Policy" };
            DateTime now = Format.FixedNowUtc.Value.ToLocalTime();
            var disk = new DiskStatus { Drive = "C:\\", SizeBytes = 511101235200L, FreeBytes = 9663676416L };
            LastRunReport run = ReportOnlyRun();
            run.EndTimeUtc = Format.FixedNowUtc.Value.AddDays(-3);
            var lines = new List<KeyValuePair<string, string>>
            {
                Pair("Tooltip, report-only", TrayContext.BuildTooltip(disk, run, reportOnly, now)),
                Pair("Tooltip, clean", TrayContext.BuildTooltip(disk, LastRunReport.Parse(Samples.Read("last-run.json")), clean, now)),
                Pair("Tooltip, off by Group Policy", TrayContext.BuildTooltip(disk, null, off, now)),
                Pair(TrayContext.FirstRunNoticeTitle, TrayContext.NotificationText(TrayContext.FirstRunNoticeText(reportOnly), reportOnly)),
                Pair(TrayContext.CompletionTitle(run), TrayContext.NotificationText(TrayContext.CompletionText(run), reportOnly)),
                Pair("Low disk space", TrayContext.NotificationText(TrayContext.LowDiskText(disk, true), reportOnly)),
                Pair("Cleanup requested", TrayContext.NotificationText(TrayContext.RequestStartedText(reportOnly), reportOnly)),
                Pair("Temp cleanup: Success", TrayContext.NotificationText("Freed 412.0 MB from your temp files.", reportOnly)),
                Pair("Temp cleanup: Success (nothing old enough)", TrayContext.NotificationText("No temp files were old enough to remove.", reportOnly)),
                Pair("Log collection: Success", TrayContext.NotificationText("Logs collected.\nSaved to C:\\Users\\sample\\Desktop\\DeadLoad-support.zip", reportOnly)),
            };
            var text = new List<string>();
            foreach (KeyValuePair<string, string> pair in lines)
            {
                text.Add("[" + pair.Key + "] (" + pair.Value.Length + " characters)");
                text.Add(pair.Value);
                text.Add(string.Empty);
            }
            File.WriteAllLines(Path.Combine(outDir, "tray-text" + suffix + ".txt"), text.ToArray());

            using (var sheet = new Form { FormBorderStyle = FormBorderStyle.None, StartPosition = FormStartPosition.Manual, Location = new Point(-30000, -30000), ShowInTaskbar = false })
            {
                sheet.AutoScaleMode = AutoScaleMode.None;
                StackPanel root = Views.PageRoot();
                Views.Header(root, "Tray texts in report-only mode", "The tooltip and the notifications as the tray builds them (Windows draws the real ones).");
                foreach (KeyValuePair<string, string> pair in lines)
                {
                    Card card = Views.Card(pair.Key);
                    card.Spacing = ThemeManager.S(2);
                    foreach (string line in pair.Value.Split('\n')) { card.Controls.Add(Views.Body(line)); }
                    root.Controls.Add(card);
                }
                Surfaces.Apply(root);
                int width = ThemeManager.S(640);
                int height = root.GetPreferredSize(new Size(width, 0)).Height;
                root.SetBounds(0, 0, width, height);
                sheet.ClientSize = new Size(width, height);
                sheet.BackColor = ThemeManager.Palette.Canvas;
                sheet.Controls.Add(root);
                sheet.Show();
                Pump();
                using (var bitmap = new Bitmap(width, height, PixelFormat.Format32bppArgb))
                {
                    root.DrawToBitmap(bitmap, new Rectangle(0, 0, width, height));
                    bitmap.Save(Path.Combine(outDir, "tray-02-texts" + suffix + ".png"), ImageFormat.Png);
                    written.Add("tray-02-texts" + suffix + ".png " + width + "x" + height);
                }
                sheet.Close();
            }
        }

        private static KeyValuePair<string, string> Pair(string key, string value)
        {
            return new KeyValuePair<string, string>(key, value);
        }

        /// <summary>Sample variant: the scan stopped early and a running Revit held temp files back.</summary>
        private static AnalysisDocument GuardedVariant()
        {
            AnalysisDocument doc = AnalysisDocument.Parse(Samples.Read("analysis.json"));
            doc.Result = "Partial";
            AnalysisCategory temp = doc.Find("user.temp");
            temp.GuardedMessage = "Revit is running in this session, so 12 of its temporary files (38.0 MB) are skipped.";
            temp.GuardedItemCount = 12;
            return doc;
        }

        /// <summary>Sample variant: nothing to clean anywhere.</summary>
        private static AnalysisDocument EmptyVariant()
        {
            AnalysisDocument doc = AnalysisDocument.Parse(Samples.Read("analysis.json"));
            foreach (AnalysisCategory c in doc.Categories)
            {
                c.Items.Clear();
                c.EstimatedBytes = 0;
                c.ItemCount = 0;
            }
            doc.ItemCount = 0;
            doc.EstimatedBytes = 0;
            return doc;
        }

        private static void Pump()
        {
            for (int i = 0; i < 5; i++)
            {
                Application.DoEvents();
                Thread.Sleep(10);
            }
        }

        /// <summary>
        /// One full-length capture: the rail, the whole page (not only the part in the viewport)
        /// and the footer, so a reviewer sees every state top to bottom.
        /// </summary>
        private static void Save(MainWindow window, string outDir, string name, List<string> written)
        {
            Pump();
            Control rail = window.ClientParts[0];
            Control page = window.PageView;
            Control footer = window.FooterControl;
            Control bar = window.ActionBarControl;
            int barHeight = bar == null ? 0 : bar.Height;
            int viewport = window.ClientSize.Height;
            int content = Math.Max(page.Height, viewport - footer.Height - barHeight);
            int height = content + barHeight + footer.Height;
            int width = window.ClientSize.Width;
            using (var bitmap = new Bitmap(width, height, PixelFormat.Format32bppArgb))
            {
                using (Graphics g = Graphics.FromImage(bitmap))
                {
                    g.Clear(ThemeManager.Palette.Canvas);
                    using (var railBrush = new SolidBrush(ThemeManager.Palette.RailBack))
                    {
                        g.FillRectangle(railBrush, 0, 0, rail.Width, height);
                    }
                }
                rail.DrawToBitmap(bitmap, new Rectangle(0, 0, rail.Width, rail.Height));
                page.DrawToBitmap(bitmap, new Rectangle(rail.Width, 0, page.Width, page.Height));
                if (bar != null) { bar.DrawToBitmap(bitmap, new Rectangle(rail.Width, height - footer.Height - barHeight, bar.Width, barHeight)); }
                footer.DrawToBitmap(bitmap, new Rectangle(rail.Width, height - footer.Height, footer.Width, footer.Height));
                string path = Path.Combine(outDir, name + ".png");
                bitmap.Save(path, ImageFormat.Png);
                int preferred = page.GetPreferredSize(new Size(page.Width, 0)).Height;
                written.Add(name + ".png " + width + "x" + height + " page=" + page.Width + "x" + page.Height + " preferred=" + preferred +
                    (preferred != page.Height ? " MISMATCH" : string.Empty) +
                    " viewport=" + page.Parent.ClientSize.Width + "x" + page.Parent.ClientSize.Height +
                    " vscroll=" + ((ScrollableControl)page.Parent).VerticalScroll.Visible +
                    " hscroll=" + ((ScrollableControl)page.Parent).HorizontalScroll.Visible);
            }
        }

        private static void SaveDialog(Form dialog, string outDir, string name, List<string> written)
        {
            using (dialog)
            {
                dialog.StartPosition = FormStartPosition.Manual;
                dialog.Location = new Point(-30000, -30000);
                dialog.Show();
                Pump();
                using (var bitmap = new Bitmap(dialog.Width, dialog.Height, PixelFormat.Format32bppArgb))
                {
                    dialog.DrawToBitmap(bitmap, new Rectangle(0, 0, dialog.Width, dialog.Height));
                    bitmap.Save(Path.Combine(outDir, name + ".png"), ImageFormat.Png);
                    written.Add(name + ".png " + dialog.Width + "x" + dialog.Height);
                }
                dialog.Close();
            }
        }
    }
}
