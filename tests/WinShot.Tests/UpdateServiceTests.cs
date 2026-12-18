using System.IO;
using System.Net;
using System.Net.Http;
using System.Security.Cryptography;
using System.Text.Json;
using WinShot.Core;
using Xunit;

namespace WinShot.Tests;

public class UpdateServiceTests
{
    [Theory]
    [InlineData("v1.0.1", "1.0.1")]
    [InlineData("V2.3.4", "2.3.4")]
    [InlineData(" 1.2.3 ", "1.2.3")]
    [InlineData("1.0.0+build42", "1.0.0")]
    [InlineData("1.0.0-beta.2", "1.0.0")]
    [InlineData("v1.2.0-rc1+sha", "1.2.0")]
    public void CleanVersion_StripsPrefixAndSuffixes(string raw, string expected) =>
        Assert.Equal(expected, UpdateService.CleanVersion(raw));

    [Theory]
    [InlineData("1.0.0", "1.0.1", true)]
    [InlineData("1.0.1", "1.0.1", false)]   // equal => not newer
    [InlineData("1.0.2", "1.0.1", false)]   // older latest => not newer
    [InlineData("1.0", "1.0.1", true)]
    [InlineData("garbage", "1.0.1", false)] // unparseable current => up to date, no error
    [InlineData("1.0.0", "garbage", false)] // unparseable latest => up to date, no error
    public void IsNewerVersion_StrictGreaterThanAndSafeOnGarbage(string current, string latest, bool expected) =>
        Assert.Equal(expected, UpdateService.IsNewerVersion(current, latest));

    [Fact]
    public void FindSetupAssetUrl_PicksMatchingVersionOverStableAlias()
    {
        const string json = """
        {
          "assets": [
            { "browser_download_url": "https://github.com/IsaiahCalvo/WinShot/releases/download/v1.0.1/WinShot-Setup.exe" },
            { "browser_download_url": "https://github.com/IsaiahCalvo/WinShot/releases/download/v1.0.1/WinShot_1.0.2-Setup.exe" },
            { "browser_download_url": "https://github.com/IsaiahCalvo/WinShot/releases/download/v1.0.1/WinShot-win-x64.zip" },
            { "browser_download_url": "http://github.com/IsaiahCalvo/WinShot/releases/download/v1.0.1/WinShot_1.0.1-Setup.exe" },
            { "browser_download_url": "https://evil.example.com/WinShot_1.0.1-Setup.exe" },
            { "browser_download_url": "https://github.com/IsaiahCalvo/WinShot/releases/download/v1.0.1/WinShot_1.0.1-Setup.exe" }
          ]
        }
        """;
        using var doc = JsonDocument.Parse(json);

        string? url = UpdateService.FindSetupAssetUrl(doc.RootElement, "1.0.1");

        // http:// and the non-github host must be rejected; only the HTTPS github Setup.exe wins.
        Assert.Equal("https://github.com/IsaiahCalvo/WinShot/releases/download/v1.0.1/WinShot_1.0.1-Setup.exe", url);
    }

    [Fact]
    public void FindSetupAssetUrl_ReturnsNullWhenNoSetupExe()
    {
        const string json = """
        { "assets": [ { "browser_download_url": "https://github.com/IsaiahCalvo/WinShot/releases/download/v1.0.1/WinShot-win-x64.zip" } ] }
        """;
        using var doc = JsonDocument.Parse(json);

        Assert.Null(UpdateService.FindSetupAssetUrl(doc.RootElement, "1.0.1"));
    }

    private const string Url = "https://github.com/IsaiahCalvo/WinShot/releases/download/v1.0.1/WinShot_1.0.1-Setup.exe";
    private static readonly byte[] Installer = "test installer"u8.ToArray();

