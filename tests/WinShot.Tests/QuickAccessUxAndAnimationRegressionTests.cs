using System.Diagnostics;
using System.Reflection;
using System.Runtime.ExceptionServices;
using System.Runtime.InteropServices;
using WinShot.Capture;
using WinShot.Core;
using WinShot.Overlay;
using Xunit;
using SD = System.Drawing;
using WF = System.Windows.Forms;

namespace WinShot.Tests;

[Collection("MotionRefcount")]
public class QuickAccessUxAndAnimationRegressionTests
{
    [Fact]
    public void MotionDeliversIntermediateFramesThroughTheUiQueue() => Sta(() =>
    {
        var previous = Motion.AnimationsEnabled;
        Motion.AnimationsEnabled = () => true;
        try
        {
            var samples = new List<double>();
            var clock = FrameClock.ForCurrentThread();
            bool done = false;
            using var animation = Motion.Run(Motion.GlideDurationMs, Motion.Linear, samples.Add,
                () => done = true, startOnFirstFrame: true);
            Assert.NotNull(animation);
            Assert.False(done);
            PumpUntil(() => done);
            Assert.True(samples.Count(x => x is > 0 and < 1) >= 3);
            Assert.Equal(samples.Order(), samples);
            Assert.Equal(1d, samples[^1]);
            Assert.Equal(0, clock.Count);
        }
        finally { Motion.AnimationsEnabled = previous; }
    });

    // Exercise the default policy too. Forcing animations on in every test masked
    // both regressions on a Windows session with client-area effects disabled.
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void FollowTimerGlidesAfterThePointerStops(bool windows) => Sta(() =>
    {
        Assert.Equal(200, Motion.GlideDurationMs);
        var cursor = FastRegionSelectorDialog.CursorProvider;
        var modifiers = FastRegionSelectorDialog.ModifiersProvider;
        FastRegionSelectorDialog.CursorProvider = () => SD.Point.Empty;
        FastRegionSelectorDialog.ModifiersProvider = () => WF.Keys.None;
        try
        {
            using var selector = new FastRegionSelectorDialog(() => Task.FromResult(new List<WindowInfo>()), null);
            var a = new SD.Rectangle(10, 15, 100, 80);
            var b = new SD.Rectangle(330, 165, 200, 150);
            Set(selector, "_currentScreen", SD.Point.Empty);
            Set(selector, "_paneHover", !windows);
            if (windows) Set(selector, "_mode", FastRegionSelectorDialog.SelectorMode.Window);
            void Hover(SD.Rectangle rect)
            {
                if (windows) selector.SetHoverWindow(new WindowInfo(IntPtr.Zero, "Display", rect));
                else Invoke(selector, "SetHoverPane", rect);
            }
            Hover(a);
            var tween = Field<RectangleTween>(selector, "_hoverTween");
            tween.Update(1f);
            Invoke(selector, "StartFollowMotion");
            var frames = new List<SD.Rectangle>();
            Field<FrameTimer>(selector, "_followTimer").Tick += (_, _) => frames.Add(tween.Current);
            Hover(b);
            Assert.True(tween.IsActive);
            Assert.Equal(a, tween.Current);
            PumpUntil(() => !tween.IsActive);
            Assert.True(frames.Where(r => r.X > a.X && r.X < b.X).Distinct().Count() >= 3);
            Assert.Equal(frames.OrderBy(r => r.X), frames);
            Assert.Equal(b, frames[^1]);
        }
        finally
        {
            FastRegionSelectorDialog.CursorProvider = cursor;
            FastRegionSelectorDialog.ModifiersProvider = modifiers;
        }
    });

