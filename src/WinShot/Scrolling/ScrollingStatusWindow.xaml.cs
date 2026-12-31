using System.Runtime.InteropServices;
using WinShot.Core;
using SD = System.Drawing;

namespace WinShot.Scrolling;

/// <summary>
/// Orchestrates the scrolling-capture UI, mirroring CleanShot's flow: a dim overlay keeps
/// the captured region bright, a controls bar offers Start Capture / Auto-Scroll / Done /
/// Cancel, and a live preview panel shows the stitch growing. Capture is armed only when
/// the user clicks Start Capture (or Auto-Scroll, which starts with autopilot on), so they
/// can position the page first. Done keeps the stitched result; Cancel and Esc discard it.
/// </summary>
public static class ScrollingStatusWindow
{
    /// <summary>
    /// Shows the chrome around <paramref name="screenRegion"/> (physical screen coordinates),
    /// runs the scrolling capture and tears the chrome down when done. Must be called on the
    /// UI thread. Returns the stitched bitmap (caller owns disposal), and whether the user
    /// aborted deliberately — Escape or Cancel. Those two outcomes both arrive as a null
    /// image and mean opposite things to the person watching: an abort must not be reported
    /// back as a failure. <paramref name="presetDirection"/> forces an axis (the
    /// scroll-horizontal command); null auto-detects from the first movement.
    /// <paramref name="reverse"/> captures upward, for content you are already at the
    /// bottom of (the scroll-up command).
    /// </summary>
    public static async Task<(SD.Bitmap? Image, bool Cancelled)> Run(SD.Rectangle screenRegion, ScrollDirection? presetDirection = null,
        bool autoStart = false, TimeSpan? autoStop = null, bool paneScoped = false, bool reverse = false)
    {
        using var cts = new CancellationTokenSource();
        bool cancelled = false;
        var autoFlag = new bool[1]; // written on the UI thread, read by the capture thread
        var started = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);

        var overlay = new ScrollDimOverlay(screenRegion);
        var preview = new ScrollPreviewPanel(screenRegion);
        var controls = new ScrollControlsBar(screenRegion, presetDirection, reverse);
        using var keyboard = new HotkeyManager();
        controls.StartRequested += () => started.TrySetResult(true);
        controls.AutoScrollToggled += on => Volatile.Write(ref autoFlag[0], on);
        controls.DoneRequested += () => { try { cts.Cancel(); } catch { /* already torn down */ } };
        controls.CancelRequested += () =>
        {
            cancelled = true;
            started.TrySetResult(false);
            try { cts.Cancel(); } catch { /* already torn down */ }
        };

        // The chrome intentionally never activates, so regular Tab/accelerator routing would
        // steal focus from the page being captured. Scoped global accelerators keep that page
        // focused and are unregistered automatically when this capture ends.
        keyboard.Register(ScrollKeyboardShortcuts.Start,
            () => controls.PerformAction(ScrollChromeAction.Start));
        keyboard.Register(ScrollKeyboardShortcuts.ToggleAuto,
            () => controls.PerformAction(ScrollChromeAction.ToggleAuto));
        keyboard.Register(ScrollKeyboardShortcuts.Done,
            () => controls.PerformAction(ScrollChromeAction.Done));
        keyboard.Register(ScrollKeyboardShortcuts.Cancel,
            () => controls.PerformAction(ScrollChromeAction.Cancel));

        try { overlay.Show(); }
        catch (Exception ex) { Log.Error("Scroll dim overlay failed to show (non-fatal)", ex); }
        try { preview.Show(); }
        catch (Exception ex) { Log.Error("Scroll preview failed to show (non-fatal)", ex); }
        controls.Show(); // shown last so the buttons sit above the overlay/preview
        if (autoStart)
            controls.StartAutomatically(auto: true); // automation: skip the Start click
        else if (autoStop is not null)
            controls.StartAutomatically(auto: false); // scripted manual run
        if (autoStop is TimeSpan stopAfter)
            cts.CancelAfter(stopAfter); // automation: acts like Done after the deadline

