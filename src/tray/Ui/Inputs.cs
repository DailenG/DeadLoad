using System;
using System.Collections.Generic;
using System.Drawing;
using System.Windows.Forms;

namespace DeadLoad.Tray.Ui
{
    /// <summary>A small tone pill with an optional glyph (source, unsaved): text, never color alone.</summary>
    internal static class Pill
    {
        private static Font PillFont
        {
            get { return ThemeManager.Semibold(FontRole.Text, ThemeTokens.FontSizeAppCaptionPx); }
        }

        public static Size Measure(string text, Glyph glyph)
        {
            int left = glyph == Glyph.None ? ThemeManager.S(8) : ThemeManager.S(8 + 12 + 4);
            return new Size(left + Draw.Measure(text, PillFont).Width + ThemeManager.S(8), ThemeManager.S(22));
        }

        public static void Paint(Graphics g, Point location, string text, Tone tone, Glyph glyph)
        {
            Palette p = ThemeManager.Palette;
            var body = new Rectangle(location, Measure(text, glyph));
            Color back = p.ToneBack(tone);
            Color fore = p.ToneText(tone);
            Draw.Smooth(g);
            if (p.IsHighContrast) { Draw.FillRounded(g, body, ThemeManager.S(4), back, p.Border); }
            else { Draw.FillRounded(g, body, ThemeManager.S(4), back); }
            int left = ThemeManager.S(8);
            if (glyph != Glyph.None)
            {
                int icon = ThemeManager.S(12);
                Draw.Icon(g, glyph, new Rectangle(body.X + left, body.Y + ((body.Height - icon) / 2), icon, icon), fore);
                left = ThemeManager.S(8 + 12 + 4);
            }
            TextRenderer.DrawText(g, text, PillFont, new Rectangle(body.X + left, body.Y, body.Width - left, body.Height), fore, back, Draw.SingleLine | TextFormatFlags.VerticalCenter);
        }
    }

    /// <summary>Where a setting's value comes from, as the editor labels it: Group Policy, Local or Default.</summary>
    internal static class SourceBadge
    {
        public static bool IsPolicy(string source)
        {
            return string.Equals(source, "Policy", StringComparison.OrdinalIgnoreCase) || string.Equals(source, "UserPolicy", StringComparison.OrdinalIgnoreCase);
        }

        public static string Label(string source)
        {
            if (string.Equals(source, "Policy", StringComparison.OrdinalIgnoreCase)) { return "Group Policy"; }
            if (string.Equals(source, "UserPolicy", StringComparison.OrdinalIgnoreCase)) { return "Group Policy (user)"; }
            if (string.Equals(source, "Local", StringComparison.OrdinalIgnoreCase)) { return "Local"; }
            return "Default";
        }

        public static Glyph GlyphOf(string source)
        {
            return IsPolicy(source) ? Glyph.Lock : Glyph.None;
        }
    }

    /// <summary>
    /// The text of a field or row: title with its pills (risk, source, unsaved) on the first line
    /// (the pills wrap below a long title), the description, and an optional note line (why a
    /// field is locked). Shared by the field header, the toggle row and the choice row.
    /// </summary>
    internal sealed class LabelBlock
    {
        public string Title = string.Empty;
        public string Description;
        public string Note;
        public Glyph NoteGlyph = Glyph.None;
        public string Risk;
        public string Source;
        public bool Dirty;
        public bool Muted;

        public const string DirtyText = "Unsaved";

        private Font TitleFont { get { return ThemeManager.Semibold(FontRole.Text, ThemeTokens.FontSizeAppBodyPx); } }

        private Font BodyFont { get { return ThemeManager.Font(FontRole.Text, ThemeTokens.FontSizeAppCaptionPx); } }

        private int PillsWidth()
        {
            int gap = ThemeManager.S(6);
            int width = 0;
            if (!string.IsNullOrEmpty(Risk)) { width += RiskBadge.BadgeSize(Risk).Width + gap; }
            if (Source != null) { width += Pill.Measure(SourceBadge.Label(Source), SourceBadge.GlyphOf(Source)).Width + gap; }
            if (Dirty) { width += Pill.Measure(DirtyText, Glyph.None).Width + gap; }
            return width == 0 ? 0 : width - gap;
        }

        private bool HasPills { get { return !string.IsNullOrEmpty(Risk) || Source != null || Dirty; } }

        private bool PillsWrap(int width)
        {
            return HasPills && Draw.Measure(Title, TitleFont).Width + ThemeManager.S(10) + PillsWidth() > width;
        }

        /// <summary>Height of the first line: the title, or the pills when they are taller.</summary>
        public int TitleLineHeight
        {
            get { return Math.Max(TitleFont.Height, HasPills ? ThemeManager.S(22) : 0); }
        }

        public int Measure(int width)
        {
            width = Math.Max(1, width);
            int height = PillsWrap(width) ? TitleFont.Height + ThemeManager.S(4) + ThemeManager.S(22) : TitleLineHeight;
            if (!string.IsNullOrEmpty(Description)) { height += ThemeManager.S(2) + Draw.MeasureWrapped(Description, BodyFont, width).Height; }
            if (!string.IsNullOrEmpty(Note))
            {
                int iconRoom = NoteGlyph == Glyph.None ? 0 : ThemeManager.S(16);
                height += ThemeManager.S(4) + Math.Max(BodyFont.Height, Draw.MeasureWrapped(Note, BodyFont, Math.Max(1, width - iconRoom)).Height);
            }
            return height;
        }

