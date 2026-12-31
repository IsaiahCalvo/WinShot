#include "native.hpp"
#include "graphics.hpp"
#include "recorder_camera.hpp"
#include <roapi.h>
#include <cwchar>
#include <cstdlib>

namespace ws {
double Milliseconds(Clock start) {
    LARGE_INTEGER frequency{};
    QueryPerformanceFrequency(&frequency);
    return (Now().QuadPart - start.QuadPart) * 1000.0 / frequency.QuadPart;
}
void Check(HRESULT hr) { if (FAILED(hr)) throw hr; }
}
int WINAPI wWinMain(HINSTANCE, HINSTANCE, PWSTR, int) {
    const auto entry = ws::Now();

    const int argc = __argc;
    const auto argv = __wargv;
    int code = 1;
    try {
        if (argc==5 && wcscmp(argv[1],L"--self-test-clipboard")==0)
            return ws::TestCaptureClipboard(argv[2],argv[3],unsigned(_wtoi(argv[4])));
        const bool test = argc == 4 && wcscmp(argv[1], L"--self-test") == 0;
        const bool webcam = argc == 2 && wcscmp(argv[1], L"--probe-webcam") == 0;
        const bool edit = argc == 3 && wcscmp(argv[1], L"--edit") == 0;
        const bool settingsProof = argc == 3 && wcscmp(argv[1], L"--settings-proof") == 0;
        const bool visual = argc == 3 && (settingsProof || wcscmp(argv[1], L"--visual-proof") == 0);
        const auto editUri = argc == 2 ? ws::ParseEditUri(argv[1]) : std::wstring{};
        const bool parity = argc==3 && wcscmp(argv[1],L"--parity-proof")==0;
        if (test || webcam || visual || parity || edit || !editUri.empty()) {
            SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
            if (SUCCEEDED(RoInitialize(RO_INIT_MULTITHREADED))) {
                struct Apartment { ~Apartment() { ws::DrainScreenshotJobs(true); ws::ReleaseUiGraphics(); RoUninitialize(); } } apartment;
                if (test) code = ws::SelfTest(argv[2], argv[3]);
                else if (webcam) code = ws::ProbeCamera();
                else if (parity) { ws::RenderParityProof(argv[2]); code=0; }
                else if (visual) { ws::RenderVisualProof(argv[2],settingsProof); code = 0; }
                else code = ws::RunFileEditor(edit ? argv[2] : editUri.c_str());
            }
        } else if (argc == 3 && wcscmp(argv[1], L"--probe-start") == 0) {
            code = ws::RunTray({}, argv[2], true, entry);
        } else if (argc == 4 && wcscmp(argv[1], L"--probe-forward") == 0) {
            code = ws::RunTray(ws::ParseCaptureCommand(argv[3]), argv[2], true);
        } else {
            auto action = ws::ParseCaptureCommand(argc < 2 ? L"" :
                (argc == 3 && wcscmp(argv[1], L"--action") == 0 ? argv[2] : argv[1]));
            code = ws::RunTray(action, nullptr, false);
        }
    } catch (...) {}
    return code;
}
