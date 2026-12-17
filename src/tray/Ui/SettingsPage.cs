using System;
using System.Collections.Generic;
using System.Globalization;
using System.Windows.Forms;

namespace DeadLoad.Tray.Ui
{
    /// <summary>
    /// Settings (ARCHITECTURE D28; ENGINE-UI-CONTRACT.md sections 10 and 11): the common settings
    /// of this computer as an editor in five cards (Mode, Schedule, Disk pressure, Categories,
    /// Notifications), each field with its value and where it comes from, and the full effective
    /// configuration read-only below. A field Group Policy sets is locked and never sent. Save
    /// sends only the changed fields, in one elevated ApplySettings run (one approval prompt);
    /// the engine checks every change again, then the page shows the outcome and reads the
    /// configuration again.
    /// </summary>
    internal sealed class SettingsPage : Page
    {
        private const string EnabledName = @"General\Enabled";
        private const string ReportOnlyName = @"General\ReportOnly";
        private const string MoveBakId = "autocad.movebak";
        private const string FoldersName = @"Categories\autocad.movebak\Folders";
        private const string ReadUserSettingName = @"Categories\autocad.movebak\ReadUserSetting";

        private static readonly Dictionary<string, FieldText> Texts = BuildTexts();

        private readonly Dictionary<string, string> edits = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        private readonly Dictionary<string, string> invalid = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        private readonly Dictionary<string, string> refused = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        private readonly Dictionary<string, FieldView> views = new Dictionary<string, FieldView>(StringComparer.OrdinalIgnoreCase);
        private ConfigurationSnapshot snapshot;
        private string error;
        private bool loading;
        private bool saving;
        private bool showAll;
        private ApplySettingsResult saveResult;
        private TextBlock barLine;
        private ThemedButton saveButton;
        private ThemedButton discardButton;
        private TraySettings tray;

        public SettingsPage(MainWindow window, IWindowBackend backend) : base(window, backend)
        {
            tray = backend.ReadTraySettings();
            // A configuration read elsewhere (window open, the first-run card's switch) replaces
            // this page's copy unless the user is in the middle of a save.
            window.ConfigurationChanged += (sender, args) =>
            {
                if (saving || Window.Configuration == null || Window.Configuration == snapshot) { return; }
                snapshot = Window.Configuration;
                error = null;
                PruneEdits();
                Render(true);
            };
        }

        /// <summary>Tray.AllowChangeSettings (D40): off, the editor is read-only and Save is gone.</summary>
        private bool ChangesAllowed { get { return tray.AllowChangeSettings; } }

        private string ChangesOffText
        {
            get { return "Changing settings in this window is turned off " + MachineMode.ByWhom(tray.SourceOf("AllowChangeSettings")) + "."; }
        }

        /// <summary>The words of one field: label, help, unit, input width.</summary>
        private sealed class FieldText
        {
            public string Label;
            public string Help;
            public string Suffix;
            public int Width;
        }

        /// <summary>The live parts of one field, updated in place while the user edits (no rebuild, so the caret stays).</summary>
        private sealed class FieldView
        {
            public string[] Names;
            public LabelBlock Label;
            public Control Repaint;
            public FieldPanel Panel;
            public InputBox Input;
            public InlineMessage Message;
        }