        try
        {
            // Wait for Start Capture / Auto-Scroll; Esc cancels while waiting.
            while (!started.Task.IsCompleted)
            {
                if ((GetAsyncKeyState(VkEscape) & 0x8000) != 0)
                {
                    cancelled = true;
                    break;
                }
                await Task.Delay(50);
            }
            if (cancelled || !await started.Task)
                return (null, cancelled);

            keyboard.Register("Enter", () => controls.PerformAction(ScrollChromeAction.Done));
            keyboard.Register("Escape", () => controls.PerformAction(ScrollChromeAction.Cancel));
            keyboard.Register("Alt+P", () => controls.PerformAction(ScrollChromeAction.Pause));
            SD.Bitmap? result = await ScrollingCaptureService.RunControlledAsync(
                screenRegion,
                presetDirection,
                () => Volatile.Read(ref autoFlag[0]),
                text => MarshalStatus(controls, preview, text),
                hint => MarshalHint(controls, preview, hint),
                cts.Token, controls.Session,
                thumb => PushPreview(preview, thumb),
                paneScoped: paneScoped,
                reverse: reverse);

            if (cancelled)
            {
                result?.Dispose();
                return (null, true);
            }
            return (result, false);
        }
        catch (Exception ex)
        {
            Log.Error("Scrolling capture failed", ex);
            return (null, false);
        }
        finally
        {
            // Fade all three out together before tearing them down, mirroring the ramp they
            // arrived on. A failed fade must never leave the chrome on screen, so the close
            // runs whatever happens.
            try
            {
                // Raced against a deadline: the ramps run on WinForms timers, and a flow that
                // ends while the pump is going away would otherwise never return the capture.
                Task fades = Task.WhenAll(
                    controls.FadeOutAsync(), preview.FadeOutAsync(), overlay.FadeOutAsync());
                await Task.WhenAny(fades, Task.Delay(ScrollChromeFade.DurationMs * 4));
            }
            catch (Exception ex)
            {
                Log.Error("Scroll chrome fade-out failed (non-fatal)", ex);
            }

            try { controls.Close(); controls.Dispose(); } catch { /* best effort */ }
            try { preview.Close(); preview.Dispose(); } catch { /* best effort */ }
            try { overlay.Close(); overlay.Dispose(); } catch { /* best effort */ }
        }
    }

    /// <summary>
    /// The live-stitch snapshot arrives on a capture thread with ownership transferred here;
    /// hand it to the preview panel (which takes ownership) on its UI thread.
    /// </summary>
    private static void PushPreview(ScrollPreviewPanel preview, SD.Bitmap thumb)
    {
        try
        {
            if (!preview.IsDisposed && preview.IsHandleCreated)
                preview.BeginInvoke(new Action(() => preview.SetImage(thumb)));
            else
                thumb.Dispose();
        }
        catch
        {
            thumb.Dispose();
        }
    }

    /// <summary>Status arrives on a thread-pool thread; hop to each window's UI thread.</summary>
    private static void MarshalStatus(ScrollControlsBar controls, ScrollPreviewPanel preview, string text)
    {
        try
        {
            if (!controls.IsDisposed && controls.IsHandleCreated)
                controls.BeginInvoke(new Action(() => controls.SetStatus(text)));
            if (!preview.IsDisposed && preview.IsHandleCreated)
                preview.BeginInvoke(new Action(() => preview.SetCaption(text)));
        }
        catch
        {
            // The capture can end while a status update is in flight; ignore.
        }
    }

    /// <summary>Guidance hints from the capture thread — shown on the bar AND the preview
    /// panel (the user watches the bottom-right preview while scrolling).</summary>
    private static void MarshalHint(ScrollControlsBar controls, ScrollPreviewPanel preview, ScrollHint hint)
    {
        try
        {
            if (!controls.IsDisposed && controls.IsHandleCreated)
                controls.BeginInvoke(new Action(() => controls.SetHint(hint)));
            if (!preview.IsDisposed && preview.IsHandleCreated)
                preview.BeginInvoke(new Action(() => preview.SetHint(hint)));
        }
        catch
        {
            // The capture can end while a hint toggle is in flight; ignore.
        }
    }

    private const int VkEscape = 0x1B;

    [DllImport("user32.dll")]
    private static extern short GetAsyncKeyState(int vKey);
}
