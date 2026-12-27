using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Text.Json;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Threading;
using WinShot.Core;
using WinShot.SettingsUi;
using Xunit;

namespace WinShot.Tests;

public sealed class MorphIconsTests
{
    [Theory]
    [InlineData(MorphIcon.Copy, MorphIcon.Check)]
    [InlineData(MorphIcon.QuickCopy, MorphIcon.Check)]
    [InlineData(MorphIcon.Lock, MorphIcon.Unlock)]
    [InlineData(MorphIcon.Unlock, MorphIcon.Lock)]
    [InlineData(MorphIcon.Play, MorphIcon.Pause)]
    [InlineData(MorphIcon.Pause, MorphIcon.Play)]
    [InlineData(MorphIcon.FitPage, MorphIcon.FitWidth)]
    [InlineData(MorphIcon.FitWidth, MorphIcon.FitHeight)]
    [InlineData(MorphIcon.FitHeight, MorphIcon.FitPage)]
    [InlineData(MorphIcon.Magnet, MorphIcon.MagnetOff)]
    [InlineData(MorphIcon.MagnetOff, MorphIcon.Magnet)]
    public void NativeSpringEvaluatesDistinctFramesAndSettles(MorphIcon from, MorphIcon to)
    {
        using var engine = new MorphIconEngine(from);
        engine.SetIcon(to, animate: true);
        Assert.True(engine.IsAnimating);
        Assert.True(engine.StrokeCount > 0);
        Assert.All(engine.Counts.Take(engine.StrokeCount),
            count => Assert.Equal((uint)MorphIconEngine.SamplesPerStroke, count));
        Assert.All(engine.Closed.Take(engine.StrokeCount), closed => Assert.InRange(closed, (byte)0, (byte)1));
        float[] start = engine.Points.ToArray();

        engine.Step(.016f);
        float[] early = engine.Points.ToArray();
        Assert.True(engine.IsAnimating);
        engine.Step(.032f);
        float[] middle = engine.Points.ToArray();
        Assert.True(engine.IsAnimating);
        for (int i = 0; i < 90 && engine.IsAnimating; i++)
            engine.Step(.016f);
        Assert.False(engine.IsAnimating);

        // The native matcher can rotate a stroke, so individual coordinates
        // can start out moving away from their destination.
        double Travel(float[] frame) =>
            Math.Sqrt(start.Zip(frame, (a, b) => (a - b) * (a - b)).Sum());
        double total = Travel(engine.Points);
        Assert.True(total > .1);
        double first = Travel(early) / total;
        Assert.InRange(first, .005, .2);
        Assert.InRange(Travel(middle) / total, first + .05, .8);
        Assert.All(engine.Alphas.Take(engine.StrokeCount), alpha => Assert.True(alpha is 0 or 1));
    }

    [Fact]
    public void NativeRetargetStartsAtTheCurrentPointsAndAlpha()
    {
        using var engine = new MorphIconEngine(MorphIcon.Copy);
        engine.SetIcon(MorphIcon.Check, animate: true);
        engine.Step(.065f);
        float[] before = engine.Points.ToArray();
        float[] alpha = engine.Alphas.ToArray();
        int strokes = engine.StrokeCount;
        Assert.Contains(alpha.Take(strokes), value => value is > 0 and < 1);

        engine.SetIcon(MorphIcon.Copy, animate: true);
        Assert.True(engine.IsAnimating);
        Assert.True(engine.StrokeCount >= strokes);
        for (int i = 0; i < before.Length; i++)
            Assert.InRange(Math.Abs(before[i] - engine.Points[i]), 0, .0001f);
        for (int i = 0; i < strokes; i++)
            Assert.InRange(Math.Abs(alpha[i] - engine.Alphas[i]), 0, .0001f);

        engine.Step(.016f);
        Assert.True(engine.IsAnimating);
        Assert.False(before.AsSpan().SequenceEqual(engine.Points.AsSpan(0, before.Length)));
    }

    [Fact]
    public void SteppingAndEvaluatingTheNativeFrameReusesAllBuffers()
    {
        using var engine = new MorphIconEngine(MorphIcon.Magnet);
        engine.SetIcon(MorphIcon.MagnetOff, animate: true);
        float[] points = engine.Points;
        float[] alphas = engine.Alphas;
        uint[] counts = engine.Counts;
        byte[] closed = engine.Closed;
        for (int i = 0; i < 32; i++)
            engine.Step(.001f);
        long before = GC.GetAllocatedBytesForCurrentThread();
        for (int i = 0; i < 32; i++)
            engine.Step(.001f);
        Assert.Equal(0, GC.GetAllocatedBytesForCurrentThread() - before);
        Assert.True(engine.IsAnimating);
        Assert.Same(points, engine.Points);
        Assert.Same(alphas, engine.Alphas);
        Assert.Same(counts, engine.Counts);
        Assert.Same(closed, engine.Closed);
    }