        private static Dictionary<string, FieldText> BuildTexts()
        {
            var texts = new Dictionary<string, FieldText>(StringComparer.OrdinalIgnoreCase);
            Action<string, string, string, string, int> add = (name, label, help, suffix, width) =>
                texts[name] = new FieldText { Label = label, Help = help, Suffix = suffix, Width = width };
            add(EnabledName, "DeadLoad on or off", null, null, 0);
            add(ReportOnlyName, "Report-only mode", null, null, 0);
            add(@"General\TimeBudgetMinutes", "Time budget per run", "A run stops cleanly between items when this time is used up.", "minutes", 180);
            add(@"Schedule\MaintenanceDays", "Maintenance days", "The weekly maintenance runs on the chosen days.", null, 0);
            add(@"Schedule\MaintenanceTime", "Maintenance time", "Local time, 24-hour (HH:mm). A missed run starts when the computer is next available.", null, 120);
            add(@"Schedule\PressureCheckTime", "Daily disk check time", "Local time, 24-hour (HH:mm). The check also runs when Windows reports low disk space.", null, 120);
            add(@"Schedule\RunOnlyIfIdle", "Run maintenance only when the computer is idle", "Adds an idle condition to the maintenance task.", null, 0);
            add(@"Schedule\AllowOnBattery", "Allow runs on battery power", "Off: scheduled runs do not start while the computer runs on battery.", null, 0);
            add(@"Pressure\FloorGB", "Floor (GB free)", null, "GB", 160);
            add(@"Pressure\FloorPercent", "Floor (percent free)", null, "%", 160);
            add(@"Pressure\TargetGB", "Target (GB free)", null, "GB", 160);
            add(@"Pressure\TargetPercent", "Target (percent free)", null, "%", 160);
            add(@"Tray\LowDiskNotifications", "Low disk notifications", "At most one notification every 4 hours.", null, 0);
            add(@"Tray\NotifyBelowGB", "Notify below (GB free)", null, "GB", 160);
            add(@"Tray\NotifyBelowPercent", "Notify below (percent free)", null, "%", 160);
            add(@"Tray\NotifyOnCompletion", "Notify when a cleanup completes", "Shown when the scheduled maintenance has finished.", null, 0);
            add(FoldersName, "AutoCAD backup folders (optional)",
                "Each user's own MOVEBAK folder is found from their AutoCAD settings automatically (when the setting below is on). List other folders here, separated by semicolons: start with {UserProfile}, {LocalAppData} or {AppData} for a folder in every profile, or give a local drive path such as D:\\CAD\\Backups. Network paths, wildcards and .. are not allowed; only *.bak files directly in each folder are cleaned.",
                null, 0);
            add(ReadUserSettingName, "Use each user's MOVEBAK folder",
                "Reads the folder each signed-in user set with the AutoCAD MOVEBAK command and remembers it for runs while they are signed out. A folder outside the user's own profile is not used from it; list it above instead.",
                null, 0);
            return texts;
        }

        // ---- state ----

        public override bool Busy { get { return saving; } }

        public override string Status
        {
            get
            {
                if (saving) { return "Saving your changes..."; }
                if (snapshot == null) { return string.Empty; }
                if (edits.Count > 0) { return Format.Count(edits.Count, "unsaved change", "unsaved changes") + "."; }
                int ignored = 0;
                int policy = 0;
                foreach (ConfigurationSetting s in snapshot.Settings)
                {
                    if (s.Ignored) { ignored++; }
                    else if (SourceBadge.IsPolicy(s.Source)) { policy++; }
                }
                return Format.Count(snapshot.Settings.Count - ignored, "setting", "settings") + " read; " + Format.Number(policy) + " set by Group Policy.";
            }
        }

        public override void OnShown()
        {
            tray = Backend.ReadTraySettings();
            if (snapshot == null && Window.Configuration != null) { snapshot = Window.Configuration; }
            if (snapshot == null && error == null) { Load(); }
        }

        /// <summary>Forgets the configuration so the next visit reads it again (after a save elsewhere).</summary>
        public void MarkStale()
        {
            if (saving) { return; }
            snapshot = null;
            error = null;
        }

        /// <summary>Shows a configuration without running the action (the render harness).</summary>
        public void SetSnapshot(ConfigurationSnapshot value)
        {
            snapshot = value;
            error = null;
            loading = false;
            PruneEdits();
            Window.PublishConfiguration(value);
        }

        /// <summary>Re-reads the tray settings (the render harness changes AllowChangeSettings).</summary>
        public void ReloadTraySettings()
        {
            tray = Backend.ReadTraySettings();
        }

        /// <summary>Puts an edit in place as if the user typed it (the render harness shows edited and invalid states).</summary>
        public void SetEdit(string name, string value)
        {
            SetValue(name, value);
        }

        public void SetShowAll(bool value)
        {
            showAll = value;
        }

        /// <summary>Builds the view again from the current state (the render harness).</summary>
        public void Rebuild()
        {
            Render(false);
        }

