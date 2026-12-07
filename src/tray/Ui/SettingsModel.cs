using System;
using System.Collections.Generic;
using System.Globalization;
using System.Text;
using System.Text.RegularExpressions;
using System.Web.Script.Serialization;

namespace DeadLoad.Tray.Ui
{
    /// <summary>One change the Settings page sends to ApplySettings: a value, or a reset to policy or default.</summary>
    internal sealed class SettingChange
    {
        public string Name;
        public string Value;
        public bool Reset;
    }

    /// <summary>The outcome of one change (ENGINE-UI-CONTRACT.md section 11).</summary>
    internal sealed class ApplyChange
    {
        public string Name;
        public string Action;
        public string Requested;
        public string OldValue;
        public string NewValue;
        public string EffectiveValue;
        public string EffectiveSource;
        public string Status;
        public string Error;

        public bool Saved
        {
            get { return string.Equals(Status, "Applied", StringComparison.OrdinalIgnoreCase) || string.Equals(Status, "Unchanged", StringComparison.OrdinalIgnoreCase); }
        }
    }

    /// <summary>
    /// What a Save came to: the result file of -Action ApplySettings, or the tray's own outcome when
    /// no file came back (the approval was canceled, the process could not start).
    /// </summary>
    internal sealed class ApplySettingsResult
    {
        /// <summary>Success, Partial, Refused, Failed, or Canceled (the approval prompt was canceled).</summary>
        public string Result;
        public string Message;
        public string Account;
        public DateTime? CreatedUtc;
        public bool? ScheduleOk;
        public string ScheduleMessage;
        public int ExitCode;
        public readonly List<ApplyChange> Changes = new List<ApplyChange>();

        public const string CanceledResult = "Canceled";

        public bool Is(string result)
        {
            return string.Equals(Result, result, StringComparison.OrdinalIgnoreCase);
        }

        public static ApplySettingsResult Parse(string text)
        {
            Dictionary<string, object> root = Json.ParseObject(text);
            var result = new ApplySettingsResult
            {
                Result = Json.Str(root, "result"),
                Message = Json.Str(root, "message"),
                Account = Json.Str(root, "account"),
                CreatedUtc = Json.Time(Json.Str(root, "createdUtc")),
            };
            Dictionary<string, object> schedule = Json.Obj(root, "schedule");
            if (schedule != null)
            {
                object ok;
                result.ScheduleOk = schedule.TryGetValue("ok", out ok) && ok is bool ? (bool?)(bool)ok : null;
                result.ScheduleMessage = Json.Str(schedule, "message");
            }
            foreach (Dictionary<string, object> c in Json.Objects(root, "changes"))
            {
                result.Changes.Add(new ApplyChange
                {
                    Name = Json.Str(c, "name"),
                    Action = Json.Str(c, "action"),
                    Requested = Json.Str(c, "requested"),
                    OldValue = Json.Str(c, "oldValue"),
                    NewValue = Json.Str(c, "newValue"),
                    EffectiveValue = Json.Str(c, "effectiveValue"),
                    EffectiveSource = Json.Str(c, "effectiveSource"),
                    Status = Json.Str(c, "status"),
                    Error = Json.Str(c, "error"),
                });
            }
            if (string.IsNullOrEmpty(result.Result)) { result.Result = "Failed"; }
            return result;
        }

        public static ApplySettingsResult Canceled()
        {
            return new ApplySettingsResult { Result = CanceledResult, Message = "The administrator approval was canceled, so nothing was saved.", ExitCode = -1 };
        }

        public static ApplySettingsResult Failed(string message)
        {
            return new ApplySettingsResult { Result = "Failed", Message = message, ExitCode = -1 };
        }
    }

    /// <summary>The -Changes argument: base64 of a UTF-8 JSON array (only base64 characters reach the command line).</summary>
    internal static class SettingsPayload
    {
        public static string Encode(IList<SettingChange> changes)
        {
            var list = new List<Dictionary<string, object>>();
            foreach (SettingChange change in changes)
            {
                var item = new Dictionary<string, object> { { "name", change.Name } };
                if (change.Reset) { item["reset"] = true; }
                else { item["value"] = change.Value ?? string.Empty; }
                list.Add(item);
            }
            string json = new JavaScriptSerializer().Serialize(list);
            return Convert.ToBase64String(new UTF8Encoding(false).GetBytes(json));
        }
    }

