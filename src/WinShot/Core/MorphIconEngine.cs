using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace WinShot.Core;

public enum MorphIcon
{
    Copy, Check, FitPage, FitWidth, FitHeight, Magnet, MagnetOff, Lock, Unlock, Play, Pause, QuickCopy,
}

internal static class MorphIconPaths
{
    private const string Magnet = "M5 3h5v9a2 2 0 0 0 4 0V3h5v9a7 7 0 0 1-14 0V3Z M5 7h5 M14 7h5";
    private const string LockBody = "M7 11H17a2 2 0 0 1 2 2v5a2 2 0 0 1-2 2H7a2 2 0 0 1-2-2v-5a2 2 0 0 1 2-2Z";

    internal static string Get(MorphIcon icon) => icon switch
    {
        MorphIcon.Copy => "M9.56 8h10.88a1.56 1.56 0 0 1 1.56 1.56v10.88A1.56 1.56 0 0 1 20.44 22H9.56A1.56 1.56 0 0 1 8 20.44V9.56A1.56 1.56 0 0 1 9.56 8Z M4 16c-1.1 0-2-.9-2-2V4c0-1.1.9-2 2-2h10c1.1 0 2 .9 2 2",
        MorphIcon.QuickCopy => "M10 8h7a2 2 0 0 1 2 2v7a2 2 0 0 1-2 2h-7a2 2 0 0 1-2-2v-7a2 2 0 0 1 2-2Z M16 8V6a2 2 0 0 0-2-2H6a2 2 0 0 0-2 2v8a2 2 0 0 0 2 2h2",
        MorphIcon.Check => "M20 6L9 17L4 12",
        MorphIcon.FitPage => "M7.33 3h9.34A1.33 1.33 0 0 1 18 4.33v15.34A1.33 1.33 0 0 1 16.67 21H7.33A1.33 1.33 0 0 1 6 19.67V4.33A1.33 1.33 0 0 1 7.33 3Z M9 7h6 M9 11h6 M9 15h4",
        MorphIcon.FitWidth => "M5.56 5h12.88A1.56 1.56 0 0 1 20 6.56v10.88A1.56 1.56 0 0 1 18.44 19H5.56A1.56 1.56 0 0 1 4 17.44V6.56A1.56 1.56 0 0 1 5.56 5Z M7 12H17 M7 12l3-3 M7 12l3 3 M17 12l-3-3 M17 12l-3 3",
        MorphIcon.FitHeight => "M6.56 4h10.88A1.56 1.56 0 0 1 19 5.56v12.88A1.56 1.56 0 0 1 17.44 20H6.56A1.56 1.56 0 0 1 5 18.44V5.56A1.56 1.56 0 0 1 6.56 4Z M12 7V17 M12 7l-3 3 M12 7l3 3 M12 17l-3-3 M12 17l3-3",
        MorphIcon.Magnet => Magnet,
        MorphIcon.MagnetOff => Magnet + " M3 21 21 3",
        MorphIcon.Lock => LockBody + " M8 11V7a4 4 0 0 1 8 0v4",
        MorphIcon.Unlock => LockBody + " M8 11V7a4 4 0 0 1 7.7-1.5",
        MorphIcon.Play => "M8 4L19 12L8 20Z",
        MorphIcon.Pause => "M8 4V20 M16 4V20",
        _ => throw new ArgumentOutOfRangeException(nameof(icon)),
    };
}

/// <summary>Owns the native spring and the flat ABI buffers, with no allocations in Step.</summary>
internal sealed class MorphIconEngine(MorphIcon initialIcon) : IDisposable
{
    internal const int SamplesPerStroke = 32;
    private static bool _nativeUnavailable;
    private AnimationHandle? _animation;

    internal MorphIcon Icon { get; private set; } = initialIcon;
    internal bool IsAnimating { get; private set; }
    internal float[] Points { get; private set; } = [];
    internal uint[] Counts { get; private set; } = [];
    internal byte[] Closed { get; private set; } = [];
    internal float[] Alphas { get; private set; } = [];
    internal int StrokeCount { get; private set; }

    internal static bool MotionAllowed(SettingsService? settings) =>
        (settings?.Current.MorphIcons ?? true) && Motion.AnimationsEnabled();

