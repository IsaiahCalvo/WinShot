using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;
using WinShot.Core;
using static WinShot.Core.NativeWinRt;

namespace WinShot.History;

public enum BlipShareResult
{
    Opened,
    NothingToShare,
    /// <summary>Blip is up but its handoff socket is gone; only restarting Blip fixes it.</summary>
    NeedsRestart,
    Failed,
}

internal static class HistoryShareService
{
    internal const string BlipExecutableName = "blip.exe";
    private static readonly Guid DataTransferManagerId = new(0xa5caee9b, 0x8708, 0x49d1, 0x8d, 0x36, 0x67, 0xd2, 0x5a, 0x8d, 0xa0, 0x0c);

    public static bool IsBlipInstalled() => IsBlipInstalled(
        Environment.GetEnvironmentVariable("PATH"),
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
        File.Exists);

    internal static bool IsBlipInstalled(string? pathValue, string? localAppData, Func<string, bool> fileExists)
    {
        foreach (string directory in BlipSearchDirectories(pathValue, localAppData))
        {
            if (fileExists(Path.Combine(directory, BlipExecutableName)))
                return true;
        }
        return false;
    }

    internal static IReadOnlyList<string> BlipArguments(IEnumerable<string> paths) =>
        paths.SelectMany(static path => new[] { "--file", path }).ToArray();

    internal const string BlipProcessName = "Blip";

    /// <summary>
    /// True when Blip is running but cannot be handed anything, so launching it would only
    /// raise Blip's own "SingleInstance failure" dialog.
    ///
    /// Blip is single-instance: <c>blip.exe --file ...</c> starts a second process that passes
    /// its arguments to the running one over a socket at
    /// <c>%TEMP%\net.blip.desktop\ui.sock</c> and exits. The lock file beside it is held open
    /// for the life of the primary instance so it survives, but the socket file is not, and
    /// Windows temp cleanup eventually deletes it out from under a long-running Blip. After
    /// that every launch — from here, from Explorer, from the Start menu — finds the lock,
    /// fails to reach a socket that is gone, and dies. Restarting Blip recreates it.
    ///
    /// Diagnosed in Clip (<c>Clip.Core.BlipShareLaunchPlan</c>); WinShot cannot repair it from
    /// outside Blip either, but it can refuse to launch into it and say why.
    /// </summary>
    public static bool IsBlipHandoffBroken() => IsBlipHandoffBroken(
        Process.GetProcessesByName(BlipProcessName).Length > 0,
        BlipHandoffSocketPath(),
        File.Exists);

    internal static bool IsBlipHandoffBroken(bool blipIsRunning, string socketPath, Func<string, bool> fileExists)
        => blipIsRunning && !fileExists(socketPath);

    internal static string BlipHandoffSocketPath() =>
        Path.Combine(Path.GetTempPath(), "net.blip.desktop", "ui.sock");

    /// <summary>
    /// Hands the files to Blip, or reports why it did not. The caller shows the message —
    /// the History window and the capture card surface it differently.
    /// </summary>
    public static BlipShareResult ShareWithBlip(IReadOnlyList<string> paths)
    {
        if (paths.Count == 0)
            return BlipShareResult.NothingToShare;
        if (IsBlipHandoffBroken())
            return BlipShareResult.NeedsRestart;

        try
        {
            var start = new ProcessStartInfo(BlipExecutableName) { UseShellExecute = true };
            foreach (string argument in BlipArguments(paths))
                start.ArgumentList.Add(argument);
            Process.Start(start);
            return BlipShareResult.Opened;
        }
        catch (Exception ex)
        {
            Log.Error("Blip share failed", ex);
            return BlipShareResult.Failed;
        }
    }

    private const string TransferManager = "Windows.ApplicationModel.DataTransfer.DataTransferManager";

    public static bool IsWindowsShareSupported()
    {
        try
        {
            using var factory = Factory(TransferManager, "C54EC2EC-9F97-4D63-9868-395E271AD8F5");
            return factory.Get<byte>(6) != 0;
        }
        catch (COMException) { return false; }
    }

    public static void ShowWindowsShare(Window owner, IReadOnlyList<string> paths, Action<Exception> onFailed)
        => ShowWindowsShare(new WindowInteropHelper(owner).EnsureHandle(), paths, onFailed);

    /// <summary>The share sheet for a plain HWND — the quick-actions card is a WinForms form.</summary>
    public static unsafe void ShowWindowsShare(IntPtr hwnd, IReadOnlyList<string> paths, Action<Exception> onFailed)
    {
        using var interop = Factory(TransferManager, "3A3DCD6C-3EAB-43DC-BCDE-45671CE800C8");
        Guid iid = DataTransferManagerId;
        nint ptr;
        Check(((delegate* unmanaged[Stdcall]<nint, nint, Guid*, nint*, int>)interop[3])(interop.Ptr, hwnd, &iid, &ptr));
        using var manager = new ComPtr(ptr);
        var handler = new ShareHandler(paths, onFailed);
        using var callback = new ComPtr(Marshal.GetComInterfaceForObject(handler, typeof(IDataRequestedHandler)));
        long token;
        Check(((delegate* unmanaged[Stdcall]<nint, nint, long*, int>)manager[6])(manager.Ptr, callback.Ptr, &token));
        handler.Token = token;
        try { interop.Set(4, hwnd); }
        catch
        {
            manager.Set(7, token);
            throw;
        }
    }

