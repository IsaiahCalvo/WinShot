using static WinShot.Core.NativeWinRt;

namespace WinShot.Core;

/// <summary>
/// Asks Windows to let this process capture without the yellow "display is being captured"
/// rectangle it otherwise paints around the monitor. Setting
/// <c>GraphicsCaptureSession.IsBorderRequired</c> only takes effect once the process
/// holds this grant, so WinShot requests it on the first screen capture and caches the result.
///
/// Windows 11 21H2 (build 22000) and up; a no-op everywhere else, and a denial is harmless —
/// capture still works, the border just stays.
/// </summary>
internal static class BorderlessCaptureAccess
{
    private static Task<bool>? _request;

    /// <summary>Kicks the request off in the background; safe to call more than once.</summary>
    public static void RequestOnce()
    {
        if (_request is not null) return;
        _request = RequestAsync();
    }

    private static async Task<bool> RequestAsync()
    {
        if (!OperatingSystem.IsWindowsVersionAtLeast(10, 0, 22000))
            return false;

        try
        {
            using var factory = Factory("Windows.Graphics.Capture.GraphicsCaptureAccess", "743ED370-06EC-5040-A58A-901F0F757095");
            using var operation = factory.Indexed(6, 0); // RequestAccessAsync(Borderless)
            int status = await StatusAsync(operation);
            bool granted = status == 4; // AppCapabilityAccessStatus.Allowed
            Log.Info($"Borderless capture access: {status}");
            return granted;
        }
        catch (Exception ex)
        {
            Log.Info($"Borderless capture access unavailable: {ex.Message}");
            return false;
        }
    }
}
