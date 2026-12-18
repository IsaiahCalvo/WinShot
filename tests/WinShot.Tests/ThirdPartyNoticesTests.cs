using System.IO;
using System.Xml.Linq;
using WinShot.Core;
using Xunit;

namespace WinShot.Tests;

public class ThirdPartyNoticesTests
{
    private static string Source(params string[] parts) =>
        File.ReadAllText(Path.Combine(TestPaths.RepoRoot(), Path.Combine(parts)));

    [Fact]
    public void BuildCarriesWinShotLicense()
    {
        string license = Source("LICENSE");
        Assert.StartsWith("MIT License", license);
        Assert.Contains("Copyright (c) 2026 Kal Voe", license);
        Assert.Contains("Permission is hereby granted", license);
        Assert.Contains("THE SOFTWARE IS PROVIDED", license);
        Assert.Equal(license, File.ReadAllText(Path.Combine(ThirdPartyNotices.LicensesDirectory, "WinShot.txt")));
    }

    [Fact]
    public void AboutShowsTheCompleteDistributedNotice()
    {
        string notices = Source(ThirdPartyNotices.FileName);
        Assert.Equal(notices, ThirdPartyNotices.Read());
        Assert.Contains("Microsoft PowerToys", notices);
        Assert.Contains("Copyright (c) Microsoft Corporation.", notices);
        Assert.Contains("Permission is hereby granted", notices);
        Assert.Contains("THE SOFTWARE IS PROVIDED", notices);
        Assert.DoesNotContain("Still open", notices);
    }

    [Fact]
    public void PackageInventoryMatchesDesktopProject()
    {
        var project = XDocument.Parse(Source("src", "WinShot", "WinShot.csproj"));
        Assert.Empty(project.Descendants("PackageReference"));
        string notices = Source(ThirdPartyNotices.FileName);
        Assert.Contains("no external", notices);
        Assert.DoesNotContain("SkiaSharp", notices);
        Assert.DoesNotContain("ScreenRecorderLib", notices);
        Assert.Contains("test project", notices);
        Assert.Contains("ZXing.Net", notices);
    }

    [Fact]
    public void SelectAllIsAnOriginalVectorWithoutThirdPartyMetadata()
    {
        string svg = Source("src", "WinShot", "Theme", "Icons", "select-all-svgrepo-com.svg");
        var icon = XElement.Parse(svg);
        Assert.Equal("svg", icon.Name.LocalName);
        Assert.NotEmpty(icon.Elements());
        Assert.All(icon.Elements(), child => Assert.Equal("path", child.Name.LocalName));
        Assert.DoesNotContain("creativecommons", svg, StringComparison.OrdinalIgnoreCase);
        Assert.DoesNotContain("svgrepo", svg, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public void ExtensionIncludesSnapzyConditionsAndDisclaimer()
    {
        string notices = Source("browser-extension", ThirdPartyNotices.FileName);
        Assert.Contains("Copyright (c) 2026, Trong Duong Duc", notices);
        Assert.Contains("1. Redistributions of source code", notices);
        Assert.Contains("2. Redistributions in binary form", notices);
        Assert.Contains("3. Neither the name", notices);
        Assert.Contains("THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS", notices);
        Assert.Contains("EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.", notices);
    }
}