    [ComVisible(true), ClassInterface(ClassInterfaceType.None)]
    private sealed class ShareHandler(IReadOnlyList<string> paths, Action<Exception> onFailed) : IDataRequestedHandler
    {
        internal long Token;

        public int Invoke(nint sender, nint args)
        {
            // The event source lends these references until Invoke returns.
            Marshal.AddRef(sender);
            using var manager = new ComPtr(sender);
            Marshal.AddRef(args);
            using var arguments = new ComPtr(args);
            manager.Set(7, Token);
            _ = PrepareAsync(arguments.Object(6));
            return 0;
        }

        private async Task PrepareAsync(ComPtr request)
        {
            using (request)
            try
            {
                using var deferral = request.Object(10);
                try
                {
                    using var data = request.Object(6);
                    using var properties = data.Object(7);
                    properties.SetText(7, paths.Count == 1 ? "Share WinShot capture" : $"Share {paths.Count:N0} WinShot captures");
                    properties.SetText(9, "Local files from WinShot History");
                    data.Set(9, 1); // DataPackageOperation.Copy
                    await SetFilesAsync(data, paths);
                }
                catch (Exception ex)
                {
                    request.SetText(9, "WinShot could not prepare these files for sharing.");
                    onFailed(ex);
                }
                finally { deferral.Call(6); }
            }
            catch (Exception ex) { Log.Error("Windows share request failed", ex); }
        }
    }

    private static async Task SetFilesAsync(ComPtr data, IReadOnlyList<string> paths)
    {
        var items = new List<ComPtr>(paths.Count);
        try
        {
            foreach (string path in paths)
            {
                using var file = await FileAsync(path);
                items.Add(file.Query("4207A996-CA2F-42F7-BDE8-8B10457A7F30")); // IStorageItem
            }
            // SetStorageItemsReadOnly enumerates the input and retains the items.
            data.SetHandler<IStorageItemIterable>(22, new Items(items));
        }
        finally { foreach (var item in items) item.Dispose(); }
    }

    // WinRT consumes IIterable<IStorageItem>. These two COM callable wrappers
    // include the three IInspectable methods before the collection methods.
    [ComVisible(true), ClassInterface(ClassInterfaceType.None)]
    private sealed class Items(List<ComPtr> files) : IStorageItemIterable, IStorageItemIterator
    {
        private int _index;
        public void GetIids(out uint count, out nint ids) { count = 0; ids = 0; }
        public nint GetRuntimeClassName() => 0;
        public int GetTrustLevel() => 0;
        public nint First() => Marshal.GetComInterfaceForObject(new Items(files), typeof(IStorageItemIterator));
        public byte HasCurrent() => (byte)(_index < files.Count ? 1 : 0);
        public byte MoveNext() { _index++; return HasCurrent(); }
        public nint Current()
        {
            nint value = files[_index].Ptr;
            Marshal.AddRef(value);
            return value;
        }

        public uint GetMany(uint capacity, nint destination)
        {
            int count = 0;
            while (count < capacity && _index < files.Count)
            {
                Marshal.WriteIntPtr(destination, count++ * IntPtr.Size, Current());
                _index++;
            }
            return (uint)count;
        }
    }

    private static IEnumerable<string> BlipSearchDirectories(string? pathValue, string? localAppData)
    {
        if (!string.IsNullOrWhiteSpace(pathValue))
        {
            foreach (string directory in pathValue.Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
                yield return directory;
        }
        if (!string.IsNullOrWhiteSpace(localAppData))
            yield return Path.Combine(localAppData, "Microsoft", "WindowsApps");
    }
}

[System.ComponentModel.EditorBrowsable(System.ComponentModel.EditorBrowsableState.Never)]
[ComVisible(true), Guid("BB8B8418-65D1-544B-B083-6D172F568C73"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IStorageItemIterable
{
    void GetIids(out uint count, out nint ids);
    nint GetRuntimeClassName();
    int GetTrustLevel();
    nint First();
}

[System.ComponentModel.EditorBrowsable(System.ComponentModel.EditorBrowsableState.Never)]
[ComVisible(true), Guid("05B487C2-3830-5D3C-98DA-25FA11542DBD"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IStorageItemIterator
{
    void GetIids(out uint count, out nint ids);
    nint GetRuntimeClassName();
    int GetTrustLevel();
    nint Current();
    byte HasCurrent();
    byte MoveNext();
    uint GetMany(uint capacity, nint destination);
}

[System.ComponentModel.EditorBrowsable(System.ComponentModel.EditorBrowsableState.Never)]
[ComVisible(true), Guid("EC6F9CC8-46D0-5E0E-B4D2-7D7773AE37A0"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IDataRequestedHandler
{
    [PreserveSig] int Invoke(nint sender, nint args);
}
