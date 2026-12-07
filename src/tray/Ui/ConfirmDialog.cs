using System;
using System.Drawing;
using System.Windows.Forms;

namespace DeadLoad.Tray.Ui
{
    /// <summary>
    /// A confirmation (design system section 9): heading, body, an optional quote, and the confirm
    /// and Cancel buttons. Cancel has the focus and is the Escape key; there is no AcceptButton, so
    /// Enter confirms only when the confirm button itself has the focus.
    /// </summary>
    internal class ConfirmDialog : Form
    {
        public ConfirmDialog(string heading, string body, string quote, string note, string confirmText)
        {
            Palette p = ThemeManager.Palette;
            Text = heading;
            AutoScaleMode = AutoScaleMode.None;
            FormBorderStyle = FormBorderStyle.FixedDialog;
            MaximizeBox = false;
            MinimizeBox = false;
            ShowInTaskbar = false;
            ShowIcon = false;
            StartPosition = FormStartPosition.CenterParent;
            KeyPreview = true;
            BackColor = p.Card;

            Body = body;
            var root = new StackPanel
            {
                Padding = new Padding(ThemeManager.S(24), ThemeManager.S(20), ThemeManager.S(24), ThemeManager.S(20)),
                Spacing = ThemeManager.S(12),
                BackColor = p.Card,
            };
            root.Controls.Add(new TextBlock(heading, ThemeManager.Semibold(FontRole.Display, ThemeTokens.FontSizeAppTitlePx), p.Heading, true));
            Font text = ThemeManager.Font(FontRole.Text, ThemeTokens.FontSizeAppBodyPx);
            if (!string.IsNullOrEmpty(body)) { root.Controls.Add(new TextBlock(body, text, p.TextPrimary, true)); }
            if (!string.IsNullOrEmpty(quote)) { root.Controls.Add(new QuoteBlock(quote)); }
            if (!string.IsNullOrEmpty(note)) { root.Controls.Add(new TextBlock(note, text, p.TextPrimary, true)); }
            var bar = new ButtonBar(true) { Margin = new Padding(0, ThemeManager.S(8), 0, 0) };
            ConfirmButton = bar.Add(new ThemedButton(confirmText, ButtonKind.Primary, true));
            CancelButtonControl = bar.Add(new ThemedButton("Cancel", ButtonKind.Secondary, true));
            CancelButtonControl.TabIndex = 0;
            ConfirmButton.TabIndex = 1;
            ConfirmButton.DialogResult = DialogResult.OK;
            CancelButtonControl.DialogResult = DialogResult.Cancel;
            root.Controls.Add(bar);
            Surfaces.Apply(root);

            int width = ThemeManager.S(480);
            int height = root.GetPreferredSize(new Size(width, 0)).Height;
            ClientSize = new Size(width, height);
            root.Dock = DockStyle.Fill;
            Controls.Add(root);

            CancelButton = CancelButtonControl;
            ActiveControl = CancelButtonControl;
            AccessibleName = heading;
            AccessibleDescription = string.Join(" ", new[] { body ?? string.Empty, quote ?? string.Empty, note ?? string.Empty }).Trim();
        }

        public string Body { get; private set; }

        public ThemedButton ConfirmButton { get; private set; }

        public ThemedButton CancelButtonControl { get; private set; }

        protected override void OnHandleCreated(EventArgs e)
        {
            base.OnHandleCreated(e);
            NativeMethods.SetDarkTitleBar(Handle, ThemeManager.Palette.IsDark);
            NativeMethods.ShowFocusCues(this);
        }

        protected override void OnShown(EventArgs e)
        {
            base.OnShown(e);
            CancelButtonControl.Focus();
        }
    }

    /// <summary>Quoted text (a category's own description): a bar at the left, the text beside it.</summary>
    internal sealed class QuoteBlock : Control
    {
        private readonly Font font = ThemeManager.Font(FontRole.Text, ThemeTokens.FontSizeAppBodyPx);

        public QuoteBlock(string text)
        {
            SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw | ControlStyles.SupportsTransparentBackColor, true);
            SetStyle(ControlStyles.Selectable, false);
            TabStop = false;
            Text = text ?? string.Empty;
            AccessibleRole = AccessibleRole.StaticText;
            AccessibleName = Text;
            Margin = Padding.Empty;
        }

        private int TextLeft { get { return ThemeManager.S(3 + 12); } }

        public override Size GetPreferredSize(Size proposedSize)
        {
            int width = proposedSize.Width > 0 ? proposedSize.Width : ThemeManager.S(400);
            return new Size(width, Draw.MeasureWrapped(Text, font, Math.Max(1, width - TextLeft)).Height + ThemeManager.S(4));
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Palette p = ThemeManager.Palette;
            e.Graphics.Clear(BackColor);
            using (var brush = new SolidBrush(p.IsHighContrast ? p.TextPrimary : p.ControlBorder))
            {
                e.Graphics.FillRectangle(brush, 0, 0, ThemeManager.S(3), Height);
            }
            TextRenderer.DrawText(e.Graphics, Text, font, new Rectangle(TextLeft, ThemeManager.S(2), Math.Max(1, Width - TextLeft), Height), p.TextPrimary, BackColor, Draw.Wrapped);
        }
    }
}
