#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <shobjidl.h>
#include <shlwapi.h>
#include <wrl.h>
#include <memory>
#include <string>

using namespace Microsoft::WRL;
extern "C" IMAGE_DOS_HEADER __ImageBase;

namespace {
HRESULT Executable(std::wstring& exe)
{
    exe.resize(32768);
    DWORD size = GetModuleFileNameW(reinterpret_cast<HMODULE>(&__ImageBase), exe.data(), 32768);
    if (!size || size >= 32768) return HRESULT_FROM_WIN32(GetLastError());
    exe.resize(size);
    exe.resize(exe.find_last_of(L'\\') + 1);
    exe += L"WinShot.exe";
    return S_OK;
}

bool Supported(PCWSTR path)
{
    static constexpr PCWSTR extensions[] = {
        L".png", L".jpg", L".jpeg", L".jfif", L".bmp", L".gif", L".tif", L".tiff",
        L".webp", L".ico", L".heic", L".heif", L".avif", L".mp4", L".winshot"
    };
    PCWSTR ext = wcsrchr(path, L'.');
    if (ext)
        for (auto candidate : extensions)
            if (!_wcsicmp(candidate, ext)) return true;
    return false;
}

HRESULT Launch(const std::wstring& exe, std::wstring& command)
{
    STARTUPINFOW startup{ sizeof(startup) };
    PROCESS_INFORMATION process{};
    if (!CreateProcessW(exe.c_str(), command.data(), nullptr, nullptr, FALSE, 0,
                        nullptr, nullptr, &startup, &process))
        return HRESULT_FROM_WIN32(GetLastError());
    CloseHandle(process.hThread);
    CloseHandle(process.hProcess);
    return S_OK;
}

// Inspect shell metadata only. WinShot loads the files in its own process.
HRESULT Selection(IShellItemArray* items, bool invoke) try
{
    DWORD count = 0;
    if (!items || FAILED(items->GetCount(&count)) || !count) return E_INVALIDARG;
    std::wstring exe, prefix, command;
    if (invoke)
    {
        HRESULT hr = Executable(exe);
        if (FAILED(hr)) return hr;
        command = prefix = L"\"" + exe + L"\" --open";
    }
    for (DWORD i = 0; i < count; ++i)
    {
        ComPtr<IShellItem> item;
        HRESULT hr = items->GetItemAt(i, &item);
        if (FAILED(hr)) return hr;
        PWSTR raw = nullptr;
        hr = item->GetDisplayName(SIGDN_FILESYSPATH, &raw);
        if (FAILED(hr)) return hr;
        std::unique_ptr<WCHAR, decltype(&CoTaskMemFree)> path(raw, CoTaskMemFree);
        if (!Supported(raw) || wcschr(raw, L'"')) return E_INVALIDARG;
        SFGAOF flags;
        if (FAILED(item->GetAttributes(SFGAO_FOLDER, &flags)) || (flags & SFGAO_FOLDER))
            return E_INVALIDARG;
        if (!invoke) continue;
        const size_t length = wcslen(raw) + 3;
        if (prefix.size() + length >= 32767) return HRESULT_FROM_WIN32(ERROR_FILENAME_EXCED_RANGE);
        if (command.size() + length >= 32767)
        {
            hr = Launch(exe, command);
            if (FAILED(hr)) return hr;
            command = prefix;
        }
        command.append(L" \"").append(raw).append(L"\"");
    }
    return invoke ? Launch(exe, command) : S_OK;
}
catch (...) { return E_OUTOFMEMORY; }
}

class __declspec(uuid("E38BB6D6-2522-4C30-9024-19CFF753D11F")) EditWithWinShot final :
    public RuntimeClass<RuntimeClassFlags<ClassicCom>, IExplorerCommand>
{
public:
    IFACEMETHODIMP GetTitle(IShellItemArray*, PWSTR* result) override
    { return SHStrDupW(L"Edit with WinShot", result); }

    IFACEMETHODIMP GetIcon(IShellItemArray*, PWSTR* result) override try
    {
        std::wstring exe;
        HRESULT hr = Executable(exe);
        return FAILED(hr) ? hr : SHStrDupW((L"\"" + exe + L"\",0").c_str(), result);
    }
    catch (...) { return E_OUTOFMEMORY; }

    IFACEMETHODIMP GetToolTip(IShellItemArray*, PWSTR* result) override
    { *result = nullptr; return E_NOTIMPL; }

    IFACEMETHODIMP GetCanonicalName(GUID* result) override
    { *result = __uuidof(EditWithWinShot); return S_OK; }

    IFACEMETHODIMP GetState(IShellItemArray* items, BOOL, EXPCMDSTATE* state) override
    { *state = SUCCEEDED(Selection(items, false)) ? ECS_ENABLED : ECS_HIDDEN; return S_OK; }

    IFACEMETHODIMP Invoke(IShellItemArray* items, IBindCtx*) override
    { return Selection(items, true); }

    IFACEMETHODIMP GetFlags(EXPCMDFLAGS* flags) override
    { *flags = ECF_DEFAULT; return S_OK; }

    IFACEMETHODIMP EnumSubCommands(IEnumExplorerCommand** items) override
    { *items = nullptr; return E_NOTIMPL; }
};

CoCreatableClass(EditWithWinShot);

STDAPI DllGetClassObject(REFCLSID clsid, REFIID iid, void** result)
{ return Module<InProc>::GetModule().GetClassObject(clsid, iid, result); }

STDAPI DllCanUnloadNow()
{ return Module<InProc>::GetModule().GetObjectCount() == 0 ? S_OK : S_FALSE; }