    internal void SetIcon(MorphIcon icon, bool animate)
    {
        if (Icon == icon && (animate || !IsAnimating))
            return;

        MorphIcon previous = Icon;
        Icon = icon;
        if (_nativeUnavailable)
            return;

        try
        {
            string path = MorphIconPaths.Get(icon);
            if (animate && IsAnimating && _animation is { } current)
            {
                if (Native.Retarget(current, path) != 0)
                {
                    Dispose();
                    return;
                }
            }
            else
            {
                Dispose();
                _animation = Native.Create(animate ? MorphIconPaths.Get(previous) : path, path,
                    SamplesPerStroke, animate ? (byte)0 : (byte)1);
            }

            if (_animation is not { IsInvalid: false } animation)
            {
                Dispose();
                return;
            }

            StrokeCount = checked((int)Native.StrokeCount(animation));
            if (StrokeCount > Counts.Length)
            {
                Counts = new uint[StrokeCount];
                Closed = new byte[StrokeCount];
                Alphas = new float[StrokeCount];
                Points = new float[StrokeCount * SamplesPerStroke * 2];
            }
            if (!Evaluate(animation))
            {
                Dispose();
                return;
            }

            IsAnimating = animate;
            if (!animate)
                ReleaseAnimation();
        }
        catch (Exception ex) when (ex is DllNotFoundException or EntryPointNotFoundException or BadImageFormatException)
        {
            _nativeUnavailable = true;
            Dispose();
            Log.Error("Native icon morphing is unavailable", ex);
        }
    }

    internal void Step(float seconds)
    {
        if (_animation is not { } animation)
            return;

        int result = Native.Step(animation, seconds);
        if (result < 0 || !Evaluate(animation))
        {
            Dispose();
            return;
        }
        if (result == 1)
            ReleaseAnimation();
    }

    private unsafe bool Evaluate(AnimationHandle animation)
    {
        fixed (float* points = Points, alphas = Alphas)
        fixed (uint* counts = Counts)
        fixed (byte* closed = Closed)
            return Native.Evaluate(animation, points, (nuint)Points.Length, counts, closed,
                alphas, (nuint)Counts.Length) == 0;
    }

    private void ReleaseAnimation()
    {
        _animation?.Dispose();
        _animation = null;
        IsAnimating = false;
    }

    public void Dispose()
    {
        ReleaseAnimation();
        StrokeCount = 0;
    }

    private sealed class AnimationHandle() : SafeHandleZeroOrMinusOneIsInvalid(ownsHandle: true)
    {
        protected override bool ReleaseHandle()
        {
            Native.Destroy(handle);
            return true;
        }
    }

    private static class Native
    {
        private const string Library = "winshot_ffi.dll";
        private const DllImportSearchPath SearchPath = DllImportSearchPath.AssemblyDirectory;

        [DefaultDllImportSearchPaths(SearchPath)]
        [DllImport(Library, EntryPoint = "winshot_morph_animation_create", CallingConvention = CallingConvention.Cdecl)]
        internal static extern AnimationHandle Create([MarshalAs(UnmanagedType.LPUTF8Str)] string from,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string to, uint samples, byte reducedMotion);

        [DefaultDllImportSearchPaths(SearchPath)]
        [DllImport(Library, EntryPoint = "winshot_morph_animation_retarget", CallingConvention = CallingConvention.Cdecl)]
        internal static extern int Retarget(AnimationHandle animation, [MarshalAs(UnmanagedType.LPUTF8Str)] string to);

        [DefaultDllImportSearchPaths(SearchPath)]
        [DllImport(Library, EntryPoint = "winshot_morph_animation_step", CallingConvention = CallingConvention.Cdecl)]
        internal static extern int Step(AnimationHandle animation, float seconds);

        [DefaultDllImportSearchPaths(SearchPath)]
        [DllImport(Library, EntryPoint = "winshot_morph_animation_stroke_count", CallingConvention = CallingConvention.Cdecl)]
        internal static extern uint StrokeCount(AnimationHandle animation);

        [DefaultDllImportSearchPaths(SearchPath)]
        [DllImport(Library, EntryPoint = "winshot_morph_animation_eval", CallingConvention = CallingConvention.Cdecl)]
        internal static extern unsafe int Evaluate(AnimationHandle animation, float* points, nuint pointsCapacity,
            uint* counts, byte* closed, float* alphas, nuint strokeCapacity);

        [DefaultDllImportSearchPaths(SearchPath)]
        [DllImport(Library, EntryPoint = "winshot_morph_animation_destroy", CallingConvention = CallingConvention.Cdecl)]
        internal static extern void Destroy(nint animation);
    }
}
