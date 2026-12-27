using WinShot.Core;
using WinShot.Overlay;
using WinShot.Pin;
using SD = System.Drawing;

namespace WinShot.Recording;

/// <summary>
/// Shows a finished recording in the same Quick Access thumbnail card screenshots
/// get: pin/copy/save/drag act on the file, Edit opens the video editor when one
/// applies (MP4). Replaces the old text-only recording toast.
/// </summary>
public static class RecordingCompletionOverlay
{
    internal static void WireEdit(FastQuickActionsWindow overlay, Action<string> onEdit, SD.Rectangle? targetWorkingArea)
    {
        overlay.EditRequested += card =>
        {
            if (card.MediaFilePath is not { } path)
                return;

            if (string.Equals(System.IO.Path.GetExtension(path), ".mp4", StringComparison.OrdinalIgnoreCase)
                && App.Current is App app)
            {
                var area = targetWorkingArea ?? MonitorPlacement.Active().WorkingArea;
                var editor = app.CreateVideoEditorForCard(path, card, area);
                card.StepAside();
                editor.Closed += (_, _) => card.ComeBack();
                editor.Show();
            }
            else
            {
                onEdit(path);
                card.Close();
            }
        };
    }

    public static async void Show(string filePath, SettingsService settings, Action<string>? onEdit,
        SD.Rectangle? targetWorkingArea = null)
    {
        try
        {
            (SD.Bitmap thumbnail, TimeSpan? duration) = await VideoThumbnail.CreateWithDurationAsync(filePath);
            var overlay = FastQuickActionsWindow.CreateForMediaFile(
                filePath,
                thumbnail,
                settings,
                canEdit: onEdit is not null,
                duration: duration,
                targetWorkingArea: targetWorkingArea);
            if (onEdit is not null)
                WireEdit(overlay, onEdit, targetWorkingArea);
            overlay.PinRequested += o =>
            {
                var pin = new FastPinWindow(o.CloneImage(), settings);
                // Same trade as App.PinFromOverlay: the card only skips its exit flight when
                // the pin is going to grow out of it.
                bool grows = pin.GrowFrom(o.CardScreenBounds);
                PerfLog.TrackFirstShown(pin, "pin window");
                pin.Show();
                if (grows)
                    o.CloseWithoutMotion();
                else
                    o.Close();
            };
            PerfLog.TrackFirstShown(overlay, "recording overlay");
            overlay.Show();
        }
        catch (Exception ex)
        {
            Log.Error($"Failed to show the recording overlay for {filePath}", ex);
        }
    }
}
