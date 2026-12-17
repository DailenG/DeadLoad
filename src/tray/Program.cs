using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows.Forms;

namespace DeadLoad.Tray
{
    internal static class Program
    {
        private const string MutexName = @"Local\DeadLoadTray";
        // Set by a second start with --open; the running tray opens its window. Local\ scopes it
        // to this session, like the mutex.
        private const string OpenEventName = @"Local\DeadLoadTray.Open";

        /// <summary>The switch that opens the DeadLoad window (Start menu shortcut, interactive setup).</summary>
        internal const string OpenSwitch = "--open";

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool AttachConsole(int processId);

        [DllImport("user32.dll")]
        private static extern bool AllowSetForegroundWindow(int processId);

        private const int AttachParentProcess = -1;
        private const int AnyProcess = -1;

        [STAThread]
        private static int Main(string[] args)
        {
            bool open = false;
            for (int i = 0; i < args.Length; i++)
            {
                string arg = args[i];
                if (string.Equals(arg, "--self-test", StringComparison.OrdinalIgnoreCase) ||
                    string.Equals(arg, "/self-test", StringComparison.OrdinalIgnoreCase))
                {
                    return SelfTest();
                }
                // Hidden, for design review: renders every view from embedded samples to PNGs.
                // It never runs Analyze or Clean and reads no report of this machine.
                if (string.Equals(arg, "--render-samples", StringComparison.OrdinalIgnoreCase))
                {
                    string outDir = i + 1 < args.Length ? args[i + 1] : Path.Combine(Environment.CurrentDirectory, "ui-render");
                    return RenderSamples(outDir);
                }
                if (string.Equals(arg, OpenSwitch, StringComparison.OrdinalIgnoreCase) ||
                    string.Equals(arg, "/open", StringComparison.OrdinalIgnoreCase))
                {
                    open = true;
                }
            }

            TraySettings settings = TraySettings.Load();
            if (!settings.ShowTray) { return 0; }

            // Created (or opened) before the mutex is taken, so a second start that arrives while
            // this one starts up still finds it; its signal then opens the window once the
            // message loop runs. Access denied: a tray started elevated (higher integrity) owns
            // both, so a tray already runs in this session.
            EventWaitHandle openSignal;
            try { openSignal = new EventWaitHandle(false, EventResetMode.AutoReset, OpenEventName); }
            catch (UnauthorizedAccessException) { return 0; }
            using (openSignal)
            {
                // One tray per user session: the Run key starts it at every sign-in, and a user may
                // also start it by hand. Local\ scopes the mutex to this session.
                bool created;
                Mutex mutex;
                try { mutex = new Mutex(true, MutexName, out created); }
                catch (UnauthorizedAccessException) { return 0; }
                using (mutex)
                {
                    if (!created)
                    {
                        if (open)
                        {
                            // The running tray opens its window. This start may hand on the
                            // foreground right it got from the user's click; the tray has none.
                            AllowSetForegroundWindow(AnyProcess);
                            openSignal.Set();
                        }
                        return 0;
                    }
                    Application.EnableVisualStyles();
                    Application.SetCompatibleTextRenderingDefault(false);
                    // Awaited user actions resume on the UI thread through this context.
                    SynchronizationContext.SetSynchronizationContext(new WindowsFormsSynchronizationContext());
                    // Only the tray that holds the mutex creates the exit event the uninstall sets.
                    using (var watch = new InstallWatch(TrayPaths.InstallRoot, InstallWatch.ExitEventName))
                    using (var context = new TrayContext(settings, openSignal, watch, open))
                    {
                        Application.Run(context);
                    }
                    mutex.ReleaseMutex();
                }
            }
            return 0;
        }

        private static int RenderSamples(string outDir)
        {
            if (!Console.IsOutputRedirected) { AttachConsole(AttachParentProcess); }
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            SynchronizationContext.SetSynchronizationContext(new WindowsFormsSynchronizationContext());
            try
            {
                int code = DeadLoad.Tray.Ui.RenderHarness.Run(Path.GetFullPath(outDir));
                Console.Out.WriteLine("RenderSamples=OK " + Path.GetFullPath(outDir));
                Console.Out.Flush();
                return code;
            }
            catch (Exception ex)
            {
                Console.Out.WriteLine("RenderSamples=FAILED " + ex);
                Console.Out.Flush();
                return 1;
            }
        }

