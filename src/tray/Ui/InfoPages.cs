using System;
using System.Diagnostics;
using System.Globalization;
using System.Windows.Forms;

namespace DeadLoad.Tray.Ui
{
    /// <summary>
    /// Details: the machine's last maintenance per category (last-run.json) and the user's last
    /// cleanup (last-cleanup.json), each with its raw report behind a "Show raw report" button.
    /// </summary>
    internal sealed class DetailsPage : Page
    {
        private LastRunReport machine;
        private string machineError;
        private CleanupReport user;
        private string userError;
        private bool showMachineRaw;
        private bool showUserRaw;
        private bool loaded;

        public DetailsPage(MainWindow window, IWindowBackend backend) : base(window, backend)
        {
        }

        /// <summary>Set by "Open report": the user's own cleanup comes first.</summary>
        public bool UserFirst { get; set; }

        public override string Status
        {
            get { return machine != null && machine.EndTimeUtc.HasValue ? "Last maintenance " + Format.TimeOfDay(machine.EndTimeUtc.Value) + "." : "No maintenance report."; }
        }

        public override void OnShown()
        {
            Reload();
        }

        public void Reload()
        {
            machine = Backend.LoadLastRun(out machineError);
            user = Backend.LoadLastCleanup(out userError);
            loaded = true;
        }

        public void SetRawVisible(bool machineRaw, bool userRaw)
        {
            showMachineRaw = machineRaw;
            showUserRaw = userRaw;
        }

        public override StackPanel Build()
        {
            if (!loaded) { Reload(); }
            FocusTarget = null;
            StackPanel root = Views.PageRoot();
            Views.Header(root, "Details", "What the last runs found and did, per category. Recovered sizes are what the engine confirmed deleted.");
            if (UserFirst)
            {
                root.Controls.Add(UserCard());
                root.Controls.Add(MachineCard());
            }
            else
            {
                root.Controls.Add(MachineCard());
                root.Controls.Add(UserCard());
            }
            return root;
        }

        private Card MachineCard()
        {
            Card card = Views.Card("This computer's last maintenance");
            if (machine == null)
            {
                card.Controls.Add(Views.Secondary(machineError ?? "No cleanup has run yet."));
                return card;
            }
            if (machine.ReportOnly)
            {
                card.Controls.Add(new Notice(Tone.Info, "This run was in report-only mode.", "It measured what a cleanup would remove and deleted nothing."));
            }
            var facts = new FactList();
            facts.Add("Result", machine.Result + (string.IsNullOrEmpty(machine.Reason) ? string.Empty : " (" + machine.Reason + ")"), false);
            facts.Add("Finished", Format.Local(machine.EndTimeUtc), false);
            facts.Add("Mode", (machine.Mode ?? "-") + (machine.ReportOnly ? " (report only)" : string.Empty), false);
            if (machine.ReportOnly)
            {
                facts.Add("Would recover (measured)", machine.CandidateBytes.HasValue ? Format.Bytes(machine.CandidateBytes.Value) : "-", true);
            }
            else
            {
                facts.Add("Recovered", machine.FreedBytes.HasValue ? Format.Bytes(machine.FreedBytes.Value) : "-", true);
            }
            facts.Add("Items deleted, skipped, failed",
                Count(machine.DeletedCount) + ", " + Count(machine.SkippedCount) + ", " + Count(machine.FailedCount), true);
            if (machine.SizeBytes.HasValue && machine.FreeBytesAfter.HasValue)
            {
                facts.Add("Free space after", Format.Bytes(machine.FreeBytesAfter.Value) + " of " + Format.Bytes(machine.SizeBytes.Value), true);
            }
            facts.Add("Engine version", machine.Version, false);
            card.Controls.Add(facts);

            if (machine.Categories.Count > 0)
            {
                card.Controls.Add(Views.Section("Per category"));
                var table = new ItemTable("Categories of the last maintenance", 16,
                    TableColumn.FillColumn("Category"),
                    TableColumn.Text("Result", 140),
                    TableColumn.Number("Items found", 96),
                    TableColumn.Number(machine.ReportOnly ? "Would recover" : "Recovered", 112),
                    TableColumn.Number("Skipped", 80));
                foreach (RunCategory c in machine.Categories)
                {
                    string name = CategoryNames.Name(c.Id);
                    string outcome = c.Outcome(machine.ReportOnly);
                    // Report-only deleted nothing by design: show what a cleanup would have freed.
                    long bytes = machine.ReportOnly ? c.CandidateBytes : c.FreedBytes;
                    table.AddRow(
                        new[] { name, outcome, Format.Number(c.CandidateCount), Format.Bytes(bytes), Format.Number(c.SkippedCount) },
                        new IComparable[] { name, outcome, c.CandidateCount, bytes, c.SkippedCount },
                        name + " (" + c.Id + ")", c.Id);
                }
                card.Controls.Add(table);
            }
            AddRawToggle(card, machine.RawJson, showMachineRaw, value => showMachineRaw = value);
            return card;
        }

