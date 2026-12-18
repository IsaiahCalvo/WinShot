#pragma once
#include "Settings.h"
#include <sddl.h>
#include <aclapi.h>

// A single overlapped listener shares the tray's message pump. No idle reader
// thread. Each connection commits one UTF-8 line, like CommandServer.
class HostPipe {
    HANDLE pipe = INVALID_HANDLE_VALUE;
    OVERLAPPED io{};
    bool connecting = false;
    std::string buffer = std::string(131072, '\0');
    DWORD used = 0;

    bool arm(bool connect) {
        connecting = connect;
        ResetEvent(io.hEvent);
        if (connect) used = 0;
        BOOL ok = connect ? ConnectNamedPipe(pipe, &io) :
            ReadFile(pipe, buffer.data() + used, static_cast<DWORD>(buffer.size()) - used, nullptr, &io);
        if (ok || (connect && GetLastError() == ERROR_PIPE_CONNECTED)) {
            SetEvent(io.hEvent);
            return true;
        }
        return GetLastError() == ERROR_IO_PENDING;
    }
    void reset() {
        DisconnectNamedPipe(pipe);
        arm(true);
    }
public:
    HANDLE event() const { return io.hEvent; }
    bool start(const std::wstring& path) {
        io.hEvent = CreateEventW(nullptr, TRUE, FALSE, nullptr);
        if (!io.hEvent) return false;
        PSECURITY_DESCRIPTOR sd{};
        // Owner rights only. Never accept remote commands.
        if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(
            L"D:P(A;;GA;;;OW)", SDDL_REVISION_1, &sd, nullptr)) return false;
        SECURITY_ATTRIBUTES sa{ sizeof(sa), sd, FALSE };
        pipe = CreateNamedPipeW(path.c_str(), PIPE_ACCESS_INBOUND | FILE_FLAG_OVERLAPPED |
            FILE_FLAG_FIRST_PIPE_INSTANCE, PIPE_TYPE_BYTE | PIPE_REJECT_REMOTE_CLIENTS,
            1, 0, static_cast<DWORD>(buffer.size()), 100, &sa);
        LocalFree(sd);
        return pipe != INVALID_HANDLE_VALUE && arm(true);
    }
    std::wstring poll(HWND window, UINT_PTR timer) {
        std::wstring result;
        if (connecting) {
            SetTimer(window, timer, 2000, nullptr);
            if (arm(false)) return result;
        } else {
            DWORD got = 0;
            if (GetOverlappedResult(pipe, &io, &got, FALSE) && got) {
                used += got;
                auto line = std::string_view(buffer.data(), used);
                auto end = line.find('\n');
                if (end == line.npos && used < buffer.size() && arm(false)) return result;
                if (end != line.npos && line.find('\0') >= end) {
                    if (end && line[end - 1] == '\r') --end;
                    result = settings::decode(line.substr(0, end));
                }
            }
        }
        KillTimer(window, timer);
        reset();
        return result;
    }
    void timeout() {
        if (!connecting) {
            cancel();
            reset();
        }
    }
    void cancel() {
        DWORD count;
        CancelIoEx(pipe, &io);
        GetOverlappedResult(pipe, &io, &count, TRUE);
    }
    ~HostPipe() {
        if (pipe != INVALID_HANDLE_VALUE) {
            cancel();
            CloseHandle(pipe);
        }
        if (io.hEvent) CloseHandle(io.hEvent);
    }
};

// Check the connected object itself before granting foreground access or sending a path.
inline bool pipeOwnedByCurrentUser(HANDLE pipe) {
    PSID owner = nullptr;
    PSECURITY_DESCRIPTOR descriptor = nullptr;
    if (GetSecurityInfo(pipe, SE_KERNEL_OBJECT, OWNER_SECURITY_INFORMATION,
        &owner, nullptr, nullptr, nullptr, &descriptor) != ERROR_SUCCESS) return false;

    bool matches = false;
    HANDLE token{};
    if (owner && IsValidSid(owner) && OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token)) {
        alignas(TOKEN_USER) BYTE user[sizeof(TOKEN_USER) + SECURITY_MAX_SID_SIZE]{};
        DWORD size{};
        if (GetTokenInformation(token, TokenUser, user, sizeof(user), &size))
            matches = EqualSid(owner, reinterpret_cast<TOKEN_USER*>(user)->User.Sid) != FALSE;
        CloseHandle(token);
    }
    LocalFree(descriptor);
    return matches;
}

inline bool sendLine(const std::wstring& pipe, const std::wstring& command) {
    if (command.empty() || command.find_first_of(L"\r\n") != command.npos) return false;
    HANDLE h = CreateFileW(pipe.c_str(), GENERIC_WRITE | READ_CONTROL, 0, nullptr, OPEN_EXISTING,
        SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION, nullptr);
    if (h == INVALID_HANDLE_VALUE) return false;
    if (!pipeOwnedByCurrentUser(h)) {
        CloseHandle(h);
        return false;
    }
    ULONG pid{};
    if (command.find(L"edit:") == 0 && GetNamedPipeServerProcessId(h, &pid)) AllowSetForegroundWindow(pid);
    std::string line(command.size() * 4 + 1, '\0');
    int n = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, command.data(),
        static_cast<int>(command.size()), line.data(), static_cast<int>(line.size()), nullptr, nullptr);
    line[n] = '\n';
    DWORD written = 0;
    bool ok = n && WriteFile(h, line.data(), n + 1, &written, nullptr) && written == static_cast<DWORD>(n + 1);
    CloseHandle(h);
    return ok;
}
