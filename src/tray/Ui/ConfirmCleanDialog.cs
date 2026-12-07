namespace DeadLoad.Tray.Ui
{
    /// <summary>
    /// The confirmation before a cleanup (design system section 9). Cancel has the focus and is
    /// the Escape key; Enter on Cancel cancels. Only "Clean Selected Items" returns OK.
    /// </summary>
    internal sealed class ConfirmCleanDialog : ConfirmDialog
    {
        public const string Heading = "Clean selected items?";

        public ConfirmCleanDialog(int files, int categories, long estimatedBytes)
            : base(Heading, BodyText(files, categories, estimatedBytes), null, null, "Clean Selected Items")
        {
        }

        public ThemedButton CleanButton { get { return ConfirmButton; } }

        public static string BodyText(int files, int categories, long estimatedBytes)
        {
            return "You're about to remove " + Format.Count(files, "selected file", "selected files") +
                " across " + Format.Count(categories, "category", "categories") +
                " (estimated " + Format.Bytes(estimatedBytes) + "). Review the included paths before continuing. Deleted files cannot be restored by DeadLoad.";
        }
    }
}
