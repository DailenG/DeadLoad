using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;
using DeadLoad.Tray.Ui;

namespace DeadLoad.Tray
{
    /// <summary>
    /// The Settings page's Save: one elevated run of Invoke-DeadLoadUserAction.ps1 -Action
    /// ApplySettings (ENGINE-UI-CONTRACT.md section 11). The only place the tray elevates.
    /// </summary>
    /// <remarks>
    /// The changes travel on the command line (base64 JSON), never in a file the user can write:
    /// with over-the-shoulder elevation the administrator approves this exact command line, and a
    /// standard user could otherwise change a file between the approval and the elevated read.
    /// The outcome comes back in a file in %ProgramData%\DeadLoad\settings: the elevated account
    /// (the signed-in user or another administrator) can write there and every user can read, but
    /// a standard user cannot plant a link there that would redirect the elevated write.
    /// </remarks>
    internal static class SettingsSaver
    {
        private const int ErrorCancelled = 1223;
        private const uint SeeMaskNoCloseProcess = 0x00000040;
        private const uint SeeMaskNoAsync = 0x00000100;
        private const uint SeeMaskFlagNoUi = 0x00000400;
        private const int SwHide = 0;
        private const uint WaitObject0 = 0;
        // Generous: a schedule change re-registers three tasks; an elevated process cannot be
        // killed from here anyway, so the wait only bounds how long the window shows progress.
        private static readonly TimeSpan Timeout = TimeSpan.FromMinutes(10);

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct ShellExecuteInfo
        {
            public int Size;
            public uint Mask;
            public IntPtr Window;
            [MarshalAs(UnmanagedType.LPWStr)] public string Verb;
            [MarshalAs(UnmanagedType.LPWStr)] public string File;
            [MarshalAs(UnmanagedType.LPWStr)] public string Parameters;
            [MarshalAs(UnmanagedType.LPWStr)] public string Directory;
            public int Show;
            public IntPtr InstApp;
            public IntPtr IdList;
            [MarshalAs(UnmanagedType.LPWStr)] public string Class;
            public IntPtr ClassKey;
            public uint HotKey;
            public IntPtr IconOrMonitor;
            public IntPtr Process;
        }

        [DllImport("shell32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool ShellExecuteEx(ref ShellExecuteInfo info);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern uint WaitForSingleObject(IntPtr handle, uint milliseconds);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GetExitCodeProcess(IntPtr process, out uint exitCode);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool CloseHandle(IntPtr handle);

        /// <summary>The folder the elevated action writes its outcome to.</summary>
        public static string ResultFolder
        {
            get { return Path.Combine(Path.GetDirectoryName(TrayPaths.LastRunReport), "settings"); }
        }

        /// <summary>
        /// Runs the save on its own STA thread (ShellExecuteEx with "runas" blocks until the
        /// approval prompt is answered), with the window as the prompt's owner.
        /// </summary>
        public static Task<ApplySettingsResult> ApplyAsync(IList<SettingChange> changes, IntPtr owner)
        {
            var completion = new TaskCompletionSource<ApplySettingsResult>();
            var thread = new Thread(() =>
            {
                try { completion.SetResult(Apply(changes, owner)); }
                catch (Exception ex) { completion.SetResult(ApplySettingsResult.Failed("The settings could not be saved: " + ex.Message)); }
            });
            thread.IsBackground = true;
            thread.SetApartmentState(ApartmentState.STA);
            thread.Start();
            return completion.Task;
        }

        private static ApplySettingsResult Apply(IList<SettingChange> changes, IntPtr owner)
        {
            string script = TrayPaths.UserActionScript;
            if (!File.Exists(script)) { return ApplySettingsResult.Failed("DeadLoad is not fully installed: " + script + " is missing."); }
            string data = Path.GetDirectoryName(TrayPaths.LastRunReport);
            if (!Directory.Exists(data)) { return ApplySettingsResult.Failed("DeadLoad is not fully installed: " + data + " is missing."); }
            string resultPath = Path.Combine(ResultFolder, "apply-" + Guid.NewGuid().ToString("N") + ".json");

            var info = new ShellExecuteInfo
            {
                Size = Marshal.SizeOf(typeof(ShellExecuteInfo)),
                Mask = SeeMaskNoCloseProcess | SeeMaskNoAsync | SeeMaskFlagNoUi,
                Window = owner,
                Verb = "runas",
                File = TrayPaths.WindowsPowerShell,
                Parameters = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File \"" + script +
                    "\" -Action ApplySettings -Changes " + SettingsPayload.Encode(changes) + " -OutputPath \"" + resultPath + "\"",
                Directory = TrayPaths.InstallRoot,
                Show = SwHide,
            };
            if (!ShellExecuteEx(ref info))
            {
                int error = Marshal.GetLastWin32Error();
                if (error == ErrorCancelled) { return ApplySettingsResult.Canceled(); }
                return ApplySettingsResult.Failed("Windows PowerShell could not be started as administrator (error " + error + ").");
            }
            if (info.Process == IntPtr.Zero) { return ApplySettingsResult.Failed("Windows PowerShell started, but its progress cannot be followed."); }

            uint exitCode;
            try
            {
                if (WaitForSingleObject(info.Process, (uint)Timeout.TotalMilliseconds) != WaitObject0)
                {
                    return ApplySettingsResult.Failed("The save did not finish within " + (int)Timeout.TotalMinutes + " minutes. Refresh later to see what was saved.");
                }
                if (!GetExitCodeProcess(info.Process, out exitCode)) { exitCode = unchecked((uint)-1); }
            }
            finally
            {
                CloseHandle(info.Process);
            }

            ApplySettingsResult result;
            try
            {
                result = File.Exists(resultPath)
                    ? ApplySettingsResult.Parse(Json.ReadShared(resultPath))
                    : ApplySettingsResult.Failed("The save returned no result (exit code " + (int)exitCode + ").");
            }
            catch (Exception ex)
            {
                result = ApplySettingsResult.Failed("The save result could not be read: " + ex.Message);
            }
            result.ExitCode = (int)exitCode;
            return result;
        }
    }
}
