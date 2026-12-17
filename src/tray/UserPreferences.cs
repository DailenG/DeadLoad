using System;
using System.Diagnostics;
using Microsoft.Win32;

namespace DeadLoad.Tray
{
    /// <summary>
    /// The signed-in user's own tray choices in HKCU\SOFTWARE\DeadLoad\Tray (ARCHITECTURE D30):
    /// read and written by the tray only, never by the engine, never machine-wide.
    /// </summary>
    internal static class UserPreferences
    {
        internal const string Key = @"SOFTWARE\DeadLoad\Tray";
        private const string FirstRunDismissedName = "FirstRunDismissed";

        /// <summary>The user closed the DeadLoad window's first-run card.</summary>
        public static bool FirstRunDismissed
        {
            get
            {
                try
                {
                    using (RegistryKey key = Registry.CurrentUser.OpenSubKey(Key, false))
                    {
                        object value = key == null ? null : key.GetValue(FirstRunDismissedName);
                        return value is int && (int)value == 1;
                    }
                }
                catch (Exception)
                {
                    // Unreadable: show the card again; it costs the user one click.
                    return false;
                }
            }
        }

        public static void DismissFirstRun()
        {
            try
            {
                using (RegistryKey key = Registry.CurrentUser.CreateSubKey(Key))
                {
                    key.SetValue(FirstRunDismissedName, 1, RegistryValueKind.DWord);
                }
            }
            catch (Exception)
            {
                // Not saved: the card comes back next time, which is harmless.
            }
        }
    }

    /// <summary>
    /// Help and feedback destinations (the tray menu and the About page). Only pages that exist
    /// today; each opens in the browser on the user's click, never in the background (no network
    /// call of DeadLoad's own).
    /// </summary>
    internal static class HelpLinks
    {
        public const string Repository = "https://github.com/DailenG/DeadLoad";
        public const string ReportProblem = Repository + "/issues/new?template=bug-report.yml";
        public const string SuggestFeature = Repository + "/issues/new?template=feature-request.yml";
        public const string AskQuestion = Repository + "/issues/new?template=question.yml";
        public const string SecurityIssue = Repository + "/security/policy";
        public const string Website = "https://daileng.github.io/DeadLoad/";
        public const string ReleaseNotes = Repository + "/releases";

        /// <summary>Menu and link text, destination, and what the page is for.</summary>
        public static readonly string[][] All =
        {
            new[] { "Report a problem", ReportProblem, "Opens the bug report form on GitHub." },
            new[] { "Suggest a feature", SuggestFeature, "Opens the feature request form on GitHub." },
            new[] { "Ask a question", AskQuestion, "Opens the question form on GitHub." },
            new[] { "Report a security issue", SecurityIssue, "How to report a vulnerability privately; never in a public issue." },
            new[] { "DeadLoad website", Website, "Features, the safety model and install steps." },
            new[] { "Release notes", ReleaseNotes, "What changed in each release." },
        };

        public static void Open(string url)
        {
            try
            {
                Process.Start(new ProcessStartInfo(url) { UseShellExecute = true });
            }
            catch (Exception)
            {
                // No browser registered: the address is shown in the window to copy.
            }
        }
    }
}