        /// <summary>
        /// Resolves everything the tray would use and prints it, without showing UI, touching the
        /// Task Scheduler or writing state. Used by the build and by support to check an install.
        /// </summary>
        private static int SelfTest()
        {
            // A WinExe has no console of its own; borrow the caller's unless output is redirected.
            if (!Console.IsOutputRedirected) { AttachConsole(AttachParentProcess); }

            var lines = new List<string>();
            try
            {
                TraySettings settings = TraySettings.Load();
                lines.Add("DeadLoadTray self-test");
                lines.Add("Version=" + typeof(Program).Assembly.GetName().Version);
                lines.Add("InstallRoot=" + TrayPaths.InstallRoot);
                lines.Add("UserActionScript=" + TrayPaths.UserActionScript + " (exists=" + File.Exists(TrayPaths.UserActionScript) + ")");
                lines.Add("WindowsPowerShell=" + TrayPaths.WindowsPowerShell + " (exists=" + File.Exists(TrayPaths.WindowsPowerShell) + ")");
                lines.Add("LastRunReport=" + TrayPaths.LastRunReport + " (exists=" + File.Exists(TrayPaths.LastRunReport) + ")");
                string error;
                LastRunReport report = LastRunReport.TryLoad(TrayPaths.LastRunReport, out error);
                if (report != null)
                {
                    lines.Add("LastRunResult=" + report.Result);
                    lines.Add("LastRunEndTime=" + report.EndTimeText);
                }
                else
                {
                    lines.Add("LastRunResult=(none: " + error + ")");
                }
                string journals = TrayPaths.NewestJournalsFolder();
                lines.Add("JournalsFolder=" + (journals ?? "(none found)"));
                lines.Add("TrayStateFile=" + TrayPaths.TrayStateFile + " (exists=" + File.Exists(TrayPaths.TrayStateFile) + ")");
                lines.Add("OnDemandTask=" + TaskStarter.FolderPath + "\\" + TaskStarter.TaskName +
                    " (Schedule.Service registered=" + (Type.GetTypeFromProgID("Schedule.Service", false) != null) + ")");

                DiskStatus disk = DiskStatus.Read(TrayPaths.SystemDrive);
                if (disk != null)
                {
                    long threshold = settings.LowDiskThresholdBytes(disk.SizeBytes);
                    lines.Add("SystemDrive=" + disk.Drive + " Free=" + disk.FreeBytes + " Size=" + disk.SizeBytes +
                        " LowDiskThreshold=" + threshold + " BelowThreshold=" + (disk.FreeBytes < threshold));
                }
                else
                {
                    lines.Add("SystemDrive=" + TrayPaths.SystemDrive + " (not readable)");
                }

                AddSetting(lines, settings, "ShowTray", settings.ShowTray);
                AddSetting(lines, settings, "AllowCleanTemp", settings.AllowCleanTemp);
                AddSetting(lines, settings, "AllowRequestCleanup", settings.AllowRequestCleanup);
                AddSetting(lines, settings, "AllowCollectLogs", settings.AllowCollectLogs);
                AddSetting(lines, settings, "AllowChangeSettings", settings.AllowChangeSettings);
                MachineMode mode = MachineMode.Load();
                lines.Add("Mode=" + mode.Name + " (Enabled " + mode.EnabledSource + ", ReportOnly " + mode.ReportOnlySource + ")");
                AddSetting(lines, settings, "LowDiskNotifications", settings.LowDiskNotifications);
                AddSetting(lines, settings, "NotifyBelowGB", settings.NotifyBelowGB);
                AddSetting(lines, settings, "NotifyBelowPercent", settings.NotifyBelowPercent);
                AddSetting(lines, settings, "NotifyOnCompletion", settings.NotifyOnCompletion);
                AddSetting(lines, settings, "SupportShare", settings.SupportShare);
                AddSetting(lines, settings, "CollectDays", settings.CollectDays);
                AddSetting(lines, settings, "CleanTempMinAgeDays", settings.CleanTempMinAgeDays);
                string parser = ParserCheck();
                lines.Add("ParserCheck=" + parser);
                if (parser != "OK")
                {
                    lines.Add("SelfTest=FAILED parser");
                    Write(lines);
                    return 1;
                }
                string exitWatch = ExitWatchCheck();
                lines.Add("ExitWatchCheck=" + exitWatch);
                if (exitWatch != "OK")
                {
                    lines.Add("SelfTest=FAILED exit watch");
                    Write(lines);
                    return 1;
                }
                lines.Add("SelfTest=OK");
            }
            catch (Exception ex)
            {
                lines.Add("SelfTest=FAILED " + ex.GetType().Name + ": " + ex.Message);
                Write(lines);
                return 1;
            }
            Write(lines);
            return 0;
        }

