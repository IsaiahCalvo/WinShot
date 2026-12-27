using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Shapes;
using System.Windows.Threading;
using WinShot.Capture;
using WinShot.Core;
using WinShot.Editor;
using WinShot.Editor.Background;
using WinShot.Ocr;
using WinShot.Overlay;
using WinShot.Recording;
using Xunit;
using SD = System.Drawing;
using WF = System.Windows.Forms;

namespace WinShot.Tests;

[Collection(nameof(ReleasePublishCollection))]
public partial class Track2UnifiedParityTests
{
    private static void RunWinFormsSta(Action body)
    {
        Exception? failure = null;
        var thread = new Thread(() =>
        {
            try { body(); }
            catch (Exception ex) { failure = ex; }
        });
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        thread.Join();
        if (failure is not null)
            throw new Exception("STA test failed", failure);
    }

    private static (SettingsService Settings, HistoryService History, string Root) CreateTempServices()
    {
        string root = System.IO.Path.Combine(System.IO.Path.GetTempPath(), "winshot-track2-" + Guid.NewGuid().ToString("N"));
        string histDir = System.IO.Path.Combine(root, "history");
        Directory.CreateDirectory(histDir);
        var settings = new SettingsService();
        var history = new HistoryService(settings, () => histDir);
        return (settings, history, root);
    }

    private static void CleanupDir(string root)
    {
        try { if (Directory.Exists(root)) Directory.Delete(root, recursive: true); }
        catch { }
    }

    // ------------------------------------------------------------------ WPF Suite (isolated child Application)

    [Fact]
    public async Task WpfEditorAndComposerUnifiedParitySuite()
    {
        // WPF permits one Application per AppDomain; isolate in a child vstest host so
        // ThemedWindowTests keeps sole ownership of Application in the main runner process.
        const string marker = "WINSHOT_TRACK2_WPF_CHILD";
        if (Environment.GetEnvironmentVariable(marker) != "1")
        {
            var start = new ProcessStartInfo("dotnet")
            {
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                ArgumentList =
                {
                    "vstest",
                    GetType().Assembly.Location,
                    $"--Tests:{GetType().FullName}.{nameof(WpfEditorAndComposerUnifiedParitySuite)}",
                },
            };
            start.Environment[marker] = "1";
            using var child = Process.Start(start)!;
            var stdout = child.StandardOutput.ReadToEndAsync();
            var stderr = child.StandardError.ReadToEndAsync();
            try { await child.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(90)); }
            catch (TimeoutException) { child.Kill(entireProcessTree: true); throw; }
            string report = await stdout + await stderr;
            Assert.True(child.ExitCode == 0 && report.Contains("Passed"), report);
            return;
        }

