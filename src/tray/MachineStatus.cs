using System;
using System.Collections.Generic;
using System.Globalization;
using DeadLoad.Tray.Ui;

namespace DeadLoad.Tray
{
    /// <summary>
    /// What the scheduled runs do on this computer: General\Enabled and General\ReportOnly, each
    /// with the source the engine took it from (machine policy, then the local key, then the
    /// shipped default; the engine never reads user policy for these). Read from the registry
    /// for the tray icon, or from the Configuration action's snapshot once the window has one.
    /// </summary>
    internal sealed class MachineMode
    {
        internal const string MachinePolicyKey = @"SOFTWARE\Policies\DeadLoad";
        internal const string LocalKey = @"SOFTWARE\DeadLoad";

        // Data\Defaults.psd1 General section: the engine on, report-only off.
        public bool Enabled = true;
        public string EnabledSource = "Default";
        public bool ReportOnly;
        public string ReportOnlySource = "Default";

        /// <summary>The scheduled runs measure and delete nothing.</summary>
        public bool IsReportOnly { get { return Enabled && ReportOnly; } }

        public bool IsOff { get { return !Enabled; } }

        public bool IsClean { get { return Enabled && !ReportOnly; } }

        /// <summary>The source of the value that decides the mode (Enabled when off, else ReportOnly).</summary>
        public string Source { get { return Enabled ? ReportOnlySource : EnabledSource; } }

        /// <summary>Group Policy sets a value the mode depends on, so the window cannot change it.</summary>
        public bool SetByPolicy
        {
            get { return SourceBadge.IsPolicy(EnabledSource) || (Enabled && SourceBadge.IsPolicy(ReportOnlySource)); }
        }

        /// <summary>The mode's name as the Settings page's Mode card calls it.</summary>
        public string Name
        {
            get
            {
                if (IsOff) { return "Off"; }
                return ReportOnly ? "Report only" : "Clean up on schedule";
            }
        }

        /// <summary>Where the mode comes from, in words: never "your administrator".</summary>
        public string SourceText
        {
            get { return SourceWords(Source); }
        }

        /// <summary>One line for a tooltip, a balloon or a fact row.</summary>
        public string Summary
        {
            get
            {
                if (IsOff) { return "DeadLoad is off: scheduled runs change nothing."; }
                if (ReportOnly) { return "Report-only mode: the scheduled cleanup measures what it would remove and deletes nothing."; }
                return "The scheduled cleanup removes what its rules select.";
            }
        }

        /// <summary>"set by Group Policy", "set in this computer's settings" or "the default".</summary>
        public static string SourceWords(string source)
        {
            if (SourceBadge.IsPolicy(source)) { return "set by Group Policy"; }
            if (string.Equals(source, "Local", StringComparison.OrdinalIgnoreCase)) { return "set in this computer's settings"; }
            return "the default";
        }

        /// <summary>"by Group Policy" or "in this computer's settings", for "turned off ..." sentences.</summary>
        public static string ByWhom(string source)
        {
            return SourceBadge.IsPolicy(source) ? "by Group Policy" : "in this computer's settings";
        }

        /// <summary>The mode from the registry: cheap enough for every tray poll.</summary>
        public static MachineMode Load()
        {
            var layers = new List<TraySettings.Layer>
            {
                new TraySettings.Layer { Source = "Policy", Values = TraySettings.ReadKey(Microsoft.Win32.RegistryHive.LocalMachine, MachinePolicyKey) },
                new TraySettings.Layer { Source = "Local", Values = TraySettings.ReadKey(Microsoft.Win32.RegistryHive.LocalMachine, LocalKey) },
            };
            var sources = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            var mode = new MachineMode();
            mode.Enabled = TraySettings.ResolveBool(layers, sources, "Enabled", mode.Enabled);
            mode.ReportOnly = TraySettings.ResolveBool(layers, sources, "ReportOnly", mode.ReportOnly);
            mode.EnabledSource = sources["Enabled"];
            mode.ReportOnlySource = sources["ReportOnly"];
            return mode;
        }

        /// <summary>
        /// The mode from the engine's own resolution (configuration.json), which validates exactly
        /// as a run does; the fallback when the snapshot lacks a row.
        /// </summary>
        public static MachineMode FromConfiguration(ConfigurationSnapshot snapshot, MachineMode fallback)
        {
            var mode = new MachineMode
            {
                Enabled = fallback.Enabled,
                EnabledSource = fallback.EnabledSource,
                ReportOnly = fallback.ReportOnly,
                ReportOnlySource = fallback.ReportOnlySource,
            };
            if (snapshot == null) { return mode; }
            ConfigurationSetting enabled = snapshot.Effective("Enabled");
            if (enabled != null && (enabled.Value == "0" || enabled.Value == "1"))
            {
                mode.Enabled = enabled.Value == "1";
                mode.EnabledSource = enabled.Source ?? "Default";
            }
            ConfigurationSetting reportOnly = snapshot.Effective("ReportOnly");
            if (reportOnly != null && (reportOnly.Value == "0" || reportOnly.Value == "1"))
            {
                mode.ReportOnly = reportOnly.Value == "1";
                mode.ReportOnlySource = reportOnly.Source ?? "Default";
            }
            return mode;
        }
    }

