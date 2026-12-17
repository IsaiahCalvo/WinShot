using System.Diagnostics;
using System.Runtime.InteropServices;
using W = System.Windows;
using WF = System.Windows.Forms;

namespace WinShot.Core;

/// <summary>
/// One motion vocabulary for the whole app: the animation frame interval, the standard
/// durations, the shared easings, and the high-resolution timer scope that makes any of it
/// actually hit its interval.
///
/// Windows' default timer tick is ~15.6 ms, so a WinForms timer asking for 8 ms silently runs
/// at ~64 fps and coalesces under load — that is the stutter. timeBeginPeriod(1) drops the tick
/// to 1 ms, but it is process-wide and costs power, so it is reference-counted here and held
/// only while something is actually animating.
/// </summary>
internal static class Motion
{
    /// <summary>
    /// The fallback animation tick, for when there is no display refresh to pace by (see
    /// <see cref="FrameTimer"/>, which every tween and frame loop now runs on). USER32 clamps
    /// window timers to 10 ms, which is why this asks for the floor.
    /// </summary>
    public const int FrameIntervalMs = 8;

    /// <summary>
    /// Hover highlight gliding between elements in the region selector (see RectangleTween).
    /// Do not retune this to match the other durations — 200 ms is the feel Isaiah signed off
    /// on for the selector, and it is deliberately its own number.
    /// </summary>
    public const int GlideDurationMs = 200;

    /// <summary>Overlay cards restacking when another capture lands.</summary>
    public const int RestackDurationMs = 280;

    /// <summary>Overlay card flying off screen on dismiss.</summary>
    public const int ExitDurationMs = 360;

    /// <summary>Hover / press fills and other same-place tint changes.</summary>
    public const int QuickMs = 140;

    /// <summary>One panel or pane replacing another in the same slot.</summary>
    public const int SwapMs = 220;

    /// <summary>A surface arriving on screen for the first time.</summary>
    public const int EnterDurationMs = 280;

    private static readonly object Gate = new();
    private static int _holders;

    private static readonly Func<bool> WindowsAnimations = () => W.SystemParameters.ClientAreaAnimation;

    /// <summary>General transitions follow Windows unless the host supplies a motion policy.</summary>
    internal static Func<bool> AnimationsEnabled { get; set; } = WindowsAnimations;

    // Keep the two spatial capture cues (tracking a new target and dismissing a card)
    // even when Windows disables client-area effects. An explicit app policy still
    // takes precedence, including when running without motion.
    internal static bool CaptureFeedbackEnabled => AnimationsEnabled == WindowsAnimations || AnimationsEnabled();

    /// <summary>
    /// Raises the system timer resolution for as long as the returned handle is alive.
    /// Nesting is safe; the resolution drops back when the last holder is disposed.
    /// </summary>
    public static IDisposable Acquire() => new Hold();

    /// <summary>
    /// No easing. For motion whose position IS the value it reports — a countdown ring
    /// depleting, a progress arc — where an ease would make the readout lie about the time
    /// left.
    /// </summary>
    public static double Linear(double progress) => Math.Clamp(progress, 0d, 1d);

    /// <summary>Standard ease for motion that starts and stops in place.</summary>
    public static double EaseInOutSine(double progress)
    {
        double value = Math.Clamp(progress, 0d, 1d);
        return -(Math.Cos(Math.PI * value) - 1d) / 2d;
    }

    /// <summary>Standard ease for motion that flies out and never comes back.</summary>
    public static double EaseOutCubic(double progress)
    {
        double value = 1d - Math.Clamp(progress, 0d, 1d);
        return 1d - value * value * value;
    }

    /// <summary>
    /// The mirror of <see cref="EaseOutCubic"/>: starts slow and accelerates away. An exit
    /// wants this, so that leaving reads as the entrance played backwards — running the
    /// entrance ease over reversed time instead dumps most of the opacity in the first third
    /// and then lingers invisible for the rest of the tween.
    /// </summary>
    public static double EaseInCubic(double progress) => 1d - EaseOutCubic(1d - progress);

