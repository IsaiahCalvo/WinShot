using System.Diagnostics;
using System.IO;
using System.Net.Http;
using System.Reflection;
using System.Security.Cryptography;
using System.Text.Json;

namespace WinShot.Core;

public enum UpdateState { UpToDate, UpdateAvailable, Error }

/// <summary>Thrown when a downloaded installer fails its SHA-256 integrity check.</summary>
public sealed class UpdateVerificationException(string message) : Exception(message);

/// <summary>
/// Result of an update check. <see cref="LatestVersion"/> and <see cref="DownloadUrl"/> are only
/// populated when <see cref="State"/> is <see cref="UpdateState.UpdateAvailable"/>.
/// </summary>
public sealed record UpdateCheckResult(
    UpdateState State,
    string? LatestVersion = null,
    string? DownloadUrl = null,
    string? Message = null,
    /// <summary>The release body, verbatim, for the About pane's "What's new".
    /// Populated whenever GitHub answered, not only when an update is available.</summary>
    string? ReleaseNotes = null);

/// <summary>
/// Anonymous GitHub-Releases poller for WinShot, modelled on Clip's updater:
/// hits the public "latest release" REST endpoint with a User-Agent (GitHub rejects requests
/// without one), parses the tag, and compares it to the running assembly version.
/// All network/parse failures collapse to <see cref="UpdateState.Error"/> — it never throws.
/// </summary>
public static class UpdateService
{
    public static bool IsStoreManaged => PackageIdentity.IsPackaged;
    internal const string StoreMessage = "Updates are managed by Microsoft Store";
    internal const string StoreUpdatesUri = "ms-windows-store://pdp/?productid=9PK17F2DXD2F";

    // HTTPS-only, hardcoded to the official repo. Never accept a URL from outside this file.
    private const string LatestReleaseUrl =
        "https://api.github.com/repos/IsaiahCalvo/WinShot/releases/latest";

    private static readonly HttpClient Http = new(new HttpClientHandler { AllowAutoRedirect = false }) { Timeout = TimeSpan.FromSeconds(20) };

    /// <summary>Running version, read from the assembly (defaults to 0.0.0 if unset).</summary>
    public static string CurrentVersion => CleanVersion(
        Assembly.GetExecutingAssembly().GetName().Version?.ToString() ?? "0.0.0");

    public static async Task<UpdateCheckResult> CheckAsync(CancellationToken ct = default)
    {
        if (IsStoreManaged) return new(UpdateState.UpToDate, Message: StoreMessage);

        try
        {
            using var request = new HttpRequestMessage(HttpMethod.Get, LatestReleaseUrl);
            request.Headers.UserAgent.ParseAdd("WinShotUpdateChecker/1.0");
            request.Headers.Accept.ParseAdd("application/vnd.github+json");

            using var response = await Http.SendAsync(request, ct);
            if (!response.IsSuccessStatusCode)
                return new UpdateCheckResult(UpdateState.Error, Message: $"GitHub returned {(int)response.StatusCode}.");

            await using var stream = await response.Content.ReadAsStreamAsync(ct);
            using var doc = await JsonDocument.ParseAsync(stream, cancellationToken: ct);
            var root = doc.RootElement;

            string? tag = GetString(root, "tag_name") ?? GetString(root, "name");
            if (string.IsNullOrWhiteSpace(tag))
                return new UpdateCheckResult(UpdateState.Error, Message: "Release has no tag.");

            string latest = CleanVersion(tag);
            string? notes = GetString(root, "body");
            if (!IsNewerVersion(CurrentVersion, latest))
                return new UpdateCheckResult(UpdateState.UpToDate, latest, ReleaseNotes: notes);

            string? downloadUrl = FindSetupAssetUrl(root, latest);
            if (downloadUrl is null)
                return new UpdateCheckResult(UpdateState.Error, Message: "The release has no matching WinShot installer.");

            return new UpdateCheckResult(UpdateState.UpdateAvailable, latest, downloadUrl,
                $"WinShot {latest} is available.", notes);
        }
        catch (Exception ex)
        {
            // SettingsWindow renders Message straight into a dialog, so a dead network must
            // not surface as "No such host is known." with the stack left in the dark.
            Log.Error("Update check failed", ex);
            return new UpdateCheckResult(UpdateState.Error, Message: FriendlyError.For(ex));
        }
    }

    private const string DownloadRoot = "https://github.com/IsaiahCalvo/WinShot/releases/download/";

    private static string? InstallerUrl(string version) =>
        Version.TryParse(version, out var parsed) && parsed.Build >= 0 && parsed.Revision < 0 &&
        parsed.ToString() == version
            ? $"{DownloadRoot}v{version}/WinShot_{version}-Setup.exe"
            : null;

    internal static string? FindSetupAssetUrl(JsonElement root, string version)
    {
        string? expected = InstallerUrl(version);
        if (expected is null || !root.TryGetProperty("assets", out var assets) ||
            assets.ValueKind != JsonValueKind.Array) return null;

        foreach (var asset in assets.EnumerateArray())
            if (GetString(asset, "browser_download_url") == expected) return expected;
        return null;
    }

    public static async Task DownloadAndLaunchAsync(
        string downloadUrl, string version, CancellationToken ct = default, Action<double?>? onProgress = null)
    {
        if (IsStoreManaged) throw new InvalidOperationException(StoreMessage);
        await DownloadAndLaunchAsync(downloadUrl, version, Http, Path.GetTempPath(), LaunchInstaller, ct, onProgress);
    }

