using System;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Threading;
using System.Windows.Forms;
using DeadLoad.Tray.Ui;
using Timer = System.Windows.Forms.Timer;

namespace DeadLoad.Tray
{
    /// <summary>
    /// The tray icon and its menu. Owns the poll timer: every poll re-reads policy (so a GPO
    /// change shows without a sign-out), refreshes the tooltip, and decides on notifications.
    /// Owns the one DeadLoad window and the requested-run watch the window shares.
    /// </summary>
    internal sealed class TrayContext : ApplicationContext, ITrayHost
    {
        private static readonly TimeSpan PollInterval = TimeSpan.FromMinutes(10);
        // After "Request a cleanup": look for the finished run this often, for at most this long.
        private static readonly TimeSpan RequestedRunPollInterval = TimeSpan.FromSeconds(30);
        private static readonly TimeSpan RequestedRunWatchLimit = TimeSpan.FromMinutes(90);
        private static readonly TimeSpan LowDiskQuietPeriod = TimeSpan.FromHours(4);
        // Is the install still there (D43)? A cheap file check; a first miss is confirmed sooner.
        private static readonly TimeSpan InstallCheckInterval = TimeSpan.FromSeconds(15);
        private static readonly TimeSpan InstallConfirmInterval = InstallWatch.ConfirmAfter + TimeSpan.FromMilliseconds(500);
        private const int BalloonMilliseconds = 10000;
        private bool balloonVisible;
        private DateTime? watchRequestedRunUntilUtc;
        // The page a click on the current balloon opens; null opens nothing.
        private PageId? balloonPage;
        private MachineMode mode = new MachineMode();
        private bool firstRunNoticeChecked;

        /// <summary>Added to every notification while the scheduled runs are report-only (issue 5).</summary>
        internal const string ReportOnlyLine = "Report-only mode: the scheduled cleanup deletes nothing.";

        private readonly NotifyIcon icon;
        private readonly ContextMenuStrip menu;
        private readonly ToolStripMenuItem cleanTempItem;
        private readonly ToolStripMenuItem requestCleanupItem;
        private readonly ToolStripMenuItem collectLogsItem;
        private readonly ToolStripMenuItem journalsItem;
        private readonly ToolStripMenuItem reportItem;
        private readonly ToolStripMenuItem openItem;
        private readonly ToolStripMenuItem helpItem;
        private readonly Timer timer;
        private readonly TrayState state;
        private TraySettings settings;
        private MainWindow window;
        private bool cleanTempRunning;
        private bool collectLogsRunning;
        private readonly SynchronizationContext uiContext;
        private readonly RegisteredWaitHandle openWait;
        private readonly InstallWatch installWatch;
        private readonly Timer installTimer;
        private readonly RegisteredWaitHandle exitWait;
        private bool exited;