    /// <summary>
    /// The window's mirror of the engine catalog's checks (Data\Settings.psd1 types and the ranges
    /// configuration.json carries), for messages next to the field. The elevated action checks
    /// every value again: nothing here is trusted.
    /// </summary>
    internal static class SettingRules
    {
        public static readonly string[] WeekDays = { "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };
        private static readonly Regex TimePattern = new Regex(@"^\s*([01]?\d|2[0-3]):([0-5]\d)\s*$", RegexOptions.CultureInvariant);
        private static readonly Regex TokenFolder = new Regex(@"^\{(\w+)\}(\\.*)?$", RegexOptions.CultureInvariant);
        private static readonly Regex DriveFolder = new Regex(@"^[A-Za-z]:\\", RegexOptions.CultureInvariant);
        private static readonly Regex DotDot = new Regex(@"(^|\\)\.\.(\\|$)", RegexOptions.CultureInvariant);

        /// <summary>Null when the text is a valid value (normalized gets the form to send), else the message to show.</summary>
        public static string Check(EditableSetting setting, string text, out string normalized)
        {
            normalized = text ?? string.Empty;
            string type = setting == null ? "String" : setting.Type;
            switch (type)
            {
                case "Bool":
                    if (normalized == "0" || normalized == "1") { return null; }
                    return "Choose on or off.";
                case "Int":
                    long number;
                    string range = RangeText(setting);
                    if (!long.TryParse(normalized.Trim(), NumberStyles.None, CultureInfo.InvariantCulture, out number))
                    {
                        return "Enter a whole number" + range + ".";
                    }
                    if ((setting.Min.HasValue && number < setting.Min.Value) || (setting.Max.HasValue && number > setting.Max.Value))
                    {
                        return "Enter a whole number" + range + ".";
                    }
                    normalized = number.ToString(CultureInfo.InvariantCulture);
                    return null;
                case "Time":
                    Match time = TimePattern.Match(normalized);
                    if (!time.Success) { return "Enter a time as HH:mm (24-hour), for example 03:00."; }
                    normalized = int.Parse(time.Groups[1].Value, CultureInfo.InvariantCulture).ToString("00", CultureInfo.InvariantCulture) + ":" + time.Groups[2].Value;
                    return null;
                case "Days":
                    normalized = NormalizeDays(normalized);
                    return normalized.Length == 0 ? "Choose at least one day." : null;
                case "Enum":
                    foreach (string allowed in setting.Values)
                    {
                        if (string.Equals(allowed, normalized, StringComparison.Ordinal)) { return null; }
                    }
                    return "Choose one of " + string.Join(", ", setting.Values.ToArray()) + ".";
                default:
                    if (normalized.Length > 1024) { return "Use at most 1024 characters."; }
                    if (setting != null && setting.Name.EndsWith("\\Folders", StringComparison.OrdinalIgnoreCase)) { return CheckFolders(normalized); }
                    return null;
            }
        }

        private static string RangeText(EditableSetting setting)
        {
            if (setting.Min.HasValue && setting.Max.HasValue)
            {
                return " from " + setting.Min.Value.ToString("N0", CultureInfo.CurrentCulture) + " to " + setting.Max.Value.ToString("N0", CultureInfo.CurrentCulture);
            }
            return string.Empty;
        }

        /// <summary>Day names in week order, joined with commas; unknown names are dropped.</summary>
        public static string NormalizeDays(string text)
        {
            var chosen = new List<string>();
            string[] parts = (text ?? string.Empty).Split(',');
            foreach (string day in WeekDays)
            {
                foreach (string part in parts)
                {
                    if (string.Equals(part.Trim(), day, StringComparison.OrdinalIgnoreCase)) { chosen.Add(day); break; }
                }
            }
            return string.Join(",", chosen.ToArray());
        }

        /// <summary>The shape checks of the engine's Folders setting (MoveBak.ps1); the engine also checks the token names.</summary>
        public static string CheckFolders(string text)
        {
            foreach (string raw in text.Split(';'))
            {
                string entry = raw.Trim();
                if (entry.Length == 0) { continue; }
                if (entry.StartsWith("\\\\", StringComparison.Ordinal)) { return entry + ": network paths are not allowed."; }
                if (entry.IndexOfAny(new[] { '*', '?', '/', '"', '<', '>', '|' }) >= 0) { return entry + ": wildcards, forward slashes and quotes are not allowed."; }
                if (DotDot.IsMatch(entry)) { return entry + ": .. is not allowed."; }
                if (TokenFolder.IsMatch(entry))
                {
                    if (entry.IndexOf(':') >= 0) { return entry + ": a colon is allowed only after a drive letter."; }
                }
                else if (DriveFolder.IsMatch(entry))
                {
                    if (entry.IndexOf(':', 2) >= 0) { return entry + ": a colon is allowed only after a drive letter."; }
                }
                else
                {
                    return entry + ": start with {UserProfile}, {LocalAppData} or {AppData}, or give a drive path such as D:\\CAD\\Backups.";
                }
            }
            return null;
        }

        /// <summary>Whether two values are the same setting value (so an edit back to it is no edit).</summary>
        public static bool SameValue(EditableSetting setting, string a, string b)
        {
            string na;
            string nb;
            bool va = Check(setting, a, out na) == null;
            bool vb = Check(setting, b, out nb) == null;
            if (va && vb) { return string.Equals(na, nb, StringComparison.Ordinal); }
            return string.Equals(a ?? string.Empty, b ?? string.Empty, StringComparison.Ordinal);
        }
    }
}