        private Card UserCard()
        {
            Card card = Views.Card("Your last cleanup");
            if (user == null)
            {
                card.Controls.Add(Views.Secondary(userError ?? "You have not cleaned anything from this window yet."));
                return card;
            }
            var facts = new FactList();
            facts.Add("Result", user.Result + (string.IsNullOrEmpty(user.Reason) ? string.Empty : " (" + user.Reason + ")"), false);
            facts.Add("Finished", Format.Local(user.EndUtc), false);
            facts.Add("Recovered", Format.Bytes(user.FreedBytes) + " of an estimated " + Format.Bytes(user.EstimatedBytes), true);
            facts.Add("Items deleted, skipped, failed", Format.Number(user.DeletedCount) + ", " + Format.Number(user.SkippedCount) + ", " + Format.Number(user.FailedCount), true);
            var names = new System.Collections.Generic.List<string>();
            foreach (string id in user.Categories) { names.Add(CategoryNames.Name(id)); }
            facts.Add("Categories", string.Join(", ", names.ToArray()), false);
            card.Controls.Add(facts);

            if (user.Deleted.Count + user.Skipped.Count > 0)
            {
                var table = new ItemTable("Items of your last cleanup", 12,
                    TableColumn.PathColumn("Path"),
                    TableColumn.Text("Outcome", 96),
                    TableColumn.Number("Size", 88),
                    TableColumn.Text("Reason", 180));
                foreach (CleanupEntry e in user.Deleted)
                {
                    table.AddRow(new[] { e.Path, "Deleted", Format.Bytes(e.Bytes), string.Empty },
                        new IComparable[] { e.Path, "Deleted", e.Bytes, string.Empty }, e.Path, e.Path);
                }
                foreach (CleanupEntry e in user.Skipped)
                {
                    string reason = Format.SkipReason(e.Reason, e.ReasonText);
                    table.AddRow(new[] { e.Path, "Skipped", Format.Bytes(e.Bytes), reason },
                        new IComparable[] { e.Path, "Skipped", e.Bytes, reason }, e.Path, e.Path);
                }
                card.Controls.Add(table);
            }
            AddRawToggle(card, user.RawJson, showUserRaw, value => showUserRaw = value);
            return card;
        }

        private void AddRawToggle(Card card, string raw, bool visible, Action<bool> set)
        {
            var bar = new ButtonBar(false);
            ThemedButton toggle = bar.Add(new ThemedButton(visible ? "Hide raw report" : "Show raw report", ButtonKind.Secondary, false));
            toggle.AccessibleDescription = "Shows the report file as the engine wrote it.";
            toggle.Click += (s, e) =>
            {
                set(!visible);
                FocusTarget = null;
                Render(true);
            };
            card.Controls.Add(bar);
            if (visible) { card.Controls.Add(Views.Raw(raw, 280)); }
        }

        private static string Count(long? value)
        {
            return value.HasValue ? Format.Number(value.Value) : "-";
        }
    }

    /// <summary>History: every run report kept (machine and the user's own), newest first.</summary>
    internal sealed class HistoryPage : Page
    {
        private HistoryLoad load;
        private bool loading;

        public HistoryPage(MainWindow window, IWindowBackend backend) : base(window, backend)
        {
        }

        public override string Status
        {
            get { return load == null ? string.Empty : Format.Count(load.Entries.Count, "run", "runs") + " listed."; }
        }

        public override void OnShown()
        {
            Load();
        }

        public async void Load()
        {
            if (loading) { return; }
            loading = true;
            try
            {
                load = await Backend.LoadHistoryAsync();
            }
            catch (Exception)
            {
                load = new HistoryLoad { Unreadable = 1 };
            }
            finally
            {
                loading = false;
            }
            if (!Window.IsDisposed) { Render(true); }
        }

        public void SetLoaded(HistoryLoad value)
        {
            load = value;
            loading = false;
        }

