using System.IO;
using System.IO.Compression;
using System.Runtime.InteropServices;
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
    public void StoreBuildStagesNativeTrayAndPreservesActivation()
    {
        var script = File.ReadAllText(Path.Combine(TestPaths.RepoRoot(), "tools", "build-msix.ps1"));
        Assert.Contains("$hostExecutable = 'WinShot.Host.exe'", script);
        Assert.Contains("build-host.ps1\" -OutputDir $stage -Version $v", script);
        Assert.Contains("$required = @($hostExecutable,'WinShot.exe','WinShot.ShellExt.dll'", script);

        // The packaging run supplies an exact archive for payload and manifest checks.
        if (Environment.GetEnvironmentVariable("WINSHOT_TEST_MSIX") is not { } path) return;
        using var archive = ZipFile.OpenRead(path);
        foreach (var name in new[] { "WinShot.Host.exe", "WinShot.exe", "WinShot.ShellExt.dll", "winshot_ffi.dll", "resources.pri" })
            Assert.True(archive.GetEntry(name)?.Length > 0, name);
        using var manifestStream = archive.GetEntry("AppxManifest.xml")!.Open();
        var package = XDocument.Load(manifestStream);
        var app = package.Descendants(Manifest.Root!.Name.Namespace + "Application").Single();
        Assert.Equal("WinShot", (string?)app.Attribute("Id"));
        Assert.Equal("WinShot.Host.exe", (string?)app.Attribute("Executable"));
        Assert.Equal("Windows.FullTrustApplication", (string?)app.Attribute("EntryPoint"));
        var extensions = app.Elements().Single(e => e.Name.LocalName == "Extensions").Elements().ToArray();
        var startup = extensions.Single(e => (string?)e.Attribute("Category") == "windows.startupTask");
        Assert.Equal("WinShot.Host.exe", (string?)startup.Attribute("Executable"));
        Assert.Equal("WinShotStartupTask", (string?)startup.Elements().Single().Attribute("TaskId"));
        Assert.Equal("false", (string?)startup.Elements().Single().Attribute("Enabled"));
        Assert.Equal("winshot", (string?)package.Descendants(Ns("uap") + "Protocol").Single().Attribute("Name"));
        var associations = package.Descendants(Ns("uap") + "FileTypeAssociation").ToArray();
        Assert.Equal(2, associations.Length);
        Assert.Equal(CommandServer.EditableExtensions.Order(), associations
            .SelectMany(e => e.Descendants(Ns("uap") + "FileType")).Select(e => e.Value).Order());
        var server = package.Descendants(Ns("com") + "Class").Single();
        Assert.Equal("WinShot.ShellExt.dll", (string?)server.Attribute("Path"));
        var items = package.Descendants(Ns("desktop4") + "FileExplorerContextMenus").Single()
            .Elements(Ns("desktop5") + "ItemType").ToArray();
        Assert.Equal(CommandServer.EditableExtensions.Order(), items.Select(e => (string)e.Attribute("Type")!).Order());
        foreach (var item in items)
            Assert.Equal((string?)server.Attribute("Id"),
                (string?)item.Elements(Ns("desktop5") + "Verb").Single().Attribute("Clsid"));
    }

    [Fact]
    public void ShellActivationPreservesArgvAndResolvesFilesBeforeTheWorkingDirectoryChanges()
    {
        string file = Path.Combine(AppContext.BaseDirectory, $"camera # {Guid.NewGuid():N} \u00fc.png");
        File.WriteAllBytes(file, []);
        try
        {
            string relative = Path.GetRelativePath(Environment.CurrentDirectory, file);
            Assert.Equal(new[] { "--open", file }, ReadArguments(EntryPoint.PackagedArguments(["--open", relative])));
            string[] args = ["--action", "winshot://capture-area?then=copy", "with \"quotes\" and slash\\", ""];
            Assert.Equal(args, ReadArguments(EntryPoint.PackagedArguments(args)));
        }
        finally { File.Delete(file); }
    }

    private static string[] ReadArguments(string arguments)
    {
        nint argv = CommandLineToArgvW("WinShot.Host.exe " + arguments, out int count);
        Assert.NotEqual(0, argv);
        try
        {
            return Enumerable.Range(1, count - 1)
                .Select(i => Marshal.PtrToStringUni(Marshal.ReadIntPtr(argv, i * IntPtr.Size))!).ToArray();
        }
        finally { LocalFree(argv); }
    }

    [DllImport("shell32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern nint CommandLineToArgvW(string command, out int count);

    [DllImport("kernel32.dll")]
    private static extern nint LocalFree(nint handle);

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