        /// <summary>
        /// The uninstall triggers (D43) on a scratch install folder in %TEMP%: a missing engine
        /// counts only once confirmed, an engine that comes back (an upgrade's folder swap)
        /// cancels it, and a set exit event is seen. Writes nothing outside that folder.
        /// </summary>
        private static string ExitWatchCheck()
        {
            string root = Path.Combine(Path.GetTempPath(), "DeadLoadTray-selftest-" + Guid.NewGuid().ToString("N"));
            string manifest = InstallWatch.EngineManifest(root);
            string name = @"Local\DeadLoadTray.Exit.SelfTest-" + Guid.NewGuid().ToString("N");
            try
            {
                Directory.CreateDirectory(Path.GetDirectoryName(manifest));
                File.WriteAllText(manifest, "@{}");
                using (var watch = new InstallWatch(root, name))
                {
                    DateTime now = DateTime.UtcNow;
                    DateTime later = now + InstallWatch.ConfirmAfter;
                    if (!watch.Armed || watch.InstallGone(now)) { return "FAILED engine present"; }
                    File.Delete(manifest);
                    if (watch.InstallGone(now)) { return "FAILED first miss ended the tray"; }
                    File.WriteAllText(manifest, "@{}");
                    if (watch.InstallGone(later)) { return "FAILED an engine back in place ended the tray"; }
                    File.Delete(manifest);
                    watch.InstallGone(now);
                    if (!watch.InstallGone(later)) { return "FAILED confirmed miss"; }
                    if (watch.ExitSignal == null || watch.ExitRequested) { return "FAILED exit event"; }
                    using (EventWaitHandle signal = EventWaitHandle.OpenExisting(name)) { signal.Set(); }
                    if (!watch.ExitRequested) { return "FAILED exit event not seen"; }
                }
                return "OK";
            }
            finally
            {
                // Its own scratch folders only, each removed when empty.
                try
                {
                    if (File.Exists(manifest)) { File.Delete(manifest); }
                    string folder = Path.GetDirectoryName(manifest);
                    while (folder.Length >= root.Length)
                    {
                        if (Directory.Exists(folder)) { Directory.Delete(folder, false); }
                        folder = Path.GetDirectoryName(folder);
                    }
                }
                catch (IOException)
                {
                    // A scratch folder left in %TEMP% is harmless.
                }
            }
        }

        /// <summary>
        /// Feeds fixed samples of both JSON contracts (last-run.json and the user action result)
        /// through the real parsers, so a self-test proves more than path resolution.
        /// </summary>
        private static string ParserCheck()
        {
            const string report = "{\"SchemaVersion\":1,\"Result\":\"Partial\",\"Reason\":null,\"Mode\":\"Maintenance\"," +
                "\"EndTime\":\"2026-01-02T03:04:05.0000000Z\",\"DurationSeconds\":12.5,\"ReportOnly\":false," +
                "\"Volume\":{\"Drive\":\"C:\",\"SizeBytes\":500000000000,\"FreeBytesBefore\":1000,\"FreeBytesAfter\":3000,\"TargetReached\":true}," +
                "\"Totals\":{\"FreedBytes\":2000,\"DeletedCount\":4,\"SkippedCount\":1,\"FailedCount\":0}}";
            LastRunReport parsed = LastRunReport.Parse(report);
            if (parsed.Result != "Partial" || parsed.FreedBytes != 2000 || parsed.SizeBytes != 500000000000L ||
                parsed.TargetReached != true || !parsed.EndTimeUtc.HasValue ||
                parsed.EndTimeUtc.Value != new DateTime(2026, 1, 2, 3, 4, 5, DateTimeKind.Utc))
            {
                return "FAILED last-run.json sample";
            }

            const string action = "banner line\r\n{\"Action\":\"CollectLogs\",\"Result\":\"Success\",\"Message\":\"Logs collected.\",\"Path\":\"C:\\\\Users\\\\x\\\\Desktop\\\\b\\u00e9.zip\"}\r\n";
            UserActionResult result = UserActionRunner.Parse("CollectLogs", action);
            if (result.Result != "Success" || result.Path != "C:\\Users\\x\\Desktop\\b\u00e9.zip" || !result.Succeeded)
            {
                return "FAILED user action sample";
            }
            return WindowParserCheck();
        }

