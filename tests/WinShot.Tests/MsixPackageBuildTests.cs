using System.IO;
using System.Xml.Linq;
using WinShot.Core;
using Xunit;

namespace WinShot.Tests;

public class MsixPackageBuildTests
{
    private static readonly string Src = FindSource();
    private static string FindSource()
    {
        for (var dir = new DirectoryInfo(AppContext.BaseDirectory); dir != null; dir = dir.Parent)
            if (Directory.Exists(Path.Combine(dir.FullName, "src", "WinShot.Package")))
                return Path.Combine(dir.FullName, "src");
        throw new DirectoryNotFoundException("WinShot.Package");
    }

    private static readonly XDocument Manifest = XDocument.Load(Path.Combine(Src, "WinShot.Package", "AppxManifest.template.xml"));
    private static XNamespace Ns(string prefix) => Manifest.Root!.GetNamespaceOfPrefix(prefix)!;
    private static XElement Single(string prefix, string name) => Manifest.Descendants(Ns(prefix) + name).Single();

    [Fact]
    public void BothManifestsAndStoreBuildDefaultToKalVoe()
    {
        var shell = XDocument.Load(Path.Combine(Src, "WinShot.ShellExt", "AppxManifest.xml"));
        foreach (var manifest in new[] { Manifest, shell })
        {
            var ns = manifest.Root!.Name.Namespace;
            Assert.Equal("Kal Voe", manifest.Root.Element(ns + "Properties")!.Element(ns + "PublisherDisplayName")!.Value);
        }

        var script = File.ReadAllText(Path.Combine(TestPaths.RepoRoot(), "tools", "build-msix.ps1"));
        Assert.Contains("$PublisherDisplayName = 'Kal Voe'", script);
        Assert.Contains("$IdentityName = 'IsaiahCalvo.WinShotX'", script);
        Assert.Contains("$Publisher = 'CN=1666FAED-AF3C-418C-9176-DAED5D1E1F33'", script);
    }

    [Fact]
    public void FullTrustPackageContainsItsOwnExecutable()
    {
        var ns = Manifest.Root!.Name.Namespace;
        Assert.Equal("{{DISPLAY_NAME}}", Manifest.Root.Element(ns + "Properties")!.Element(ns + "DisplayName")!.Value);
        Assert.Equal("{{DISPLAY_NAME}}", (string?)Single("uap", "VisualElements").Attribute("DisplayName"));
        Assert.Equal("Edit with WinShot", (string?)Single("com", "SurrogateServer").Attribute("DisplayName"));
        var app = Manifest.Descendants(Manifest.Root!.Name.Namespace + "Application").Single();
        Assert.Equal("WinShot", (string?)app.Attribute("Id"));
        Assert.Equal("WinShot.exe", (string?)app.Attribute("Executable"));
        Assert.Equal("Windows.FullTrustApplication", (string?)app.Attribute("EntryPoint"));
        Assert.Equal("runFullTrust", (string?)Single("rescap", "Capability").Attribute("Name"));
        Assert.DoesNotContain(Manifest.Descendants(), e => e.Name.LocalName == "AllowExternalContent");
    }

    [Fact]
    public void StartupIsOptInAndProtocolMatches()
    {
        var startup = Single("desktop", "StartupTask");
        Assert.Equal("WinShotStartupTask", (string?)startup.Attribute("TaskId"));
        Assert.Equal("false", (string?)startup.Attribute("Enabled"));
        Assert.Equal("winshot", (string?)Single("uap", "Protocol").Attribute("Name"));
    }

    [Fact]
    public void ExplorerUsesNativeCommandForEveryEditableFile()
    {
        const string id = "E38BB6D6-2522-4C30-9024-19CFF753D11F";
        Assert.Contains($"uuid(\"{id}\")", File.ReadAllText(Path.Combine(Src, "WinShot.ShellExt", "ExplorerCommand.cpp")));
        var server = Single("com", "Class");
        Assert.Equal(id, (string?)server.Attribute("Id"));
        Assert.Equal("WinShot.ShellExt.dll", (string?)server.Attribute("Path"));
        var items = Single("desktop4", "FileExplorerContextMenus").Elements(Ns("desktop5") + "ItemType").ToArray();
        Assert.Equal(15, items.Length);
        Assert.Equal(CommandServer.EditableExtensions.Order(), items.Select(i => (string)i.Attribute("Type")!).Order());
        foreach (var item in items)
            Assert.Equal(id, (string?)item.Elements(Ns("desktop5") + "Verb").Single().Attribute("Clsid"));
    }

    [Fact]
    public void OpenWithCoversProjectsAndMedia()
    {
        var uap = Ns("uap");
        var associations = Manifest.Descendants(uap + "FileTypeAssociation").ToDictionary(
            e => (string)e.Attribute("Name")!, e => e.Descendants(uap + "FileType").Select(t => t.Value).Order());
        Assert.Equal(new[] { ".winshot" }, associations["winshotproject"]);
        Assert.Equal(CommandServer.EditableExtensions.Where(e => e != ".winshot").Order(), associations["winshotmedia"]);
    }
}
