using System.Runtime.InteropServices;

namespace WinShot.Capture;

/// <summary>Routes the picker gesture without moving focus away from the desktop being sampled.</summary>
internal sealed class LivePickerInput : IDisposable
{
    internal const int Move = 0x8001;
    internal const int Confirm = 0x8002;
    internal const int Cancel = 0x8003;
    internal const int ToggleZoom = 0x8004;
    internal const int ConfirmCmyk = 0x8005;

    private readonly IntPtr _window;
    private readonly Hook _mouseHook;
    private readonly Hook _keyboardHook;
    private readonly IntPtr _mouse;
    private readonly IntPtr _keyboard;
    private int _pressedButton;
    private bool _altPressed;
    private bool _moveQueued;

    internal LivePickerInput(IntPtr window)
    {
        _window = window;
        _mouseHook = MouseInput;
        _keyboardHook = KeyboardInput;
        var module = GetModuleHandleW(null);
        _mouse = SetWindowsHookExW(14, _mouseHook, module, 0); // WH_MOUSE_LL
        if (_mouse != IntPtr.Zero)
            _keyboard = SetWindowsHookExW(13, _keyboardHook, module, 0); // WH_KEYBOARD_LL
    }

    internal bool Attached => _mouse != IntPtr.Zero && _keyboard != IntPtr.Zero;
    internal void MoveHandled() => _moveQueued = false;

    private IntPtr MouseInput(int code, IntPtr message, IntPtr data)
    {
        if (code >= 0)
        {
            switch (message.ToInt32())
            {
                case 0x0200: // WM_MOUSEMOVE
                    if (!_moveQueued)
                        _moveQueued = PostMessageW(_window, Move, IntPtr.Zero, IntPtr.Zero);
                    break;
                case 0x0201: // WM_LBUTTONDOWN
                case 0x0204: // WM_RBUTTONDOWN
                    _pressedButton = message.ToInt32();
                    return new IntPtr(1);
                case 0x0202: // WM_LBUTTONUP
                case 0x0205: // WM_RBUTTONUP
                    if (_pressedButton + 1 == message.ToInt32())
                    {
                        int action = _pressedButton == 0x0201 ? Confirm : Cancel;
                        _pressedButton = 0;
                        var point = Marshal.ReadInt64(data);
                        PostMessageW(_window, action, new IntPtr(point), IntPtr.Zero);
                        return new IntPtr(1);
                    }
                    break;
                case 0x020A: // WM_MOUSEWHEEL
                case 0x020E: // WM_MOUSEHWHEEL
                    return new IntPtr(1);
            }
        }
        return CallNextHookEx(IntPtr.Zero, code, message, data);
    }

    private IntPtr KeyboardInput(int code, IntPtr message, IntPtr data)
    {
        if (code >= 0)
        {
            bool down = message.ToInt32() is 0x0100 or 0x0104; // WM_[SYS]KEYDOWN
            switch (Marshal.ReadInt32(data))
            {
                case 0x12: // VK_MENU
                case 0xA4: // VK_LMENU
                case 0xA5: // VK_RMENU
                    if (down)
                    {
                        _altPressed = true;
                        return new IntPtr(1);
                    }
                    // The Alt used to start the picker was pressed before the hook
                    // was attached. Its release belongs to the foreground app.
                    if (_altPressed)
                    {
                        _altPressed = false;
                        PostMessageW(_window, ToggleZoom, IntPtr.Zero, IntPtr.Zero);
                        return new IntPtr(1);
                    }
                    break;
                case 0x1B: // VK_ESCAPE
                case 0x0D: // VK_RETURN
                    if (down)
                        PostMessageW(_window, Marshal.ReadInt32(data) == 0x1B ? Cancel : Confirm,
                            IntPtr.Zero, new IntPtr(1));
                    return new IntPtr(1);
                case 0x43 when down && !_altPressed && IsDown(0x11) && IsDown(0x10): // Ctrl+Shift+C
                    PostMessageW(_window, ConfirmCmyk, IntPtr.Zero, new IntPtr(1));
                    return new IntPtr(1);
            }
        }
        return CallNextHookEx(IntPtr.Zero, code, message, data);
    }

    public void Dispose()
    {
        if (_keyboard != IntPtr.Zero) UnhookWindowsHookEx(_keyboard);
        if (_mouse != IntPtr.Zero) UnhookWindowsHookEx(_mouse);
    }

    private delegate IntPtr Hook(int code, IntPtr message, IntPtr data);
    private static bool IsDown(int key) => GetAsyncKeyState(key) < 0;
    [DllImport("user32.dll")] private static extern short GetAsyncKeyState(int key);
    [DllImport("user32.dll")] private static extern IntPtr SetWindowsHookExW(int id, Hook hook, IntPtr module, uint thread);
    [DllImport("user32.dll")] private static extern bool UnhookWindowsHookEx(IntPtr hook);
    [DllImport("user32.dll")] private static extern IntPtr CallNextHookEx(IntPtr hook, int code, IntPtr message, IntPtr data);
    [DllImport("user32.dll")] private static extern bool PostMessageW(IntPtr window, int message, IntPtr wParam, IntPtr lParam);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] private static extern IntPtr GetModuleHandleW(string? moduleName);
}