    [Theory]
    [InlineData("close", "bottom-right")]
    [InlineData("escape", "bottom-right")]
    [InlineData("auto", "bottom-right")]
    [InlineData("close", "bottom-left")]
    public void DismissSlidesAndFadesBeforeDisposal(string route, string position) => Sta(() =>
    {
        var settings = Settings();
        settings.Current.OverlayPosition = position;
        settings.Current.OverlayAutoCloseAction = "close";
        using var card = new FastQuickActionsWindow(new SD.Bitmap(320, 200), settings);
        card.Show();
        PumpUntil(() => !Field<bool>(card, "_enterMotionRunning"));
        int start = card.Left;
        int sign = position == "bottom-left" ? -1 : 1;
        var travel = new List<int>();
        var opacity = new List<double>();
        card.LocationChanged += (_, _) =>
        {
            travel.Add((card.Left - start) * sign);
            opacity.Add(card.Opacity);
        };
        if (route == "auto") Invoke(card, "RunAutoCloseActionAsync");
        else if (route == "escape") Invoke(card, "OnOverlayKeyDown", card, new WF.KeyEventArgs(WF.Keys.Escape));
        else card.Close();
        Assert.False(card.IsDisposed);
        PumpUntil(() => card.IsDisposed);
        Assert.True(travel.Distinct().Count() >= 4);
        Assert.Equal(travel.Order(), travel);
        Assert.True(travel[^1] > card.Width);
        Assert.True(opacity.Distinct().Count() >= 3);
        Assert.Equal(opacity.OrderDescending(), opacity);
    });

    [Fact]
    public void HandoffClosesImmediately() => Sta(() =>
    {
        using var card = new FastQuickActionsWindow(new SD.Bitmap(320, 200), Settings());
        card.Show();
        card.CloseWithoutMotion();
        Assert.True(card.IsDisposed);
    });

    [Theory]
    [InlineData(null)]
    [InlineData("capture.mp4")]
    [InlineData("capture.gif")]
    public void NativeDoublePressAndSingleReleaseEditOnce(string? path) => Sta(() =>
    {
        var image = new SD.Bitmap(320, 200);
        using var card = path is null ? new FastQuickActionsWindow(image, Settings())
            : FastQuickActionsWindow.CreateForMediaFile(path, image, Settings(), canEdit: true);
        card.Show();
        Invoke(card, "SetHovering", true);
        int edits = 0;
        card.EditRequested += _ => edits++;
        var body = new SD.Point(card.Width / 2, card.Height / 4);
        Mouse(card, 0x201, body);
        Assert.True(Field<bool>(card, "_dragArmed"));
        Mouse(card, 0x202, body);
        Assert.Equal(0, edits);
        Mouse(card, 0x203, body);
        Assert.Equal(0, edits);
        Mouse(card, 0x202, body);
        Assert.Equal(1, edits);
    });

    [Fact]
    public void DoublePressOverAnyActionCannotFallThroughOrRepeatEdit() => Sta(() =>
    {
        using var card = new FastQuickActionsWindow(new SD.Bitmap(320, 200), Settings());
        card.Show();
        Invoke(card, "SetHovering", true);
        int edits = 0;
        card.EditRequested += _ => edits++;
        var body = new SD.Point(card.Width / 2, card.Height / 4);
        var buttons = Buttons(card).ToArray();
        Assert.Equal(5, buttons.Length);
        foreach (var button in buttons)
        {
            // Start on the body so a second press across a hit boundary also
            // exercises the guard. Do not actually save or change the clipboard.
            Mouse(card, 0x201, body);
            Mouse(card, 0x202, body);
            var point = new SD.Point(button.X + button.Width / 2, button.Y + button.Height / 2);
            Mouse(card, 0x203, point);
            Mouse(card, 0x202, point);
            Assert.False(Field<bool>(card, "_exitMotionStarted"));
            Assert.Equal(0, edits);
        }
        var edit = buttons[2];
        var at = new SD.Point(edit.X + edit.Width / 2, edit.Y + edit.Height / 2);
        foreach (int message in new[] { 0x201, 0x202, 0x203, 0x202 }) Mouse(card, message, at);
        Assert.Equal(1, edits);
    });

