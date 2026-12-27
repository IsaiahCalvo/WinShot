using System.Diagnostics;
using System.Reflection;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using WinShot.Core;
using WinShot.Editor;
using WinShot.History;
using Xunit;
using Xunit.Abstractions;
using Rectangle = System.Windows.Shapes.Rectangle;
using ShapePath = System.Windows.Shapes.Path;

namespace WinShot.Tests;

[Collection(nameof(ReleasePublishCollection))]
public class EditorAlignmentAuditTests(ITestOutputHelper output)
{
    [Fact]
    public async Task ToolbarInkAndBounds()
    {
        // WPF permits a single Application per test host. Inherit the hidden desktop.
        const string marker = "WINSHOT_ALIGNMENT_CHILD";
        if (Environment.GetEnvironmentVariable(marker) != "1")
        {
            var start = new ProcessStartInfo("dotnet")
            {
                UseShellExecute = false, CreateNoWindow = true,
                RedirectStandardOutput = true, RedirectStandardError = true,
                ArgumentList = { "vstest", GetType().Assembly.Location,
                    $"--Tests:{GetType().FullName}.{nameof(ToolbarInkAndBounds)}",
                    "--Logger:console;verbosity=detailed" },
            };
            start.Environment[marker] = "1";
            using var child = Process.Start(start)!;
            var stdout = child.StandardOutput.ReadToEndAsync();
            var stderr = child.StandardError.ReadToEndAsync();
            try { await child.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(90)); }
            catch (TimeoutException) { child.Kill(entireProcessTree: true); throw; }
            string report = await stdout + await stderr;
            Assert.True(child.ExitCode == 0 && report.Contains("144 DPI"), report);
            return;
        }
        Exception? failure = null;
        var thread = new Thread(() =>
        {
            var app = new Application { ShutdownMode = ShutdownMode.OnExplicitShutdown };
            try
            {
                ThemeResources.EnsureLoaded();
                Motion.AnimationsEnabled = () => false;
                var settings = new SettingsService();
                foreach (int dpi in new[] { 96, 120, 144 })
                {
                    using var bitmap = new System.Drawing.Bitmap(800, 500);
                    var editor = new EditorWindow(bitmap, settings, new HistoryService(settings))
                        { Width = 1400, Height = 800, ShowInTaskbar = false };
                    editor.Show();
                    try { Audit(editor, dpi); }
                    finally { editor.Close(); }
                }
                Assert.True(errors.Count == 0, string.Join(Environment.NewLine, errors));
            }
            catch (Exception ex) { failure = ex; }
            finally { app.Shutdown(); }
        });
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        thread.Join();
        Assert.Null(failure);
    }

    private readonly List<string> errors = [];

    private void Audit(EditorWindow editor, int dpi)
    {
        output.WriteLine($"{dpi} DPI");
        double scale = dpi / 96d;
        // Set the layout DPI as well as the raster DPI. Popups have separate visual roots.
        void Layout(FrameworkElement root)
        {
            root.Dispatcher.Invoke(() => { }, DispatcherPriority.ApplicationIdle);
            VisualTreeHelper.SetRootDpi(root, new DpiScale(scale, scale));
            foreach (var e in Descendants(root)) e.InvalidateMeasure();
            root.UpdateLayout();
        }
        Layout(editor);
        void Tool(string name)
        {
            ((RadioButton)editor.FindName(name + "ToolBtn")).IsChecked = true;
            editor.UpdateLayout();
        }
        void Sample(FrameworkElement pill, string name)
        {
            Assert.True(pill.IsVisible, name);
            Assert.Equal(scale, VisualTreeHelper.GetDpi(pill).DpiScaleY);
            var sample = Descendants(pill).Single(e => e.Width == 28 && e.Height == 14);
            var p = sample.TranslatePoint(default, pill);
            var ink = Ink(pill, dpi, p.X + 1, p.X + 27);
            var label = Descendants(pill).OfType<TextBlock>().Single();
            Leaf(pill, label, name);
            if (pill is ComboBox)
            {
                var caret = Descendants(pill).Single(e => e.Name == "Caret");
                Leaf(pill, caret, name);
                var labelRight = label.TranslatePoint(new Point(label.ActualWidth, 0), pill).X;
                double gap = (caret.TranslatePoint(default, pill).X - labelRight) * scale;
                Assert.True(gap >= 2, $"{dpi} {name}: only {gap:F2}px between label and chevron");
            }
            if (pill is ComboBox { Name: "ArrowStyleBox" } || pill is ToggleButton ||
                pill is ComboBoxItem { Tag: "solidTriangle" or "vShape" or "openCircle" or "square" or "horizontalLine" })
            {
                var shaft = Ink(pill, dpi, p.X + 7, p.X + 19);
                var head = Ink(pill, dpi, p.X + 20, p.X + 28);
                if (Math.Abs(shaft.Mass) > 1 || Math.Abs(head.Mass) > 1 ||
                    Math.Abs(shaft.Center) > 1 || Math.Abs(head.Center) > 1)
                    errors.Add($"{dpi} {name} shaft {shaft}, head {head}");
            }
            double offset = (p.Y + sample.ActualHeight / 2 - pill.ActualHeight / 2) * scale;
            string result = $"{dpi} {name} bounds {ink.Center:F2}, centroid {ink.Mass:F2}, layout {offset:F2}";
            output.WriteLine(result);
            if (Math.Abs(ink.Center) > 1 || Math.Abs(ink.Mass) > 1 || Math.Abs(offset) > 1) errors.Add(result);
        }
        void Menu(string name)
        {
            var combo = (ComboBox)editor.FindName(name);
            var original = combo.SelectedItem;
            foreach (ComboBoxItem item in combo.Items)
            {
                if (item.Visibility != Visibility.Visible) continue;
                combo.SelectedItem = item;
                editor.UpdateLayout();
                Sample(combo, $"closed {item.Content}");
            }
            combo.IsDropDownOpen = true;
            var popup = (Popup)combo.Template.FindName("PART_Popup", combo);
            PopupCard(popup);
            var rows = combo.Items.Cast<ComboBoxItem>().Where(i => i.IsVisible).ToList();
            Assert.Equal(name == "ArrowStyleBox" ? 6 : 4, rows.Count);
            foreach (var item in rows) Sample(item, $"open {item.Content}");
            if (name == "ArrowStyleBox") Sample((ToggleButton)editor.FindName("ArrowBothEndsBtn"), "Both ends");
            combo.IsDropDownOpen = false;
            combo.SelectedItem = original;
        }
        void Leaf(FrameworkElement cell, FrameworkElement leaf, string name)
        {
            Rect box = leaf == cell ? new Rect(cell.RenderSize) : leaf.TransformToAncestor(cell).TransformBounds(new Rect(leaf.RenderSize));
            Assert.True(box.Width > 0 && box.Height > 0, name);
            var ink = Ink(cell, dpi, 0, cell.ActualWidth, leaf);
            double layout = (box.Top + box.Height / 2 - cell.ActualHeight / 2) * scale;
            string result = $"{dpi} {name} {leaf.GetType().Name} {ink.Center:F2} {ink.Mass:F2} layout {layout:F2}";
            if (leaf is TextBlock tb) result += $" {tb.Text}";
            output.WriteLine(result);
            // Descenders and asymmetric artwork (e.g. the Save arrow) change mass.
            // Use the ink extents, not the font line box, for optical alignment.
            if (Math.Abs(ink.Center) > 1.5 || leaf is not TextBlock && Math.Abs(layout) > 1.501)
                errors.Add(result);
        }
        var seen = new HashSet<FrameworkElement>();
        void Row(string name, bool horizontal = true, FrameworkElement? host = null)
        {
            var row = host ?? (FrameworkElement)editor.FindName(name);
            if (!row.IsVisible) return;
            foreach (var cell in Descendants(row, stopAtControls: true))
            {
                if (cell is not (ButtonBase or ComboBox or Slider or TextBox or Rectangle { Width: 1 } or TextBlock)
                    || !seen.Add(cell)) continue;
                string key = cell.Name.Length > 0 ? cell.Name : (cell as Control)?.ToolTip?.ToString() ?? cell.GetType().Name;
                double offset = (cell.TranslatePoint(new Point(0, cell.ActualHeight / 2), row).Y - row.ActualHeight / 2) * scale;
                if (horizontal && cell is not TextBlock && Math.Abs(offset) > 1.501) errors.Add($"{dpi} row {name} {key} {offset}");
                if (cell is TextBox)
                    Leaf(cell, cell, key);
                else if (cell is Rectangle or TextBlock or Slider)
                    Leaf(row, cell, key);
                else
                {
                    var parts = Descendants(cell).Where(e => e is SurveyGlyph or MorphIconControl or TextBlock ||
                        e is ShapePath { Parent: not Canvas, Opacity: > 0 } && cell is not CheckBox ||
                        e is Canvas { Width: 12 or 24 } || e.Name == "AlignTriggerGrid" ||
                        e is Grid { Width: 22 or 24 } && cell is Button).ToList();
                    Assert.True(parts.Count > 0, $"Missing artwork for {key}");
                    foreach (var leaf in parts) Leaf(cell, leaf, key);
                }
            }
        }
        void PopupCard(Popup popup)
        {
            popup.IsOpen = true;
            Layout((FrameworkElement)PresentationSource.FromVisual(popup.Child)!.RootVisual);
            var card = (FrameworkElement)popup.Child;
            Assert.True(card.SnapsToDevicePixels && card.UseLayoutRounding);
        }
        Tool("Select");
        Row("ToolbarPrimaryRow");
        Row("EditorBottomBar");
        Row("ZoomRail", false);
        var fit = (Popup)editor.FindName("FitMenuPopup");
        PopupCard(fit);
        Row("Fit menu", false, (FrameworkElement)fit.Child);
        fit.IsOpen = false;
        ((Button)editor.FindName("ImageGroupBtn")).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        editor.UpdateLayout();
        Row("ToolbarPrimaryRow");
        foreach (string tool in new[] { "Freehand", "Arrow", "Rectangle", "Cloud", "Eraser", "Redact", "Step", "Magnifier", "Text" })
        {
            Tool(tool);
            Assert.True(((FrameworkElement)editor.FindName("EditorFormatRow")).IsVisible, tool);
            Assert.Equal(34, ((Border)editor.FindName("EditorGroupBar")).Height);
            Row("ToolbarPrimaryRow");
            Row("EditorFormatRow");
            if (tool == "Redact")
            {
                var redact = (ComboBox)editor.FindName("RedactStyleBox");
                foreach (int index in new[] { 1, 2, 3, 0 })
                {
                    redact.SelectedIndex = index;
                    editor.UpdateLayout();
                    Leaf(redact, Descendants(redact).OfType<TextBlock>().Single(), "Redact");
                }
            }
        }
        var crop = (Button)editor.FindName("CropUtilityBtn");
        crop.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        editor.UpdateLayout();
        Row("EditorFormatRow");
        crop.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        Tool("Rectangle");
        ((Button)editor.FindName("ColorWellBtn")).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
        var colors = (Popup)editor.FindName("ColorPickerPopup");
        PopupCard(colors);
        Row("Color tabs", host: (FrameworkElement)editor.FindName("FillStrokeTabPanel"));
        var opacity = (Slider)editor.FindName("PickerOpacitySlider");
        var opacityRow = (DockPanel)opacity.Parent;
        foreach (FrameworkElement child in opacityRow.Children) Leaf(opacityRow, child, "Opacity");
        colors.IsOpen = false;
        Tool("Arrow");
        var size = (Popup)editor.FindName("SizePresetsPopup");
        PopupCard(size);
        var sizeInput = (TextBox)editor.FindName("SizeInput");
        Leaf(sizeInput, sizeInput, "Size");
        var presets = (UniformGrid)editor.FindName("SizePresetList");
        Assert.NotEmpty(presets.Children.Cast<UIElement>());
        foreach (Button chip in presets.Children)
            Leaf(chip, (Grid)chip.Content, "Preset " + chip.Tag);
        size.IsOpen = false;
        Sample((ComboBox)editor.FindName("LineStyleBox"), "Arrow line");
        Menu("ArrowStyleBox");
        Tool("Rectangle");
        Menu("LineStyleBox");
        var canvas = (Canvas)editor.FindName("AnnotationCanvas");
        var viewport = (Grid)editor.FindName("Viewport");
        EditorWindow.PointerArgs At(Point point) => new(point, canvas.TranslatePoint(point, viewport));
        void Drag(string tool)
        {
            Tool(tool);
            editor.PointerDown(At(new Point(200, 220)));
            editor.PointerMove(At(new Point(430, 280)));
            editor.PointerUp(At(new Point(430, 280)));
            editor.Dispatcher.Invoke(() => { }, DispatcherPriority.ApplicationIdle);
            editor.UpdateLayout();
        }
        var select = typeof(EditorWindow).GetMethod("Select", BindingFlags.NonPublic | BindingFlags.Instance)!;
        foreach (string tool in new[] { "Cloud", "Arrow", "Step" })
        {
            Tool("Select");
            select.Invoke(editor, [null]);
            canvas.Children.Clear();
            if (tool != "Cloud") ((ComboBox)editor.FindName("LineStyleBox")).SelectedIndex = 0;
            Drag(tool);
            var mark = Assert.Single(canvas.Children.Cast<UIElement>());
            Tool("Select");
            select.Invoke(editor, [mark]);
            editor.Dispatcher.Invoke(() => { }, DispatcherPriority.ApplicationIdle);
            var bar = ((Canvas)editor.FindName("OverlayCanvas")).Children.OfType<Border>()
                .Single(b => System.Windows.Automation.AutomationProperties.GetName(b) == "Selection actions");
            Assert.True(bar.IsVisible, tool);
            seen.Clear();
            Row("QuickBar", host: bar);
            Row("EditorFormatRow");
        }
        Drag("Text");
        Assert.True(((ComboBox)editor.FindName("FontSizeBox")).IsVisible);
        Row("EditorFormatRow");
        foreach (string key in new[] { "FontFamilyBox", "FontSizeBox" })
        {
            var combo = (ComboBox)editor.FindName(key);
            combo.IsDropDownOpen = true;
            var popup = (Popup)combo.Template.FindName("PART_Popup", combo);
            PopupCard(popup);
            foreach (ComboBoxItem item in combo.Items)
                if (item.IsVisible) Leaf(item, Descendants(item).OfType<TextBlock>().Single(), key + " item");
            combo.IsDropDownOpen = false;
        }
    }

    private static IEnumerable<FrameworkElement> Descendants(DependencyObject root, bool stopAtControls = false)
    {
        for (int i = 0; i < VisualTreeHelper.GetChildrenCount(root); i++)
        {
            var child = VisualTreeHelper.GetChild(root, i);
            if (child is FrameworkElement e && e.IsVisible) yield return e;
            if (stopAtControls && child is Control) continue;
            foreach (var nested in Descendants(child, stopAtControls)) yield return nested;
        }
    }

    private static (double Center, double Mass) Ink(FrameworkElement pill, int dpi, double left, double right, FrameworkElement? leaf = null)
    {
        double scale = dpi / 96d;
        int w = (int)Math.Ceiling(pill.ActualWidth * scale);
        int h = (int)Math.Ceiling(pill.ActualHeight * scale);
        var bitmap = new RenderTargetBitmap(w, h, dpi, dpi, PixelFormats.Pbgra32);
        leaf ??= pill;
        // VisualBrush's absolute viewbox includes the offset in the immediate parent.
        // Reproduce the arranged position in the cell, including Viewbox scaling.
        var bounds = new Rect((Point)VisualTreeHelper.GetOffset(leaf), leaf.RenderSize);
        Rect target = leaf == pill ? new Rect(pill.RenderSize) : leaf.TransformToAncestor(pill).TransformBounds(new Rect(leaf.RenderSize));
        var visual = new DrawingVisual();
        using (var dc = visual.RenderOpen())
            dc.DrawRectangle(new VisualBrush(leaf) { ViewboxUnits = BrushMappingMode.Absolute, Viewbox = bounds }, null, target);
        bitmap.Render(visual);
        var pixels = new byte[w * h * 4];
        bitmap.CopyPixels(pixels, w * 4, 0);
        int top = h, bottom = -1;
        double sum = 0, moment = 0;
        for (int y = 0; y < h; y++)
        for (int x = (int)Math.Ceiling(left * scale); x < (int)(right * scale); x++)
        {
            int i = (y * w + x) * 4;
            // For the intact pill, reject its dark surface but retain both white and
            // selected blue ink. Isolated parts instead paint onto transparent pixels.
            int weight = leaf == pill ? Math.Max(pixels[i + 1], pixels[i + 2]) - 85 : pixels[i + 3] - 25;
            if (weight <= 0) continue;
            top = Math.Min(top, y);
            bottom = Math.Max(bottom, y);
            moment += (y + 0.5) * weight;
            sum += weight;
        }
        Assert.True(sum > 0, $"Missing ink for {pill.Name} {leaf.GetType().Name} {leaf.Name} at {dpi} DPI.");
        if (leaf is Rectangle { Width: 1 } rule)
        {
            Assert.True(rule.UseLayoutRounding && rule.SnapsToDevicePixels);
            // Count every nontransparent column through the divider, including faint edges.
            var columns = Enumerable.Range(0, w).Select(x => pixels[((h / 2) * w + x) * 4 + 3])
                .Where(a => a != 0).ToArray();
            Assert.Equal((int)Math.Round(scale), columns.Length);
            Assert.All(columns, a => Assert.Equal(((SolidColorBrush)rule.Fill).Color.A, a));
        }
        double mid = pill.ActualHeight * scale / 2;
        return ((top + bottom + 1) / 2d - mid, moment / sum - mid);
    }
}
