using System.Diagnostics;
using System.Reflection;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using WinShot.Core;
using WinShot.SettingsUi;
using Xunit;

namespace WinShot.Tests;

public class SettingsPolishAuditTests
{
    [Fact]
    public async Task AllTabsFitAtDesktopScales()
    {
        // WPF permits one Application per process. ThemedWindowTests owns the suite's
        // instance, so give this offscreen render its own test host on the same desktop.
        const string child = "WINSHOT_SETTINGS_AUDIT_CHILD";
        if (Environment.GetEnvironmentVariable(child) != "1")
        {
            var start = new ProcessStartInfo("dotnet")
            {
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardOutput = true,
                ArgumentList =
                {
                    "vstest", GetType().Assembly.Location,
                    $"--Tests:{GetType().FullName}.{nameof(AllTabsFitAtDesktopScales)}",
                },
            };
            start.Environment[child] = "1";
            using var process = Process.Start(start)!;
            var stdout = process.StandardOutput.ReadToEndAsync();
            try { await process.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(90)); }
            catch (TimeoutException) { process.Kill(entireProcessTree: true); throw; }
            string result = await stdout;
            Assert.True(process.ExitCode == 0 && result.Contains("Passed!"), result);
            return;
        }

        Exception? failure = null;
        var thread = new Thread(() =>
        {
            try
            {
                Motion.AnimationsEnabled = () => false;
                _ = new Application { ShutdownMode = ShutdownMode.OnExplicitShutdown };
                foreach (int dpi in new[] { 96, 120, 144 })
                    Audit(dpi);
            }
            catch (Exception ex) { failure = ex; }
        });
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        thread.Join();
        Assert.Null(failure);
    }

    private static void Audit(int dpi)
    {
        var settings = new SettingsService();
        settings.Current.SaveFolder = @"C:\Pictures\WinShot";
        settings.Current.ScreenshotBackground = "color";
        settings.Current.RecordingMicrophoneDevice = "Disconnected microphone with a long name and channel number";
        var window = new SettingsWindow(settings);
        Assert.Empty(((ComboBox)window.FindName("MicrophoneDeviceCombo")).Items);
        Assert.True(string.IsNullOrEmpty(((TextBlock)window.FindName("AboutVersionText")).Text));
        // Exercise About without a network request.
        typeof(SettingsWindow).GetField("_releaseNotesRequested", BindingFlags.NonPublic | BindingFlags.Instance)!
            .SetValue(window, true);
        var tabs = (ListBox)window.FindName("SectionList");
        var recording = (ListBox)window.FindName("RecordingSubList");
        Assert.Equal(8, tabs.Items.Count);
        string[] icons = ["gear", "Keyboard", "overlay", "Video", "Camera", "Pen", "Sliders", "Info"];
        for (int i = 0; i < icons.Length; i++)
        {
            var header = (StackPanel)((ListBoxItem)tabs.Items[i]).Content;
            string? icon = header.Children[0] switch
            {
                CaptureSymbol symbol => symbol.Symbol,
                ContentControl { Content: SurveyGlyph glyph } => glyph.Icon,
                _ => null
            };
            Assert.Equal(icons[i], icon);
        }
        Assert.Equal(3, recording.Items.Count);
        var root = (FrameworkElement)window.Content;
        Assert.True(window.UseLayoutRounding && window.SnapsToDevicePixels);
        window.Content = null;
        NameScope.SetNameScope(root, NameScope.GetNameScope(window));
        root.Resources = window.Resources;
        root.UseLayoutRounding = window.UseLayoutRounding;
        root.SnapsToDevicePixels = window.SnapsToDevicePixels;
        TextOptions.SetTextFormattingMode(root, TextOptions.GetTextFormattingMode(window));
        // Scale layout itself, not just the output bitmap. Use the client size after
        // subtracting a conservative allowance for the system frame.
        double scale = dpi / 96d;
        VisualTreeHelper.SetRootDpi(root, new DpiScale(scale, scale));
        string[] panes = ["General", "Shortcuts", "QuickAccess", "Recording",
                          "Screenshots", "Annotate", "Advanced", "About"];
        var expected = LogicalInputs(root).ToHashSet();
        for (int i = 0; i < panes.Length; i++)
        {
            tabs.SelectedIndex = i;
            var pane = (ScrollViewer)window.FindName("Section" + panes[i]);
            Assert.Equal(Visibility.Visible, pane.Visibility);
            if (i == 7)
            {
                Assert.Contains("Copyright © 2026 Kal Voe", ((TextBlock)window.FindName("AboutVersionText")).Text);
                ((ToggleButton)window.FindName("AboutDiagnosticsToggle")).IsChecked = true;
                ((ToggleButton)window.FindName("AboutNoticesToggle")).IsChecked = true;
            }
            if (i == 1)
            {
                var shortcuts = LogicalInputs(pane).OfType<HotkeyBox>().ToArray();
                shortcuts[1].Text = shortcuts[0].Text;
                typeof(SettingsWindow).GetMethod("RefreshInlineHotkeyConflicts",
                    BindingFlags.NonPublic | BindingFlags.Instance)!.Invoke(window, null);
            }
            for (int sub = 0; sub < (i == 3 ? 3 : 1); sub++)
            {
                if (i == 3) recording.SelectedIndex = sub;
                foreach (var size in new[] { new Size(window.Width - 16, window.Height - 44),
                                              new Size(window.MinWidth - 16, window.MinHeight - 44) })
                {
                    string where = $"{panes[i]} {sub}, {dpi} DPI, {size}";
                    root.Measure(size);
                    root.Arrange(new Rect(size));
                    root.UpdateLayout();
                    Assert.Equal(scale, VisualTreeHelper.GetDpi(pane).DpiScaleX);
                    var bitmap = new RenderTargetBitmap((int)(size.Width * scale), (int)(size.Height * scale),
                        dpi, dpi, PixelFormats.Pbgra32);
                    bitmap.Render(root);
                    var pixels = new int[bitmap.PixelWidth * bitmap.PixelHeight];
                    bitmap.CopyPixels(pixels, bitmap.PixelWidth * 4, 0);
                    Assert.True(pixels.Any(p => p != pixels[0]), where);
                    CheckLayout(root, pane, tabs, where, scale);
                    expected.ExceptWith(VisibleChildren(root).OfType<Control>());
                }
            }
            if (i == 1)
            {
                var boxes = LogicalInputs(pane).OfType<HotkeyBox>().ToArray();
                Assert.Equal(2, VisibleChildren(pane).OfType<TextBlock>().Count(t => t.Text == "Conflict"));
                var clear = ((DockPanel)boxes[1].Parent).Children.OfType<Button>().Single();
                clear.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
                Assert.Empty(boxes[1].Text);
                Assert.DoesNotContain(VisibleChildren(pane).OfType<TextBlock>(), t => t.Text == "Conflict");
            }
        }
        Assert.Empty(expected.Select(c => c.Name));
        window.Close();
    }

    private static IEnumerable<Control> LogicalInputs(DependencyObject parent)
    {
        foreach (var child in LogicalTreeHelper.GetChildren(parent).OfType<DependencyObject>())
        {
            // Four legacy controls exist solely for persistence.
            if (child is Control input and (ToggleButton or TextBox or ComboBox or Slider or Button)
                && input.Name is not ("ShowCrosshairCheck" or "RetentionDaysBox" or "HistoryLimitBox" or "SelfTimerBox")
                && (input.Name.Length > 0 || input is HotkeyBox))
                yield return input;
            foreach (var descendant in LogicalInputs(child)) yield return descendant;
        }
    }

    private static IEnumerable<FrameworkElement> VisibleChildren(DependencyObject parent)
    {
        for (int i = 0; i < VisualTreeHelper.GetChildrenCount(parent); i++)
        {
            var child = VisualTreeHelper.GetChild(parent, i);
            if (child is FrameworkElement element)
            {
                if (element.Visibility != Visibility.Visible) continue;
                yield return element;
            }
            foreach (var descendant in VisibleChildren(child)) yield return descendant;
        }
    }

    private static void CheckLayout(FrameworkElement root, ScrollViewer pane, ListBox tabs,
        string where, double scale)
    {
        Rect Bounds(FrameworkElement element) =>
            element.TransformToAncestor(root).TransformBounds(new Rect(element.RenderSize));
        var elements = VisibleChildren(root).ToArray();
        var rows = elements.OfType<DockPanel>().Where(p => p.Style == root.Resources["Row"]).ToList();
        Assert.NotEmpty(rows);
        Assert.Equal(8, tabs.Items.Cast<ListBoxItem>().Count(item => elements.Contains(item)));
        foreach (var tab in tabs.Items.Cast<ListBoxItem>())
        {
            var rect = Bounds(tab);
            Assert.True(rect.Left >= 0 && rect.Right <= root.ActualWidth, $"{where}: {tab.Name} {rect}");
        }

        double lastBottom = double.NegativeInfinity;
        foreach (var row in rows)
        {
            Rect rect = Bounds(row);
            Assert.True(rect.Height >= 38 && rect.Top >= lastBottom - 0.01, $"{where}: overlapping row {rect}");
            Assert.True(Math.Abs(rect.Left - (root.ActualWidth - rect.Right)) <= 1, $"{where}: asymmetric {rect}");
            Assert.True(Math.Abs(rect.Left * scale - Math.Round(rect.Left * scale)) < 0.01, $"{where}: {rect}");
            lastBottom = rect.Bottom;
            var controls = row.Children.OfType<FrameworkElement>()
                .Where(e => e.Visibility == Visibility.Visible).OrderBy(e => Bounds(e).Left).ToArray();
            double right = rect.Left;
            foreach (var control in controls)
            {
                Rect b = Bounds(control);
                Assert.True(b.Left >= right - 0.01 && b.Right <= rect.Right + 0.01,
                    $"{where}: {control.Name} overlaps or escapes {rect}: {b}");
                right = b.Right;
            }
            if (controls.Any(c => c is CheckBox or ComboBox))
                Assert.True(Math.Abs(right - rect.Right) < 1, $"{where}: control edge {right} vs {rect}");
        }

        foreach (var element in elements)
        {
            if (element is TextBlock text && text.Text.Length > 0)
            {
                var clip = LayoutInformation.GetLayoutClip(text);
                Assert.True(text.ActualWidth > 0 && text.ActualHeight > 0 &&
                    (clip == null || (clip.Bounds.Width >= text.ActualWidth - 1 &&
                                      clip.Bounds.Height >= text.ActualHeight - 1)),
                    $"{where}: clipped '{text.Text}' {text.RenderSize} {clip?.Bounds}");
                if (text.TextWrapping == TextWrapping.NoWrap && !text.Text.Contains('\n'))
                {
                    var face = new Typeface(text.FontFamily, text.FontStyle, text.FontWeight, text.FontStretch);
                    var measured = new FormattedText(text.Text, text.Language.GetSpecificCulture(),
                        text.FlowDirection, face, text.FontSize, text.Foreground, scale);
                    Assert.True(measured.Width <= text.ActualWidth + 1,
                        $"{where}: '{text.Text}' needs {measured.Width}, has {text.ActualWidth}");
                }
            }
            if (element is ComboBox combo)
            {
                var label = VisibleChildren(combo).OfType<TextBlock>().FirstOrDefault();
                Assert.NotNull(label);
                Assert.True(Bounds(label).Right <= Bounds(combo).Right - 20, $"{where}: {combo.Name} covers caret");
            }
            if (element is CheckBox or ComboBox or Slider or TextBox or Button or ListBoxItem)
                Assert.True(element.ActualWidth > 0 && element.ActualHeight > 0, $"{where}: empty {element.Name}");
        }
        Assert.True(pane.ViewportHeight > 0 && pane.ScrollableWidth == 0, where);
        if (pane.Name == "SectionShortcuts")
            Assert.Equal(SettingsTruthCatalog.ExecutableShortcutIds.Count, elements.OfType<HotkeyBox>().Count());
    }
}
