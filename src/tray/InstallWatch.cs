using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
using Microsoft.Win32.SafeHandles;

namespace DeadLoad.Tray
{
    /// <summary>
    /// Tells the tray when DeadLoad is being uninstalled (ARCHITECTURE D43), so it leaves instead
    /// of staying in the notification area with nothing behind it. Two triggers: the uninstall
    /// sets this session's exit event, and the engine's module manifest is missing from the
    /// install folder at two checks at least <see cref="ConfirmAfter"/> apart (an upgrade swaps
    /// the engine folder with two renames, so one miss proves nothing). The second trigger is
    /// armed only when the engine was there when the tray started: a tray started from a build
    /// folder has no engine beside it and keeps running.
    /// C# 5 and no Windows Forms: the tests compile this file on both PowerShell hosts.
    /// </summary>
    public sealed class InstallWatch : IDisposable
    {
        /// <summary>
        /// The event the uninstall sets (Send-DLTrayExitRequest in DeadLoad.Install.psm1). Local\
        /// puts it in this session's namespace; the uninstall opens it as Session\&lt;id&gt;\.
        /// </summary>
        public const string ExitEventName = @"Local\DeadLoadTray.Exit";

        /// <summary>How long the engine must stay missing before the tray leaves.</summary>
        public static readonly TimeSpan ConfirmAfter = TimeSpan.FromSeconds(2);

        // The owner (the account the tray runs as) keeps full access; SYSTEM and Administrators
        // may set the event and wait on it (EVENT_MODIFY_STATE | SYNCHRONIZE), which is all an
        // uninstall needs. Other users get nothing, so they cannot close someone else's tray.
        private const string EventSecurity = "D:(A;;0x1F0003;;;OW)(A;;0x100002;;;SY)(A;;0x100002;;;BA)";

        private readonly string engineManifest;
        private readonly bool armed;
        private readonly NativeEvent exitSignal;
        private DateTime? missingSinceUtc;

        public InstallWatch(string installRoot, string eventName)
        {
            engineManifest = EngineManifest(installRoot);
            armed = File.Exists(engineManifest);
            exitSignal = NativeEvent.Create(eventName, EventSecurity);
        }

        /// <summary>The file whose absence means the engine is gone.</summary>
        public static string EngineManifest(string installRoot)
        {
            return Path.Combine(installRoot, "engine", "DeadLoad", "DeadLoad.psd1");
        }

        /// <summary>The engine was there at start, so its absence means an uninstall.</summary>
        public bool Armed
        {
            get { return armed; }
        }

        /// <summary>Set by the uninstall; null when the event could not be created.</summary>
        public WaitHandle ExitSignal
        {
            get { return exitSignal; }
        }

        public bool ExitRequested
        {
            get { return exitSignal != null && exitSignal.WaitOne(0); }
        }

        /// <summary>The last check found the engine missing; the next one decides.</summary>
        public bool Confirming
        {
            get { return missingSinceUtc.HasValue; }
        }

        /// <summary>
        /// True once the engine has been missing at two checks at least ConfirmAfter apart. A
        /// check that finds it again starts over.
        /// </summary>
        public bool InstallGone(DateTime nowUtc)
        {
            if (!armed || File.Exists(engineManifest))
            {
                missingSinceUtc = null;
                return false;
            }
            if (!missingSinceUtc.HasValue)
            {
                missingSinceUtc = nowUtc;
                return false;
            }
            return nowUtc - missingSinceUtc.Value >= ConfirmAfter;
        }

        public void Dispose()
        {
            if (exitSignal != null) { exitSignal.Dispose(); }
        }

        /// <summary>
        /// A manual-reset event created with an explicit DACL. EventWaitHandle cannot take one on
        /// every runtime the tests use, so it is created natively and wrapped.
        /// </summary>
        private sealed class NativeEvent : WaitHandle
        {
            private NativeEvent(SafeWaitHandle handle)
            {
                SafeWaitHandle = handle;
            }

            public static NativeEvent Create(string name, string sddl)
            {
                IntPtr descriptor;
                uint size;
                if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl, 1, out descriptor, out size)) { return null; }
                try
                {
                    SecurityAttributes attributes = new SecurityAttributes();
                    attributes.Length = Marshal.SizeOf(typeof(SecurityAttributes));
                    attributes.Descriptor = descriptor;
                    SafeWaitHandle handle = CreateEventW(ref attributes, true, false, name);
                    if (handle.IsInvalid)
                    {
                        // Another process of a higher integrity made it first: no exit event,
                        // the engine check still applies.
                        handle.Dispose();
                        return null;
                    }
                    return new NativeEvent(handle);
                }
                finally
                {
                    LocalFree(descriptor);
                }
            }

            [StructLayout(LayoutKind.Sequential)]
            private struct SecurityAttributes
            {
                public int Length;
                public IntPtr Descriptor;
                public int InheritHandle;
            }

            [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
            private static extern bool ConvertStringSecurityDescriptorToSecurityDescriptorW(string sddl, uint revision, out IntPtr descriptor, out uint size);

            [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
            private static extern SafeWaitHandle CreateEventW(ref SecurityAttributes attributes, bool manualReset, bool initialState, string name);

            [DllImport("kernel32.dll")]
            private static extern IntPtr LocalFree(IntPtr memory);
        }
    }
}