        /// <param name="openSignal">Set by a second start with --open (Program): opens the window.</param>
        /// <param name="watch">Says when DeadLoad is being uninstalled: the tray then leaves (D43).</param>
        /// <param name="openNow">Started with --open: the window opens once the message loop runs.</param>
        public TrayContext(TraySettings initialSettings, EventWaitHandle openSignal, InstallWatch watch, bool openNow)
        {
            settings = initialSettings;
            installWatch = watch;
            state = TrayState.Load(TrayPaths.TrayStateFile);
            uiContext = SynchronizationContext.Current;

            menu = new ContextMenuStrip();
            openItem = new ToolStripMenuItem("Open DeadLoad", null, (sender, args) => OpenWindow(PageId.Cleanup));
            // Bold marks the default item, the one a double-click on the icon runs.
            openItem.Font = new Font(menu.Font, FontStyle.Bold);
            cleanTempItem = new ToolStripMenuItem("Clean my temp files", null, OnCleanTemp);
            requestCleanupItem = new ToolStripMenuItem("Request a cleanup", null, OnRequestCleanup);
            collectLogsItem = new ToolStripMenuItem("Collect my logs for support", null, OnCollectLogs);
            journalsItem = new ToolStripMenuItem("Open my journals folder", null, OnOpenJournals);
            reportItem = new ToolStripMenuItem("View last report", null, (sender, args) => OpenWindow(PageId.Details));
            helpItem = BuildHelpMenu();
            menu.Items.Add(openItem);
            menu.Items.Add(new ToolStripSeparator());
            menu.Items.Add(cleanTempItem);
            menu.Items.Add(requestCleanupItem);
            menu.Items.Add(collectLogsItem);
            menu.Items.Add(new ToolStripSeparator());
            menu.Items.Add(journalsItem);
            menu.Items.Add(reportItem);
            menu.Items.Add(helpItem);
            menu.Items.Add(new ToolStripSeparator());
            menu.Items.Add(new ToolStripMenuItem("Exit", null, OnExit));
            menu.Opening += (sender, args) =>
            {
                // A menu of an uninstalled DeadLoad would offer actions that can only fail.
                if (CheckInstall())
                {
                    args.Cancel = true;
                    return;
                }
                // The journals folder can appear after start (a first Revit launch); look again on open.
                journalsItem.Enabled = TrayPaths.NewestJournalsFolder() != null;
            };

            icon = new NotifyIcon
            {
                Icon = LoadIcon(),
                ContextMenuStrip = menu,
                Text = "DeadLoad",
                Visible = true,
            };
            icon.DoubleClick += (sender, args) => OpenWindow(PageId.Cleanup);
            icon.BalloonTipShown += (sender, args) => balloonVisible = true;
            icon.BalloonTipClosed += (sender, args) => balloonVisible = false;
            icon.BalloonTipClicked += (sender, args) =>
            {
                balloonVisible = false;
                if (balloonPage.HasValue) { OpenWindow(balloonPage.Value); }
            };

            timer = new Timer { Interval = (int)PollInterval.TotalMilliseconds };
            timer.Tick += (sender, args) => Poll();
            timer.Start();

            installTimer = new Timer { Interval = (int)InstallCheckInterval.TotalMilliseconds };
            installTimer.Tick += (sender, args) => CheckInstall();
            installTimer.Start();
            WaitHandle exitSignal = installWatch.ExitSignal;
            if (exitSignal != null)
            {
                // The uninstall's request arrives on a pool thread; the tray leaves on the UI thread.
                exitWait = ThreadPool.RegisterWaitForSingleObject(exitSignal,
                    (stateObject, timedOut) => uiContext.Post(unused => ExitThread(), null),
                    null, Timeout.Infinite, true);
            }

            // Program already checked ShowTray with these settings; ExitThread here, before the
            // message loop runs, would be lost, so the first pass skips the policy reload.
            ApplyMenuPolicy();
            Refresh();

            // The wait runs on a pool thread; the window is opened on the UI thread.
            openWait = ThreadPool.RegisterWaitForSingleObject(openSignal,
                (stateObject, timedOut) => uiContext.Post(unused => OpenWindow(PageId.Cleanup), null),
                null, Timeout.Infinite, false);
            if (openNow) { uiContext.Post(unused => OpenWindow(PageId.Cleanup), null); }
        }

        /// <summary>
        /// Help and feedback (FR-16): the GitHub issue forms by their file names, the security
        /// policy, the website and the release notes. Each opens in the browser on click only.
        /// </summary>
        internal static ToolStripMenuItem BuildHelpMenu()
        {
            var help = new ToolStripMenuItem("Help and feedback");
            foreach (string[] entry in HelpLinks.All)
            {
                string url = entry[1];
                var item = new ToolStripMenuItem(entry[0], null, (sender, args) => HelpLinks.Open(url)) { ToolTipText = entry[2] };
                help.DropDownItems.Add(item);
                // The security entry ends the GitHub forms; the website and release notes follow.
                if (url == HelpLinks.SecurityIssue) { help.DropDownItems.Add(new ToolStripSeparator()); }
            }
            return help;
        }