        /// <summary>The on/off row of one category in the current view, or null (the render harness focuses it).</summary>
        public Control CategoryToggle(string id)
        {
            FieldView view;
            return views.TryGetValue(@"Categories\" + id + @"\Enabled", out view) ? view.Repaint : null;
        }

        /// <summary>Drops every unsaved edit and message without rebuilding the view.</summary>
        public void DiscardEdits()
        {
            edits.Clear();
            invalid.Clear();
            refused.Clear();
            saveResult = null;
        }

        /// <summary>Shows the outcome of a Save: saved fields lose their edit, refused ones keep it with the reason.</summary>
        public void ShowSaveResult(ApplySettingsResult result)
        {
            saveResult = result;
            refused.Clear();
            if (!result.Is(ApplySettingsResult.CanceledResult))
            {
                foreach (ApplyChange change in result.Changes)
                {
                    if (string.IsNullOrEmpty(change.Name)) { continue; }
                    if (change.Saved)
                    {
                        edits.Remove(change.Name);
                        invalid.Remove(change.Name);
                    }
                    else if (!string.IsNullOrEmpty(change.Error))
                    {
                        refused[change.Name] = change.Error;
                    }
                }
            }
            Render(false);
        }

        private async void Load()
        {
            if (loading || Backend.IsSample) { return; }
            loading = true;
            error = null;
            Render(false);
            UserActionResult result = await Backend.ConfigurationAsync();
            loading = false;
            if (Window.IsDisposed) { return; }
            if (!string.IsNullOrEmpty(result.Path) && !result.Is("Failed"))
            {
                try { snapshot = Backend.LoadConfiguration(result.Path); }
                catch (Exception ex) { error = "The configuration file could not be read: " + ex.Message; }
                if (error == null) { Window.PublishConfiguration(snapshot); }
            }
            else
            {
                error = result.Message ?? "The configuration could not be read.";
            }
            PruneEdits();
            Render(true);
        }

        /// <summary>After a fresh read: an edit that now matches the value, or whose field became locked, is gone.</summary>
        private void PruneEdits()
        {
            if (snapshot == null) { return; }
            foreach (string name in new List<string>(edits.Keys))
            {
                EditableSetting setting = snapshot.FindEditable(name);
                if (IsLocked(name) || SettingRules.SameValue(setting, edits[name], Original(name)))
                {
                    edits.Remove(name);
                    invalid.Remove(name);
                }
            }
        }

        private ConfigurationSetting Row(string name)
        {
            if (snapshot == null) { return null; }
            EditableSetting setting = snapshot.FindEditable(name);
            string trace = setting != null ? setting.TraceName : (name.StartsWith(@"General\", StringComparison.OrdinalIgnoreCase) ? name.Substring(8) : name);
            return snapshot.Effective(trace);
        }

        private string Original(string name)
        {
            ConfigurationSetting row = Row(name);
            return row == null ? null : row.Value;
        }

        private string SourceOf(string name)
        {
            ConfigurationSetting row = Row(name);
            return row == null || string.IsNullOrEmpty(row.Source) ? "Default" : row.Source;
        }

        private bool IsLocked(string name)
        {
            return !ChangesAllowed || snapshot == null || snapshot.FindEditable(name) == null || SourceBadge.IsPolicy(SourceOf(name));
        }

        private string LockNote(string name)
        {
            if (SourceBadge.IsPolicy(SourceOf(name))) { return "Set by Group Policy. Change it in the policy."; }
            if (!ChangesAllowed) { return ChangesOffText; }
            return "Change with Group Policy or Set-DeadLoadSetting.";
        }

        private string Current(string name)
        {
            string value;
            return edits.TryGetValue(name, out value) ? value : Original(name);
        }

        private string MessageOf(string name)
        {
            string text;
            if (invalid.TryGetValue(name, out text)) { return text; }
            return refused.TryGetValue(name, out text) ? text : null;
        }

        /// <summary>Records what the user entered: an edit unless it is the value in effect, and its check.</summary>
        private void SetValue(string name, string raw)
        {
            if (saving || IsLocked(name)) { return; }
            EditableSetting setting = snapshot.FindEditable(name);
            string normalized;
            string message = SettingRules.Check(setting, raw, out normalized);
            refused.Remove(name);
            if (message == null && SettingRules.SameValue(setting, normalized, Original(name))) { edits.Remove(name); }
            else { edits[name] = message == null ? normalized : (raw ?? string.Empty); }
            if (message == null) { invalid.Remove(name); }
            else { invalid[name] = message; }
            UpdateField(name);
            UpdateBar();
            Window.UpdateStatus();
        }

        private void UpdateField(string name)
        {
            FieldView view;
            if (!views.TryGetValue(name, out view)) { return; }
            bool relayout = false;
            bool dirty = false;
            foreach (string n in view.Names) { if (edits.ContainsKey(n)) { dirty = true; } }
            if (view.Label.Dirty != dirty) { view.Label.Dirty = dirty; relayout = true; }
            view.Repaint.Invalidate();
            if (view.Panel != null)
            {
                string text = MessageOf(name);
                if (text != null && view.Message == null)
                {
                    view.Message = new InlineMessage(text) { BackColor = view.Panel.BackColor };
                    view.Panel.Controls.Add(view.Message);
                    relayout = true;
                }
                else if (text != null && view.Message.Text != text)
                {
                    view.Message.Text = text;
                    relayout = true;
                }
                else if (text == null && view.Message != null)
                {
                    view.Panel.Controls.Remove(view.Message);
                    view.Message.Dispose();
                    view.Message = null;
                    relayout = true;
                }
                if (view.Input != null)
                {
                    view.Input.Invalid = invalid.ContainsKey(name) || refused.ContainsKey(name);
                    view.Input.Box.AccessibleDescription = (view.Label.AccessibleText() + " " + (text ?? string.Empty)).Trim();
                }
            }
            if (relayout) { Window.RelayoutContent(); }
        }

        private string BarText()
        {
            if (saving) { return "Saving. Approve the administrator prompt to continue."; }
            if (invalid.Count > 0) { return "Correct the marked " + (invalid.Count == 1 ? "value" : "values") + " to save."; }
            if (edits.Count == 0) { return "No unsaved changes."; }
            return Format.Count(edits.Count, "unsaved change", "unsaved changes") + ". Saving asks for administrator approval.";
        }

        private void UpdateBar()
        {
            if (barLine == null || barLine.IsDisposed) { return; }
            barLine.Text = BarText();
            saveButton.Enabled = !saving && edits.Count > 0 && invalid.Count == 0;
            discardButton.Enabled = !saving && edits.Count > 0;
            if (barLine.Parent != null) { barLine.Parent.PerformLayout(); }
        }

        // ---- actions ----

        private void Discard()
        {
            if (saving) { return; }
            DiscardEdits();
            Render(true);
        }

        private async void Save()
        {
            if (saving || snapshot == null || edits.Count == 0 || invalid.Count > 0) { return; }
            var changes = new List<SettingChange>();
            foreach (EditableSetting setting in snapshot.Editable)
            {
                string value;
                // Locked fields are never sent; the engine would refuse them anyway.
                if (edits.TryGetValue(setting.Name, out value) && !IsLocked(setting.Name))
                {
                    changes.Add(new SettingChange { Name = setting.Name, Value = value });
                }
            }
            if (changes.Count == 0) { return; }
            if (Backend.IsSample)
            {
                saveResult = new ApplySettingsResult { Result = "Refused", Message = "Sample data: nothing is saved." };
                Render(true);
                return;
            }
            saving = true;
            saveResult = null;
            Render(false);
            ApplySettingsResult result = await Backend.ApplySettingsAsync(changes, Window.Handle);
            saving = false;
            if (Window.IsDisposed) { return; }
            ShowSaveResult(result);
            if (!result.Is(ApplySettingsResult.CanceledResult)) { Load(); }
        }

        private bool ConfirmCategory(CategoryInfo category)
        {
            using (ConfirmDialog dialog = CreateCategoryConfirm(category))
            {
                return dialog.ShowDialog(Window) == DialogResult.OK;
            }
        }

        /// <summary>Turning on an AutoCAD category, or a Review or Restricted one, is confirmed first.</summary>
        public static bool NeedsConfirmation(CategoryInfo category)
        {
            return category.Id.StartsWith("autocad.", StringComparison.OrdinalIgnoreCase) ||
                string.Equals(category.Risk, "Restricted", StringComparison.OrdinalIgnoreCase) ||
                string.Equals(category.Risk, "Review", StringComparison.OrdinalIgnoreCase);
        }

        /// <summary>The confirmation quoting the category's own description (also rendered by the harness).</summary>
        public static ConfirmDialog CreateCategoryConfirm(CategoryInfo category)
        {
            string risk = string.Empty;
            if (string.Equals(category.Risk, "Restricted", StringComparison.OrdinalIgnoreCase))
            {
                risk = "This is a Restricted category: no user cleans it from their own window; only the scheduled runs do. ";
            }
            else if (string.Equals(category.Risk, "Review", StringComparison.OrdinalIgnoreCase))
            {
                risk = "This is a Review category: removing these files can mean reprocessing or a download later. ";
            }
            string note = risk + "After you save, the scheduled maintenance removes these files on this computer as the category's rules select them (in report-only mode it only measures them). Deleted files cannot be restored by DeadLoad.";
            if (string.Equals(category.Id, MoveBakId, StringComparison.OrdinalIgnoreCase))
            {
                note += " Each user's own MOVEBAK folder is found from their AutoCAD settings; other folders go under AutoCAD backup folders.";
            }
            return new ConfirmDialog("Turn on " + category.DisplayName + "?", "DeadLoad describes this category as:", category.Description, note, "Turn On");
        }

        // ---- view ----

        public override StackPanel Build()
        {
            FocusTarget = null;
            views.Clear();
            StackPanel root = Views.PageRoot();
            tray = Backend.ReadTraySettings();
            Views.Header(root, "Settings", ChangesAllowed
                ? "How DeadLoad works on this computer. Saving asks for administrator approval once. Settings set by Group Policy are locked."
                : "How DeadLoad works on this computer, read-only.");
            if (!ChangesAllowed)
            {
                root.Controls.Add(new Notice(Tone.Info, ChangesOffText,
                    "Every value below is shown as DeadLoad uses it and cannot be changed here. An administrator can change settings with Set-DeadLoadSetting in an elevated PowerShell" +
                    (SourceBadge.IsPolicy(tray.SourceOf("AllowChangeSettings")) ? ", or in the Group Policy that turned this off." : ", or turn this window's editor back on with Set-DeadLoadSetting -Name Tray\\AllowChangeSettings -Value 1.")));
            }
            if (saveResult != null) { root.Controls.Add(SaveNotice()); }
            if (saving)
            {
                root.Controls.Add(new ProgressStrip("Saving your changes...", "Approve the administrator prompt to continue. Every change is saved in one step and checked again by DeadLoad."));
            }
            if (snapshot == null)
            {
                Card card = Views.Card(null);
                if (error != null) { card.Controls.Add(new Notice(Tone.Danger, "The configuration could not be read.", error)); }
                else { card.Controls.Add(new ProgressStrip("Reading the effective configuration...", null)); }
                AddRefresh(card);
                root.Controls.Add(card);
                return root;
            }
            if (error != null) { root.Controls.Add(new Notice(Tone.Danger, "The configuration could not be read again.", error)); }
            if (snapshot.Editable.Count == 0)
            {
                root.Controls.Add(new Notice(Tone.Info, "These settings cannot be changed here.", "This engine does not offer the settings editor. The effective configuration is listed below."));
            }
            else
            {
                Notice mode = ModeNotice();
                if (mode != null) { root.Controls.Add(mode); }
                root.Controls.Add(ModeCard());
                root.Controls.Add(ScheduleCard());
                root.Controls.Add(PressureCard());
                if (snapshot.Categories.Count > 0) { root.Controls.Add(CategoriesCard()); }
                root.Controls.Add(NotificationsCard());
            }
            root.Controls.Add(AllSettingsCard());
            // Typing during the elevated run would be lost: the page waits with it.
            root.Enabled = !saving;
            return root;
        }

        public override Control BuildActionBar()
        {
            if (snapshot == null || snapshot.Editable.Count == 0 || !ChangesAllowed) { return null; }
            barLine = new TextBlock(BarText(), ThemeManager.Font(FontRole.Text, ThemeTokens.FontSizeAppBodyPx), ThemeManager.Palette.TextSecondary, true);
            var buttons = new ButtonBar(true);
            saveButton = buttons.Add(new ThemedButton("Save Changes", ButtonKind.Primary, false));
            discardButton = buttons.Add(new ThemedButton("Discard", ButtonKind.Secondary, false));
            discardButton.TabIndex = 0;
            saveButton.TabIndex = 1;
            saveButton.AccessibleDescription = "Saves the changed settings after one administrator approval.";
            saveButton.Click += (s, e) => Save();
            discardButton.Click += (s, e) => Discard();
            UpdateBar();
            return new ActionBar(barLine, buttons);
        }

        /// <summary>Report-only (or off) said at the top of the page, pointing at the Mode card.</summary>
        private Notice ModeNotice()
        {
            bool policy = SourceBadge.IsPolicy(SourceOf(ReportOnlyName)) || SourceBadge.IsPolicy(SourceOf(EnabledName));
            if (Original(EnabledName) == "0")
            {
                return new Notice(Tone.Warning, "DeadLoad is turned off on this computer.",
                    policy ? "Group Policy turned it off on this computer; it can be changed only in the policy."
                           : "Scheduled runs end at once and change nothing. To turn it on, choose a mode under Mode below.");
            }
            if (Original(ReportOnlyName) == "1")
            {
                return new Notice(Tone.Info, "Report-only mode is on.",
                    "The scheduled maintenance measures and reports what it would clean, and deletes nothing; your own cleanup on the Cleanup page still removes the files you select. " +
                    (SourceBadge.IsPolicy(SourceOf(ReportOnlyName))
                        ? "Group Policy sets this on this computer; it can be changed only in the policy."
                        : (ChangesAllowed
                            ? "To let the scheduled maintenance clean up, choose \"Clean up on schedule\" under Mode below and save."
                            : ChangesOffText)));
            }
            return null;
        }

        private FieldView Register(string[] names, LabelBlock label, Control repaint, FieldPanel panel, InputBox input)
        {
            var view = new FieldView { Names = names, Label = label, Repaint = repaint, Panel = panel, Input = input };
            foreach (string name in names) { views[name] = view; }
            return view;
        }

        private LabelBlock LabelFor(string name, string title, string help)
        {
            bool locked = IsLocked(name);
            return new LabelBlock
            {
                Title = title,
                Description = help,
                Source = SourceOf(name),
                Dirty = edits.ContainsKey(name),
                Note = locked ? LockNote(name) : null,
                NoteGlyph = locked ? Glyph.Lock : Glyph.None,
            };
        }

        private ToggleRow BoolField(string name)
        {
            FieldText text = Texts[name];
            LabelBlock label = LabelFor(name, text.Label, text.Help);
            var row = new ToggleRow(label, Current(name) == "1", IsLocked(name));
            row.CheckedChanged += (s, e) => SetValue(name, row.Checked ? "1" : "0");
            Register(new[] { name }, label, row, null, null);
            return row;
        }

        private FieldPanel InputField(string name, bool digits)
        {
            FieldText text = Texts[name];
            LabelBlock label = LabelFor(name, text.Label, text.Help);
            var panel = new FieldPanel();
            var header = new FieldHeader(label);
            panel.Controls.Add(header);
            var input = new InputBox(Current(name), text.Label, text.Suffix, text.Width, digits, IsLocked(name));
            input.ValueChanged += (s, e) => SetValue(name, input.Box.Text);
            panel.Controls.Add(input);
            Register(new[] { name }, label, header, panel, input);
            AttachMessage(name, panel, input);
            return panel;
        }

        private FieldPanel DaysField(string name)
        {
            FieldText text = Texts[name];
            LabelBlock label = LabelFor(name, text.Label, text.Help);
            var panel = new FieldPanel();
            var header = new FieldHeader(label);
            panel.Controls.Add(header);
            var picker = new DayPicker(Current(name), text.Label, IsLocked(name));
            picker.ValueChanged += (s, e) => SetValue(name, picker.Value);
            panel.Controls.Add(picker);
            Register(new[] { name }, label, header, panel, null);
            AttachMessage(name, panel, null);
            return panel;
        }

        private void AttachMessage(string name, FieldPanel panel, InputBox input)
        {
            string message = MessageOf(name);
            if (message == null) { return; }
            FieldView view = views[name];
            view.Message = new InlineMessage(message);
            panel.Controls.Add(view.Message);
            if (input != null) { input.Invalid = true; }
        }

        private Card ModeCard()
        {
            Card card = Views.Card("Mode");
            bool anyPolicy = SourceBadge.IsPolicy(SourceOf(EnabledName)) || SourceBadge.IsPolicy(SourceOf(ReportOnlyName));
            string source = anyPolicy ? "Policy" :
                (SourceOf(EnabledName) == "Local" || SourceOf(ReportOnlyName) == "Local" ? "Local" : "Default");
            var label = new LabelBlock
            {
                Title = "What the scheduled runs do",
                Description = "Applies to the weekly maintenance and the disk checks on this computer.",
                Source = source,
                Dirty = edits.ContainsKey(EnabledName) || edits.ContainsKey(ReportOnlyName),
            };
            var header = new FieldHeader(label);
            card.Controls.Add(header);
            Register(new[] { EnabledName, ReportOnlyName }, label, header, null, null);

            string enabled = Current(EnabledName);
            string reportOnly = Current(ReportOnlyName);
            string selected = enabled == "0" ? "Off" : (reportOnly == "1" ? "ReportOnly" : "Clean");
            AddChoice(card, "Off", "Off", "DeadLoad does nothing: scheduled runs end at once and change nothing.", selected, "0", null);
            AddChoice(card, "ReportOnly", "Report only", "Measure and report what would be cleaned; delete nothing.", selected, "1", "1");
            AddChoice(card, "Clean", "Clean up on schedule", "The scheduled maintenance and disk checks clean the turned-on categories below, by their rules.", selected, "1", "0");
            return card;
        }

        /// <summary>One Mode option: available when every setting it needs is changeable or already has its value.</summary>
        private void AddChoice(Card card, string id, string title, string help, string selected, string enabled, string reportOnly)
        {
            bool available = Reachable(EnabledName, enabled) && (reportOnly == null || Reachable(ReportOnlyName, reportOnly));
            var label = new LabelBlock { Title = title, Description = help };
            if (!available)
            {
                label.Note = ChangesAllowed ? "Not available: Group Policy sets the mode." : "Not available: " + char.ToLowerInvariant(ChangesOffText[0]) + ChangesOffText.Substring(1);
                label.NoteGlyph = Glyph.Lock;
            }
            var row = new ChoiceRow(label, id == selected, available);
            row.Chosen += (s, e) =>
            {
                SetValue(EnabledName, enabled);
                // Off keeps whatever report-only value is in effect; the others set it.
                SetValue(ReportOnlyName, reportOnly ?? Original(ReportOnlyName));
            };
            card.Controls.Add(row);
        }

        private bool Reachable(string name, string value)
        {
            return !IsLocked(name) || Original(name) == value;
        }

        private Card ScheduleCard()
        {
            Card card = Views.Card("Schedule");
            card.Controls.Add(Views.Secondary("When the weekly maintenance and the daily disk check run. Saving updates the scheduled tasks at once."));
            card.Controls.Add(DaysField(@"Schedule\MaintenanceDays"));
            card.Controls.Add(new PairPanel(InputField(@"Schedule\MaintenanceTime", false), InputField(@"Schedule\PressureCheckTime", false)));
            card.Controls.Add(InputField(@"General\TimeBudgetMinutes", true));
            card.Controls.Add(BoolField(@"Schedule\RunOnlyIfIdle"));
            card.Controls.Add(BoolField(@"Schedule\AllowOnBattery"));
            return card;
        }

        private Card PressureCard()
        {
            Card card = Views.Card("Disk pressure");
            card.Controls.Add(Views.Secondary("When free space on the system drive falls below the floor, DeadLoad cleans the categories that may give up files under pressure until free space reaches the target. Of each GB and percent pair, the larger amount applies."));
            card.Controls.Add(new PairPanel(InputField(@"Pressure\FloorGB", true), InputField(@"Pressure\FloorPercent", true)));
            card.Controls.Add(new PairPanel(InputField(@"Pressure\TargetGB", true), InputField(@"Pressure\TargetPercent", true)));
            return card;
        }

        private Card NotificationsCard()
        {
            Card card = Views.Card("Notifications");
            card.Controls.Add(Views.Secondary("Tray notifications for everyone who signs in to this computer."));
            card.Controls.Add(BoolField(@"Tray\LowDiskNotifications"));
            card.Controls.Add(new PairPanel(InputField(@"Tray\NotifyBelowGB", true), InputField(@"Tray\NotifyBelowPercent", true)));
            card.Controls.Add(BoolField(@"Tray\NotifyOnCompletion"));
            return card;
        }

        private Card CategoriesCard()
        {
            Card card = Views.Card("Categories");
            card.Spacing = ThemeManager.S(4);
            card.Controls.Add(Views.Secondary("What the scheduled maintenance cleans on this computer. Turning on an AutoCAD category, or a Review or Restricted one, asks you to confirm first."));
            foreach (CategoryInfo category in snapshot.Categories)
            {
                string name = @"Categories\" + category.Id + @"\Enabled";
                bool locked = !category.Editable || IsLocked(name);
                // A category the window does not offer reads "Change with Group Policy or
                // Set-DeadLoadSetting" (LockNote): revit.collabcache, revit.oldversions.
                LabelBlock label = LabelFor(name, category.DisplayName, category.Description);
                label.Risk = category.Risk;
                var row = new ToggleRow(label, Current(name) == "1", locked);
                CategoryInfo info = category;
                row.Confirm = next => !next || !NeedsConfirmation(info) || ConfirmCategory(info);
                row.CheckedChanged += (s, e) => SetValue(name, row.Checked ? "1" : "0");
                Register(new[] { name }, label, row, null, null);
                card.Controls.Add(row);
                if (string.Equals(category.Id, MoveBakId, StringComparison.OrdinalIgnoreCase) && snapshot.FindEditable(FoldersName) != null)
                {
                    card.Controls.Add(MoveBakPanel());
                }
            }
            return card;
        }

        /// <summary>The MOVEBAK settings, indented under its row.</summary>
        private FieldPanel MoveBakPanel()
        {
            var panel = new FieldPanel { Spacing = ThemeManager.S(8) };
            int inset = Draw.FocusInset;
            panel.Padding = new Padding(ThemeManager.S(52) + inset, inset, inset, ThemeManager.S(8) + inset);
            panel.Controls.Add(InputField(FoldersName, false));
            panel.Controls.Add(BoolField(ReadUserSettingName));
            return panel;
        }

        private Card AllSettingsCard()
        {
            Card card = Views.Card("All settings");
            card.Controls.Add(Views.Secondary("Every setting with the value DeadLoad uses and where it comes from: Group Policy, Local (this computer) or Default. Change the others with Group Policy or Set-DeadLoadSetting."));
            if (showAll)
            {
                int policy = 0;
                int ignored = 0;
                var table = new ItemTable("Effective configuration", 18,
                    TableColumn.Text("Section", 180),
                    TableColumn.Text("Setting", 190),
                    TableColumn.Text("Value", 120),
                    TableColumn.FillColumn("Source"));
                // Section and setting names matter as much as the source here.
                table.MinFillShare = 0.25;
                int order = 0;
                foreach (ConfigurationSetting s in snapshot.Settings)
                {
                    if (s.Ignored) { ignored++; }
                    else if (SourceBadge.IsPolicy(s.Source)) { policy++; }
                    string value = s.Value ?? "(not set)";
                    table.AddRow(new[] { s.Section, s.Setting, value, s.SourceText },
                        new IComparable[] { order.ToString("D6", CultureInfo.InvariantCulture), s.Setting, value, s.SourceText },
                        s.Name + " = " + value + " (" + s.SourceText + ")", s.Name);
                    order++;
                }
                card.Controls.Add(table);
                string summary = Format.Count(snapshot.Settings.Count - ignored, "setting", "settings") + " \u00B7 " + Format.Number(policy) + " set by Group Policy";
                if (ignored > 0) { summary += " \u00B7 " + Format.Count(ignored, "value", "values") + " ignored as invalid"; }
                if (snapshot.CreatedUtc.HasValue) { summary += " \u00B7 read " + Format.TimeOfDay(snapshot.CreatedUtc.Value); }
                card.Controls.Add(Views.Caption(summary));
            }
            var bar = new ButtonBar(false);
            ThemedButton toggle = bar.Add(new ThemedButton(showAll ? "Hide All Settings" : "Show All Settings", ButtonKind.Secondary, false));
            toggle.Click += (s, e) =>
            {
                showAll = !showAll;
                Render(true);
            };
            card.Controls.Add(bar);
            AddRefresh(card, bar);
            return card;
        }

        private void AddRefresh(Card card)
        {
            var bar = new ButtonBar(false);
            card.Controls.Add(bar);
            AddRefresh(card, bar);
        }

        private void AddRefresh(Card card, ButtonBar bar)
        {
            ThemedButton refresh = bar.Add(new ThemedButton("Refresh", ButtonKind.Secondary, false));
            refresh.AccessibleDescription = "Reads the effective configuration again. Unsaved changes stay.";
            refresh.Enabled = !loading && !saving;
            refresh.Click += (s, e) => Load();
        }

        /// <summary>The outcome of the last Save: what was saved, and each change that was not, with the reason.</summary>
        private Notice SaveNotice()
        {
            ApplySettingsResult r = saveResult;
            var lines = new List<string>();
            var saved = new List<string>();
            foreach (ApplyChange change in r.Changes)
            {
                if (change.Saved) { saved.Add(LabelOf(change.Name)); }
                else { lines.Add(LabelOf(change.Name) + ": " + (string.IsNullOrEmpty(change.Error) ? change.Status : change.Error)); }
            }
            string who = string.IsNullOrEmpty(r.Account) ? string.Empty : " (approved as " + r.Account + ")";
            if (saved.Count > 0) { lines.Insert(0, "Saved" + who + ": " + string.Join(", ", saved.ToArray()) + "."); }
            if (!string.IsNullOrEmpty(r.ScheduleMessage)) { lines.Add(r.ScheduleMessage); }
            Tone tone;
            string title;
            if (r.Is(ApplySettingsResult.CanceledResult))
            {
                tone = Tone.Info;
                title = "Not saved.";
                lines.Clear();
                lines.Add("The administrator approval was canceled. Your changes are still here; save again when an administrator can approve.");
            }
            else if (r.Is("Success"))
            {
                tone = Tone.Success;
                title = "Settings saved.";
            }
            else if (r.Is("Partial"))
            {
                tone = Tone.Warning;
                title = "Some changes were not saved.";
            }
            else if (r.Is("Refused"))
            {
                tone = Tone.Warning;
                title = "Nothing was saved.";
                if (r.Changes.Count == 0 && !string.IsNullOrEmpty(r.Message)) { lines.Add(r.Message); }
            }
            else
            {
                tone = Tone.Danger;
                title = saved.Count > 0 ? "Some settings could not be saved." : "The settings could not be saved.";
                if (r.Changes.Count == 0 && !string.IsNullOrEmpty(r.Message)) { lines.Add(r.Message); }
            }
            return new Notice(tone, title, string.Join("\r\n", lines.ToArray()));
        }

        private string LabelOf(string name)
        {
            FieldText text;
            if (name != null && Texts.TryGetValue(name, out text)) { return text.Label; }
            if (name != null && snapshot != null && name.StartsWith(@"Categories\", StringComparison.OrdinalIgnoreCase) && name.EndsWith(@"\Enabled", StringComparison.OrdinalIgnoreCase))
            {
                string id = name.Substring(11, name.Length - 11 - 8);
                foreach (CategoryInfo c in snapshot.Categories)
                {
                    if (string.Equals(c.Id, id, StringComparison.OrdinalIgnoreCase)) { return c.DisplayName + " (category)"; }
                }
            }
            return name ?? "(unnamed)";
        }
    }
}
