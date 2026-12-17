using System.Runtime.InteropServices;
using System.Windows.Interop;
using WinShot.Recording;
using SD = System.Drawing;
using WF = System.Windows.Forms;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;

namespace WinShot.Core;

/// <summary>
/// The app's themed replacement for MessageBox.Show: a dark card with pill-button
/// footer, so confirmations and errors stop popping light-gray Win32 chrome over
/// the dark shell. One OK-style message and one two-button confirm cover most call
/// sites; the hotkey dialogs build their own body and footer on <see cref="Build"/>.
/// Buttons run left to right with the primary LAST, so the default action is always
/// the rightmost one.
/// </summary>
public static class ThemedMessageDialog
{
    /// <summary>Shows a message with a single OK button.</summary>
    public static void Show(Window? owner, string title, string message)
    {
        var (dialog, _, footer) = Build(owner, title, message);
        Button ok = AddButton(footer, "OK", primary: true, () => dialog.DialogResult = true);
        ok.IsDefault = true;
        ok.IsCancel = true;
        dialog.ShowDialog();
    }

    /// <summary>
    /// Shows a confirm/cancel prompt. Returns true when the user confirms.
    /// Destructive confirms render the confirm button with the red fill.
    /// </summary>
    /// <param name="cancelLabel">The way out. Name the outcome where "Cancel" would be vague —
    /// "Keep both" says what happens, which is what makes the safe choice the obvious one.</param>
    public static bool Confirm(
        Window? owner,
        string title,
        string message,
        string confirmLabel,
        bool destructive = false,
        string cancelLabel = "Cancel")
    {
        var (dialog, _, footer) = Build(owner, title, message);

        Button cancel = AddButton(footer, cancelLabel, primary: false, () => { });
        cancel.IsCancel = true;

        Button confirm = AddButton(
            footer, confirmLabel, primary: true, () => dialog.DialogResult = true,
            styleKey: destructive ? "PillButtonDestructive" : "PillButtonPrimary");
        // Enter never commits something that cannot be undone: on a destructive confirm the
        // safe button is the default and the red one has to be aimed at.
        if (destructive)
            cancel.IsDefault = true;
        else
            confirm.IsDefault = true;

        return dialog.ShowDialog() == true;
    }

    /// <summary>
    /// Asks for one line of text. Returns null when the user cancels, so an empty answer and
    /// a cancelled prompt stay distinguishable. Same card and footer as the other two, so a
    /// rename prompt does not have to be a second dialog style.
    /// </summary>
    public static string? Prompt(
        Window? owner, string title, string message, string initialValue, string confirmLabel)
    {
        var (dialog, body, footer) = Build(owner, title, message);

        var input = new TextBox { Text = initialValue, Margin = new Thickness(0, 0, 0, 18) };
        input.SetResourceReference(FrameworkElement.StyleProperty, "DarkTextBox");
        // The sentence above the field is the only label it has; without this a screen reader
        // announces an unnamed edit box.
        System.Windows.Automation.AutomationProperties.SetName(input, message);
        // Build hands back the whole card, footer included, so the field goes in above it.
        body.Children.Insert(body.Children.IndexOf(footer), input);
        dialog.Loaded += (_, _) =>
        {
            input.Focus();
            input.SelectAll();
        };

        AddButton(footer, "Cancel", primary: false, () => { }).IsCancel = true;
        Button confirm = AddButton(footer, confirmLabel, primary: true, () => dialog.DialogResult = true);
        confirm.IsDefault = true;

        return dialog.ShowDialog() == true ? input.Text : null;
    }

    /// <summary>
    /// Appends a themed footer button. Every dialog in the app gets its buttons from
    /// here, so nothing has to hand-roll a Background/Foreground pair again.
    /// </summary>
    internal static Button AddButton(
        StackPanel footer, string label, bool primary, Action onClick, string? styleKey = null)
    {
        var button = new Button { Content = label, MinWidth = 84 };
        button.SetResourceReference(
            FrameworkElement.StyleProperty,
            styleKey ?? (primary ? "PillButtonPrimary" : "PillButtonSecondary"));
        button.Click += (_, _) => onClick();
        footer.Children.Add(button);
        return button;
    }