    private sealed class ReleaseHandler(HttpStatusCode status, string body) : HttpMessageHandler
    {
        public int Requests { get; private set; }

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
        {
            Requests++;
            Assert.Equal(Requests == 1 ? Url : Url + ".sha256", request.RequestUri!.AbsoluteUri);
            if (Requests == 1)
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK) { Content = new ByteArrayContent(Installer) });
            var response = new HttpResponseMessage(status) { Content = new StringContent(body) };
            if (status == HttpStatusCode.Redirect) response.Headers.Location = new Uri(body);
            return Task.FromResult(response);
        }
    }

    [Theory]
    [InlineData(HttpStatusCode.NotFound, "", "404")]
    [InlineData(HttpStatusCode.OK, "broken", "malformed")]
    [InlineData(HttpStatusCode.OK, "0000000000000000000000000000000000000000000000000000000000000000", "does not match")]
    [InlineData(HttpStatusCode.Redirect, "https://example.com/checksum", "redirect")]
    public async Task InvalidChecksumDeletesInstallerWithoutLaunching(HttpStatusCode status, string body, string error)
    {
        var temp = Directory.CreateTempSubdirectory();
        try
        {
            var handler = new ReleaseHandler(status, body);
            using var client = new HttpClient(handler);
            bool launched = false;
            var ex = await Assert.ThrowsAsync<UpdateVerificationException>(() =>
                UpdateService.DownloadAndLaunchAsync(Url, "1.0.1", client, temp.FullName, _ => launched = true));
            Assert.Contains(error, ex.Message);
            Assert.Equal(2, handler.Requests);
            Assert.False(launched);
            Assert.Empty(temp.GetFileSystemInfos());
        }
        finally { temp.Delete(true); }
    }

    [Theory]
    [InlineData("https://", "http://")]
    [InlineData("IsaiahCalvo", "OtherOwner")]
    [InlineData("github.com", "github.com.example.org")]
    [InlineData("/WinShot/", "/OtherRepo/")]
    [InlineData("/download/", "/latest/download/")]
    [InlineData("v1.0.1/", "v1.0.2/")]
    public async Task RejectsUntrustedUrlBeforeAnyRequest(string from, string to)
    {
        var handler = new ReleaseHandler(HttpStatusCode.OK, "");
        using var client = new HttpClient(handler);
        await Assert.ThrowsAsync<InvalidOperationException>(() => UpdateService.DownloadAndLaunchAsync(
            Url.Replace(from, to), "1.0.1", client, Path.GetTempPath(), _ => Assert.Fail("Unexpected launch")));
        Assert.Equal(0, handler.Requests);
    }

    [Fact]
    public async Task MatchingChecksumLaunchesOnlyTheVerifiedFile()
    {
        var temp = Directory.CreateTempSubdirectory();
        try
        {
            string digest = Convert.ToHexString(SHA256.HashData(Installer));
            using var client = new HttpClient(new ReleaseHandler(HttpStatusCode.OK, digest));
            var launched = new List<string>();
            await UpdateService.DownloadAndLaunchAsync(Url, "1.0.1", client, temp.FullName, launched.Add);
            Assert.Equal(Installer, File.ReadAllBytes(Assert.Single(launched)));
        }
        finally { temp.Delete(true); }
    }

    [Theory]
    [InlineData("abc", "ABC", true)]                 // case-insensitive match
    [InlineData("deadbeef", "deadbeef", true)]
    [InlineData("deadbeef", "deadbee0", false)]      // one nibble off => reject
    public void HashesEqual_MatchesCaseInsensitivelyAndRejectsDifferences(string a, string b, bool expected) =>
        Assert.Equal(expected, UpdateService.HashesEqual(a, b));

    [Fact]
    public void ParseSha256_AcceptsBareHashAndSha256sumFormat()
    {
        string hash = new string('a', 64);
        Assert.Equal(hash, UpdateService.ParseSha256(hash, "WinShot-Setup.exe"));                       // bare hash
        Assert.Equal(hash, UpdateService.ParseSha256($"  {hash}  \n", "WinShot-Setup.exe"));            // surrounding whitespace
        Assert.Equal(hash, UpdateService.ParseSha256($"{hash}  WinShot-Setup.exe", "WinShot-Setup.exe")); // sha256sum "<hash>  <file>"
        Assert.Equal(hash, UpdateService.ParseSha256(hash.ToUpperInvariant(), "WinShot-Setup.exe"));    // normalized to lowercase
    }

    [Theory]
    [InlineData("")]                                 // empty
    [InlineData("not-a-hash")]                        // not hex / wrong length
    [InlineData("abc123")]                            // too short
    public void ParseSha256_RejectsMalformed(string body) =>
        Assert.Null(UpdateService.ParseSha256(body, "WinShot-Setup.exe"));

    /// <summary>
    /// The release body is what the About pane's "What's new" renders. It used to be
    /// fetched and dropped, which is why the update flow could only ever say a number.
    /// </summary>
    [Fact]
    public void CheckResultCarriesReleaseNotes()
    {
        var available = new UpdateCheckResult(
            UpdateState.UpdateAvailable, "1.4.0", "https://github.com/x/y-Setup.exe",
            "WinShot 1.4.0 is available.", "- Faster scrolling capture");
        Assert.Contains("scrolling", available.ReleaseNotes);

        // Populated on the up-to-date path too: About shows notes for the build you are on.
        var current = new UpdateCheckResult(UpdateState.UpToDate, "1.4.0", ReleaseNotes: "- Nothing new");
        Assert.Equal("- Nothing new", current.ReleaseNotes);
        Assert.Null(current.DownloadUrl);
    }
}