    [Fact]
    public void FirstThresholdMoveStartsDragWithoutWaitingForDoubleClick() => Sta(() =>
    {
        using var card = FastQuickActionsWindow.CreateForMediaFile("capture.mp4", new SD.Bitmap(320, 200), Settings(), true);
        card.Show();
        int edits = 0;
        card.EditRequested += _ => edits++;
        bool started = false;
        card.QueryContinueDrag += (_, e) => { started = true; e.Action = WF.DragAction.Cancel; };
        var body = new SD.Point(card.Width / 2, card.Height / 4);
        Mouse(card, 0x201, body);
        var move = new WF.MouseEventArgs(WF.MouseButtons.Left, 0,
            body.X + WF.SystemInformation.DragSize.Width / 2, body.Y, 0);
        // OLE waits for the next input message before QueryContinueDrag.
        Assert.True(PostMessage(card.Handle, 0x202, 0, move.X | (move.Y << 16)));
        Invoke(card, "OnOverlayMouseMove", card, move);
        Assert.True(started);
        Assert.False(Field<bool>(card, "_dragArmed"));
        Mouse(card, 0x202, body);
        Assert.Equal(0, edits);
    });

    [Theory]
    [InlineData(96)]
    [InlineData(120)]
    [InlineData(144)]
    public void TooltipHasSmoothAlphaAndUniformEdge(int dpi) => Sta(() =>
    {
        var visuals = QuickAccessOverlayThemePalette.For(QuickAccessOverlayTheme.Dark);
        using var tip = new FastQuickActionsWindow.LayeredCardTooltip("Close", visuals, dpi);
        using var owner = new WF.Form();
        owner.Show();
        tip.ShowNear(owner, owner.Bounds, owner.Bounds);
        Assert.True(tip.Visible);
        Assert.Null(tip.Region);
        Assert.NotEqual(0, GetWindowLong(tip.Handle, -20) & 0x80000);
        using var frame = FastQuickActionsWindow.LayeredCardTooltip.Render("Close", visuals, dpi);
        Assert.Equal(frame.Size, tip.ClientSize);
        Assert.Equal(0, frame.GetPixel(0, 0).A);
        Assert.Contains(Enumerable.Range(0, frame.Width), x => frame.GetPixel(x, frame.Height / 2).R > 125);
        CheckCorners(frame, (int)Math.Round(6 * dpi / 96d), 255);
        var edges = EdgeSamples(frame, 0).Select(c => (int)c.R).ToArray();
        Assert.InRange(edges.Max() - edges.Min(), 0, 3);
        Assert.All(edges, value => Assert.InRange(value, 55, 75));
    });

    [Theory]
    [InlineData(96)]
    [InlineData(120)]
    [InlineData(144)]
    public void CardAndControlsKeepOnePixelBordersInsideTheirBounds(int dpi) => Sta(() =>
    {
        using var image = new SD.Bitmap(320, 200);
        using var card = new FastQuickActionsWindow(image, Settings());
        Invoke(card, "BuildLayout", image, dpi);
        using var edge = new SD.Bitmap(card.Width, card.Height);
        using (var g = SD.Graphics.FromImage(edge))
        {
            g.SmoothingMode = SD.Drawing2D.SmoothingMode.AntiAlias;
            Invoke(card, "DrawCardEdge", g);
        }
        Assert.Null(card.Region);
        using var surface = card.CopyLayeredSurface();
        Assert.Equal(0, surface.GetPixel(0, 0).A);
        Assert.All(EdgeSamples(edge, 0), c => Assert.Equal(0, c.A));
        Assert.All(EdgeSamples(edge, 1), c => Assert.InRange(c.A, 44, 46));
        Assert.All(EdgeSamples(edge, 2), c => Assert.Equal(0, c.A));
        CheckCorners(edge, Field<int>(card, "_cornerRadius"), 46);

        Set(card, "_hoverAmount", 1d);
        using var frame = new SD.Bitmap(card.Width, card.Height);
        using (var g = SD.Graphics.FromImage(frame))
        using (var args = new WF.PaintEventArgs(g, card.ClientRectangle))
            Invoke(card, "OnPaint", args);
        foreach (var button in Buttons(card))
        {
            using var crop = frame.Clone(button, frame.PixelFormat);
            int[] samples = EdgeSamples(crop, 0).Select(c => (int)c.R).ToArray();
            var inside = EdgeSamples(crop, 1).Select(c => c.R).ToArray();
            using var border = PopupChrome.RenderHairline(button.Size, button.Height / 2f,
                QuickAccessOverlayThemePalette.For(QuickAccessOverlayTheme.Dark).ControlBorder);
            CheckCorners(border, button.Height / 2, 36);
            string detail = $"{button}: {string.Join(",", samples)} inside {string.Join(",", inside)}";
            Assert.True(samples.Max() - samples.Min() <= 6, detail);
            Assert.True(samples.Min() > inside.Max() + 15, detail);
        }
    });

