using WinShot.Core;
using Xunit;
using WF = System.Windows.Forms;

namespace WinShot.Tests;

/// <summary>
/// The tray menu was 32 flat rows, taller than a 1080p work area at 150 %, so it opened with
/// scroll arrows and History, Settings and Exit below the fold. These pin the grouped layout
/// and check no row lost its action in the move.
/// </summary>
public class TrayMenuLayoutTests
{
    private static readonly string[] NonCaptureActions =
    {
        "record", "record-display", "clipboard", "open-image", "pin-file", "restore",
        "desktop-icons", "history", "settings", "pin-last", "pins-toggle", "pins-close",
        "pins-unlock", "install-update", "check-updates", "about", "exit",
    };

    [Theory]
    [InlineData(96)]
    [InlineData(144)]
    [InlineData(192)]
    public void CaptureParityUsesDistinctVisiblePaths(int dpi)
    {
        using var menu = WinShot.App.BuildTrayMenu(new Settings(), _ => () => { }).Menu;
        WinShot.App.ScaleMenuGlyphs(menu, dpi);
        var expected = new Dictionary<string, string>
        {
            ["All-in-One"]="reticle", ["Capture Area"]="area", ["Capture Previous Area"]="previous",
            ["Capture Fullscreen"]="display", ["Capture Window"]="window", ["Capture Fullscreen (Self-Timer)"]="timer",
            ["Scrolling Capture"]="scroll", ["Record Screen"]="video", ["Record Display…"]="videoPlus", ["Capture Text (OCR)"]="ocr",
            ["Color Picker"]="color", ["Measure"]="ruler", ["Capture History"]="history", ["Open Image…"]="photo",
            ["Restore Last Overlay"]="restore", ["Settings…"]="gear", ["Quit WinShot"]="power"
        };
        Assert.Equal(expected.Keys, menu.Items.OfType<WF.ToolStripMenuItem>()
            .Select(item => item.Text!).Where(expected.ContainsKey));
        var images = new HashSet<string>();
        foreach (var (title, key) in expected)
        {
            var row = menu.Items.OfType<WF.ToolStripMenuItem>().Single(item => item.Text == title);
            Assert.Equal(key, row.Tag);
            var icon = Assert.IsType<System.Drawing.Bitmap>(row.Image);
            var mask = (from x in Enumerable.Range(0, icon.Width) from y in Enumerable.Range(0, icon.Height)
                        select icon.GetPixel(x, y).A).ToArray();
            Assert.True(mask.Count(alpha => alpha > 80) >= 20, title);
            Assert.True(images.Add(Convert.ToBase64String(mask)), title);
        }
        if (dpi == 96 && Environment.GetEnvironmentVariable("WINSHOT_PARITY_DIR") is { } dir)
        {
            menu.Show(10, 10);
            WF.Application.DoEvents();
            using var bitmap = new System.Drawing.Bitmap(menu.Width, menu.Height);
            menu.DrawToBitmap(bitmap, menu.ClientRectangle);
            bitmap.Save(System.IO.Path.Combine(dir, "tray.png"));
            menu.Close();
        }
    }

    [Fact]
    public void EveryRowKeepsItsAction()
    {
        var ids = new List<string>();
        WinShot.App.TrayMenuParts parts = WinShot.App.BuildTrayMenu(new Settings(), id =>
        {
            ids.Add(id);
            return () => { };
        });
        using WF.ContextMenuStrip menu = parts.Menu;

        string[] expectedCaptures =
        {
            "capture-area", "capture-window", "capture-fullscreen", "capture-previous", "self-timer",
            "all-in-one", "measure", "pick-color", "capture-window-background", "capture-display",
            "self-timer-region", "scroll-horizontal", "scroll-up", "ocr", "scrolling",
        };
        Assert.Equal(
            expectedCaptures.Concat(NonCaptureActions).OrderBy(x => x),
            ids.OrderBy(x => x));
        foreach (string id in ids.Except(NonCaptureActions))
            Assert.True(WinShot.App.IsCaptureCommand(id), $"'{id}' would be queued as a capture but is not one.");
    }

    [Fact]
    public void TopLevelFitsA1080pScreenAt150Percent()
    {
        WinShot.App.TrayMenuParts parts = WinShot.App.BuildTrayMenu(new Settings(), _ => () => { });
        using WF.ContextMenuStrip menu = parts.Menu;

        int rows = menu.Items.OfType<WF.ToolStripMenuItem>().Count(i => i != parts.Update);
        int separators = menu.Items.OfType<WF.ToolStripSeparator>().Count();
        // 1080 px at 150 % is 720 DIP, about 670 above the taskbar. At 22 DIP a row and 9 a
        // separator, 25 rows and 6 separators is 604: room to spare.
        Assert.InRange(rows, 1, 25);
        Assert.InRange(separators, 1, 6);
        Assert.Contains(menu.Items.OfType<WF.ToolStripMenuItem>(), i => i.Text == "Capture History");
        Assert.Contains(menu.Items.OfType<WF.ToolStripMenuItem>(), i => i.Text == "Quit WinShot");
    }

    [Fact]
    public void CaptureAndRecordRowsKeepTheirGlyphs()
    {
        WinShot.App.TrayMenuParts parts = WinShot.App.BuildTrayMenu(new Settings(), _ => () => { });
        using WF.ContextMenuStrip menu = parts.Menu;

        // Groups after the version header: 1 is the captures, 2 is record/OCR/scrolling.
        var missing = new List<string>();
        int group = 0;
        foreach (WF.ToolStripItem item in menu.Items)
        {
            if (item is WF.ToolStripSeparator) { group++; continue; }
            if (group is not (1 or 2) || item is not WF.ToolStripMenuItem row) continue;
            if (row.Tag is not string { Length: > 0 }) missing.Add(row.Text ?? "");
            foreach (WF.ToolStripItem sub in row.DropDownItems)
                if (sub.Tag is not string { Length: > 0 }) missing.Add(sub.Text ?? "");
        }
        Assert.True(missing.Count == 0, "capture rows with no glyph: " + string.Join(", ", missing));
    }

    [Fact]
    public void RarerVerbsSitOneLevelDown()
    {
        var settings = new Settings { HotkeyPinLast = "Ctrl+Shift+P" };
        WinShot.App.TrayMenuParts parts = WinShot.App.BuildTrayMenu(settings, _ => () => { });
        using WF.ContextMenuStrip menu = parts.Menu;

        WF.ToolStripMenuItem Parent(string text) =>
            menu.Items.OfType<WF.ToolStripMenuItem>().Single(i => i.Text == text);

        Assert.Equal(6, Parent("More ways to capture").DropDownItems.Count);
        Assert.Equal(5, Parent("Pins").DropDownItems.Count);
        // The pin shortcuts still show beside their rows inside the submenu.
        Assert.Contains(Parent("Pins").DropDownItems.OfType<WF.ToolStripMenuItem>(),
            i => i.Text == "Pin last screenshot" && !string.IsNullOrEmpty(i.ShortcutKeyDisplayString));
    }
}