    internal static async Task DownloadAndLaunchAsync(
        string downloadUrl, string version, HttpClient client, string tempRoot, Action<string> launch,
        CancellationToken ct = default, Action<double?>? onProgress = null)
    {
        if (InstallerUrl(version) is not string expectedUrl || downloadUrl != expectedUrl)
            throw new InvalidOperationException("Only the matching WinShot GitHub release installer is allowed.");

        string dir = Directory.CreateDirectory(Path.Combine(tempRoot, $"WinShot-{Guid.NewGuid():N}")).FullName;
        string name = $"WinShot_{version}-Setup.exe";
        string path = Path.Combine(dir, name);
        try
        {
            using (var response = await GetAssetAsync(client, new Uri(expectedUrl), ct))
            {
                response.EnsureSuccessStatusCode();
                await using var src = await response.Content.ReadAsStreamAsync(ct);
                await using var dst = new FileStream(path, FileMode.CreateNew, FileAccess.Write, FileShare.None);
                await CopyWithProgressAsync(src, dst, response.Content.Headers.ContentLength, onProgress, ct);
            }

            using var checksum = await GetAssetAsync(client, new Uri(expectedUrl + ".sha256"), ct);
            if (!checksum.IsSuccessStatusCode)
                throw new UpdateVerificationException($"Installer checksum unavailable (HTTP {(int)checksum.StatusCode}).");
            string body = await checksum.Content.ReadAsStringAsync(ct);
            string expected = ParseSha256(body, name)
                ?? throw new UpdateVerificationException("The installer checksum is malformed.");

            // Keep the verified file locked against writes and replacement through launch.
            using var file = File.OpenRead(path);
            string actual = Convert.ToHexString(await SHA256.HashDataAsync(file, ct));
            if (!HashesEqual(expected, actual))
                throw new UpdateVerificationException("The installer does not match its SHA-256 checksum.");
            ct.ThrowIfCancellationRequested();
            launch(path);
        }
        catch
        {
            try { File.Delete(path); Directory.Delete(dir); }
            catch (Exception ex) { Log.Error("Failed to remove the downloaded installer", ex); }
            throw;
        }
    }

    // GitHub redirects a release asset once to a signed URL on its storage host.
    private static async Task<HttpResponseMessage> GetAssetAsync(HttpClient client, Uri url, CancellationToken ct)
    {
        async Task<HttpResponseMessage> SendAsync(Uri target)
        {
            using var request = new HttpRequestMessage(HttpMethod.Get, target);
            request.Headers.UserAgent.ParseAdd("WinShotUpdateChecker/1.0");
            return await client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, ct);
        }

        var response = await SendAsync(url);
        if ((int)response.StatusCode is < 300 or >= 400) return response;
        using (response)
        {
            var target = response.Headers.Location;
            if (target is not { IsAbsoluteUri: true, Scheme: "https", Host: "release-assets.githubusercontent.com",
                                IsDefaultPort: true, UserInfo: "" })
                throw new UpdateVerificationException("Unexpected GitHub release download redirect.");
            return await SendAsync(target);
        }
    }

    private static void LaunchInstaller(string path)
    {
        Process.Start(new ProcessStartInfo
        {
            FileName = path,
            Arguments = "/SILENT /CLOSEAPPLICATIONS /RESTARTAPPLICATIONS /SUPPRESSMSGBOXES /NORESTART",
            UseShellExecute = true,
        });
    }

    /// <summary>An installer is ~40 MB over whatever connection the user has: copying it with
    /// no progress is the "app silently vanishes and reappears" complaint from the audit.</summary>
    private static async Task CopyWithProgressAsync(
        Stream source, Stream destination, long? total, Action<double?>? onProgress, CancellationToken ct)
    {
        byte[] buffer = new byte[81920];
        long written = 0;
        int read;
        onProgress?.Invoke(total is > 0 ? 0 : null);
        while ((read = await source.ReadAsync(buffer, ct).ConfigureAwait(false)) > 0)
        {
            await destination.WriteAsync(buffer.AsMemory(0, read), ct).ConfigureAwait(false);
            written += read;
            onProgress?.Invoke(total is > 0 ? Math.Clamp(written / (double)total.Value, 0, 1) : null);
        }
    }

    // Accept one bare digest or a single sha256sum record for this exact installer.
    internal static string? ParseSha256(string body, string installerName)
    {
        string line = body.Trim();
        if (line.Length < 64) return null;
        string suffix = line[64..];
        if (suffix.Length != 0 && suffix != "  " + installerName && suffix != " *" + installerName)
            return null;
        string token = line[..64];
        return token.All(char.IsAsciiHexDigit) ? token.ToLowerInvariant() : null;
    }

    /// <summary>Case-insensitive compare of two hex digests.</summary>
    internal static bool HashesEqual(string expected, string actual) =>
        string.Equals(expected, actual, StringComparison.OrdinalIgnoreCase);

    private static string? GetString(JsonElement element, string name) =>
        element.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String
            ? value.GetString()
            : null;

    /// <summary>True only if both parse as System.Version AND latest is strictly greater.</summary>
    internal static bool IsNewerVersion(string current, string latest) =>
        Version.TryParse(current, out var c) && Version.TryParse(latest, out var l) && l > c;

    /// <summary>Trim, drop a leading 'v'/'V', then cut at the first '+' (build) or '-' (prerelease).</summary>
    internal static string CleanVersion(string raw)
    {
        string v = raw.Trim();
        if (v.Length > 0 && (v[0] == 'v' || v[0] == 'V'))
            v = v[1..];
        int cut = v.IndexOfAny(['+', '-']);
        if (cut >= 0)
            v = v[..cut];
        return v;
    }
}