        private static Icon LoadIcon()
        {
            // The embedded ICO gives the frame drawn for the notification area's own size (16, 20
            // or 24 px by DPI); the exe's associated icon is the 32 px frame shrunk by Windows.
            try
            {
                using (Stream stream = typeof(TrayContext).Assembly.GetManifestResourceStream("DeadLoad.ico"))
                {
                    if (stream != null) { return new Icon(stream, SystemInformation.SmallIconSize); }
                }
            }
            catch (Exception)
            {
                // Fall through to the exe's own icon.
            }
            try
            {
                Icon own = Icon.ExtractAssociatedIcon(typeof(TrayContext).Assembly.Location);
                if (own != null) { return own; }
            }
            catch (Exception)
            {
                // Fall through to the stock icon; a missing icon must not stop the tray.
            }
            return SystemIcons.Application;
        }

        /// <summary>
        /// Leaves when the uninstall asked or the engine is gone (D43): hiding the icon and
        /// closing the window as the Exit item does. True when the tray is leaving.
        /// </summary>
        private bool CheckInstall()
        {
            if (exited) { return true; }
            if (installWatch.ExitRequested || installWatch.InstallGone(DateTime.UtcNow))
            {
                ExitThread();
                return true;
            }
            TimeSpan next = installWatch.Confirming ? InstallConfirmInterval : InstallCheckInterval;
            if (installTimer.Interval != (int)next.TotalMilliseconds) { installTimer.Interval = (int)next.TotalMilliseconds; }
            return false;
        }

        private void ApplyMenuPolicy()
        {
            // A disabled action is hidden, not grayed, so users are not invited to ask for it.
            cleanTempItem.Visible = settings.AllowCleanTemp;
            requestCleanupItem.Visible = settings.AllowRequestCleanup;
            collectLogsItem.Visible = settings.AllowCollectLogs;
        }

        private void Poll()
        {
            settings = TraySettings.Load();
            if (!settings.ShowTray)
            {
                // Policy turned the tray off while it was running: leave as if never started.
                ExitThread();
                return;
            }
            ApplyMenuPolicy();
            Refresh();
            if (watchRequestedRunUntilUtc.HasValue && DateTime.UtcNow > watchRequestedRunUntilUtc.Value) { StopWatchingRequestedRun(); }
        }

        /// <summary>
        /// Shows one notification. Windows queues a new balloon behind one still on screen
        /// until the user closes it (measured: the result stayed hidden behind a "started"
        /// notice), so a visible one is dismissed first; hiding the icon for a moment is the
        /// only way NotifyIcon offers to do that.
        /// </summary>
        private void Notify(string title, string text, ToolTipIcon level)
        {
            Notify(title, text, level, null);
        }

        private void Notify(string title, string text, ToolTipIcon level, PageId? page)
        {
            if (balloonVisible)
            {
                icon.Visible = false;
                icon.Visible = true;
                balloonVisible = false;
            }
            balloonPage = page;
            icon.ShowBalloonTip(BalloonMilliseconds, title, NotificationText(text, mode), level);
        }

        /// <summary>
        /// The balloon text with the report-only line when the scheduled runs are report-only and
        /// the text does not say so already; cut to the 255 characters a balloon takes, keeping
        /// the report-only line.
        /// </summary>
        internal static string NotificationText(string text, MachineMode current)
        {
            text = text ?? string.Empty;
            bool says = text.IndexOf("report-only", StringComparison.OrdinalIgnoreCase) >= 0 || text.IndexOf("report only", StringComparison.OrdinalIgnoreCase) >= 0;
            string suffix = current.IsReportOnly && !says ? "\n" + ReportOnlyLine : string.Empty;
            int room = 255 - suffix.Length;
            if (text.Length > room) { text = "..." + text.Substring(text.Length - room + 3); }
            return text + suffix;
        }

        private void StartWatchingRequestedRun()
        {
            watchRequestedRunUntilUtc = DateTime.UtcNow + RequestedRunWatchLimit;
            timer.Interval = (int)RequestedRunPollInterval.TotalMilliseconds;
        }