    /// <summary>
    /// Overshoots past the target and settles back — the ease for a surface arriving on
    /// screen, so an entrance reads as landing rather than sliding to a halt. Starts at 0 and
    /// ends at exactly 1; in between it goes above 1, which is the whole point, so callers
    /// must not clamp the value they get.
    /// </summary>
    public static double EaseOutBack(double progress)
    {
        const double overshoot = 1.70158d;
        double value = Math.Clamp(progress, 0d, 1d) - 1d;
        return 1d + ((overshoot + 1d) * value * value * value) + (overshoot * value * value);
    }

    /// <summary>
    /// Runs a tween: ticked once per display refresh (<see cref="FrameTimer"/>), wall-clock time from a
    /// stopwatch (a dropped frame shortens the animation instead of stretching it), and the
    /// high-resolution clock held for exactly as long as it runs.
    ///
    /// <paramref name="onFrame"/> receives the eased position, and is always called one last
    /// time with exactly 1.0 before <paramref name="onDone"/> — so a caller never has to paint
    /// the end state itself. Disposing the returned handle mid-flight cancels: no final frame,
    /// no <paramref name="onDone"/>. Disposing after it finished does nothing.
    ///
    /// With animation turned off system-wide the end state is applied inline and no timer is
    /// ever created — and the return is NULL in that case, not an inert handle. It has to be:
    /// the inline path runs <paramref name="onDone"/> before Run returns, so a caller whose
    /// onDone nulls its own field would then have a non-null sentinel assigned back over that
    /// null, and any later "is a tween running?" test would read backwards.
    /// </summary>
    public static IDisposable? Run(
        int durationMs,
        Func<double, double> ease,
        Action<double> onFrame,
        Action? onDone = null,
        bool startOnFirstFrame = false)
    {
        ArgumentNullException.ThrowIfNull(ease);
        ArgumentNullException.ThrowIfNull(onFrame);

        if (durationMs <= 0 || !AnimationsEnabled())
        {
            onFrame(1d);
            onDone?.Invoke();
            return null;
        }

        return new Tween(durationMs, ease, onFrame, onDone, startOnFirstFrame);
    }

    /// <summary>
    /// A one-shot dwell: <paramref name="onElapsed"/> runs once, <paramref name="delayMs"/>
    /// from now, on the UI thread. Deliberately NOT <see cref="Run"/>: a dwell is not a
    /// transition, so turning animations off must take the message's RAMP away, never the
    /// message itself — a tween would apply its end state inline and the caller would undo
    /// its own state inside one call stack, before a single paint could run. It also ticks
    /// once instead of at the frame clock, so a 1.2 s hold no longer costs ~150 empty
    /// callbacks and 1.2 s of raised system timer resolution.
    ///
    /// Disposing the returned handle before it fires cancels it; disposing after is a no-op.
    /// </summary>
    public static IDisposable Delay(int delayMs, Action onElapsed)
    {
        ArgumentNullException.ThrowIfNull(onElapsed);
        return new Dwell(Math.Max(1, delayMs), onElapsed);
    }

    private sealed class Dwell : IDisposable
    {
        private readonly Action _onElapsed;
        private WF.Timer? _timer;

        public Dwell(int delayMs, Action onElapsed)
        {
            _onElapsed = onElapsed;
            _timer = new WF.Timer { Interval = delayMs };
            _timer.Tick += OnTick;
            _timer.Start();
        }

        private void OnTick(object? sender, EventArgs e)
        {
            if (_timer is null)
                return;
            Dispose();
            try
            {
                _onElapsed();
            }
            catch (Exception ex)
            {
                // Same reasoning as Tween.OnTick: a WinForms timer callback throws through
                // NativeWindow, not the dispatcher, so rethrowing pops an invisible modal.
                Log.Error("Delayed callback failed", ex);
            }
        }

        public void Dispose()
        {
            WF.Timer? timer = _timer;
            _timer = null;
            if (timer is null)
                return;
            timer.Tick -= OnTick;
            timer.Stop();
            timer.Dispose();
        }
    }

