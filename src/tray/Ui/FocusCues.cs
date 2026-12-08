using System;
using System.Windows.Forms;

namespace DeadLoad.Tray.Ui
{
    /// <summary>
    /// Focus rings for keyboard focus only, as Windows draws them for its own controls: shown once
    /// Tab or an arrow key moves the focus, hidden again by a mouse, pen or touch press (a click
    /// focuses a row without a ring). Always shown when the user turned on "Underline access keys"
    /// (the system's keyboard cues setting). Every custom input asks <see cref="Show"/> before it
    /// draws its ring; the standard controls of the high contrast path follow the same state
    /// through WM_CHANGEUISTATE.
    /// </summary>
    internal sealed class FocusCues : IMessageFilter
    {
        private const int WM_KEYDOWN = 0x0100;
        private const int WM_SYSKEYDOWN = 0x0104;
        private const int WM_LBUTTONDOWN = 0x0201;
        private const int WM_RBUTTONDOWN = 0x0204;
        private const int WM_MBUTTONDOWN = 0x0207;
        private const int WM_XBUTTONDOWN = 0x020B;
        private const int WM_NCLBUTTONDOWN = 0x00A1;
        private const int WM_NCRBUTTONDOWN = 0x00A4;
        private const int WM_POINTERDOWN = 0x0246;

        private static readonly FocusCues Filter = new FocusCues();
        private static bool installed;
        private static bool keyboard;

        private FocusCues()
        {
        }

        /// <summary>Starts following the input on this (the UI) thread; once per process.</summary>
        public static void Install()
        {
            if (installed) { return; }
            installed = true;
            Application.AddMessageFilter(Filter);
        }

        /// <summary>True while focus rings are drawn: after keyboard navigation, or always by the system setting.</summary>
        public static bool Visible
        {
            get { return keyboard || SystemInformation.MenuAccessKeysUnderlined; }
        }

        /// <summary>
        /// The last input was keyboard navigation. Set by the input itself; the render harness sets
        /// it to capture a keyboard-focused control.
        /// </summary>
        public static bool Keyboard
        {
            get { return keyboard; }
            set { Set(value); }
        }

        /// <summary>Whether a control that has the focus draws its ring now.</summary>
        public static bool Show(Control control)
        {
            return control.Focused && Visible;
        }

        /// <summary>
        /// Sends the current state to a window's standard controls (the high contrast buttons and
        /// list views draw their own focus rectangle); access keys are always underlined.
        /// </summary>
        public static void Apply(Control window)
        {
            if (window == null || !window.IsHandleCreated) { return; }
            int focus = (Visible ? NativeMethods.UIS_CLEAR : NativeMethods.UIS_SET) | (NativeMethods.UISF_HIDEFOCUS << 16);
            NativeMethods.SendMessage(window.Handle, NativeMethods.WM_CHANGEUISTATE, (IntPtr)focus, IntPtr.Zero);
            int accel = NativeMethods.UIS_CLEAR | (NativeMethods.UISF_HIDEACCEL << 16);
            NativeMethods.SendMessage(window.Handle, NativeMethods.WM_CHANGEUISTATE, (IntPtr)accel, IntPtr.Zero);
        }

        public bool PreFilterMessage(ref Message m)
        {
            switch (m.Msg)
            {
                case WM_KEYDOWN:
                case WM_SYSKEYDOWN:
                    Keys key = (Keys)((int)(long)m.WParam) & Keys.KeyCode;
                    if (key == Keys.Tab || key == Keys.Up || key == Keys.Down || key == Keys.Left || key == Keys.Right)
                    {
                        Set(true);
                    }
                    break;
                case WM_LBUTTONDOWN:
                case WM_RBUTTONDOWN:
                case WM_MBUTTONDOWN:
                case WM_XBUTTONDOWN:
                case WM_NCLBUTTONDOWN:
                case WM_NCRBUTTONDOWN:
                case WM_POINTERDOWN:
                    Set(false);
                    break;
            }
            // Only watches: every message goes on to its window.
            return false;
        }

        private static void Set(bool value)
        {
            if (keyboard == value) { return; }
            keyboard = value;
            // The focused control (and the frame around a text box or list) repaints its ring now;
            // a control that gains the focus next repaints on its own.
            Control focused = Control.FromChildHandle(NativeMethods.GetFocus());
            if (focused == null) { return; }
            Apply(focused.FindForm());
            focused.Invalidate();
            if (focused.Parent != null) { focused.Parent.Invalidate(); }
        }
    }
}