    /// <summary>
    /// The schedule and disk pressure numbers of "This computer", from the effective configuration
    /// (the values the engine uses, already validated). Pure arithmetic, so the self-test checks it.
    /// </summary>
    internal static class MachineSchedule
    {
        private static readonly string[] DayNames = { "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };

        /// <summary>HH:mm as a time of day, or null.</summary>
        public static TimeSpan? ParseTime(string text)
        {
            TimeSpan value;
            if (string.IsNullOrEmpty(text) || !TimeSpan.TryParseExact(text.Trim(), "hh\\:mm", CultureInfo.InvariantCulture, out value)) { return null; }
            return value;
        }

        /// <summary>The days of a comma-separated Days value (Data\Settings.psd1 type Days), in week order.</summary>
        public static List<DayOfWeek> ParseDays(string text)
        {
            var days = new List<DayOfWeek>();
            if (string.IsNullOrEmpty(text)) { return days; }
            foreach (string part in text.Split(','))
            {
                for (int i = 0; i < DayNames.Length; i++)
                {
                    if (string.Equals(part.Trim(), DayNames[i], StringComparison.OrdinalIgnoreCase) && !days.Contains((DayOfWeek)i)) { days.Add((DayOfWeek)i); }
                }
            }
            days.Sort();
            return days;
        }

        /// <summary>
        /// The next weekly start after now (local time), as the Maintenance task's weekly trigger
        /// fires it; null when the values do not describe a schedule.
        /// </summary>
        public static DateTime? NextWeekly(string days, string time, DateTime nowLocal)
        {
            TimeSpan? at = ParseTime(time);
            List<DayOfWeek> list = ParseDays(days);
            if (!at.HasValue || list.Count == 0) { return null; }
            for (int offset = 0; offset <= 7; offset++)
            {
                DateTime candidate = nowLocal.Date.AddDays(offset) + at.Value;
                if (candidate > nowLocal && list.Contains(candidate.DayOfWeek)) { return candidate; }
            }
            return null;
        }

        /// <summary>The next daily start after now (local time), or null.</summary>
        public static DateTime? NextDaily(string time, DateTime nowLocal)
        {
            TimeSpan? at = ParseTime(time);
            if (!at.HasValue) { return null; }
            DateTime candidate = nowLocal.Date + at.Value;
            return candidate > nowLocal ? candidate : candidate.AddDays(1);
        }

        /// <summary>"Sunday" or "Monday and Thursday" or "Monday, Wednesday and Friday".</summary>
        public static string DaysText(string days)
        {
            List<DayOfWeek> list = ParseDays(days);
            if (list.Count == 7) { return "every day"; }
            var names = new List<string>();
            foreach (DayOfWeek d in list) { names.Add(DayNames[(int)d]); }
            if (names.Count <= 1) { return names.Count == 1 ? names[0] : string.Empty; }
            return string.Join(", ", names.GetRange(0, names.Count - 1).ToArray()) + " and " + names[names.Count - 1];
        }

        /// <summary>The larger of the GB and percent values in bytes, as the engine computes floor and target.</summary>
        public static long? Threshold(string gb, string percent, long sizeBytes)
        {
            long gbValue;
            long percentValue;
            bool hasGb = long.TryParse(gb, NumberStyles.Integer, CultureInfo.InvariantCulture, out gbValue);
            bool hasPercent = long.TryParse(percent, NumberStyles.Integer, CultureInfo.InvariantCulture, out percentValue);
            if (!hasGb && !hasPercent) { return null; }
            long byGb = hasGb ? gbValue * 1024L * 1024L * 1024L : 0;
            long byPercent = hasPercent ? (long)(sizeBytes * (percentValue / 100.0)) : 0;
            return Math.Max(byGb, byPercent);
        }
    }

    /// <summary>
    /// The sentences of "This computer" (FR-15), from the mode, the effective configuration, the
    /// free space and the last machine run. Report-only and off are stated in every line they
    /// change.
    /// </summary>
    internal static class MachineText
    {
        private static string Value(ConfigurationSnapshot config, string traceName)
        {
            ConfigurationSetting row = config == null ? null : config.Effective(traceName);
            return row == null ? null : row.Value;
        }