    private sealed class Tween : IDisposable
    {
        private readonly Func<double, double> _ease;
        private readonly Action<double> _onFrame;
        private readonly Action? _onDone;
        private readonly Stopwatch _clock = new();
        private readonly double _durationMs;
        private FrameTimer? _timer;
        private IDisposable? _hold;
        private bool _cancelled;

        public Tween(int durationMs, Func<double, double> ease, Action<double> onFrame, Action? onDone,
            bool startOnFirstFrame)
        {
            _durationMs = durationMs;
            _ease = ease;
            _onFrame = onFrame;
            _onDone = onDone;
            if (!startOnFirstFrame)
                _clock.Start();
            _hold = Acquire();
            // Paced by the display, not a 10 ms window timer: see FrameTimer.
            _timer = new FrameTimer();
            _timer.Tick += OnTick;
            _timer.Start();
        }

        private void OnTick(object? sender, EventArgs e)
        {
            if (_timer is null)
                return;

            if (!_clock.IsRunning)
                _clock.Start();
            double progress = Math.Clamp(_clock.Elapsed.TotalMilliseconds / _durationMs, 0d, 1d);
            try
            {
                if (progress < 1d)
                {
                    _onFrame(_ease(progress));
                    return;
                }

                Release();
                _onFrame(1d);
                // A caller that cancels (or retargets) from inside the final frame has
                // replaced this tween; firing its onDone afterwards would apply the dead
                // tween's end state over the new one.
                if (!_cancelled)
                    _onDone?.Invoke();
            }
            catch (Exception ex)
            {
                // A throwing frame must not strand the process-wide timer resolution — and
                // it must not be rethrown either: a tween ticks from a window message, so the
                // exception leaves through NativeWindow's callback rather than WPF's
                // dispatcher. That pops a modal ThreadExceptionDialog (invisible, and
                // unclickable, on the hidden test desktop) and DispatcherUnhandledException
                // never sees it. Cancel the tween and log instead.
                Release();
                Log.Error("Animation frame failed; tween cancelled", ex);
            }
        }

        public void Dispose()
        {
            _cancelled = true;
            Release();
        }

        private void Release()
        {
            FrameTimer? timer = _timer;
            _timer = null;
            if (timer is not null)
            {
                timer.Tick -= OnTick;
                timer.Stop();
                timer.Dispose();
            }

            _clock.Stop();
            IDisposable? hold = _hold;
            _hold = null;
            hold?.Dispose();
        }
    }

    /// <summary>Live holder count; for tests.</summary>
    internal static int Holders
    {
        get { lock (Gate) return _holders; }
    }

    /// <summary>For tests: record where each live holder was created, so a leak names its
    /// source instead of failing as a bare count in whichever test runs next.</summary>
    internal static bool TrackHolders { get; set; }

    private static readonly Dictionary<Hold, string> HolderOrigins = new();

    /// <summary>The creation stacks of the holders still alive while tracking was on.</summary>
    internal static string DescribeLiveHolders()
    {
        lock (Gate)
            return string.Join("\n----\n", HolderOrigins.Values);
    }

    private sealed class Hold : IDisposable
    {
        private bool _released;

        public Hold()
        {
            lock (Gate)
            {
                if (_holders == 0)
                    TimeBeginPeriod(1);
                _holders++;
                if (TrackHolders)
                    HolderOrigins[this] = Environment.StackTrace;
            }
        }

        public void Dispose()
        {
            // The released flag is read and set inside the same lock the count uses: two
            // threads disposing one handle would otherwise both get past an unguarded check
            // and unbalance timeEndPeriod. Every holder today is created and disposed by a
            // Tween on the UI thread, so this is a guard against the next caller, not a bug.
            lock (Gate)
            {
                if (_released) return;
                _released = true;
                _holders--;
                HolderOrigins.Remove(this);
                if (_holders == 0)
                    TimeEndPeriod(1);
            }
        }
    }

    [DllImport("winmm.dll", EntryPoint = "timeBeginPeriod")]
    private static extern uint TimeBeginPeriod(uint period);

    [DllImport("winmm.dll", EntryPoint = "timeEndPeriod")]
    private static extern uint TimeEndPeriod(uint period);
}
