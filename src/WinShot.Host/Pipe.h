#pragma once
#include "Settings.h"
#include <sddl.h>
#include <aclapi.h>
#include <array>
#include <memory>

// A single overlapped listener shares the tray's message pump. No idle reader
// thread. Each connection commits one UTF-8 line, like CommandServer.
class HostPipe {
    HANDLE pipe = INVALID_HANDLE_VALUE;
    OVERLAPPED io{};
    bool connecting = false;
    static constexpr size_t MaxLineBytes = 131072;
    std::array<char, 4096> chunk;
    std::string line;

    bool arm(bool connect) {
        connecting = connect;
        ResetEvent(io.hEvent);
        BOOL ok = connect ? ConnectNamedPipe(pipe, &io) :
            ReadFile(pipe, chunk.data(), static_cast<DWORD>(chunk.size()), nullptr, &io);
        if (ok || (connect && GetLastError() == ERROR_PIPE_CONNECTED)) {
            SetEvent(io.hEvent);
            return true;
        }
        return GetLastError() == ERROR_IO_PENDING;
    }
    void reset() {
        std::string{}.swap(line);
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
            1, 0, static_cast<DWORD>(chunk.size()), 100, &sa);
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
                std::string_view bytes(chunk.data(), got);
                auto end = bytes.find('\n');
                auto segment = bytes.substr(0, end);
                if (line.size() + segment.size() < MaxLineBytes && segment.find('\0') == segment.npos) {
                    line.append(segment);
                    if (end == bytes.npos && arm(false)) return result;
                    if (end != bytes.npos) {
                        if (!line.empty() && line.back() == '\r') line.pop_back();
                        result = settings::decode(line);
                    }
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

inline std::string encodeLine(const std::wstring& command, bool acknowledge = false) {
    if (command.empty() || command.find_first_of(L"\r\n") != command.npos) return {};
    size_t prefix = acknowledge ? 1 : 0;
    std::string line(prefix + command.size() * 4 + 1, '\0');
    int n = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, command.data(),
        static_cast<int>(command.size()), line.data() + prefix,
        static_cast<int>(line.size() - prefix), nullptr, nullptr);
    if (!n) return {};
    if (acknowledge) line[0] = '\1';
    line.resize(prefix + n + 1);
    line.back() = '\n';
    return line;
}

inline HANDLE openCommandPipe(const std::wstring& pipe, const std::wstring& command, DWORD access, DWORD flags) {
    HANDLE h = CreateFileW(pipe.c_str(), access | READ_CONTROL, 0, nullptr, OPEN_EXISTING,
        flags | SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION, nullptr);
    if (h == INVALID_HANDLE_VALUE) return h;
    if (!pipeOwnedByCurrentUser(h)) {
        CloseHandle(h);
        SetLastError(ERROR_ACCESS_DENIED);
        return INVALID_HANDLE_VALUE;
    }
    ULONG pid{};
    if (command.find(L"edit:") == 0 && GetNamedPipeServerProcessId(h, &pid)) AllowSetForegroundWindow(pid);
    return h;
}

inline bool sendLine(const std::wstring& pipe, const std::wstring& command) {
    auto line = encodeLine(command);
    if (line.empty()) return false;
    HANDLE h = openCommandPipe(pipe, command, GENERIC_WRITE, 0);
    if (h == INVALID_HANDLE_VALUE) return false;
    DWORD written = 0;
    bool ok = WriteFile(h, line.data(), static_cast<DWORD>(line.size()), &written, nullptr) && written == line.size();
    CloseHandle(h);
    return ok;
}

// The worker acknowledges admission before running a command. The host keeps a
// single request in flight and waits through its regular message pump.
class WorkerDelivery {
    // Keep the OVERLAPPED and both buffers alive through cancellation. Never
    // wait on the tray thread for the driver to complete a cancelled request.
    struct Transfer {
        HANDLE pipe = INVALID_HANDLE_VALUE;
        OVERLAPPED io{};
        std::string line;
        char reply{};
        bool reading = false;
        PTP_WAIT cleanup{};

        static void CALLBACK release(PTP_CALLBACK_INSTANCE, void* context, PTP_WAIT, TP_WAIT_RESULT) {
            delete static_cast<Transfer*>(context);
        }
        ~Transfer() {
            if (cleanup) CloseThreadpoolWait(cleanup);
            if (pipe != INVALID_HANDLE_VALUE) CloseHandle(pipe);
            if (io.hEvent) CloseHandle(io.hEvent);
        }
    };
    std::unique_ptr<Transfer> current;
public:
    enum class Result { Pending, Accepted, Rejected };
    bool active() const { return current != nullptr; }
    HANDLE event() const { return current->io.hEvent; }

    DWORD start(const std::wstring& path, const std::wstring& command, const std::wstring& header) {
        auto t = std::make_unique<Transfer>();
        t->pipe = openCommandPipe(path, command, GENERIC_READ | GENERIC_WRITE, FILE_FLAG_OVERLAPPED);
        if (t->pipe == INVALID_HANDLE_VALUE) return GetLastError();
        t->io.hEvent = CreateEventW(nullptr, TRUE, FALSE, nullptr);
        t->cleanup = CreateThreadpoolWait(Transfer::release, t.get(), nullptr);
        t->line = encodeLine(header + command, true);
        if (!t->io.hEvent || !t->cleanup || t->line.empty()) return ERROR_PIPE_BUSY;
        if (!WriteFile(t->pipe, t->line.data(), static_cast<DWORD>(t->line.size()), nullptr, &t->io) &&
            GetLastError() != ERROR_IO_PENDING) return ERROR_PIPE_BUSY;
        current = std::move(t);
        return ERROR_SUCCESS;
    }

    Result poll() {
        auto& t = *current;
        DWORD count = 0;
        if (GetOverlappedResult(t.pipe, &t.io, &count, FALSE)) {
            if (!t.reading && count == t.line.size()) {
                t.reading = true;
                ResetEvent(t.io.hEvent);
                if (ReadFile(t.pipe, &t.reply, 1, nullptr, &t.io) || GetLastError() == ERROR_IO_PENDING)
                    return Result::Pending;
            } else if (t.reading && count == 1 && t.reply == 1) {
                current.reset();
                return Result::Accepted;
            }
        }
        current.reset();
        return Result::Rejected;
    }

    void cancel() {
        if (!current) return;
        auto t = current.release();
        CancelIoEx(t->pipe, &t->io);
        if (WaitForSingleObject(t->io.hEvent, 0) == WAIT_OBJECT_0) delete t;
        else SetThreadpoolWait(t->cleanup, t->io.hEvent, nullptr);
    }
    ~WorkerDelivery() { cancel(); }
};