        private void StopWatchingRequestedRun()
        {
            watchRequestedRunUntilUtc = null;
            timer.Interval = (int)PollInterval.TotalMilliseconds;
        }

        private void Refresh()
        {
            DiskStatus disk = DiskStatus.Read(TrayPaths.SystemDrive);
            string error;
            LastRunReport report = LastRunReport.TryLoad(TrayPaths.LastRunReport, out error);
            mode = MachineMode.Load();
            icon.Text = BuildTooltip(disk, report, mode, DateTime.Now);

            bool changed = CheckFirstRunNotice();
            changed |= CheckLowDisk(disk);
            changed |= CheckCompletion(report);
            if (changed) { state.Save(); }
        }

        /// <summary>
        /// The tooltip: the mode on the first line (report-only or off is never hidden), free
        /// space, the last run. NotifyIcon.Text throws above 63 characters on .NET Framework, so
        /// the last line drops its time before anything is cut.
        /// </summary>
        internal static string BuildTooltip(DiskStatus disk, LastRunReport report, MachineMode current, DateTime nowLocal)
        {
            string text = "DeadLoad";
            if (current.IsOff) { text = "DeadLoad (off)"; }
            else if (current.IsReportOnly) { text = "DeadLoad (report only)"; }
            if (disk != null)
            {
                text += "\n" + disk.Drive.TrimEnd('\\') + " " + LastRunReport.FormatBytes(disk.FreeBytes) + " free";
            }
            string full;
            string brief;
            if (report != null && report.EndTimeUtc.HasValue)
            {
                brief = "Last run: " + report.Result;
                full = brief + ", " + Ago(report.EndTimeUtc.Value.ToLocalTime(), nowLocal);
            }
            else
            {
                full = "No cleanup has run yet";
                brief = "No run yet";
            }
            string result = text + "\n" + full;
            if (result.Length > 63) { result = text + "\n" + brief; }
            return result.Length > 63 ? result.Substring(0, 63) : result;
        }

        private static string Ago(DateTime local, DateTime nowLocal)
        {
            if (local.Date == nowLocal.Date) { return "today"; }
            if (local.Date == nowLocal.Date.AddDays(-1)) { return "yesterday"; }
            int days = (int)Math.Max(2, (nowLocal.Date - local.Date).TotalDays);
            return days + " days ago";
        }

        /// <summary>
        /// The post-install notice: once per user, until the first-run card is dismissed, a
        /// notification says DeadLoad is set up and in which mode; a click opens the window,
        /// where the card offers "Switch to Clean". Interactive setups open the window anyway.
        /// </summary>
        private bool CheckFirstRunNotice()
        {
            if (firstRunNoticeChecked) { return false; }
            firstRunNoticeChecked = true;
            if (state.FirstRunNoticeShown || UserPreferences.FirstRunDismissed) { return false; }
            state.FirstRunNoticeShown = true;
            Notify(FirstRunNoticeTitle, FirstRunNoticeText(mode), ToolTipIcon.Info, PageId.Cleanup);
            return true;
        }

        // The notification texts, also written out by the render harness for review.
        internal const string FirstRunNoticeTitle = "DeadLoad is set up";

        internal static string FirstRunNoticeText(MachineMode current)
        {
            if (current.IsClean) { return "It cleans up leftovers on a schedule and never touches design files or your documents. Select to open DeadLoad."; }
            if (current.IsOff) { return "It is turned off on this computer (" + current.SourceText + "). Select to open DeadLoad."; }
            return "It is in report-only mode (" + current.SourceText + "): it measures and deletes nothing. Select to open DeadLoad and see what it does, or switch to Clean.";
        }

        internal static string LowDiskText(DiskStatus disk, bool allowCleanTemp)
        {
            string hint = allowCleanTemp ? " Use \"Clean my temp files\" from this icon to free some space." : string.Empty;
            return "Drive " + disk.Drive.TrimEnd('\\') + " has " + LastRunReport.FormatBytes(disk.FreeBytes) + " free." + hint;
        }