    [Theory]
    [InlineData(false, true)]
    [InlineData(true, false)]
    public void EitherMotionPreferenceSnapsWithoutScheduling(bool morphIcons, bool windowsMotion)
    {
        Func<bool> oldMotion = Motion.AnimationsEnabled;
        try
        {
            Motion.AnimationsEnabled = () => windowsMotion;
            var settings = new SettingsService();
            settings.Current.MorphIcons = morphIcons;
            Assert.False(MorphIconEngine.MotionAllowed(settings));

            using var engine = new MorphIconEngine(MorphIcon.Play);
            engine.SetIcon(MorphIcon.Pause, MorphIconEngine.MotionAllowed(settings));
            Assert.False(engine.IsAnimating);
            Assert.Equal(2, engine.StrokeCount);
            Assert.Equal(new[] { 8f, 4f }, engine.Points[..2]);
            Assert.All(engine.Alphas.Take(engine.StrokeCount), value => Assert.Equal(1f, value));

            int holders = Motion.Holders;
            using var animator = new MorphIconAnimator(MorphIcon.Play, settings, () => { });
            animator.SetIcon(MorphIcon.Pause);
            Assert.Equal(MorphIcon.Pause, animator.Icon);
            Assert.False(animator.HasPendingTick);
            Assert.Equal(holders, Motion.Holders);
        }
        finally { Motion.AnimationsEnabled = oldMotion; }
    }

    [Fact]
    public void PreferenceDefaultsOnAndUsesTheProductionJsonContract()
    {
        var json = SettingsJsonContext.Default.Settings;
        Assert.True(new Settings().MorphIcons);
        Assert.True(JsonSerializer.Deserialize("{}", json)!.MorphIcons);
        string saved = JsonSerializer.Serialize(new Settings { MorphIcons = false }, json);
        Assert.False(JsonSerializer.Deserialize(saved, json)!.MorphIcons);
        Assert.Contains(nameof(Settings.MorphIcons), SettingsTruthCatalog.VisibleRuntimeBackedProperties);
    }

    [Fact]
    public async Task GeneralCheckboxAppliesLiveAndRestoreDefaultsTurnsItBackOn()
    {
        // A WPF Application can only be created once per test host.
        const string marker = "WINSHOT_MORPH_ICONS_CHILD";
        if (Environment.GetEnvironmentVariable(marker) != "1")
        {
            var start = new ProcessStartInfo("dotnet")
            {
                UseShellExecute = false, CreateNoWindow = true,
                RedirectStandardOutput = true, RedirectStandardError = true,
                ArgumentList = { "vstest", GetType().Assembly.Location,
                    $"--Tests:{GetType().FullName}.{nameof(GeneralCheckboxAppliesLiveAndRestoreDefaultsTurnsItBackOn)}" },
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
        var sta = new Thread(() =>
        {
            string dir = Path.Combine(Path.GetTempPath(), "winshot-morph-icons-" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(dir);
            SettingsService.DirOverride = dir;
            var app = new Application { ShutdownMode = ShutdownMode.OnExplicitShutdown };
            try
            {
                Motion.AnimationsEnabled = () => true;
                var settings = new SettingsService();
                settings.Load();
                var window = new SettingsWindow(settings);
                var check = Assert.IsType<CheckBox>(window.FindName("MorphIconsCheck"));
                Assert.True(check.IsChecked);
                check.IsChecked = false;
                Assert.False(MorphIconEngine.MotionAllowed(settings));
                window.FlushLiveApplyForTest();
                var reopened = new SettingsService();
                reopened.Load();
                Assert.False(reopened.Current.MorphIcons);

                var icon = new MorphIconControl { Settings = settings, Width = 16, Height = 16 };
                var host = new Window { ShowInTaskbar = false, Content = icon };
                host.Show();
                Dispatcher.CurrentDispatcher.Invoke(() => { }, DispatcherPriority.Loaded);
                Assert.True(icon.IsLoaded);
                icon.Icon = MorphIcon.Check;
                Assert.False(icon.HasPendingTick);

                window.RestoreSectionDefaults(0);
                Assert.True(check.IsChecked);
                Assert.True(MorphIconEngine.MotionAllowed(settings));
                icon.Icon = MorphIcon.Copy;
                Assert.True(icon.HasPendingTick);
                host.UpdateLayout();
                VerifyWpfFrameUpdates(icon);
                host.Close();
                Assert.False(icon.HasPendingTick);
                window.Close();
                done.SetResult();
            }
            catch (Exception ex) { done.SetException(ex); }
            finally
            {
                app.Shutdown();
                SettingsService.DirOverride = null;
                Directory.Delete(dir, recursive: true);
            }
        }) { IsBackground = true };
        sta.SetApartmentState(ApartmentState.STA);
        sta.Start();
        await done.Task.WaitAsync(TimeSpan.FromSeconds(60));
    }

    private static void VerifyWpfFrameUpdates(MorphIconControl control)
    {
        var render = typeof(MorphIconControl).GetMethod("UpdateFrame", BindingFlags.Instance | BindingFlags.NonPublic)!
            .CreateDelegate<Action<MorphIconEngine>>(control);
        using var engine = new MorphIconEngine(MorphIcon.Check);
        engine.SetIcon(MorphIcon.Copy, animate: true);
        for (int i = 0; i < 8; i++)
        {
            engine.Step(.002f);
            render(engine);
        }

        long before = GC.GetAllocatedBytesForCurrentThread();
        for (int i = 0; i < 16; i++)
        {
            engine.Step(.002f);
            render(engine);
        }
        Assert.Equal(0, GC.GetAllocatedBytesForCurrentThread() - before);
    }
}
