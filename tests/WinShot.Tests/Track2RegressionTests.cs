using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Shapes;
using System.Windows.Threading;
using WinShot.Capture;
using WinShot.Core;
using WinShot.Editor;
using WinShot.Editor.Background;
using WinShot.Overlay;
using WinShot.Recording;
using Xunit;
using SD = System.Drawing;
using WF = System.Windows.Forms;

namespace WinShot.Tests;

public partial class Track2UnifiedParityTests
{
    private const BindingFlags InstancePrivate = BindingFlags.Instance | BindingFlags.NonPublic;

    [Fact]
    public void SizeChipTemplateBelongsToItsDispatcher()
    {
        var templateProperty = typeof(EditorWindow).GetProperty("SizeChipTemplate", BindingFlags.Static | BindingFlags.NonPublic)!;
        ControlTemplate? first = null;
        RunWinFormsSta(() =>
        {
            first = (ControlTemplate)templateProperty.GetValue(null)!;
            Assert.Same(first, new Button { Template = first }.Template);
        });
        RunWinFormsSta(() =>
        {
            var second = (ControlTemplate)templateProperty.GetValue(null)!;
            Assert.NotSame(first, second);
            Assert.Same(second, new Button { Template = second }.Template);
        });
    }

    [Fact]
    public void TrayReopensRecentColorsAndContinuesRefreshing()
    {
        RunWinFormsSta(() =>
        {
            using var menu = new WF.ContextMenuStrip();
            var recent = new WF.ToolStripMenuItem("Recent colors");
            menu.Items.Add(recent);
            int refreshes = 0;
            SD.Color clicked = default;
            menu.Opening += (_, _) => App.PopulateRecentColors(
                recent, [SD.Color.Red, SD.Color.Blue], color => clicked = color, 96);
            menu.Opening += (_, _) => refreshes++;

            menu.Show(new SD.Point(20, 20));
            var oldItems = recent.DropDownItems.Cast<WF.ToolStripItem>().ToArray();
            Assert.Equal(2, oldItems.Length);
            menu.Close();
            menu.Show(new SD.Point(20, 20));
            Assert.Equal(2, refreshes);
            Assert.Equal(2, recent.DropDownItems.Count);
            foreach (var item in oldItems) Assert.True(item.IsDisposed);
            recent.DropDownItems[1].PerformClick();
            Assert.Equal(SD.Color.Blue, clicked);
        });
    }

    [Fact]
    public void RecordingSetupInteriorReceivesMouseInputWithMinimalTint()
    {
        RunWinFormsSta(() =>
        {
            var bounds = WF.Screen.PrimaryScreen!.Bounds;
            var region = new SD.Rectangle(bounds.X + 40, bounds.Y + 40, 220, 160);
            using var setup = new RecordingSetupOverlay(bounds, region);
            setup.Show();
            WF.Application.DoEvents();

            var center = new SD.Point(region.X + 100, region.Y + 80);
            Assert.Equal(setup.Handle, WindowFromPoint(center));
            const uint wmLeftDown = 0x0201, wmLeftUp = 0x0202, wmMouseMove = 0x0200, wmLeftDoubleClick = 0x0203;
            static nint PointParam(SD.Point p) => p.X | (p.Y << 16);
            var press = setup.PointToClient(center);
            var moved = press + new SD.Size(23, 17);
            SendMessage(setup.Handle, wmLeftDown, 1, PointParam(press));
            SendMessage(setup.Handle, wmMouseMove, 1, PointParam(moved));
            SendMessage(setup.Handle, wmLeftUp, 0, PointParam(moved));
            Assert.Equal(region with { X = region.X + 23, Y = region.Y + 17 }, setup.RegionRect);
            int starts = 0;
            setup.StartRecordingRequested += () => starts++;
            SendMessage(setup.Handle, wmLeftDoubleClick, 1, PointParam(moved));
            SendMessage(setup.Handle, wmLeftUp, 0, PointParam(moved));
            Assert.Equal(1, starts);
        });
    }