    private static SD.Color[] EdgeSamples(SD.Bitmap frame, int inset) =>
    [
        frame.GetPixel(inset, frame.Height / 2), frame.GetPixel(frame.Width - 1 - inset, frame.Height / 2),
        frame.GetPixel(frame.Width / 2, inset), frame.GetPixel(frame.Width / 2, frame.Height - 1 - inset),
    ];

    private static void CheckCorners(SD.Bitmap frame, int radius, int full)
    {
        int partial = 0;
        for (int y = 0; y < radius; y++)
        for (int x = 0; x < radius; x++)
        {
            int right = frame.Width - 1 - x, bottom = frame.Height - 1 - y;
            int[] alpha = [frame.GetPixel(x, y).A, frame.GetPixel(right, y).A,
                frame.GetPixel(x, bottom).A, frame.GetPixel(right, bottom).A];
            Assert.True(alpha.Max() == alpha.Min(),
                $"Uneven corner at {x},{y}: {string.Join(",", alpha)}");
            if (alpha.Min() > 0 && alpha.Max() < full) partial++;
        }
        Assert.True(partial >= radius - 1, $"Only {partial} partially covered corner pixels");
    }

    private static IEnumerable<SD.Rectangle> Buttons(FastQuickActionsWindow card) =>
        Field<System.Collections.IEnumerable>(card, "_buttons").Cast<object>()
            .Select(b => (SD.Rectangle)b.GetType().GetProperty("Bounds")!.GetValue(b)!);

    private static SettingsService Settings()
    {
        var service = new SettingsService();
        service.Current.OverlayAutoClose = false;
        service.Current.OverlayMoveToActiveScreen = false;
        return service;
    }

    private static void Mouse(WF.Form card, int message, SD.Point p) =>
        SendMessage(card.Handle, message, message == 0x202 ? 0 : 1, p.X | (p.Y << 16));

    [DllImport("user32.dll")]
    private static extern nint SendMessage(nint handle, int message, nint wParam, nint lParam);
    [DllImport("user32.dll")]
    private static extern bool PostMessage(nint handle, int message, nint wParam, nint lParam);
    [DllImport("user32.dll")]
    private static extern int GetWindowLong(nint handle, int index);

    private const BindingFlags Private = BindingFlags.Instance | BindingFlags.NonPublic;
    private static T Field<T>(object target, string name) =>
        (T)target.GetType().GetField(name, Private)!.GetValue(target)!;
    private static void Set(object target, string name, object value) =>
        target.GetType().GetField(name, Private)!.SetValue(target, value);
    private static void Invoke(object target, string name, params object[] args) =>
        target.GetType().GetMethod(name, Private)!.Invoke(target, args);

    private static void PumpUntil(Func<bool> done)
    {
        var watch = Stopwatch.StartNew();
        while (!done() && watch.ElapsedMilliseconds < 5000)
        {
            WF.Application.DoEvents();
            Thread.Sleep(1);
        }
        Assert.True(done(), "The UI did not finish within five seconds");
    }

    private static void Sta(Action action)
    {
        ExceptionDispatchInfo? failure = null;
        var thread = new Thread(() =>
        {
            try { action(); }
            catch (Exception ex) { failure = ExceptionDispatchInfo.Capture(ex); }
        }) { IsBackground = true };
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        Assert.True(thread.Join(TimeSpan.FromSeconds(15)));
        failure?.Throw();
    }
}