        /// <summary>
        /// The window's contracts (docs/design/ENGINE-UI-CONTRACT.md): the embedded copies of its
        /// examples, plus the Configuration action's shape, through the window's parsers.
        /// </summary>
        private static string WindowParserCheck()
        {
            try
            {
                var analysis = Ui.AnalysisDocument.Parse(Ui.Samples.Read("analysis.json"));
                Ui.AnalysisCategory temp = analysis.Find("user.temp");
                Ui.AnalysisCategory cer = analysis.Find("autodesk.cer");
                Ui.AnalysisCategory journals = analysis.Find("revit.journals");
                if (analysis.AnalysisId != "20261104T162738Z-8a94343b" || analysis.Categories.Count != 8 || analysis.ItemCount != 5 ||
                    analysis.EstimatedBytes != 8396800 || analysis.SizeBytes != 511101235200L || temp == null || temp.Items.Count != 3 ||
                    !temp.DefaultSelected || cer == null || !cer.Items[0].IsFolder || cer.FileCount != 2 ||
                    journals == null || journals.Available || journals.Selectable || journals.Risk != "Restricted")
                {
                    return "FAILED analysis.json sample";
                }

                UserActionResult analyze = UserActionRunner.Parse("Analyze", Ui.Samples.Read("analyze-result.json"));
                if (analyze.Result != "Success" || analyze.AnalysisId != analysis.AnalysisId || analyze.EstimatedBytes != 8396800 || analyze.ItemCount != 5)
                {
                    return "FAILED Analyze result sample";
                }

                var cleanup = Ui.CleanupReport.Parse(Ui.Samples.Read("last-cleanup.json"));
                if (cleanup.Result != "Partial" || cleanup.FreedBytes != 4726784 || cleanup.Deleted.Count != 2 || cleanup.Skipped.Count != 2 ||
                    cleanup.AnalysisId != analysis.AnalysisId || Ui.Format.SkipReason("Locked", "In use by a program.") != "File in use; skipped.")
                {
                    return "FAILED last-cleanup.json sample";
                }

                UserActionResult clean = UserActionRunner.Parse("Clean", Ui.Samples.Read("clean-result.json"));
                UserActionResult refused = UserActionRunner.Parse("Clean", Ui.Samples.Read("clean-refused-restricted.json"));
                UserActionResult disabled = UserActionRunner.Parse("Analyze", Ui.Samples.Read("analyze-disabled.json"));
                if (!clean.Is("Partial") || clean.FreedBytes != 4726784 || clean.DeletedCount != 2 || clean.SkippedCount != 2 ||
                    !refused.Is("Refused") || refused.Path != null || !disabled.Is("Disabled") || disabled.Path != null)
                {
                    return "FAILED Clean result samples";
                }

                var configuration = Ui.ConfigurationSnapshot.Parse(Ui.Samples.Read("configuration.json"));
                Ui.ConfigurationSetting rejected = configuration.Settings[configuration.Settings.Count - 1];
                UserActionResult configurationResult = UserActionRunner.Parse("Configuration", Ui.Samples.Read("configuration-result.json"));
                Ui.EditableSetting floorPercent = configuration.FindEditable(@"Pressure\FloorPercent");
                Ui.ConfigurationSetting targetGB = configuration.Effective(@"Pressure\TargetGB");
                if (configuration.Settings.Count != 42 || configuration.Settings[0].Section != "General" || !rejected.Ignored ||
                    rejected.Section != "Pressure" || rejected.Setting != "TargetGB" || !rejected.SourceText.StartsWith("Ignored (Policy", StringComparison.Ordinal) ||
                    targetGB == null || targetGB.Value != "45" || configuration.Editable.Count != 32 || configuration.Categories.Count != 16 ||
                    floorPercent == null || floorPercent.Type != "Int" || floorPercent.Max != 90 || configuration.FindEditable(@"Categories\revit.collabcache\Enabled") != null ||
                    !configurationResult.Succeeded || configurationResult.EngineVersion != "0.1.0" || string.IsNullOrEmpty(configurationResult.Path))
                {
                    return "FAILED configuration samples";
                }

                string settingsCheck = SettingsEditorCheck(configuration);
                if (settingsCheck != null) { return settingsCheck; }

                LastRunReport machine = LastRunReport.Parse(Ui.Samples.Read("last-run.json"));
                if (machine.Categories.Count != 6 || machine.Categories[0].Outcome(false) != "Partly cleaned" || machine.Categories[5].Outcome(false) != "Turned off")
                {
                    return "FAILED last-run.json categories sample";
                }

                string status = StatusCheck(machine);
                if (status != null) { return status; }

                string body = Ui.ConfirmCleanDialog.BodyText(5, 2, 6299648);
                if (!body.StartsWith("You're about to remove 5 selected files across 2 categories (estimated ", StringComparison.Ordinal) ||
                    !body.EndsWith("). Review the included paths before continuing. Deleted files cannot be restored by DeadLoad.", StringComparison.Ordinal))
                {
                    return "FAILED confirmation text";
                }
            }
            catch (Exception ex)
            {
                return "FAILED window samples: " + ex.Message;
            }
            return "OK";
        }