        internal static string CompletionTitle(LastRunReport report)
        {
            return report.ReportOnly ? "Report-only run finished" : "Cleanup finished";
        }

        internal static string CompletionText(LastRunReport report)
        {
            // A report-only run deleted nothing by design: say what it measured, never "Freed nothing".
            return "Result: " + report.Result + ". " + report.OutcomeText();
        }

        internal static string RequestStartedText(MachineMode current)
        {
            return current.IsReportOnly
                ? "A report-only run has started in the background: it measures what a cleanup would remove and deletes nothing. You will be told when it finishes."
                : "A cleanup has started in the background. You can keep working; you will be told when it finishes.";
        }

        private bool CheckLowDisk(DiskStatus disk)
        {
            if (disk == null || !settings.LowDiskNotifications) { return false; }
            long threshold = settings.LowDiskThresholdBytes(disk.SizeBytes);
            if (disk.FreeBytes >= threshold) { return false; }
            DateTime now = DateTime.UtcNow;
            if (state.LastLowDiskNotificationUtc.HasValue && now - state.LastLowDiskNotificationUtc.Value < LowDiskQuietPeriod)
            {
                return false;
            }
            state.LastLowDiskNotificationUtc = now;
            Notify("Low disk space", LowDiskText(disk, settings.AllowCleanTemp), ToolTipIcon.Warning, PageId.Cleanup);
            return true;
        }

        private bool CheckCompletion(LastRunReport report)
        {
            if (report == null || string.IsNullOrEmpty(report.EndTimeText)) { return false; }
            if (string.Equals(report.EndTimeText, state.LastSeenEndTime, StringComparison.Ordinal)) { return false; }
            // The first report this user ever sees is history, not news, unless they asked for it.
            bool requested = watchRequestedRunUntilUtc.HasValue;
            bool firstSighting = state.LastSeenEndTime == null;
            state.LastSeenEndTime = report.EndTimeText;
            if (requested) { StopWatchingRequestedRun(); }
            // A run the user requested is always reported; other runs only when policy asks.
            if (requested || (!firstSighting && settings.NotifyOnCompletion))
            {
                Notify(CompletionTitle(report), CompletionText(report), ToolTipIcon.Info, PageId.Details);
            }
            if (MachineReportChanged != null) { MachineReportChanged(this, EventArgs.Empty); }
            return true;
        }

        /// <summary>Raised when last-run.json shows a new run; the window refreshes "This computer".</summary>
        public event EventHandler MachineReportChanged;

        /// <summary>
        /// Starts the on-demand task and watches for its report, for the menu and the window
        /// alike. Null on success, else the message to show.
        /// </summary>
        public string RequestCleanup()
        {
            string error = TaskStarter.StartOnDemand();
            if (error == null) { StartWatchingRequestedRun(); }
            return error;
        }

        private void OpenWindow(PageId page)
        {
            if (window == null || window.IsDisposed)
            {
                window = new MainWindow(new LiveBackend(this), null);
                window.FormClosed += (sender, args) => window = null;
            }
            if (page == PageId.Details) { window.Details.UserFirst = false; }
            window.ShowPage(page);
            if (!window.Visible) { window.Show(); }
            if (window.WindowState == FormWindowState.Minimized) { window.WindowState = FormWindowState.Normal; }
            window.Activate();
        }

        private async void OnCleanTemp(object sender, EventArgs e)
        {
            if (cleanTempRunning) { return; }
            cleanTempRunning = true;
            // Progress shows on the menu item, not in a notification that would hide the result.
            string label = cleanTempItem.Text;
            cleanTempItem.Text = "Cleaning your temp files...";
            cleanTempItem.Enabled = false;
            try
            {
                UserActionResult result = await UserActionRunner.RunAsync("CleanTemp");
                ShowActionResult("Temp cleanup", result, false);
                Poll();
            }
            finally
            {
                cleanTempRunning = false;
                cleanTempItem.Text = label;
                cleanTempItem.Enabled = true;
            }
        }

