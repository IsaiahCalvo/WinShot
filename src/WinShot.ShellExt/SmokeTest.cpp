// Built as a disposable WinShot.exe next to the test DLL. Invoke must launch
// this stub with exactly the selected paths, never the user's installed editor.
#include <windows.h>
#include <shlobj.h>
#include <wrl.h>
#include <string>
#include <cstdio>

using Microsoft::WRL::ComPtr;
#define CHECK(expr) if (!(expr)) { fwprintf(stderr, L"Smoke test failed at line %d\n", __LINE__); return 1; }

int wmain(int argc, wchar_t** argv)
{
    wchar_t directory[32768];
    CHECK(GetCurrentDirectoryW(32768, directory));
    const auto first = std::wstring(directory) + L"\\Package\\Logo.png";
    const auto second = std::wstring(directory) + L"\\Package\\Square44.png";
    constexpr auto signal = L"WINSHOT_SHELL_TEST_EVENT";
    if (argc > 1)
    {
        CHECK(argc == 4 && !wcscmp(argv[1], L"--open") && first == argv[2] && second == argv[3]);
        wchar_t name[128];
        CHECK(GetEnvironmentVariableW(signal, name, 128));
        HANDLE done = OpenEventW(EVENT_MODIFY_STATE, FALSE, name);
        CHECK(done && SetEvent(done));
        CloseHandle(done);
        return 0;
    }
    CHECK(SUCCEEDED(CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED)));
    const auto name = L"Local\\WinShotSmoke" + std::to_wstring(GetCurrentProcessId());
    HANDLE done = CreateEventW(nullptr, FALSE, FALSE, name.c_str());
    CHECK(done && SetEnvironmentVariableW(signal, name.c_str()));
    HMODULE dll = LoadLibraryW((std::wstring(directory) + L"\\WinShot.ShellExt.dll").c_str());
    CHECK(dll);
    auto factory = reinterpret_cast<decltype(&DllGetClassObject)>(GetProcAddress(dll, "DllGetClassObject"));
    auto unload = reinterpret_cast<decltype(&DllCanUnloadNow)>(GetProcAddress(dll, "DllCanUnloadNow"));
    CHECK(factory && unload);
    CLSID id{};
    CHECK(SUCCEEDED(CLSIDFromString(L"{E38BB6D6-2522-4C30-9024-19CFF753D11F}", &id)));
    {
        ComPtr<IClassFactory> creator;
        CHECK(SUCCEEDED(factory(id, IID_PPV_ARGS(&creator))));
        ComPtr<IExplorerCommand> command;
        CHECK(SUCCEEDED(creator->CreateInstance(nullptr, IID_PPV_ARGS(&command))));
        CHECK(unload() == S_FALSE);
        PWSTR title = nullptr;
        CHECK(SUCCEEDED(command->GetTitle(nullptr, &title)) && !wcscmp(title, L"Edit with WinShot"));
        CoTaskMemFree(title);
        PWSTR icon = nullptr;
        CHECK(SUCCEEDED(command->GetIcon(nullptr, &icon)) && wcsstr(icon, L"WinShot.exe"));
        CoTaskMemFree(icon);
        PIDLIST_ABSOLUTE paths[3]{};
        CHECK(SUCCEEDED(SHParseDisplayName(first.c_str(), nullptr, &paths[0], 0, nullptr)));
        CHECK(SUCCEEDED(SHParseDisplayName(second.c_str(), nullptr, &paths[1], 0, nullptr)));
        CHECK(SUCCEEDED(SHParseDisplayName((std::wstring(directory) + L"\\WinShot.exe").c_str(), nullptr, &paths[2], 0, nullptr)));
        ComPtr<IShellItemArray> valid, mixed;
        PCIDLIST_ABSOLUTE selection[] = { paths[0], paths[1], paths[2] };
        CHECK(SUCCEEDED(SHCreateShellItemArrayFromIDLists(2, selection, &valid)));
        CHECK(SUCCEEDED(SHCreateShellItemArrayFromIDLists(3, selection, &mixed)));
        for (auto path : paths) CoTaskMemFree(path);
        EXPCMDSTATE state{};
        CHECK(SUCCEEDED(command->GetState(mixed.Get(), FALSE, &state)) && state == ECS_HIDDEN);
        CHECK(SUCCEEDED(command->GetState(valid.Get(), FALSE, &state)) && state == ECS_ENABLED);
        CHECK(SUCCEEDED(command->Invoke(valid.Get(), nullptr)));
        CHECK(WaitForSingleObject(done, 10000) == WAIT_OBJECT_0);
    }
    CHECK(unload() == S_OK);
    CloseHandle(done);
    FreeLibrary(dll);
    CoUninitialize();
    puts("Explorer COM activation, menu state and multi-file launch passed.");
}