        /// <summary>
        /// "This computer" and the report-only texts (issues 5 and 15): the next weekly and daily
        /// run, the pressure floor, the tooltip within 63 characters with the mode first, the
        /// report-only line on every notification, and no "freed nothing" for a report-only run.
        /// </summary>
        private static string StatusCheck(LastRunReport machine)
        {
            // 2026-11-04 is a Wednesday.
            var now = new DateTime(2026, 11, 4, 17, 0, 0, DateTimeKind.Local);
            DateTime? weekly = MachineSchedule.NextWeekly("Monday,Thursday", "03:00", now);
            DateTime? sameDay = MachineSchedule.NextWeekly("Wednesday", "18:30", now);
            DateTime? daily = MachineSchedule.NextDaily("12:30", now);
            if (weekly != new DateTime(2026, 11, 5, 3, 0, 0) || sameDay != new DateTime(2026, 11, 4, 18, 30, 0) ||
                daily != new DateTime(2026, 11, 5, 12, 30, 0) || MachineSchedule.NextWeekly("Someday", "03:00", now).HasValue ||
                MachineSchedule.DaysText("Thursday,Monday") != "Monday and Thursday")
            {
                return "FAILED schedule arithmetic";
            }
            long size = 500L * 1024 * 1024 * 1024;
            if (MachineSchedule.Threshold("30", "5", size) != 30L * 1024 * 1024 * 1024 || MachineSchedule.Threshold("10", "10", size) != size / 10)
            {
                return "FAILED pressure threshold";
            }

            var reportOnly = new MachineMode { ReportOnly = true, ReportOnlySource = "Local" };
            var disk = new DiskStatus { Drive = "C:\\", SizeBytes = 2000L * 1024 * 1024 * 1024, FreeBytes = 1234L * 1024 * 1024 * 1024 };
            machine.ReportOnly = true;
            machine.FreedBytes = 0;
            machine.CandidateBytes = 1024L * 1024 * 1024;
            machine.CandidateCount = 12;
            string tooltip = TrayContext.BuildTooltip(disk, machine, reportOnly, now);
            string outcome = machine.OutcomeText();
            string notice = TrayContext.NotificationText(new string('x', 300), reportOnly);
            if (tooltip.Length > 63 || !tooltip.StartsWith("DeadLoad (report only)", StringComparison.Ordinal) ||
                outcome.IndexOf("would remove about " + LastRunReport.FormatBytes(1024L * 1024 * 1024) + " in 12 items", StringComparison.Ordinal) < 0 || outcome.IndexOf("Freed", StringComparison.OrdinalIgnoreCase) >= 0 ||
                notice.Length > 255 || !notice.EndsWith(TrayContext.ReportOnlyLine, StringComparison.Ordinal) ||
                TrayContext.NotificationText("Done.", new MachineMode()) != "Done." ||
                TrayContext.NotificationText(TrayContext.RequestStartedText(reportOnly), reportOnly).IndexOf(TrayContext.ReportOnlyLine, StringComparison.Ordinal) >= 0)
            {
                return "FAILED report-only texts: " + tooltip.Replace("\n", " | ");
            }
            return null;
        }