        private async void OnCollectLogs(object sender, EventArgs e)
        {
            if (collectLogsRunning) { return; }
            collectLogsRunning = true;
            string label = collectLogsItem.Text;
            collectLogsItem.Text = "Collecting your logs...";
            collectLogsItem.Enabled = false;
            try
            {
                UserActionResult result = await UserActionRunner.RunAsync("CollectLogs");
                ShowActionResult("Log collection", result, true);
            }
            finally
            {
                collectLogsRunning = false;
                collectLogsItem.Text = label;
                collectLogsItem.Enabled = true;
            }
        }

        private void ShowActionResult(string title, UserActionResult result, bool showPath)
        {
            string text = string.IsNullOrEmpty(result.Message) ? result.Result : result.Message;
            if (showPath && !string.IsNullOrEmpty(result.Path))
            {
                text += "\nSaved to " + result.Path;
            }
            ToolTipIcon level = ToolTipIcon.Info;
            if (string.Equals(result.Result, "Partial", StringComparison.OrdinalIgnoreCase) ||
                string.Equals(result.Result, "Disabled", StringComparison.OrdinalIgnoreCase))
            {
                level = ToolTipIcon.Warning;
            }
            else if (!result.Succeeded)
            {
                level = ToolTipIcon.Error;
            }
            // NotificationText keeps the end (the path matters most) within the 255 characters.
            Notify(title + ": " + result.Result, text, level);
        }

        private void OnRequestCleanup(object sender, EventArgs e)
        {
            string error = RequestCleanup();
            if (error == null)
            {
                Notify("Cleanup requested", RequestStartedText(mode), ToolTipIcon.Info);
            }
            else
            {
                Notify("Cleanup not started", error, ToolTipIcon.Warning);
            }
        }

        private void OnOpenJournals(object sender, EventArgs e)
        {
            string folder = TrayPaths.NewestJournalsFolder();
            if (folder == null)
            {
                Notify("No journals folder", "No Revit journals folder was found for your account.", ToolTipIcon.Info);
                return;
            }
            try
            {
                string explorer = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "explorer.exe");
                Process.Start(new ProcessStartInfo(explorer, "\"" + folder + "\"") { UseShellExecute = false });
            }
            catch (Exception ex)
            {
                Notify("Could not open the folder", ex.Message, ToolTipIcon.Warning);
            }
        }

        private void OnExit(object sender, EventArgs e)
        {
            ExitThread();
        }

        protected override void ExitThreadCore()
        {
            // The exit event and the Exit item can both arrive; leave once.
            if (exited) { return; }
            exited = true;
            timer.Stop();
            installTimer.Stop();
            openWait.Unregister(null);
            if (exitWait != null) { exitWait.Unregister(null); }
            // Hide first, or the icon lingers in the notification area until the mouse passes over it.
            icon.Visible = false;
            // Dispose, not Close: closing a window with a cleanup running only hides it.
            if (window != null && !window.IsDisposed) { window.Dispose(); }
            base.ExitThreadCore();
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                timer.Dispose();
                installTimer.Dispose();
                icon.Dispose();
                menu.Dispose();
            }
            base.Dispose(disposing);
        }
    }

    /// <summary>Free and total bytes of one volume; null when it cannot be read.</summary>
    internal sealed class DiskStatus
    {
        public string Drive;
        public long FreeBytes;
        public long SizeBytes;

        public static DiskStatus Read(string drive)
        {
            try
            {
                var info = new DriveInfo(drive);
                if (!info.IsReady) { return null; }
                // AvailableFreeSpace honors the user's quota, which is what this user can fill.
                return new DiskStatus { Drive = drive, FreeBytes = info.AvailableFreeSpace, SizeBytes = info.TotalSize };
            }
            catch (Exception)
            {
                return null;
            }
        }
    }
}