    [Fact]
    public void ExportedVideoCardEditsNewPathAndShowsNewSize()
    {
        RunWinFormsSta(() =>
        {
            var (settings, _, root) = CreateTempServices();
            try
            {
                string original = System.IO.Path.Combine(root, "original.mp4");
                string exported = System.IO.Path.Combine(root, "exported.mp4");
                File.WriteAllBytes(original, new byte[1024]);
                File.WriteAllBytes(exported, new byte[2048]);
                using var card = FastQuickActionsWindow.CreateForMediaFile(original, new SD.Bitmap(24, 24),
                    settings, canEdit: true, duration: TimeSpan.FromSeconds(10));
                Assert.Contains(MediaCardStrip.FormatSize(1024), card.AccessibleDescription);
                string? edited = null;
                RecordingCompletionOverlay.WireEdit(card, path => edited = path, null);
                int stale = card.BeginMediaFileUpdate(original)!.Value;
                int revision = card.BeginMediaFileUpdate(exported)!.Value;
                Assert.Contains(MediaCardStrip.FormatSize(2048), card.AccessibleDescription);
                var stalePreview = card.CompleteMediaFileUpdateAsync(stale, new SD.Bitmap(12, 12), TimeSpan.FromSeconds(10));
                var currentPreview = card.CompleteMediaFileUpdateAsync(revision, new SD.Bitmap(30, 30), TimeSpan.FromSeconds(5));
                PumpUntil(() => stalePreview.IsCompleted && currentPreview.IsCompleted);
                Task.WhenAll(stalePreview, currentPreview).GetAwaiter().GetResult();
                Assert.Contains(MediaCardStrip.FormatDuration(TimeSpan.FromSeconds(5)), card.AccessibleDescription);
                typeof(FastQuickActionsWindow).GetMethod("RequestEdit", InstancePrivate)!.Invoke(card, null);
                Assert.Equal(exported, edited);
            }
            finally { CleanupDir(root); }
        });
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void DisplayPickerDefersCancelResultUntilFadeCompletes(bool escape)
    {
        RunWinFormsSta(() =>
        {
            var prior = Motion.AnimationsEnabled;
            Motion.AnimationsEnabled = () => true;
            try
            {
                using var dialog = new FastDisplayPickerDialog(forRecording: false);
                Exception? failure = null;
                using var quit = new WF.Timer { Interval = 5000 };
                quit.Tick += (_, _) =>
                {
                    quit.Stop();
                    failure = new TimeoutException("Display picker did not complete its cancel fade.");
                    dialog.DialogResult = WF.DialogResult.Cancel;
                };
                dialog.Shown += (_, _) =>
                {
                    try
                    {
                        if (escape)
                            Assert.True((bool)typeof(FastDisplayPickerDialog).GetMethod("ProcessDialogKey", InstancePrivate)!
                                .Invoke(dialog, [WF.Keys.Escape])!);
                        else
                            Descendants(dialog).OfType<DarkButton>().Single(button => button.Text == "Cancel").PerformClick();
                        Assert.Equal(WF.DialogResult.None, dialog.DialogResult);
                        Assert.True(dialog.Visible);
                    }
                    catch (Exception ex)
                    {
                        failure = ex;
                        dialog.DialogResult = WF.DialogResult.Cancel;
                    }
                };
                quit.Start();
                Assert.Equal(WF.DialogResult.Cancel, dialog.ShowDialog());
                Assert.Null(failure);
            }
            finally { Motion.AnimationsEnabled = prior; }
        });
    }

    [Fact]
    public void ColorResultsFadeReversesFromCurrentOpacity()
    {
        RunWinFormsSta(() =>
        {
            var prior = Motion.AnimationsEnabled;
            Motion.AnimationsEnabled = () => true;
            try
            {
                using var window = new ScreenColorResultsWindow(() => { }, () => { });
                window.Shown += (_, _) => Assert.True(window.Opacity < 1d);
                window.Display(SD.Color.Blue, [SD.Color.Blue]);
                PumpUntil(() => window.Opacity == 1d);
                window.HideResults();
                PumpUntil(() => window.Opacity is > 0 and < 1d);
                double before = window.Opacity;
                window.Display(SD.Color.Red, [SD.Color.Red]);
                Assert.Equal(before, window.Opacity);
                PumpUntil(() => window.Opacity == 1d);
            }
            finally { Motion.AnimationsEnabled = prior; }
        });
    }

    [Fact]
    public void DisplayRecordingDisposesSetupBeforeCountdown()
    {
        RunWinFormsSta(() =>
        {
            var (settings, history, root) = CreateTempServices();
            var prior = Motion.AnimationsEnabled;
            Motion.AnimationsEnabled = () => false;
            var controller = new RecordingController(settings, history);
            FastRecordingOptionsDialog? options = null;
            try
            {
                settings.Current.RecordingCountdownSeconds = 3;
                RecordingSetupOverlay? setup = null;
                bool countdownOpened = false, setupDisposedAtCountdown = false;
                using var drive = new WF.Timer { Interval = 10 };
                drive.Tick += (_, _) =>
                {
                    var forms = WF.Application.OpenForms.Cast<WF.Form>().ToArray();
                    if (forms.OfType<FastDisplayPickerDialog>().FirstOrDefault() is { } picker)
                        Descendants(picker).OfType<DarkButton>().Single(btn => btn.Text == "Record all displays").PerformClick();
                    if (forms.OfType<FastRecordingOptionsDialog>().FirstOrDefault(form => form.Visible) is { } dialog)
                    {
                        options = dialog;
                        setup = forms.OfType<RecordingSetupOverlay>().Single();
                        dialog.ConfirmStartRecording();
                    }
                    if (forms.OfType<FastRecordingCountdownWindow>().FirstOrDefault() is { } countdown)
                    {
                        countdownOpened = true;
                        setupDisposedAtCountdown = setup?.IsDisposed == true;
                        countdown.DialogResult = WF.DialogResult.Cancel;
                    }
                };
                drive.Start();
                var flow = (Task)typeof(RecordingController).GetMethod("StartDisplayFlowAsync", InstancePrivate)!
                    .Invoke(controller, [settings.Current])!;
                PumpUntil(() => flow.IsCompleted);
                flow.GetAwaiter().GetResult();
                Assert.True(countdownOpened);
                Assert.True(setupDisposedAtCountdown);
            }
            finally
            {
                controller.Shutdown();
                if (options is not null)
                {
                    var cache = typeof(FastRecordingOptionsDialog).GetField("_cached", BindingFlags.Static | BindingFlags.NonPublic)!;
                    if (ReferenceEquals(cache.GetValue(null), options)) cache.SetValue(null, null);
                    options.Dispose();
                }
                Motion.AnimationsEnabled = prior;
                CleanupDir(root);
            }
        });
    }

    private static IEnumerable<WF.Control> Descendants(WF.Control control) =>
        control.Controls.Cast<WF.Control>().SelectMany(child => Descendants(child).Prepend(child));

    private static void PumpUntil(Func<bool> done)
    {
        var timeout = Stopwatch.StartNew();
        while (!done() && timeout.Elapsed < TimeSpan.FromSeconds(5))
        {
            WF.Application.DoEvents();
            Thread.Sleep(10);
        }
        Assert.True(done(), "The window operation did not settle in five seconds.");
    }

    private static FrameworkElement AddTestRectangle(Canvas canvas, Rect box, bool locked = false)
    {
        var mark = AnnotationFactory.CreateBoxShape(AnnotationData.TypeRectangle, new Rect(box.Size),
            Colors.Blue, Colors.Transparent, 2, LineBorderStyle.Solid, 8);
        mark.Tag = new AnnotationData
        {
            Type = AnnotationData.TypeRectangle, Rect = [box.X, box.Y, box.Width, box.Height],
            Color = "#FF0000FF", Thickness = 2, Locked = locked,
        };
        Canvas.SetLeft(mark, box.X);
        Canvas.SetTop(mark, box.Y);
        canvas.Children.Add(mark);
        return mark;
    }

    private static void VerifyOpaqueHexRestoresMarkOpacity()
    {
        var (settings, history, root) = CreateTempServices();
        var editor = new EditorWindow(new SD.Bitmap(300, 200), settings, history) { ShowInTaskbar = false };
        try
        {
            editor.Show();
            var canvas = (Canvas)editor.FindName("AnnotationCanvas")!;
            var mark = AddTestRectangle(canvas, new Rect(50, 50, 100, 60));
            // Filled shapes may drop their stroke without becoming impossible to select.
            var meta = (AnnotationData)mark.Tag;
            meta.Fill = ShapeFillMode.Solid.ToString();
            meta.FillColor = "#FFFFFFFF";
            typeof(EditorWindow).GetMethod("Select", InstancePrivate)!.Invoke(editor, [mark]);
            var hex = (TextBox)editor.FindName("ColorPickerHex")!;
            var slider = (Slider)editor.FindName("PickerOpacitySlider")!;
            hex.Text = "#00000000";
            Assert.Equal(0, ((Color)ColorConverter.ConvertFromString(((AnnotationData)mark.Tag).Color!)).A);
            hex.Text = "#FF0000";
            Assert.Equal(100, slider.Value);
            Assert.Equal(Colors.Red, (Color)ColorConverter.ConvertFromString(((AnnotationData)mark.Tag).Color!));
        }
        finally
        {
            editor.Close();
            CleanupDir(root);
        }
    }

    private static void VerifyGroupFrameAndCounterResize()
    {
        var (settings, history, root) = CreateTempServices();
        var editor = new EditorWindow(new SD.Bitmap(380, 260), settings, history) { ShowInTaskbar = false };
        try
        {
            settings.Current.EditorSnapping = false;
            var canvas = (Canvas)editor.FindName("AnnotationCanvas")!;
            var mark = AddTestRectangle(canvas, new Rect(50, 60, 100, 70));
            var badge = AnnotationFactory.CreateStepBadge(1, Colors.Blue, 14, false);
            badge.Tag = new AnnotationData
            {
                Type = AnnotationData.TypeStep, Points = [[200, 120]], Number = 1, Thickness = 14,
                Color = "#FF0000FF", PointerAngle = CounterGeometry.DefaultPointerAngle,
            };
            Canvas.SetLeft(badge, 200);
            Canvas.SetTop(badge, 120);
            canvas.Children.Add(badge);
            typeof(EditorWindow).GetMethod("SelectMany", InstancePrivate)!.Invoke(editor, [new UIElement[] { mark, badge }]);
            var outline = (Rectangle)editor.FindName("SelectionRect")!;
            var begin = typeof(EditorWindow).GetMethod("BeginResize", InstancePrivate)!;
            var drag = typeof(EditorWindow).GetMethod("DragResize", InstancePrivate)!;
            var end = typeof(EditorWindow).GetMethod("EndResize", InstancePrivate)!;
            const int bottomRight = 2;
            var rotate = (int)typeof(EditorWindow).GetField("RotateHandleIndex", InstancePrivate | BindingFlags.Static)!.GetRawConstantValue()!;

            Point FramePoint(double x, double y)
            {
                var local = outline.RenderTransform.Transform(new Point(outline.Width * x, outline.Height * y));
                return new Point(Canvas.GetLeft(outline) + local.X, Canvas.GetTop(outline) + local.Y);
            }

            void ResizeTwiceAtSamePoint(double factor)
            {
                double oldWidth = badge.Width;
                Point corner = FramePoint(1, 1);
                Point anchor = FramePoint(0, 0);
                Point target = anchor + (corner - anchor) * factor;
                begin.Invoke(editor, [bottomRight, corner]);
                for (int i = 0; i < 3; i++)
                {
                    drag.Invoke(editor, [target]);
                    Assert.Equal(oldWidth * factor, badge.Width, 4);
                }
                end.Invoke(editor, null);
            }

            ResizeTwiceAtSamePoint(1.25);
            Point pivot = FramePoint(.5, .5);
            typeof(EditorWindow).GetField("_zoom", InstancePrivate)!.SetValue(editor, 1d);
            Point top = pivot - new Vector(0, 100);
            begin.Invoke(editor, [rotate, top]);
            drag.Invoke(editor, [AnnotationRotation.RotatePoint(top, pivot, 30)]);
            Assert.Equal(30, Assert.IsType<RotateTransform>(outline.RenderTransform).Angle, 4);
            end.Invoke(editor, null);
            Assert.Equal(30, Assert.IsType<RotateTransform>(outline.RenderTransform).Angle, 4);
            ResizeTwiceAtSamePoint(.8);
            Assert.Equal(30, Assert.IsType<RotateTransform>(outline.RenderTransform).Angle, 4);
            var handle = ((IList<Rectangle>)typeof(EditorWindow).GetField("_handleThumbs", InstancePrivate)!
                .GetValue(editor)!)[bottomRight];
            var handleCenter = new Point(Canvas.GetLeft(handle) + handle.Width / 2,
                Canvas.GetTop(handle) + handle.Height / 2);
            Assert.Equal(0, (FramePoint(1, 1) - handleCenter).Length, 4);
        }
        finally
        {
            editor.Close();
            CleanupDir(root);
        }
    }

    private static void VerifyWholeWindowMotionAndRepeatedClose()
    {
        var (settings, history, root) = CreateTempServices();
        var prior = Motion.AnimationsEnabled;
        Motion.AnimationsEnabled = () => true;
        try
        {
            var editor = new EditorWindow(new SD.Bitmap(160, 100), settings, history) { ShowInTaskbar = false };
            var composer = new BackgroundComposerWindow(new SD.Bitmap(160, 100), settings, history) { ShowInTaskbar = false };
            var video = new VideoEditorWindow(System.IO.Path.Combine(root, "fixture.mp4"), settings, history) { ShowInTaskbar = false };
            foreach (Window window in new Window[] { editor, video, composer })
            {
                window.SourceInitialized += (_, _) =>
                {
                    var handle = new WindowInteropHelper(window).Handle;
                    Assert.True(GetLayeredWindowAttributes(handle, out _, out byte alpha, out _),
                        $"{window.GetType().Name} could not read window alpha. Win32 error {Marshal.GetLastWin32Error()}; style {GetWindowLongPtr(handle, -20):X}.");
                    Assert.Equal(0, alpha);
                    Assert.Equal(.92, ((ScaleTransform)window.FindName("ShellScale")!).ScaleX, 3);
                };
                window.Show();
                PumpUntil(() => ((ScaleTransform)window.FindName("ShellScale")!).ScaleX >= .999);
                if (!ReferenceEquals(window, editor))
                {
                    var handle = new WindowInteropHelper(window).Handle;
                    SendMessage(handle, 0x112, 0xF060, 0);
                    SendMessage(handle, 0x112, 0xF060, 0);
                    Assert.True(window.IsVisible);
                    PumpUntil(() => !window.IsVisible);
                }
            }

            var order = new List<string>();
            SD.Bitmap? pending = null;
            editor.CopyCheckmarkDwellMs = 0;
            editor.CopyClipboardActionForTest = _ => Task.CompletedTask;
            editor.CopyToQuickAccessStage = bmp =>
            {
                pending = bmp;
                order.Add("stage");
                return new SD.Rectangle(200, 200, 170, 130);
            };
            editor.CopyToQuickAccessReveal = () =>
            {
                Assert.Equal(160, pending!.Width);
                order.Add("reveal");
            };
            editor.Closed += (_, _) => { order.Add("close"); pending?.Dispose(); };
            var copy = (Task)typeof(EditorWindow).GetMethod("OnCopyAsync", InstancePrivate)!.Invoke(editor, null)!;
            PumpUntil(() => copy.IsCompleted);
            copy.GetAwaiter().GetResult();
            var editorHandle = new WindowInteropHelper(editor).Handle;
            SendMessage(editorHandle, 0x112, 0xF060, 0);
            editor.Close();
            Assert.Equal(new[] { "stage" }, order);
            PumpUntil(() => order.Contains("close"));
            Assert.Equal(new[] { "stage", "reveal", "close" }, order);
        }
        finally
        {
            Motion.AnimationsEnabled = prior;
            CleanupDir(root);
        }
    }

    [DllImport("user32.dll")]
    private static extern nint WindowFromPoint(SD.Point point);

    [DllImport("user32.dll", EntryPoint = "SendMessageW")]
    private static extern nint SendMessage(nint window, uint message, nint wParam, nint lParam);

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetLayeredWindowAttributes(nint window, out uint colorKey, out byte alpha, out uint flags);

    [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW")]
    private static extern nint GetWindowLongPtr(nint window, int index);
}