        var done = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var thread = new Thread(() =>
        {
            var prevAnim = Motion.AnimationsEnabled;
            try
            {
                var app = new Application { ShutdownMode = ShutdownMode.OnExplicitShutdown };
                SynchronizationContext.SetSynchronizationContext(new DispatcherSynchronizationContext(app.Dispatcher));
                ThemeResources.EnsureLoaded();
                Motion.AnimationsEnabled = () => false;

                VerifyColorPickerZeroJumpAndMacPolish();
                VerifyRotationPillLivePreviewAndUndo();
                VerifyOffsetPreservingResize();
                VerifyUnifiedCanvasFillRoundTripAndUndo();
                VerifyEditorCopyToQuickAccessHandoff();
                VerifyBackgroundComposerApplyGating();
                VerifyOpaqueHexRestoresMarkOpacity();
                VerifyGroupFrameAndCounterResize();
                VerifyWholeWindowMotionAndRepeatedClose();

                app.Shutdown();
                done.SetResult();
            }
            catch (Exception ex) { done.SetException(ex); }
            finally { Motion.AnimationsEnabled = prevAnim; }
        });
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        await done.Task;
    }

    private static void VerifyColorPickerZeroJumpAndMacPolish()
    {
        var (settings, history, root) = CreateTempServices();
        try
        {
            var editor = new EditorWindow(new SD.Bitmap(200, 140), settings, history) { ShowInTaskbar = false };
            try
            {
                var card = (Border)editor.FindName("ColorPickerCard")!;
                var host = (Grid)editor.FindName("ColorPickerModeHost")!;
                var gridBtn = (RadioButton)editor.FindName("PickerGridModeBtn")!;
                var specBtn = (RadioButton)editor.FindName("PickerSpectrumModeBtn")!;
                var hexBox = (TextBox)editor.FindName("ColorPickerHex")!;
                var preview = (Rectangle)editor.FindName("ColorPickerPreview")!;
                var checker = (Rectangle)editor.FindName("ColorPickerPreviewChecker")!;
                var svCursor = (Grid)editor.FindName("SvCursor")!;
                var hueCursor = (Ellipse)editor.FindName("HueCursor")!;
                var hueValue = (TextBlock)editor.FindName("PickerHueValue")!;
                var opacitySlider = (Slider)editor.FindName("PickerOpacitySlider")!;
                var svHueRect = (Rectangle)editor.FindName("SvHueRect")!;

                // Fixed mode host 260x172 inside fixed popover shell 284x355.
                Assert.Equal(260, host.Width);
                Assert.Equal(172, host.Height);
                Assert.Equal(284, card.Width);
                Assert.Equal(355, card.Height);
                Assert.NotNull(checker.Fill);

                // Dual-stroke SV cursor (outer dark ring + inner white ring) + dark 1px border on HueCursor.
                Assert.Equal(2, svCursor.Children.OfType<Ellipse>().Count());
                Assert.Equal(1.0, hueCursor.StrokeThickness);
                Assert.NotNull(hueCursor.Stroke);

                // Switching Preset <-> Spectrum never changes card or host dimensions.
                specBtn.IsChecked = true;
                Assert.Equal(284, card.Width);
                Assert.Equal(355, card.Height);
                Assert.Equal(260, host.Width);
                Assert.Equal(172, host.Height);
                gridBtn.IsChecked = true;
                Assert.Equal(284, card.Width);
                Assert.Equal(355, card.Height);

                var flags = BindingFlags.Instance | BindingFlags.NonPublic;
                typeof(EditorWindow).GetMethod("BuildColorPickerPalette", flags)!.Invoke(editor, null);

                // Typing valid #RRGGBB immediately syncs SvCursor, HueCursor, SvHueRect, Hue readout, Opacity & Preview.
                hexBox.Text = "#00FF00"; // pure green -> Hue 120°
                Assert.Equal("120°", hueValue.Text);
                Assert.Equal(Color.FromRgb(0, 255, 0), ((SolidColorBrush)svHueRect.Fill).Color);
                Assert.Equal(Color.FromRgb(0, 255, 0), ((SolidColorBrush)preview.Fill).Color);
                Assert.Equal(100, opacitySlider.Value, 1);

                // Typing #AARRGGBB syncs opacity slider as well.
                hexBox.Text = "#800000FF";
                Assert.Equal("240°", hueValue.Text);
                Assert.InRange(opacitySlider.Value, 49, 51);

                // Transparent writes #00000000 (not #000000) and leaves preview transparent over checkerboard.
                typeof(EditorWindow).GetMethod("SyncColorPickerInputs", flags)!.Invoke(editor, [Colors.Transparent, false]);
                Assert.Equal("#00000000", hexBox.Text);
                Assert.Equal(Brushes.Transparent, preview.Fill);
            }
            finally { editor.Close(); }
        }
        finally { CleanupDir(root); }
    }

    private static void VerifyRotationPillLivePreviewAndUndo()
    {
        var (settings, history, root) = CreateTempServices();
        try
        {
            var editor = new EditorWindow(new SD.Bitmap(300, 200), settings, history) { ShowInTaskbar = false };
            try
            {
                var canvas = (Canvas)editor.FindName("AnnotationCanvas")!;
                var rotationInput = (TextBox)editor.FindName("RotationInput")!;
                var flags = BindingFlags.Instance | BindingFlags.NonPublic;
                var undoStack = (System.Collections.IList)typeof(EditorWindow).GetField("_undoStack", flags)!.GetValue(editor)!;

                var rect = AnnotationFactory.CreateBoxShape(
                    AnnotationData.TypeRectangle, new Rect(0, 0, 80, 40),
                    Colors.Red, Colors.Transparent, 2, LineBorderStyle.Solid, 8);
                Canvas.SetLeft(rect, 60);
                Canvas.SetTop(rect, 50);
                rect.Tag = new AnnotationData
                {
                    Type = AnnotationData.TypeRectangle,
                    Rect = [60, 50, 80, 40],
                    Color = "#FFFF0000",
                    Thickness = 2,
                };
                canvas.Children.Add(rect);

                typeof(EditorWindow).GetMethod("Select", flags)!.Invoke(editor, [rect]);
                var onFocus = typeof(EditorWindow).GetMethod("OnRotationInputFocus", flags)!;
                var onCommit = typeof(EditorWindow).GetMethod("CommitRotationInput", flags)!;

                // Focus at 0° -> typing "30" then "45" live-previews immediately with 0 undo entries until commit.
                onFocus.Invoke(editor, [rotationInput, null!]);
                Assert.Empty(undoStack);
                rotationInput.Text = "30";
                Assert.Equal(30, AnnotationTransform.AngleOf(rect), 3);
                Assert.Empty(undoStack);
                rotationInput.Text = "45";
                Assert.Equal(45, AnnotationTransform.AngleOf(rect), 3);
                Assert.Empty(undoStack);

                // Commit pushes ONE single undo entry.
                onCommit.Invoke(editor, [false]);
                Assert.Single(undoStack);
                Assert.Equal(45, AnnotationTransform.AngleOf(rect), 3);

                // Invalid draft keeps last valid preview (90°) and reverts to startAngle (45°) with ZERO new undo entries on commit.
                onFocus.Invoke(editor, [rotationInput, null!]);
                rotationInput.Text = "90";
                Assert.Equal(90, AnnotationTransform.AngleOf(rect), 3);
                rotationInput.Text = "abc";
                Assert.Equal(90, AnnotationTransform.AngleOf(rect), 3);
                onCommit.Invoke(editor, [false]);
                Assert.Equal(45, AnnotationTransform.AngleOf(rect), 3);
                Assert.Single(undoStack);

                var locked = AddTestRectangle(canvas, new Rect(160, 100, 70, 35), locked: true);
                onFocus.Invoke(editor, [rotationInput, null]);
                rotationInput.Text = "75";
                typeof(EditorWindow).GetMethod("Select", flags)!.Invoke(editor, [locked]);
                // A focus change can arrive after selection. It must leave the locked mark alone.
                typeof(EditorWindow).GetMethod("OnRotationInputBlur", flags)!.Invoke(editor, [rotationInput, null]);
                Assert.Equal(75, AnnotationTransform.AngleOf(rect), 3);
                Assert.Equal(0, AnnotationTransform.AngleOf(locked), 3);
                Assert.Equal(2, undoStack.Count);
                typeof(EditorWindow).GetField("_sourceOperationActive", flags)!.SetValue(editor, false);
                ((Task)typeof(EditorWindow).GetMethod("UndoAsync", flags)!.Invoke(editor, null)!).GetAwaiter().GetResult();
                Assert.Equal(45, AnnotationTransform.AngleOf(rect), 3);
                Assert.Equal(0, AnnotationTransform.AngleOf(locked), 3);
            }
            finally { editor.Close(); }
        }
        finally { CleanupDir(root); }
    }

    private static void VerifyOffsetPreservingResize()
    {
        var (settings, history, root) = CreateTempServices();
        try
        {
            var editor = new EditorWindow(new SD.Bitmap(300, 200), settings, history) { ShowInTaskbar = false };
            try
            {
                var canvas = (Canvas)editor.FindName("AnnotationCanvas")!;
                var rect = AnnotationFactory.CreateBoxShape(
                    AnnotationData.TypeRectangle, new Rect(0, 0, 100, 60),
                    Colors.Blue, Colors.Transparent, 2, LineBorderStyle.Solid, 8);
                Canvas.SetLeft(rect, 40);
                Canvas.SetTop(rect, 40);
                rect.Tag = new AnnotationData
                {
                    Type = AnnotationData.TypeRectangle,
                    Rect = [40, 40, 100, 60],
                    Color = "#FF0000FF",
                    Thickness = 2,
                };
                canvas.Children.Add(rect);

                var flags = BindingFlags.Instance | BindingFlags.NonPublic;
                typeof(EditorWindow).GetMethod("Select", flags)!.Invoke(editor, [rect]);
                // Handle 2 is bottom-right (140, 100). Click 6px off-center at (146, 105).
                var press = new Point(146, 105);
                typeof(EditorWindow).GetMethod("BeginResize", flags)!.Invoke(editor, [2, press]);
                // Zero drag -> zero jump!
                typeof(EditorWindow).GetMethod("DragResize", flags)!.Invoke(editor, [press]);
                Assert.Equal(100, rect.Width, 2);
                Assert.Equal(60, rect.Height, 2);

                // Drag +20, +10 -> exact growth of +20, +10.
                typeof(EditorWindow).GetMethod("DragResize", flags)!.Invoke(editor, [new Point(166, 115)]);
                Assert.Equal(120, rect.Width, 2);
                Assert.Equal(70, rect.Height, 2);
            }
            finally { editor.Close(); }
        }
        finally { CleanupDir(root); }
    }

    private static void VerifyUnifiedCanvasFillRoundTripAndUndo()
    {
        var (settings, history, root) = CreateTempServices();
        string projPath = System.IO.Path.Combine(root, "canvas-fill-test.winshot");
        try
        {
            var editor = new EditorWindow(new SD.Bitmap(120, 80), settings, history) { ShowInTaskbar = false };
            try
            {
                var flags = BindingFlags.Instance | BindingFlags.NonPublic;
                var undoStack = (System.Collections.IList)typeof(EditorWindow).GetField("_undoStack", flags)!.GetValue(editor)!;
                Assert.Empty(undoStack);

                // Changing Canvas Fill pushes an undo entry (marks editor dirty).
                editor.SetCanvasFill(EditorWindow.CanvasFillMode.Black);
                Assert.Single(undoStack);

                editor.SetCanvasFill(EditorWindow.CanvasFillMode.Custom, Color.FromRgb(0x33, 0x66, 0x99));
                Assert.Equal(2, undoStack.Count);

                // Save .winshot and reopen -> fill mode + custom hex preserved.
                object snap = typeof(EditorWindow).GetMethod("CreateProjectSnapshot", flags)!.Invoke(editor, null)!;
                Type snapType = snap.GetType();
                using var snapSrc = (SD.Bitmap)snapType.GetProperty("Source")!.GetValue(snap)!;
                var doc = (ProjectDocument)snapType.GetProperty("Document")!.GetValue(snap)!;
                var imgs = (IReadOnlyList<System.Windows.Media.Imaging.BitmapSource>)snapType.GetProperty("Images")!.GetValue(snap)!;
                Assert.Equal("Custom", doc.CanvasFillMode);
                Assert.Equal("#336699", doc.CanvasFillCustomColor);
                ProjectSerializer.Save(projPath, snapSrc, doc, imgs);

                var reopened = EditorWindow.OpenProject(projPath, settings, history);
                Assert.NotNull(reopened);
                try
                {
                    Assert.Equal(EditorWindow.CanvasFillMode.Custom,
                        typeof(EditorWindow).GetField("_canvasFillMode", flags)!.GetValue(reopened!));
                    Assert.Equal(Color.FromRgb(0x33, 0x66, 0x99),
                        typeof(EditorWindow).GetField("_customCanvasFill", flags)!.GetValue(reopened!));
                }
                finally { reopened!.Close(); }
            }
            finally { editor.Close(); }
        }
        finally { CleanupDir(root); }
    }

    private static void VerifyEditorCopyToQuickAccessHandoff()
    {
        var (settings, history, root) = CreateTempServices();
        try
        {
            var flags = BindingFlags.Instance | BindingFlags.NonPublic;
            var onCopyAsync = typeof(EditorWindow).GetMethod("OnCopyAsync", flags)!;

            // Success path: copies once, sets checkmark, stages bitmap, reveals card, closes editor.
            var editor = new EditorWindow(new SD.Bitmap(160, 100), settings, history) { ShowInTaskbar = false };
            typeof(EditorWindow).GetField("_sourceOperationActive", flags)!.SetValue(editor, false);
            int clipCalls = 0, stageCalls = 0, revealCalls = 0;
            editor.CopyCheckmarkDwellMs = 0;
            editor.CopyClipboardActionForTest = _ => { clipCalls++; return Task.CompletedTask; };
            editor.CopyToQuickAccessStage = bmp =>
            {
                stageCalls++;
                bmp.Dispose();
                return new SD.Rectangle(1600, 900, 220, 140);
            };
            editor.CopyToQuickAccessReveal = () => revealCalls++;

            ((Task)onCopyAsync.Invoke(editor, null)!).GetAwaiter().GetResult();

            Assert.Equal(1, clipCalls);
            Assert.Equal(1, stageCalls);
            Assert.Equal(1, revealCalls);
            var copyIcon = Assert.IsType<MorphIconControl>(((Button)editor.FindName("BtnCopy")!).Content);
            Assert.Equal(MorphIcon.Check, copyIcon.Icon);

            // Failure path: clipboard failure keeps editor open and does not stage/reveal.
            var editor2 = new EditorWindow(new SD.Bitmap(160, 100), settings, history) { ShowInTaskbar = false };
            typeof(EditorWindow).GetField("_sourceOperationActive", flags)!.SetValue(editor2, false);
            try
            {
                int stage2 = 0, reveal2 = 0;
                editor2.CopyCheckmarkDwellMs = 0;
                editor2.CopyClipboardActionForTest = _ => Task.FromException(new InvalidOperationException("Clipboard locked"));
                editor2.CopyToQuickAccessStage = bmp => { stage2++; bmp.Dispose(); return new SD.Rectangle(0, 0, 100, 100); };
                editor2.CopyToQuickAccessReveal = () => reveal2++;

                ((Task)onCopyAsync.Invoke(editor2, null)!).GetAwaiter().GetResult();
                Assert.Equal(0, stage2);
                Assert.Equal(0, reveal2);
                Assert.False((bool)typeof(EditorWindow).GetField("_closed", flags)!.GetValue(editor2)!);
            }
            finally { editor2.Close(); }
        }
        finally { CleanupDir(root); }
    }

    private static void VerifyBackgroundComposerApplyGating()
    {
        var (settings, history, root) = CreateTempServices();
        try
        {
            // Standalone: Apply button is collapsed.
            var standalone = new BackgroundComposerWindow(new SD.Bitmap(80, 60), settings, history) { ShowInTaskbar = false };
            try
            {
                Assert.Equal(Visibility.Collapsed, ((Button)standalone.FindName("BtnApply")!).Visibility);
            }
            finally { standalone.Close(); }

            // Hosted (from Editor / Quick Access): Apply button is visible and invokes callback.
            SD.Bitmap? applied = null;
            var hosted = new BackgroundComposerWindow(new SD.Bitmap(80, 60), settings, history,
                onApply: bmp => applied = bmp)
            { ShowInTaskbar = false };
            try
            {
                var btnApply = (Button)hosted.FindName("BtnApply")!;
                Assert.Equal(Visibility.Visible, btnApply.Visibility);
                hosted.OnApply(btnApply, new RoutedEventArgs());
                Assert.NotNull(applied);
                Assert.True(applied!.Width >= 80 && applied.Height >= 60);
            }
            finally
            {
                applied?.Dispose();
                hosted.Close();
            }
        }
        finally { CleanupDir(root); }
    }

    // ------------------------------------------------------------------ Pure / WinForms Unit Tests

    [Fact]
    public void CanvasFillAndRotationPureRules()
    {
        var fallback = Color.FromRgb(0x60, 0x86, 0xBC);
        var (legacyMode, legacyColor) = EditorWindow.ParseCanvasFill("Dark", null, fallback);
        Assert.Equal(EditorWindow.CanvasFillMode.Custom, legacyMode);
        Assert.Equal(Color.FromRgb(0x18, 0x1A, 0x20), legacyColor);

        var (blackMode, _) = EditorWindow.ParseCanvasFill("Black", "#123456", fallback);
        Assert.Equal(EditorWindow.CanvasFillMode.Black, blackMode);

        Assert.Equal(
            new[] { "Auto", "Transparent", "White", "Black", "Custom" },
            Enum.GetNames<EditorWindow.CanvasFillMode>());

        Assert.True(EditorWindow.TryParseRotationDraft("-45.5", out double parsed));
        Assert.Equal(-45.5, parsed, 4);
        Assert.False(EditorWindow.TryParseRotationDraft("NaN", out _));
        Assert.False(EditorWindow.TryParseRotationDraft("abc", out _));

        Assert.Equal(45, AnnotationRotation.ShiftStepDegrees(isGroup: false));
        Assert.Equal(15, AnnotationRotation.ShiftStepDegrees(isGroup: true));
        Assert.Equal(45, AnnotationRotation.SoftSnapShift(43, isGroup: false));
        Assert.Equal(41, AnnotationRotation.SoftSnapShift(41, isGroup: false));
        Assert.Equal(15, AnnotationRotation.SoftSnapShift(17, isGroup: true));
    }

    [Fact]
    public void ScreenColorResults_WcagAndApcaContrast_SetBackgroundAndSwap()
    {
        string bw = ScreenColorResultsWindow.FormatContrastReadout(SD.Color.Black, SD.Color.White);
        Assert.Contains("WCAG 21.00:1", bw);
        Assert.Contains("APCA +", bw);
        Assert.EndsWith("Lc", bw);

        string wb = ScreenColorResultsWindow.FormatContrastReadout(SD.Color.White, SD.Color.Black);
        Assert.Contains("WCAG 21.00:1", wb);
        Assert.Contains("APCA -", wb);

        RunWinFormsSta(() =>
        {
            var prevAnim = Motion.AnimationsEnabled;
            Motion.AnimationsEnabled = () => false;
            try
            {
                using var win = new ScreenColorResultsWindow(() => { }, () => { });
                win.Display(SD.Color.Black, [SD.Color.Black, SD.Color.White]);
                Assert.Contains("WCAG 21.00:1", win.ContrastReadoutText);

                var setBg = win.Controls.OfType<WF.Panel>()
                    .SelectMany(p => p.Controls.OfType<DarkButton>())
                    .Single(b => b.AccessibleName == "Set Background");
                var swap = win.Controls.OfType<WF.Panel>()
                    .SelectMany(p => p.Controls.OfType<DarkButton>())
                    .Single(b => b.AccessibleName == "Swap");

                setBg.PerformClick();
                Assert.Equal(SD.Color.Black.ToArgb(), win.ContrastBackground.ToArgb());
                Assert.Contains("WCAG 1.00:1", win.ContrastReadoutText);

                win.Display(SD.Color.White, [SD.Color.Black, SD.Color.White]);
                Assert.Contains("APCA -", win.ContrastReadoutText);
                swap.PerformClick();
                Assert.Equal(SD.Color.White.ToArgb(), win.ContrastBackground.ToArgb());
                Assert.Contains("APCA +", win.ContrastReadoutText);
            }
            finally { Motion.AnimationsEnabled = prevAnim; }
        });
    }

    [Fact]
    public void Measure_TwoPointPixelContrastSampler_FormatsAndSamplesCleanly()
    {
        Assert.Equal(
            "WCAG 21.0:1 · #000000 → #FFFFFF",
            FastRegionSelectorDialog.FormatTwoPointContrast(SD.Color.Black, SD.Color.White));

        using var bmp = new SD.Bitmap(100, 100);
        using (var g = SD.Graphics.FromImage(bmp))
        {
            g.Clear(SD.Color.White);
            using var dark = new SD.SolidBrush(SD.Color.Black);
            g.FillRectangle(dark, 0, 0, 50, 100);
        }

        RunWinFormsSta(() =>
        {
            var prevAnim = Motion.AnimationsEnabled;
            Motion.AnimationsEnabled = () => false;
            try
            {
                using var selector = new FastRegionSelectorDialog(static () => Task.FromResult(new List<WindowInfo>()), null);
                selector.EnterMeasureForRender(bmp, new SD.Rectangle(0, 0, 100, 100), new SD.Point(10, 10));
                selector.SampleTwoPointContrastForTest(new SD.Point(10, 10));
                string? result = selector.SampleTwoPointContrastForTest(new SD.Point(80, 10));
                Assert.Equal("WCAG 21.0:1 · #000000 → #FFFFFF", result);
            }
            finally { Motion.AnimationsEnabled = prevAnim; }
        });
    }

    [Fact]
    public void OcrService_FiltersOutLinesWhoseCenterLiesInsideQrBoundingBox()
    {
        var qrBox = new SD.Rectangle(100, 100, 120, 120);
        var items = new (string Text, SD.Rectangle Bounds)[]
        {
            ("GarbledQRNoise1", new SD.Rectangle(120, 130, 40, 20)),
            ("Caption Below QR", new SD.Rectangle(100, 230, 120, 20)),
            ("EdgeOverlapOut", new SD.Rectangle(20, 120, 90, 20)),
        };

        var filtered = OcrService.FilterLinesInsideQrBoxes(items, x => x.Bounds, [qrBox]);
        Assert.Equal(2, filtered.Count);
        Assert.Equal("Caption Below QR", filtered[0].Text);
        Assert.Equal("EdgeOverlapOut", filtered[1].Text);
        Assert.True(OcrService.IsLineCenterInsideQr(items[0].Bounds, qrBox));
        Assert.False(OcrService.IsLineCenterInsideQr(items[1].Bounds, qrBox));
    }

    [Fact]
    public void CommandServer_ColorPickerAliasAndLoadClipboardThenOptions()
    {
        Assert.Equal("pick-color", CommandServer.ParseCommand("winshot://color-picker"));
        Assert.Equal("pick-color", CommandServer.ParseCommand("winshot://pick-color"));
        Assert.Equal("load-clipboard", CommandServer.ParseCommand("winshot://load-clipboard?then=edit"));

        var editOpts = CommandServer.ParseOptions("winshot://load-clipboard?then=edit");
        Assert.NotNull(editOpts.Then);
        Assert.True(editOpts.Then!.Value.Annotate);

        var pinOpts = CommandServer.ParseOptions("winshot://load-clipboard?then=pin");
        Assert.True(pinOpts.Then!.Value.Pin);

        var saveOpts = CommandServer.ParseOptions("winshot://load-clipboard?then=save");
        Assert.True(saveOpts.Then!.Value.Save);

        var overlayOpts = CommandServer.ParseOptions("winshot://load-clipboard?then=overlay");
        Assert.True(overlayOpts.Then!.Value.Overlay);
    }

    [Fact]
    public void VideoExportCrop_AspectRatiosAndSaveAsDestination()
    {
        var orig = VideoCropRect.Calculate(1920, 1080, null);
        Assert.False(orig.IsCropped);
        Assert.Equal(1920u, orig.Width);
        Assert.Equal(1080u, orig.Height);

        var sq = VideoCropRect.Calculate(1920, 1080, VideoCropRect.ParsePresetIndex(1));
        Assert.True(sq.IsCropped);
        Assert.Equal(1080u, sq.Width);
        Assert.Equal(1080u, sq.Height);
        Assert.Equal(420, sq.X);
        Assert.Equal(0, sq.Y);

        var portrait = VideoCropRect.Calculate(1920, 1080, VideoCropRect.ParsePresetIndex(4));
        Assert.True(portrait.IsCropped);
        Assert.Equal(0u, portrait.Width % 2);
        Assert.Equal(0u, portrait.Height % 2);
        Assert.Equal(1080u, portrait.Height);
        Assert.InRange(portrait.Width, 606u, 608u);

        Assert.Equal(3, VideoExportDestination.SaveAs);
    }

    [Fact]
    public void WindowHighlightCornerRadius_QuickAccessFourCorners_AndRecordingSetupOverlayMath()
    {
        var work = new SD.Rectangle(0, 0, 1920, 1040);
        Assert.Equal(12f, FastRegionSelectorDialog.WindowHighlightCornerRadius(new SD.Rectangle(100, 100, 600, 400), work, 1.5), 2);
        Assert.Equal(5f, FastRegionSelectorDialog.WindowHighlightCornerRadius(new SD.Rectangle(100, 100, 10, 40), work, 1.5), 2);
        Assert.Equal(0f, FastRegionSelectorDialog.WindowHighlightCornerRadius(work, work, 1.5), 2);

        var size = new SD.Size(200, 125);
        var tl = QuickAccessOverlayLayout.Place(work, size, "top-left", 0, 96);
        var tr = QuickAccessOverlayLayout.Place(work, size, "top-right", 0, 96);
        Assert.Equal(tl.Y, tr.Y);
        Assert.True(tl.X < 50);
        Assert.True(tr.X > 1650);

        var region = new SD.Rectangle(200, 200, 640, 360);
        Assert.Equal(new SD.Rectangle(210, 195, 640, 360), RecordingSetupOverlay.ApplyNudge(region, work, 10, -5));
        var grown = RecordingSetupOverlay.ApplyBracketResize(region, work, 10, aspectRatio: null);
        Assert.Equal(660, grown.Width);
        Assert.Equal(380, grown.Height);
        var snapped = RecordingSetupOverlay.SnapToNearestEdge(
            new SD.Rectangle(12, 10, 640, 360), work, [new SD.Rectangle(0, 0, 650, 370)]);
        Assert.Equal(0, snapped.Left);
        Assert.Equal(0, snapped.Top);
    }
}