        public override StackPanel Build()
        {
            FocusTarget = null;
            StackPanel root = Views.PageRoot();
            Views.Header(root, "History", "What was analyzed and cleaned on this computer, newest first. Recovered is what the engine confirmed deleted.");
            Card card = Views.Card(null);
            if (load == null)
            {
                card.Controls.Add(new ProgressStrip("Reading the run history...", null));
            }
            else if (load.Entries.Count == 0)
            {
                card.Controls.Add(new Notice(Tone.Info, "No runs are recorded yet.", "Runs appear here after the scheduled maintenance or your own cleanup has run."));
            }
            else
            {
                var table = new ItemTable("Run history", 18,
                    TableColumn.Text("When", 140),
                    TableColumn.Text("Who", 104),
                    TableColumn.FillColumn("Mode"),
                    TableColumn.Text("Result", 84),
                    TableColumn.Number("Recovered", 88),
                    TableColumn.Number("Deleted", 70),
                    TableColumn.Number("Skipped", 70));
                // Every column here is short text; the mode needs no more room than the others.
                table.MinFillShare = 0.15;
                foreach (HistoryEntry e in load.Entries)
                {
                    table.AddRow(
                        new[]
                        {
                            Format.Local(e.EndUtc), e.Who, e.Mode ?? "-", e.Result ?? "-",
                            e.RecoveredText,
                            e.DeletedCount.HasValue ? Format.Number(e.DeletedCount.Value) : "-",
                            e.SkippedCount.HasValue ? Format.Number(e.SkippedCount.Value) : "-",
                        },
                        new IComparable[]
                        {
                            e.EndUtc.HasValue ? (IComparable)e.EndUtc.Value : null, e.Who, e.Mode, e.Result,
                            e.FreedBytes ?? -1L, e.DeletedCount ?? -1L, e.SkippedCount ?? -1L,
                        },
                        Format.Local(e.EndUtc) + " " + e.Who + " " + e.Mode + " " + e.Result, null);
                }
                card.Controls.Add(table);
            }
            if (load != null && load.Entries.Exists(e => e.ReportOnly))
            {
                card.Controls.Add(Views.Caption("Measured: a report-only run, which deleted nothing; ~ marks what a cleanup would have freed."));
            }
            if (load != null && load.Unreadable > 0)
            {
                card.Controls.Add(Views.Caption(Format.Count(load.Unreadable, "report", "reports") + " could not be read and " + (load.Unreadable == 1 ? "is" : "are") + " not listed."));
            }
            root.Controls.Add(card);
            return root;
        }
    }

    internal sealed class AboutPage : Page
    {
        public AboutPage(MainWindow window, IWindowBackend backend) : base(window, backend)
        {
        }

        public override StackPanel Build()
        {
            FocusTarget = null;
            StackPanel root = Views.PageRoot();
            Views.Header(root, "About", null);
            Card card = Views.Card(null);
            card.Spacing = ThemeManager.S(8);
            card.Controls.Add(new BrandMark(ThemeManager.S(64)));
            card.Controls.Add(new TextBlock("DeadLoad", ThemeManager.Semibold(FontRole.Display, ThemeTokens.FontSizeAppHeadlinePx), ThemeManager.Palette.Heading, false));
            string engine = Backend.EngineVersion;
            card.Controls.Add(Views.Secondary("Version " + MainWindow.VersionText() + " \u00B7 engine " + (engine ?? "not found")));
            card.Controls.Add(Views.Body("A transparent Windows cleanup utility that helps identify and remove unnecessary files without putting engineering work at risk."));
            card.Controls.Add(new Divider());
            var facts = new FactList();
            facts.Add("License", "MIT License, provided as is, without warranty. Copyright (c) 2026 Dailen Gunter.", false);
            facts.Add("Trademarks", "Not affiliated with or endorsed by Autodesk, Inc. Autodesk, Revit, AutoCAD, Civil 3D, Navisworks and DWG TrueView are trademarks of Autodesk, Inc.", false);
            facts.Add("Privacy", "No telemetry is collected. The links below open in your browser only when you select them.", false);
            card.Controls.Add(facts);
            card.Controls.Add(Views.Caption("Source code"));
            card.Controls.Add(Link(HelpLinks.Repository, HelpLinks.Repository, "Source code on GitHub"));
            root.Controls.Add(card);

            // The same destinations as the tray menu's Help and feedback submenu.
            Card help = Views.Card("Help and feedback");
            help.Spacing = ThemeManager.S(8);
            help.Controls.Add(Views.Secondary("Each link opens a page on GitHub or the DeadLoad website. Remove user, computer and project names before you post; never report a security issue in a public issue."));
            foreach (string[] entry in HelpLinks.All)
            {
                help.Controls.Add(Link(entry[0], entry[1], entry[0] + ": " + entry[2]));
            }
            root.Controls.Add(help);
            return root;
        }

        /// <summary>A themed link, keyboard reachable (Tab, then Enter), opened only on click.</summary>
        private LinkLabel Link(string text, string url, string description)
        {
            Palette p = ThemeManager.Palette;
            var link = new LinkLabel
            {
                Text = text,
                AutoSize = true,
                Font = ThemeManager.Font(FontRole.Text, ThemeTokens.FontSizeAppBodyPx),
                TabStop = true,
                AccessibleName = text,
                AccessibleDescription = description + " " + url,
                Margin = Padding.Empty,
            };
            if (!p.IsHighContrast)
            {
                link.LinkColor = p.Link;
                link.ActiveLinkColor = p.AccentPressed;
                link.VisitedLinkColor = p.Link;
            }
            link.LinkClicked += (s, e) => Backend.OpenLink(url);
            return link;
        }
    }
}