        /// <summary>
        /// The Settings editor's contract (ENGINE-UI-CONTRACT.md section 11): the ApplySettings
        /// result sample, the -Changes encoding, and the window's mirror of the catalog checks.
        /// </summary>
        private static string SettingsEditorCheck(Ui.ConfigurationSnapshot configuration)
        {
            var applied = Ui.ApplySettingsResult.Parse(Ui.Samples.Read("apply-settings-result.json"));
            if (!applied.Is("Partial") || applied.Changes.Count != 4 || !applied.Changes[0].Saved || applied.Changes[3].Saved ||
                applied.Changes[3].Name != @"Pressure\FloorPercent" || applied.ScheduleOk != true || applied.Account != @"SAMPLE-PC\admin")
            {
                return "FAILED ApplySettings result sample";
            }

            var changes = new List<Ui.SettingChange>
            {
                new Ui.SettingChange { Name = @"General\ReportOnly", Value = "0" },
                new Ui.SettingChange { Name = @"Schedule\MaintenanceTime", Reset = true },
            };
            string json = System.Text.Encoding.UTF8.GetString(Convert.FromBase64String(Ui.SettingsPayload.Encode(changes)));
            if (json != "[{\"name\":\"General\\\\ReportOnly\",\"value\":\"0\"},{\"name\":\"Schedule\\\\MaintenanceTime\",\"reset\":true}]")
            {
                return "FAILED ApplySettings payload: " + json;
            }

            string normalized;
            Ui.EditableSetting time = configuration.FindEditable(@"Schedule\MaintenanceTime");
            Ui.EditableSetting floor = configuration.FindEditable(@"Pressure\FloorPercent");
            Ui.EditableSetting days = configuration.FindEditable(@"Schedule\MaintenanceDays");
            Ui.EditableSetting folders = configuration.FindEditable(@"Categories\autocad.movebak\Folders");
            if (Ui.SettingRules.Check(time, "3:05", out normalized) != null || normalized != "03:05" ||
                Ui.SettingRules.Check(time, "25:00", out normalized) == null ||
                Ui.SettingRules.Check(floor, "90", out normalized) != null || Ui.SettingRules.Check(floor, "91", out normalized) == null ||
                Ui.SettingRules.Check(floor, "-1", out normalized) == null ||
                Ui.SettingRules.Check(days, "thursday,Monday", out normalized) != null || normalized != "Monday,Thursday" ||
                Ui.SettingRules.Check(days, string.Empty, out normalized) == null ||
                Ui.SettingRules.Check(folders, @"{UserProfile}\CAD Backups;D:\CAD\Backups", out normalized) != null ||
                Ui.SettingRules.Check(folders, @"\\server\share", out normalized) == null ||
                Ui.SettingRules.Check(folders, @"D:\CAD\..\Windows", out normalized) == null)
            {
                return "FAILED settings checks";
            }
            return null;
        }

        private static void AddSetting(List<string> lines, TraySettings settings, string name, object value)
        {
            string source;
            settings.Sources.TryGetValue(name, out source);
            string text = value is bool ? (((bool)value) ? "1" : "0") : Convert.ToString(value, System.Globalization.CultureInfo.InvariantCulture);
            lines.Add("Setting." + name + "=" + text + " (" + (source ?? "Default") + ")");
        }

        private static void Write(List<string> lines)
        {
            foreach (string line in lines) { Console.Out.WriteLine(line); }
            Console.Out.Flush();
        }
    }
}
