#pragma once
#include <windows.h>
#include <bcrypt.h>
#include <sddl.h>
#include <algorithm>
#include <string>
#pragma comment(lib, "bcrypt.lib")
#pragma comment(lib, "gdi32.lib")

// A request owns the section until the worker opens it and commits admission.
// The DIB writes directly into the section. No clipboard, file or second blit.
struct WorkerRequest {
    std::wstring command, header;
    HANDLE section{};
    ULONGLONG deadline;
    unsigned attempts{};

    WorkerRequest(const std::wstring& cmd, DWORD budget) : command(cmd), deadline(GetTickCount64()+budget) {
        DWORD id[4]{};
        if (BCryptGenRandom(nullptr,reinterpret_cast<PUCHAR>(id),sizeof(id),BCRYPT_USE_SYSTEM_PREFERRED_RNG)==0) {
            wchar_t token[39]{};
            swprintf_s(token,L"{%08X-%04X-%04X-%04X-%04X%08X}",id[0],id[1]>>16,id[1]&65535,id[2]>>16,id[2]&65535,id[3]);
            header = std::wstring(token) + L"|";
        }
    }
    WorkerRequest(const WorkerRequest&) = delete;
    ~WorkerRequest() { if (section) CloseHandle(section); }

    bool freeze(bool synthetic) {
        if (header.empty()) return false;
        const int x = GetSystemMetrics(SM_XVIRTUALSCREEN), y = GetSystemMetrics(SM_YVIRTUALSCREEN);
        const int w = GetSystemMetrics(SM_CXVIRTUALSCREEN), h = GetSystemMetrics(SM_CYVIRTUALSCREEN);
        const auto bytes = 4ull*w*h;
        if (w<=0 || h<=0 || bytes>512ull*1024*1024) return false;
        PSECURITY_DESCRIPTOR sd{};
        if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(
            L"D:P(A;;GA;;;OW)",SDDL_REVISION_1,&sd,nullptr)) return false;
        SECURITY_ATTRIBUTES sa{sizeof(sa),sd,FALSE};
        auto name = L"Local\\WinShot.Freeze." + header.substr(0,38);
        section = CreateFileMappingW(INVALID_HANDLE_VALUE,&sa,PAGE_READWRITE,0,static_cast<DWORD>(bytes),name.c_str());
        const auto error = GetLastError();
        LocalFree(sd);
        if (!section || error==ERROR_ALREADY_EXISTS) return false;
        BITMAPINFO info{};
        info.bmiHeader = {sizeof(BITMAPINFOHEADER),w,-h,1,32,BI_RGB};
        HDC screen = GetDC(nullptr);
        HDC memory = screen ? CreateCompatibleDC(screen) : nullptr;
        void* bits{};
        HBITMAP bitmap = memory ? CreateDIBSection(memory,&info,DIB_RGB_COLORS,&bits,section,0) : nullptr;
        auto old = bitmap ? SelectObject(memory,bitmap) : nullptr;
        bool ok = false;
        if (old) {
            if (synthetic) {
                std::fill_n(static_cast<DWORD*>(bits),static_cast<size_t>(w)*h,0xff204060u);
                ok = true;
            } else ok = BitBlt(memory,0,0,w,h,screen,x,y,SRCCOPY|CAPTUREBLT) && GdiFlush();
            SelectObject(memory,old);
        }
        if (bitmap) DeleteObject(bitmap);
        if (memory) DeleteDC(memory);
        if (screen) ReleaseDC(nullptr,screen);
        if (ok) header += std::to_wstring(x)+L","+std::to_wstring(y)+L","+std::to_wstring(w)+L","+std::to_wstring(h);
        return ok;
    }
};