        /// <summary>"today at 3:00 AM", "tomorrow at 3:00 AM" or "Sunday 12/20/2026 at 3:00 AM".</summary>
        public static string When(DateTime local, DateTime nowLocal)
        {
            string time = local.ToString("t", CultureInfo.CurrentCulture);
            if (local.Date == nowLocal.Date) { return "today at " + time; }
            if (local.Date == nowLocal.Date.AddDays(1)) { return "tomorrow at " + time; }
            return local.ToString("dddd", CultureInfo.CurrentCulture) + " " + local.ToString("d", CultureInfo.CurrentCulture) + " at " + time;
        }

        public static string NextMaintenance(MachineMode mode, ConfigurationSnapshot config, DateTime nowLocal)
        {
            if (mode.IsOff) { return "None: DeadLoad is off."; }
            if (config == null) { return "Reading the schedule..."; }
            string days = Value(config, @"Schedule\MaintenanceDays");
            DateTime? next = MachineSchedule.NextWeekly(days, Value(config, @"Schedule\MaintenanceTime"), nowLocal);
            if (!next.HasValue) { return "Not scheduled."; }
            string text = When(next.Value, nowLocal) + " (weekly on " + MachineSchedule.DaysText(days) + ")";
            return mode.IsReportOnly ? text + "; it will only measure." : text + ".";
        }

        public static string DiskCheck(MachineMode mode, ConfigurationSnapshot config, DateTime nowLocal)
        {
            if (mode.IsOff) { return "None: DeadLoad is off."; }
            if (config == null) { return "Reading the schedule..."; }
            TimeSpan? at = MachineSchedule.ParseTime(Value(config, @"Schedule\PressureCheckTime"));
            if (!at.HasValue) { return "When Windows reports low disk space."; }
            string time = (DateTime.Today + at.Value).ToString("t", CultureInfo.CurrentCulture);
            return "Daily at " + time + ", and when Windows reports low disk space.";
        }

        /// <summary>Free space against the pressure floor and target (the engine's larger-of rule).</summary>
        public static string Pressure(MachineMode mode, ConfigurationSnapshot config, DiskStatus disk, LastRunReport run)
        {
            if (disk == null) { return "The system drive could not be read."; }
            string text = Format.Bytes(disk.FreeBytes) + " of " + Format.Bytes(disk.SizeBytes) + ".";
            long? floor = null;
            long? target = null;
            if (config != null)
            {
                floor = MachineSchedule.Threshold(Value(config, @"Pressure\FloorGB"), Value(config, @"Pressure\FloorPercent"), disk.SizeBytes);
                target = MachineSchedule.Threshold(Value(config, @"Pressure\TargetGB"), Value(config, @"Pressure\TargetPercent"), disk.SizeBytes);
            }
            else if (run != null)
            {
                floor = run.FloorBytes;
                target = run.TargetBytes;
            }
            if (!floor.HasValue || floor.Value <= 0) { return text + " No disk pressure floor is set."; }
            if (disk.FreeBytes >= floor.Value) { return text + " Above the pressure floor of " + Format.Bytes(floor.Value) + ": no disk pressure."; }
            text += " Below the pressure floor of " + Format.Bytes(floor.Value) + ": disk pressure.";
            if (mode.IsOff) { return text + " DeadLoad is off, so nothing is cleaned."; }
            string goal = target.HasValue && target.Value > floor.Value ? Format.Bytes(target.Value) : Format.Bytes(floor.Value);
            if (mode.IsReportOnly) { return text + " In report-only mode the disk check only measures what it would remove to reach " + goal + " free."; }
            return text + " The disk check cleans until " + goal + " are free.";
        }

        private static string RunName(string mode)
        {
            if (string.Equals(mode, "Maintenance", StringComparison.OrdinalIgnoreCase)) { return "Weekly maintenance"; }
            if (string.Equals(mode, "PressureCheck", StringComparison.OrdinalIgnoreCase)) { return "Disk check"; }
            if (string.Equals(mode, "OnDemand", StringComparison.OrdinalIgnoreCase)) { return "Requested cleanup"; }
            return string.IsNullOrEmpty(mode) ? "Run" : mode;
        }

        /// <summary>"Weekly maintenance, today at 3:04 AM: Success. Recovered 1.2 GB."</summary>
        public static string LastRun(LastRunReport run)
        {
            string when = run.EndTimeUtc.HasValue ? ", " + Format.TimeOfDay(run.EndTimeUtc.Value) : string.Empty;
            string result = run.Result ?? "-";
            if (!string.IsNullOrEmpty(run.Reason)) { result += " (" + run.Reason + ")"; }
            return RunName(run.Mode) + when + ": " + result + ". " + run.OutcomeText();
        }
    }
}
