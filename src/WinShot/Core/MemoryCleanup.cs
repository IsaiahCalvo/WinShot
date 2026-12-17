using System.Diagnostics;
using System.Runtime;
using System.Runtime.InteropServices;
using System.Windows.Threading;

namespace WinShot
{
    public partial class App
    {
        // Only read on the app dispatcher, which also owns the capture state.
        internal bool CaptureBusyForCleanup => _captureInProgress || _delayedCountdownActive ||
            _recording?.BlocksStartupRecovery == true;
    }
}

namespace WinShot.Core
{
    internal static class MemoryCleanup
    {
        private const int MinIntervalMs = 15_000;
        private const int IdleDelayMs = 5_000;
        private const long HighPrivateBytes = 75L * 1024 * 1024;
        private const long HighWorkingSetBytes = 90L * 1024 * 1024;
        private static readonly object Gate = new();
        private static readonly Timer Timer = new(_ => QueueIdleCheck());
        private static long _due;
        private static long _nextAllowed;

        public static void Request()
        {
            lock (Gate)
            {
                long now = Environment.TickCount64;
                _due = Math.Max(_nextAllowed, now + IdleDelayMs);
                Timer.Change(_due - now, Timeout.Infinite);
            }
        }

        private static void QueueIdleCheck()
        {
            if (System.Windows.Application.Current is not App app || app.Dispatcher.HasShutdownStarted)
                return;

            // An idle callback cannot race capture startup on the same dispatcher.
            // Never wait on the finalizer thread here. It may need the UI thread.
            app.Dispatcher.InvokeAsync(() =>
            {
                lock (Gate)
                {
                    long now = Environment.TickCount64;
                    if (_due == 0) return;
                    long remaining = DelayUntilIdle(now, _due, app.CaptureBusyForCleanup);
                    if (remaining > 0)
                    {
                        // A timer can fire a tick early, or a new close request
                        // can arrive while this callback waits on the dispatcher.
                        _due = now + remaining;
                        Timer.Change(remaining, Timeout.Infinite);
                        return;
                    }
                    _due = 0;
                    _nextAllowed = now + MinIntervalMs;
                }
                try
                {
                    using var process = Process.GetCurrentProcess();
                    Reclaim(process.PrivateMemorySize64, process.WorkingSet64,
                        Compact, () => EmptyWorkingSet(GetCurrentProcess()));
                }
                catch
                {
                    // Process counters and trimming are best effort.
                }
            }, DispatcherPriority.ApplicationIdle);
        }

        internal static long DelayUntilIdle(long now, long due, bool captureBusy) =>
            Math.Max(due - now, captureBusy ? IdleDelayMs : 0);

        internal static void Reclaim(long privateBytes, long workingSetBytes, Action collect, Action trim)
        {
            if (privateBytes >= HighPrivateBytes) collect();
            if (workingSetBytes >= HighWorkingSetBytes) trim();
        }

        // Release committed but unused GC segments as well as live pages.
        // The idle/busy checks and throttle above keep full collections off
        // the capture path. The standby editor and DXGI devices remain rooted.
        internal static void Compact()
        {
            GCSettings.LargeObjectHeapCompactionMode = GCLargeObjectHeapCompactionMode.CompactOnce;
            GC.Collect(2, GCCollectionMode.Aggressive, blocking: true, compacting: true);
        }

        [DllImport("kernel32.dll")]
        private static extern IntPtr GetCurrentProcess();

        [DllImport("psapi.dll")]
        private static extern bool EmptyWorkingSet(IntPtr process);
    }
}