        public void Paint(Graphics g, int x, int y, int width, Color back)
        {
            Palette p = ThemeManager.Palette;
            width = Math.Max(1, width);
            bool wrap = PillsWrap(width);
            int line = wrap ? TitleFont.Height : TitleLineHeight;
            int titleWidth = wrap ? width : Math.Min(width, Draw.Measure(Title, TitleFont).Width);
            Color titleColor = Muted ? p.TextSecondary : p.TextPrimary;
            TextRenderer.DrawText(g, Title, TitleFont, new Rectangle(x, y + ((line - TitleFont.Height) / 2), titleWidth, TitleFont.Height), titleColor, back, Draw.SingleLine);
            if (HasPills)
            {
                int px = wrap ? x : x + titleWidth + ThemeManager.S(10);
                int py = wrap ? y + TitleFont.Height + ThemeManager.S(4) : y + ((line - ThemeManager.S(22)) / 2);
                int gap = ThemeManager.S(6);
                if (!string.IsNullOrEmpty(Risk))
                {
                    RiskBadge.DrawBadge(g, new Point(px, py), Risk);
                    px += RiskBadge.BadgeSize(Risk).Width + gap;
                }
                if (Source != null)
                {
                    string text = SourceBadge.Label(Source);
                    Pill.Paint(g, new Point(px, py), text, Tone.Neutral, SourceBadge.GlyphOf(Source));
                    px += Pill.Measure(text, SourceBadge.GlyphOf(Source)).Width + gap;
                }
                if (Dirty) { Pill.Paint(g, new Point(px, py), DirtyText, Tone.Info, Glyph.None); }
                if (wrap) { line = TitleFont.Height + ThemeManager.S(4) + ThemeManager.S(22); }
            }
            y += line;
            if (!string.IsNullOrEmpty(Description))
            {
                y += ThemeManager.S(2);
                int h = Draw.MeasureWrapped(Description, BodyFont, width).Height;
                TextRenderer.DrawText(g, Description, BodyFont, new Rectangle(x, y, width, h), p.TextSecondary, back, Draw.Wrapped);
                y += h;
            }
            if (!string.IsNullOrEmpty(Note))
            {
                y += ThemeManager.S(4);
                int nx = x;
                if (NoteGlyph != Glyph.None)
                {
                    int icon = ThemeManager.S(12);
                    Draw.Icon(g, NoteGlyph, new Rectangle(nx, y + ((BodyFont.Height - icon) / 2), icon, icon), p.TextSecondary);
                    nx += ThemeManager.S(16);
                }
                int nw = Math.Max(1, width - (nx - x));
                int h = Math.Max(BodyFont.Height, Draw.MeasureWrapped(Note, BodyFont, nw).Height);
                TextRenderer.DrawText(g, Note, BodyFont, new Rectangle(nx, y, nw, h), p.TextSecondary, back, Draw.Wrapped);
            }
        }

        /// <summary>What a screen reader hears after the name: description, source, unsaved, note.</summary>
        public string AccessibleText()
        {
            var parts = new List<string>();
            if (!string.IsNullOrEmpty(Description)) { parts.Add(Description); }
            if (!string.IsNullOrEmpty(Risk)) { parts.Add("Risk: " + RiskBadge.Label(Risk) + "."); }
            if (Source != null) { parts.Add("Source: " + SourceBadge.Label(Source) + "."); }
            if (Dirty) { parts.Add("Unsaved change."); }
            if (!string.IsNullOrEmpty(Note)) { parts.Add(Note); }
            return string.Join(" ", parts.ToArray());
        }
    }

    /// <summary>The label of an input field: a LabelBlock as a static control.</summary>
    internal sealed class FieldHeader : Control
    {
        public FieldHeader(LabelBlock label)
        {
            SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw | ControlStyles.SupportsTransparentBackColor, true);
            SetStyle(ControlStyles.Selectable, false);
            TabStop = false;
            Label = label;
            AccessibleRole = AccessibleRole.StaticText;
            AccessibleName = label.Title;
            Margin = Padding.Empty;
        }

        public LabelBlock Label { get; private set; }