    internal static (Window Dialog, StackPanel Body, StackPanel Footer) Build(Window? owner, string title, string message)
    {
        ThemeResources.EnsureLoaded();
        var dialog = new Window
        {
            Title = title,
            Width = 420,
            SizeToContent = SizeToContent.Height,
            ResizeMode = ResizeMode.NoResize,
            // An owner-less modal with no taskbar button can end up behind another app with
            // nothing to click back to — the Win32 MessageBox these replaced at least
            // activated itself. Owned dialogs stay off the taskbar, as a dialog should.
            ShowInTaskbar = owner is null,
            WindowStartupLocation = owner is null
                ? WindowStartupLocation.Manual
                : WindowStartupLocation.CenterOwner,
            Owner = owner,
            UseLayoutRounding = true,
        };
        if (owner is null)
            MonitorPlacement.Active().CenterOnOpen(dialog);
        dialog.SetResourceReference(Window.BackgroundProperty, "ToolbarBgBrush");
        DarkTitleBar.Apply(dialog);
        TextOptions.SetTextFormattingMode(dialog, TextFormattingMode.Display);

        var panel = new StackPanel { Margin = new Thickness(20, 16, 20, 16) };
        dialog.Content = panel;
        WindowMotion.AttachDialogEntrance(dialog);

        var titleText = new TextBlock
        {
            Text = title,
            FontWeight = FontWeights.SemiBold,
            TextWrapping = TextWrapping.Wrap,
        };
        titleText.SetResourceReference(TextBlock.FontSizeProperty, "TextTitle");
        titleText.SetResourceReference(TextBlock.ForegroundProperty, "TextPrimaryBrush");
        panel.Children.Add(titleText);

        var body = new TextBlock
        {
            Text = message,
            LineHeight = 18,
            TextWrapping = TextWrapping.Wrap,
            Margin = new Thickness(0, 8, 0, 18),
        };
        body.SetResourceReference(TextBlock.FontSizeProperty, "TextBody");
        body.SetResourceReference(TextBlock.ForegroundProperty, "TextSecondaryBrush");
        panel.Children.Add(body);

        var footer = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            HorizontalAlignment = HorizontalAlignment.Right,
        };
        panel.Children.Add(footer);
        return (dialog, panel, footer);
    }
}

/// <summary>Keep a single monitor snapshot through layout and first show. Screen
/// coordinates stay in device pixels, including negative desktop origins.</summary>
internal readonly record struct MonitorPlacement(SD.Rectangle WorkingArea, double Scale)
{
    internal static MonitorPlacement Active() => FromScreen(WF.Screen.FromPoint(WF.Cursor.Position));

    internal static MonitorPlacement ForRegion(SD.Rectangle? region) =>
        region is { Width: > 0, Height: > 0 } rect ? FromScreen(WF.Screen.FromRectangle(rect)) : Active();

    internal static MonitorPlacement ForWindow(Window window) =>
        FromScreen(WF.Screen.FromHandle(new WindowInteropHelper(window).Handle));

    internal static MonitorPlacement FromScreen(WF.Screen screen) =>
        new(screen.WorkingArea, RecordingMonitorDpi.ScaleFor(screen.Bounds));

    internal SD.Rectangle Center(Size sizeDip) =>
        History.HistoryWindowPlacement.CenterInWorkArea(WorkingArea, sizeDip, Scale);

    internal SD.Point CenterPixels(SD.Size size) => new(
        WorkingArea.Left + Math.Max(0, (WorkingArea.Width - size.Width) / 2),
        WorkingArea.Top + Math.Max(0, (WorkingArea.Height - size.Height) / 2));

    internal void CenterOnOpen(Window window)
    {
        var target = this;
        window.WindowStartupLocation = WindowStartupLocation.Manual;
        window.SourceInitialized += (_, _) => target.CenterWindow(window);
        // The native frame and wrapped text determine a message dialog's final height.
        if (window.SizeToContent == SizeToContent.Height)
            window.Loaded += (_, _) => target.CenterWindow(window);
    }

    internal void CenterWindow(Window window)
    {
        window.WindowStartupLocation = WindowStartupLocation.Manual;
        double maxWidth = WorkingArea.Width / Scale;
        double maxHeight = WorkingArea.Height / Scale;
        window.MinWidth = Math.Min(window.MinWidth, maxWidth);
        window.MinHeight = Math.Min(window.MinHeight, maxHeight);
        if (window.Width > maxWidth) window.Width = maxWidth;
        if (window.Height > maxHeight) window.Height = maxHeight;
        bool autoHeight = window.SizeToContent == SizeToContent.Height;
        if (autoHeight) window.MaxHeight = maxHeight;
        var hwnd = new WindowInteropHelper(window).EnsureHandle();
        double height = autoHeight ? Math.Max(1, window.ActualHeight) : window.Height;
        var bounds = Center(new Size(window.Width, height));
        const uint noZOrder = 0x0004, noActivate = 0x0010, noSize = 0x0001;
        if (!SetWindowPos(hwnd, IntPtr.Zero, bounds.X, bounds.Y, bounds.Width, bounds.Height,
                noZOrder | noActivate | (autoHeight ? noSize : 0)))
        {
            window.Left = bounds.X / Scale;
            window.Top = bounds.Y / Scale;
        }
    }

    [DllImport("user32.dll")]
    private static extern bool SetWindowPos(IntPtr hwnd, IntPtr after, int x, int y, int width, int height, uint flags);
}
