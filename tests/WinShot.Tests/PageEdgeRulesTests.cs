using System.IO;
using System.Windows;
using WinShot.Editor;
using Xunit;

namespace WinShot.Tests;

/// <summary>
/// Selection chrome and annotation ink can draw past the source image edge.
/// The rotate handle moves below the frame when the viewport cannot show it above.
/// </summary>
public class PageEdgeRulesTests
{
    // A 600 x 400 capture at 100 % in a 1000 x 700 viewport: it fits, so ClampView centres
    // it with 200 px of desk left and right and 150 px above and below.
    private static Rect Reach(double topInset = 0, double zoom = 1, double w = 600, double h = 400) =>
        RotateGripPlacement.ReachableContent(1000, 700, w, h, zoom, 12, topInset);

    [Fact]
    public void ReachableContent_FittingImage_IsTheCentredViewInImagePixels()
    {
        Rect r = Reach();
        Assert.Equal(-200, r.Left, 6);
        Assert.Equal(-150, r.Top, 6);
        Assert.Equal(800, r.Right, 6);
        Assert.Equal(550, r.Bottom, 6);
    }

    [Fact]
    public void ReachableContent_ImageLargerThanTheView_PansToTheMarginAtEitherEnd()
    {
        // 3000 x 2000 at 100 %: pans until 12 px of desk shows past either edge.
        Rect r = Reach(w: 3000, h: 2000);
        Assert.Equal(-12, r.Left, 6);
        Assert.Equal(-12, r.Top, 6);
        Assert.Equal(3012, r.Right, 6);
        Assert.Equal(2012, r.Bottom, 6);
    }

    [Fact]
    public void ReachableContent_LessTheSettingsRowOverTheTop()
    {
        Rect r = Reach(topInset: 42, w: 3000, h: 2000);
        Assert.Equal(30, r.Top, 6); // the row covers 42 px; the clamp leaves 12 px of desk
    }

    [Fact]
    public void RotateButton_StaysAboveWhenItFits()
    {
        var above = new Point(300, 100 - 38);
        var below = new Point(300, 200 + 38);
        Assert.False(RotateGripPlacement.ShouldPlaceBelow(above, below, 10, Reach()));
    }

    [Fact]
    public void RotateButton_MovesBelowAtTheTopOfALargeImage()
    {
        // A mark 4 px under the top of a big capture: 38 px above it is past the 12 px the
        // clamp leaves above the image, so the button goes below the frame.
        Rect reach = Reach(w: 3000, h: 2000);
        var above = new Point(300, 4 - 38);
        var below = new Point(300, 60 + 38);
        Assert.True(RotateGripPlacement.ShouldPlaceBelow(above, below, 10, reach));
    }

    [Fact]
    public void RotateButton_MovesBelowWhenTheSettingsRowWouldCoverIt()
    {
        // A fitting image with a tall settings row over the top of the canvas.
        Rect reach = Reach(topInset: 180);
        var above = new Point(300, 4 - 38);
        var below = new Point(300, 60 + 38);
        Assert.True(RotateGripPlacement.ShouldPlaceBelow(above, below, 10, reach));
    }

    [Fact]
    public void RotateButton_StaysPutWhenNeitherSideFits()
    {
        Rect reach = new(0, 0, 100, 100);
        Assert.False(RotateGripPlacement.ShouldPlaceBelow(new Point(50, -40), new Point(50, 140), 10, reach));
        Assert.False(RotateGripPlacement.ShouldPlaceBelow(new Point(50, -40), new Point(50, 60), 10, Rect.Empty));
    }

    [Fact]
    public void AnnotationInkAndSelectionChromeCanDrawPastTheSource()
    {
        string xaml = File.ReadAllText(Path.Combine(RepoRoot(), "src", "WinShot", "Editor", "EditorWindow.xaml"));
        Assert.Contains("<Canvas x:Name=\"AnnotationCanvas\" Background=\"Transparent\" ClipToBounds=\"False\"/>", xaml);
        int chrome = xaml.IndexOf("<Canvas x:Name=\"ChromeCanvas\" IsHitTestVisible=\"False\" ClipToBounds=\"False\">", StringComparison.Ordinal);
        Assert.True(chrome > 0, "ChromeCanvas must exist and not clip");
        int chromeEnd = xaml.IndexOf("</Canvas>", chrome, StringComparison.Ordinal);
        foreach (string name in new[] { "SelectionRect", "GroupRect", "HandleLayer", "CurveHandle", "MagnifierFocusHandle" })
        {
            int at = xaml.IndexOf($"x:Name=\"{name}\"", StringComparison.Ordinal);
            Assert.True(at > chrome && at < chromeEnd, $"{name} must sit on the unclipped ChromeCanvas");
        }
    }

    private static string RepoRoot()
    {
        var dir = new DirectoryInfo(AppContext.BaseDirectory);
        while (dir is not null && !File.Exists(Path.Combine(dir.FullName, "AGENTS.md")))
            dir = dir.Parent;
        return dir?.FullName ?? throw new DirectoryNotFoundException("repo root");
    }
}