        public override Size GetPreferredSize(Size proposedSize)
        {
            int width = proposedSize.Width > 0 ? proposedSize.Width : ThemeManager.S(400);
            return new Size(width, Label.Measure(width));
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            e.Graphics.Clear(BackColor);
            Label.Paint(e.Graphics, 0, 0, Width, BackColor);
        }
    }

    /// <summary>A field's validation message: error glyph and text in the danger tone.</summary>
    internal sealed class InlineMessage : Control
    {
        private readonly Font font = ThemeManager.Font(FontRole.Text, ThemeTokens.FontSizeAppCaptionPx);

        public InlineMessage(string text)
        {
            SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw | ControlStyles.SupportsTransparentBackColor, true);
            SetStyle(ControlStyles.Selectable, false);
            TabStop = false;
            Text = text ?? string.Empty;
            AccessibleRole = AccessibleRole.Alert;
            Margin = Padding.Empty;
        }

        protected override void OnTextChanged(EventArgs e)
        {
            base.OnTextChanged(e);
            AccessibleName = Text;
            Invalidate();
        }

        private int TextLeft { get { return ThemeManager.S(16); } }

        public override Size GetPreferredSize(Size proposedSize)
        {
            int width = proposedSize.Width > 0 ? proposedSize.Width : ThemeManager.S(400);
            return new Size(width, Math.Max(font.Height, Draw.MeasureWrapped(Text, font, Math.Max(1, width - TextLeft)).Height));
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Palette p = ThemeManager.Palette;
            Graphics g = e.Graphics;
            g.Clear(BackColor);
            Color color = p.ToneText(Tone.Danger);
            int icon = ThemeManager.S(12);
            Draw.Icon(g, Glyph.Error, new Rectangle(0, (font.Height - icon) / 2, icon, icon), color);
            TextRenderer.DrawText(g, Text, font, new Rectangle(TextLeft, 0, Math.Max(1, Width - TextLeft), Height), color, BackColor, Draw.Wrapped);
        }
    }

    /// <summary>
    /// One input field (header, editor, message) that reaches out by the focus ring's room on
    /// every side, so the inputs inside can draw their ring and still line up with the card text.
    /// </summary>
    internal sealed class FieldPanel : StackPanel, IBleed
    {
        public FieldPanel()
        {
            int inset = Draw.FocusInset;
            Padding = new Padding(inset);
            Spacing = ThemeManager.S(6);
            Margin = Padding.Empty;
        }

        public int Bleed { get { return Draw.FocusInset; } }
    }

    /// <summary>Two fields side by side (each half the width), stacked when the card is narrow.</summary>
    internal sealed class PairPanel : Control, IBleed
    {
        private readonly Control left;
        private readonly Control right;

        public PairPanel(Control left, Control right)
        {
            SetStyle(ControlStyles.Selectable, false);
            TabStop = false;
            Margin = Padding.Empty;
            this.left = left;
            this.right = right;
            Controls.Add(left);
            Controls.Add(right);
        }

        public int Bleed { get { return Draw.FocusInset; } }

        private int Gap { get { return ThemeManager.S(24); } }

        private bool Stacked(int inner)
        {
            return inner < ThemeManager.S(440);
        }

        public override Size GetPreferredSize(Size proposedSize)
        {
            int width = proposedSize.Width > 0 ? proposedSize.Width : ThemeManager.S(600);
            Rectangle a;
            Rectangle b;
            Arrange(width, out a, out b);
            return new Size(width, Math.Max(a.Bottom, b.Bottom));
        }

        private void Arrange(int width, out Rectangle a, out Rectangle b)
        {
            int bleed = Bleed;
            int inner = Math.Max(0, width - (bleed * 2));
            if (Stacked(inner))
            {
                int ha = StackPanel.PreferredHeight(left, width);
                a = new Rectangle(0, 0, width, ha);
                b = new Rectangle(0, ha - (bleed * 2) + ThemeManager.S(12), width, StackPanel.PreferredHeight(right, width));
                return;
            }
            int column = (inner - Gap) / 2;
            a = new Rectangle(0, 0, column + (bleed * 2), StackPanel.PreferredHeight(left, column + (bleed * 2)));
            b = new Rectangle(column + Gap, 0, column + (bleed * 2), StackPanel.PreferredHeight(right, column + (bleed * 2)));
        }

        protected override void OnLayout(LayoutEventArgs levent)
        {
            Rectangle a;
            Rectangle b;
            Arrange(Width, out a, out b);
            left.Bounds = a;
            right.Bounds = b;
            left.PerformLayout();
            right.PerformLayout();
        }
    }

    /// <summary>
    /// An on/off setting: switch, title with its pills, description, note. One tab stop; Space or
    /// a click toggles it. A locked row (set by Group Policy, or not changeable here) shows its
    /// state and why, and does not change.
    /// </summary>
    internal sealed class ToggleRow : Control, IBleed
    {
        private const int SwitchWidth = 40;
        private const int SwitchHeight = 20;
        private const int Gap = 12;
        private const int PadY = 6;
        private bool isOn;

        public ToggleRow(LabelBlock label, bool on, bool locked)
        {
            SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw | ControlStyles.Selectable | ControlStyles.StandardClick | ControlStyles.SupportsTransparentBackColor, true);
            Label = label;
            isOn = on;
            Locked = locked;
            TabStop = true;
            Margin = Padding.Empty;
            AccessibleName = label.Title;
            AccessibleRole = AccessibleRole.CheckButton;
        }

        public LabelBlock Label { get; private set; }

        public bool Locked { get; private set; }

        /// <summary>Asked before the switch turns to the given state; false keeps it as it is (a confirmation).</summary>
        public Func<bool, bool> Confirm { get; set; }

        public event EventHandler CheckedChanged;

        public bool Checked { get { return isOn; } }

        public int Bleed { get { return Draw.FocusInset; } }

        public void Toggle()
        {
            if (Locked) { return; }
            bool next = !isOn;
            if (Confirm != null && !Confirm(next)) { return; }
            isOn = next;
            Invalidate();
            AccessibilityNotifyClients(AccessibleEvents.StateChange, -1);
            if (CheckedChanged != null) { CheckedChanged(this, EventArgs.Empty); }
        }

        /// <summary>Repaints after the label changed (the unsaved pill).</summary>
        public void Refresh(bool dirty)
        {
            Label.Dirty = dirty;
            Invalidate();
        }

        private int TextLeft { get { return Bleed + ThemeManager.S(SwitchWidth + Gap); } }

        public override Size GetPreferredSize(Size proposedSize)
        {
            int width = proposedSize.Width > 0 ? proposedSize.Width : ThemeManager.S(480);
            int text = Label.Measure(Math.Max(1, width - TextLeft - Bleed));
            return new Size(width, Math.Max(ThemeManager.S(SwitchHeight), text) + ThemeManager.S(PadY * 2) + (Bleed * 2));
        }

        protected override bool IsInputKey(Keys keyData)
        {
            if ((keyData & Keys.KeyCode) == Keys.Space && (keyData & (Keys.Alt | Keys.Control)) == 0) { return true; }
            return base.IsInputKey(keyData);
        }

        protected override void OnKeyDown(KeyEventArgs e)
        {
            if (e.KeyCode == Keys.Space) { Toggle(); e.Handled = true; }
            base.OnKeyDown(e);
        }

        protected override void OnMouseDown(MouseEventArgs e)
        {
            Focus();
            base.OnMouseDown(e);
        }

        protected override void OnMouseClick(MouseEventArgs e)
        {
            base.OnMouseClick(e);
            if (e.Button == MouseButtons.Left) { Toggle(); }
        }

        protected override void OnGotFocus(EventArgs e) { Invalidate(); base.OnGotFocus(e); }
        protected override void OnLostFocus(EventArgs e) { Invalidate(); base.OnLostFocus(e); }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.Clear(BackColor);
            int top = Bleed + ThemeManager.S(PadY);
            var track = new Rectangle(Bleed, top + Math.Max(0, (Label.TitleLineHeight - ThemeManager.S(SwitchHeight)) / 2), ThemeManager.S(SwitchWidth), ThemeManager.S(SwitchHeight));
            PaintSwitch(g, track, isOn, Locked);
            Label.Paint(g, TextLeft, top, Math.Max(1, Width - TextLeft - Bleed), BackColor);
            if (Focused)
            {
                Draw.Smooth(g);
                Draw.FocusRing(g, new Rectangle(Bleed, Bleed, Width - (Bleed * 2), Height - (Bleed * 2)), ThemeManager.S(ThemeTokens.RadiusControl));
            }
        }

        /// <summary>The switch: the thumb sits right when on, left when off (position, not color alone).</summary>
        public static void PaintSwitch(Graphics g, Rectangle track, bool on, bool locked)
        {
            Palette p = ThemeManager.Palette;
            Draw.Smooth(g);
            int radius = track.Height / 2;
            Color fill;
            Color border;
            Color thumb;
            if (locked)
            {
                fill = p.DisabledBack;
                border = p.DisabledText;
                thumb = p.DisabledText;
            }
            else if (on)
            {
                fill = p.Accent;
                border = p.Accent;
                thumb = p.OnAccent;
            }
            else
            {
                fill = p.Card;
                border = p.CheckBorder;
                thumb = p.IsHighContrast ? p.TextPrimary : p.TextSecondary;
            }
            Draw.FillRounded(g, track, radius, fill, border);
            int size = ThemeManager.S(12);
            int margin = (track.Height - size) / 2;
            int x = on ? track.Right - margin - size : track.X + margin;
            using (var brush = new SolidBrush(thumb))
            {
                g.FillEllipse(brush, x, track.Y + margin, size, size);
            }
        }

        protected override AccessibleObject CreateAccessibilityInstance()
        {
            return new ToggleAccessible(this);
        }

        private sealed class ToggleAccessible : ControlAccessibleObject
        {
            private readonly ToggleRow row;

            public ToggleAccessible(ToggleRow row) : base(row)
            {
                this.row = row;
            }

            public override AccessibleRole Role { get { return AccessibleRole.CheckButton; } }

            public override string Name { get { return row.Label.Title; } set { } }

            public override string Value { get { return row.isOn ? "On" : "Off"; } set { } }

            public override string Description { get { return row.Label.AccessibleText(); } }

            public override AccessibleStates State
            {
                get
                {
                    AccessibleStates state = AccessibleStates.Focusable;
                    if (row.Focused) { state |= AccessibleStates.Focused; }
                    if (row.isOn) { state |= AccessibleStates.Checked; }
                    if (row.Locked) { state |= AccessibleStates.ReadOnly; }
                    return state;
                }
            }

            public override string DefaultAction
            {
                get { return row.Locked ? string.Empty : (row.isOn ? "Turn off" : "Turn on"); }
            }

            public override void DoDefaultAction()
            {
                row.Toggle();
            }
        }
    }

    /// <summary>
    /// One option of a choice (radio) group. The group is one tab stop: the selected option takes
    /// the focus, Up and Down (or Left and Right) move to the next available option and select it.
    /// An unavailable option shows why in its note and is skipped.
    /// </summary>
    internal sealed class ChoiceRow : Control, IBleed
    {
        private const int Circle = 18;
        private const int Gap = 12;
        private const int PadY = 6;
        private bool selected;

        public ChoiceRow(LabelBlock label, bool selected, bool available)
        {
            SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw | ControlStyles.Selectable | ControlStyles.StandardClick | ControlStyles.SupportsTransparentBackColor, true);
            Label = label;
            this.selected = selected;
            Available = available;
            label.Muted = !available;
            TabStop = selected;
            Margin = Padding.Empty;
            AccessibleName = label.Title;
            AccessibleRole = AccessibleRole.RadioButton;
        }

        public LabelBlock Label { get; private set; }

        public bool Available { get; private set; }

        public bool Selected { get { return selected; } }

        public int Bleed { get { return Draw.FocusInset; } }

        /// <summary>Raised when the user selects this option.</summary>
        public event EventHandler Chosen;

        public void Choose()
        {
            if (!Available || selected) { return; }
            foreach (ChoiceRow sibling in Siblings())
            {
                if (sibling != this && sibling.selected)
                {
                    sibling.selected = false;
                    sibling.TabStop = false;
                    sibling.Invalidate();
                    sibling.AccessibilityNotifyClients(AccessibleEvents.StateChange, -1);
                }
            }
            selected = true;
            TabStop = true;
            Invalidate();
            AccessibilityNotifyClients(AccessibleEvents.StateChange, -1);
            if (Chosen != null) { Chosen(this, EventArgs.Empty); }
        }

        private List<ChoiceRow> Siblings()
        {
            var list = new List<ChoiceRow>();
            if (Parent == null) { list.Add(this); return list; }
            foreach (Control c in Parent.Controls)
            {
                var row = c as ChoiceRow;
                if (row != null) { list.Add(row); }
            }
            return list;
        }

        private void Step(bool forward)
        {
            List<ChoiceRow> rows = Siblings();
            int index = rows.IndexOf(this);
            int step = forward ? 1 : -1;
            for (int i = index + step; i >= 0 && i < rows.Count; i += step)
            {
                if (!rows[i].Available) { continue; }
                rows[i].Focus();
                rows[i].Choose();
                return;
            }
        }

        private int TextLeft { get { return Bleed + ThemeManager.S(Circle + Gap); } }

        public override Size GetPreferredSize(Size proposedSize)
        {
            int width = proposedSize.Width > 0 ? proposedSize.Width : ThemeManager.S(480);
            int text = Label.Measure(Math.Max(1, width - TextLeft - Bleed));
            return new Size(width, Math.Max(ThemeManager.S(Circle), text) + ThemeManager.S(PadY * 2) + (Bleed * 2));
        }

        protected override bool IsInputKey(Keys keyData)
        {
            switch (keyData & Keys.KeyCode)
            {
                case Keys.Up:
                case Keys.Down:
                case Keys.Left:
                case Keys.Right:
                case Keys.Space:
                    return (keyData & (Keys.Alt | Keys.Control)) == 0;
            }
            return base.IsInputKey(keyData);
        }

        protected override void OnKeyDown(KeyEventArgs e)
        {
            switch (e.KeyCode)
            {
                case Keys.Space: Choose(); e.Handled = true; break;
                case Keys.Up:
                case Keys.Left: Step(false); e.Handled = true; break;
                case Keys.Down:
                case Keys.Right: Step(true); e.Handled = true; break;
            }
            base.OnKeyDown(e);
        }

        protected override void OnMouseDown(MouseEventArgs e)
        {
            if (Available) { Focus(); }
            base.OnMouseDown(e);
        }

        protected override void OnMouseClick(MouseEventArgs e)
        {
            base.OnMouseClick(e);
            if (e.Button == MouseButtons.Left) { Choose(); }
        }

        protected override void OnGotFocus(EventArgs e) { Invalidate(); base.OnGotFocus(e); }
        protected override void OnLostFocus(EventArgs e) { Invalidate(); base.OnLostFocus(e); }

        protected override void OnPaint(PaintEventArgs e)
        {
            Palette p = ThemeManager.Palette;
            Graphics g = e.Graphics;
            g.Clear(BackColor);
            Draw.Smooth(g);
            int top = Bleed + ThemeManager.S(PadY);
            int size = ThemeManager.S(Circle);
            var circle = new Rectangle(Bleed, top + Math.Max(0, (Label.TitleLineHeight - size) / 2), size, size);
            Color ring = !Available ? p.DisabledText : (selected ? p.Accent : p.CheckBorder);
            using (var fill = new SolidBrush(Available ? p.Card : p.DisabledBack))
            using (var pen = new Pen(ring, Math.Max(1f, ThemeManager.SF(1.5f))))
            {
                g.FillEllipse(fill, circle.X + 0.5f, circle.Y + 0.5f, circle.Width - 1f, circle.Height - 1f);
                g.DrawEllipse(pen, circle.X + 0.75f, circle.Y + 0.75f, circle.Width - 1.5f, circle.Height - 1.5f);
            }
            if (selected)
            {
                int dot = ThemeManager.S(8);
                using (var brush = new SolidBrush(Available ? p.Accent : p.DisabledText))
                {
                    g.FillEllipse(brush, circle.X + ((size - dot) / 2f), circle.Y + ((size - dot) / 2f), dot, dot);
                }
            }
            Label.Paint(g, TextLeft, top, Math.Max(1, Width - TextLeft - Bleed), BackColor);
            if (Focused)
            {
                Draw.FocusRing(g, new Rectangle(Bleed, Bleed, Width - (Bleed * 2), Height - (Bleed * 2)), ThemeManager.S(ThemeTokens.RadiusControl));
            }
        }

        protected override AccessibleObject CreateAccessibilityInstance()
        {
            return new ChoiceAccessible(this);
        }

        private sealed class ChoiceAccessible : ControlAccessibleObject
        {
            private readonly ChoiceRow row;

            public ChoiceAccessible(ChoiceRow row) : base(row)
            {
                this.row = row;
            }

            public override AccessibleRole Role { get { return AccessibleRole.RadioButton; } }

            public override string Name { get { return row.Label.Title; } set { } }

            public override string Description { get { return row.Label.AccessibleText(); } }

            public override AccessibleStates State
            {
                get
                {
                    AccessibleStates state = AccessibleStates.Focusable;
                    if (row.Focused) { state |= AccessibleStates.Focused; }
                    if (row.selected) { state |= AccessibleStates.Checked; }
                    if (!row.Available) { state |= AccessibleStates.Unavailable; }
                    return state;
                }
            }

            public override string DefaultAction { get { return row.Available && !row.selected ? "Select" : string.Empty; } }

            public override void DoDefaultAction()
            {
                row.Choose();
            }
        }
    }

    /// <summary>
    /// A themed single-line text input: a borderless TextBox inside a drawn frame (rounded, 1 px
    /// border, focus ring, danger border when invalid), with an optional unit at the right and an
    /// optional fixed width. Locked: read-only, still focusable so a screen reader reads the value.
    /// </summary>
    internal sealed class InputBox : Control, IBleed
    {
        private readonly TextBox box;
        private readonly string suffix;
        private readonly int width96;
        private readonly Font suffixFont = ThemeManager.Font(FontRole.Text, ThemeTokens.FontSizeAppBodyPx);
        private bool invalid;

        public InputBox(string text, string accessibleName, string suffix, int width96, bool digitsOnly, bool locked)
        {
            SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw | ControlStyles.SupportsTransparentBackColor, true);
            SetStyle(ControlStyles.Selectable, false);
            TabStop = false;
            Margin = Padding.Empty;
            this.suffix = suffix ?? string.Empty;
            this.width96 = width96;
            Locked = locked;
            box = new TextBox
            {
                BorderStyle = BorderStyle.None,
                Font = ThemeManager.Font(digitsOnly ? FontRole.Numeric : FontRole.Text, ThemeTokens.FontSizeAppBodyPx),
                Text = text ?? string.Empty,
                ReadOnly = locked,
                AccessibleName = accessibleName,
                MaxLength = 1024,
            };
            Palette p = ThemeManager.Palette;
            // Set in high contrast too (to the system colors Fill and the palette resolve to): a
            // read-only TextBox would otherwise paint the Control color inside the Window frame.
            box.BackColor = Fill;
            box.ForeColor = p.IsHighContrast ? (locked ? SystemColors.GrayText : SystemColors.WindowText) : (locked ? p.TextSecondary : p.TextPrimary);
            if (digitsOnly)
            {
                box.KeyPress += (sender, e) =>
                {
                    if (!char.IsControl(e.KeyChar) && (e.KeyChar < '0' || e.KeyChar > '9')) { e.Handled = true; }
                };
            }
            box.GotFocus += (sender, e) => Invalidate();
            box.LostFocus += (sender, e) => Invalidate();
            box.TextChanged += (sender, e) => { if (ValueChanged != null) { ValueChanged(this, EventArgs.Empty); } };
            Controls.Add(box);
        }

        public event EventHandler ValueChanged;

        public TextBox Box { get { return box; } }

        public bool Locked { get; private set; }

        public int Bleed { get { return Draw.FocusInset; } }

        public bool Invalid
        {
            get { return invalid; }
            set
            {
                if (invalid == value) { return; }
                invalid = value;
                Invalidate();
            }
        }

        private Color Fill
        {
            get
            {
                Palette p = ThemeManager.Palette;
                if (p.IsHighContrast) { return SystemColors.Window; }
                if (Locked) { return p.DisabledBack; }
                return p.IsDark ? p.Raised : p.Card;
            }
        }

        private Rectangle Frame
        {
            get
            {
                int available = Math.Max(0, Width - (Bleed * 2));
                int w = width96 > 0 ? Math.Min(available, ThemeManager.S(width96)) : available;
                return new Rectangle(Bleed, Bleed, w, ThemeManager.S(ThemeTokens.ControlHeight));
            }
        }

        private int SuffixWidth
        {
            get { return suffix.Length == 0 ? 0 : Draw.Measure(suffix, suffixFont).Width + ThemeManager.S(10); }
        }

        public override Size GetPreferredSize(Size proposedSize)
        {
            int width = proposedSize.Width > 0 ? proposedSize.Width : ThemeManager.S(width96 > 0 ? width96 : 320) + (Bleed * 2);
            return new Size(width, ThemeManager.S(ThemeTokens.ControlHeight) + (Bleed * 2));
        }

        protected override void OnLayout(LayoutEventArgs levent)
        {
            base.OnLayout(levent);
            Rectangle frame = Frame;
            int pad = ThemeManager.S(10);
            int h = box.PreferredHeight;
            box.SetBounds(frame.X + pad, frame.Y + Math.Max(0, (frame.Height - h) / 2), Math.Max(1, frame.Width - (pad * 2) - SuffixWidth), h);
        }

        protected override void OnMouseDown(MouseEventArgs e)
        {
            if (Frame.Contains(e.Location)) { box.Focus(); }
            base.OnMouseDown(e);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Palette p = ThemeManager.Palette;
            Graphics g = e.Graphics;
            g.Clear(BackColor);
            Draw.Smooth(g);
            Rectangle frame = Frame;
            int radius = ThemeManager.S(ThemeTokens.RadiusControl);
            Color border = invalid ? p.ToneBase(Tone.Danger) : (box.Focused && !p.IsHighContrast ? p.Accent : p.ControlBorder);
            Draw.FillRounded(g, frame, radius, Fill, border);
            if (invalid)
            {
                // A second line: the invalid state must not rest on a hue change of one pixel.
                var inner = Rectangle.Inflate(frame, -1, -1);
                using (var path = Draw.RoundedRect(new RectangleF(inner.X + 0.5f, inner.Y + 0.5f, inner.Width - 1f, inner.Height - 1f), radius - 1))
                using (var pen = new Pen(border, 1f))
                {
                    g.DrawPath(pen, path);
                }
            }
            if (suffix.Length > 0)
            {
                var area = new Rectangle(frame.Right - SuffixWidth - ThemeManager.S(4), frame.Y, SuffixWidth, frame.Height);
                TextRenderer.DrawText(g, suffix, suffixFont, area, p.TextSecondary, Fill, Draw.SingleLine | TextFormatFlags.VerticalCenter | TextFormatFlags.Right);
            }
            if (box.Focused) { Draw.FocusRing(g, frame, radius); }
        }
    }

    /// <summary>
    /// The maintenance days: seven chips, each a check button (one tab stop each; Left and Right
    /// move between them, Space toggles). A chosen day is filled and carries a check mark.
    /// </summary>
    internal sealed class DayPicker : Control, IBleed
    {
        private readonly List<DayChip> chips = new List<DayChip>();

        public DayPicker(string value, string accessibleName, bool locked)
        {
            SetStyle(ControlStyles.Selectable, false);
            SetStyle(ControlStyles.SupportsTransparentBackColor, true);
            TabStop = false;
            Margin = Padding.Empty;
            Locked = locked;
            AccessibleName = accessibleName;
            AccessibleRole = AccessibleRole.Grouping;
            string normalized = SettingRules.NormalizeDays(value);
            foreach (string day in SettingRules.WeekDays)
            {
                bool on = Array.IndexOf(normalized.Split(','), day) >= 0;
                var chip = new DayChip(this, day, on);
                chips.Add(chip);
                Controls.Add(chip);
            }
        }

        public bool Locked { get; private set; }

        public int Bleed { get { return Draw.FocusInset; } }

        public event EventHandler ValueChanged;

        public string Value
        {
            get
            {
                var days = new List<string>();
                foreach (DayChip chip in chips) { if (chip.Checked) { days.Add(chip.Day); } }
                return string.Join(",", days.ToArray());
            }
        }

        internal void OnChipChanged()
        {
            if (ValueChanged != null) { ValueChanged(this, EventArgs.Empty); }
        }

        internal void MoveFrom(DayChip chip, bool forward)
        {
            int index = chips.IndexOf(chip) + (forward ? 1 : -1);
            if (index >= 0 && index < chips.Count) { chips[index].Focus(); }
        }

        private int Stride { get { return DayChip.BodyWidth + (Bleed * 2); } }

        private int PerRow(int width)
        {
            int inner = Math.Max(0, width - (Bleed * 2));
            int gap = Bleed * 2;
            return Math.Max(1, Math.Min(chips.Count, (inner + gap) / Math.Max(1, DayChip.BodyWidth + gap)));
        }

        public override Size GetPreferredSize(Size proposedSize)
        {
            int width = proposedSize.Width > 0 ? proposedSize.Width : ThemeManager.S(480);
            int rows = (chips.Count + PerRow(width) - 1) / PerRow(width);
            int rowHeight = DayChip.BodyHeight + (Bleed * 2);
            return new Size(width, rows * rowHeight + ((rows - 1) * ThemeManager.S(4)));
        }

        protected override void OnLayout(LayoutEventArgs levent)
        {
            int perRow = PerRow(Width);
            int rowHeight = DayChip.BodyHeight + (Bleed * 2);
            for (int i = 0; i < chips.Count; i++)
            {
                int row = i / perRow;
                int column = i % perRow;
                chips[i].SetBounds(column * Stride, row * (rowHeight + ThemeManager.S(4)), DayChip.BodyWidth + (Bleed * 2), rowHeight);
            }
        }
    }

    /// <summary>One day of the DayPicker.</summary>
    internal sealed class DayChip : Control
    {
        private readonly DayPicker owner;
        private readonly Font font = ThemeManager.Semibold(FontRole.Text, ThemeTokens.FontSizeAppBodyPx);
        private bool isOn;

        public DayChip(DayPicker owner, string day, bool on)
        {
            SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.Selectable | ControlStyles.StandardClick | ControlStyles.SupportsTransparentBackColor, true);
            this.owner = owner;
            Day = day;
            isOn = on;
            TabStop = true;
            Margin = Padding.Empty;
            AccessibleName = day;
            AccessibleRole = AccessibleRole.CheckButton;
        }

        public string Day { get; private set; }

        public bool Checked { get { return isOn; } }

        public static int BodyWidth { get { return ThemeManager.S(60); } }

        public static int BodyHeight { get { return ThemeManager.S(ThemeTokens.ControlHeight); } }

        private void Toggle()
        {
            if (owner.Locked) { return; }
            isOn = !isOn;
            Invalidate();
            AccessibilityNotifyClients(AccessibleEvents.StateChange, -1);
            owner.OnChipChanged();
        }

        protected override bool IsInputKey(Keys keyData)
        {
            switch (keyData & Keys.KeyCode)
            {
                case Keys.Left:
                case Keys.Right:
                case Keys.Space:
                    return (keyData & (Keys.Alt | Keys.Control)) == 0;
            }
            return base.IsInputKey(keyData);
        }

        protected override void OnKeyDown(KeyEventArgs e)
        {
            switch (e.KeyCode)
            {
                case Keys.Space: Toggle(); e.Handled = true; break;
                case Keys.Left: owner.MoveFrom(this, false); e.Handled = true; break;
                case Keys.Right: owner.MoveFrom(this, true); e.Handled = true; break;
            }
            base.OnKeyDown(e);
        }

        protected override void OnMouseDown(MouseEventArgs e)
        {
            Focus();
            base.OnMouseDown(e);
        }

        protected override void OnMouseClick(MouseEventArgs e)
        {
            base.OnMouseClick(e);
            if (e.Button == MouseButtons.Left) { Toggle(); }
        }

        protected override void OnGotFocus(EventArgs e) { Invalidate(); base.OnGotFocus(e); }
        protected override void OnLostFocus(EventArgs e) { Invalidate(); base.OnLostFocus(e); }

        protected override void OnPaint(PaintEventArgs e)
        {
            Palette p = ThemeManager.Palette;
            Graphics g = e.Graphics;
            g.Clear(BackColor);
            Draw.Smooth(g);
            int inset = Draw.FocusInset;
            var body = new Rectangle(inset, inset, Width - (inset * 2), Height - (inset * 2));
            int radius = ThemeManager.S(ThemeTokens.RadiusControl);
            Color fill;
            Color text;
            if (owner.Locked)
            {
                fill = p.DisabledBack;
                text = p.DisabledText;
                Draw.FillRounded(g, body, radius, fill, p.IsHighContrast ? p.DisabledText : p.Border);
            }
            else if (isOn)
            {
                fill = p.Accent;
                text = p.OnAccent;
                Draw.FillRounded(g, body, radius, fill);
            }
            else
            {
                fill = p.Card;
                text = p.TextPrimary;
                Draw.FillRounded(g, body, radius, fill, p.ControlBorder);
            }
            string label = Day.Substring(0, 3);
            int textWidth = Draw.Measure(label, font).Width;
            int icon = ThemeManager.S(12);
            int total = isOn ? icon + ThemeManager.S(3) + textWidth : textWidth;
            int x = body.X + Math.Max(0, (body.Width - total) / 2);
            if (isOn)
            {
                Draw.Icon(g, Glyph.Check, new Rectangle(x, body.Y + ((body.Height - icon) / 2), icon, icon), text);
                x += icon + ThemeManager.S(3);
            }
            TextRenderer.DrawText(g, label, font, new Rectangle(x, body.Y, body.Right - x, body.Height), text, fill, Draw.SingleLine | TextFormatFlags.VerticalCenter);
            if (Focused) { Draw.FocusRing(g, body, radius); }
        }

        protected override AccessibleObject CreateAccessibilityInstance()
        {
            return new ChipAccessible(this);
        }

        private sealed class ChipAccessible : ControlAccessibleObject
        {
            private readonly DayChip chip;

            public ChipAccessible(DayChip chip) : base(chip)
            {
                this.chip = chip;
            }

            public override AccessibleRole Role { get { return AccessibleRole.CheckButton; } }

            public override string Name { get { return chip.Day; } set { } }

            public override AccessibleStates State
            {
                get
                {
                    AccessibleStates state = AccessibleStates.Focusable;
                    if (chip.Focused) { state |= AccessibleStates.Focused; }
                    if (chip.isOn) { state |= AccessibleStates.Checked; }
                    if (chip.owner.Locked) { state |= AccessibleStates.ReadOnly; }
                    return state;
                }
            }

            public override string DefaultAction { get { return chip.owner.Locked ? string.Empty : (chip.isOn ? "Uncheck" : "Check"); } }

            public override void DoDefaultAction()
            {
                chip.Toggle();
            }
        }
    }
}
