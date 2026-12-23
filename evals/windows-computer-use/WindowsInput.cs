using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Forms;

public sealed class FileDropProbe
{
    public int Entered { get; private set; }
    public string[] Paths { get; private set; }
    public void Reset() { Entered=0; Paths=null; }
    public FileDropProbe(Form target) {
        target.AllowDrop=true;
        target.DragEnter+=(sender,e) => {
            Entered++;
            if (e.Data.GetDataPresent(DataFormats.FileDrop)) e.Effect=DragDropEffects.Copy;
        };
        target.DragDrop+=(sender,e) => { Paths=e.Data.GetData(DataFormats.FileDrop) as string[]; };
    }
}

// Every row has a stable, unique color, including across stitched seams.
public sealed class ScrollFixture : Panel {
    public int Offset, Limit=540, Rate=60, Wheels, MaxTicks;
    public ScrollFixture() { DoubleBuffered=true; }
    public static Color Row(int y) {
        return Color.FromArgb((y*73)%256,(y*151)%256,20+y/8);
    }
    protected override void OnPaint(PaintEventArgs e) {
        using (var pen=new Pen(Color.Black))
            for (int y=0;y<Height;y++) {
                pen.Color=Row(y+Offset);
                e.Graphics.DrawLine(pen,0,y,Width-1,y);
            }
    }
    protected override void WndProc(ref Message m) {
        if (m.Msg==0x20A) {
            int ticks=-(short)(m.WParam.ToInt64()>>16)/120;
            Wheels++;
            MaxTicks=Math.Max(MaxTicks,ticks);
            Offset=Math.Max(0,Math.Min(Limit,Offset+ticks*Rate));
            Refresh();
            return;
        }
        base.WndProc(ref m);
    }
    public static void Verify(Bitmap image,int height) {
        if (image.Width!=360 || image.Height!=height)
            throw new Exception("Unexpected scroll size "+image.Size+", expected 360 x "+height);
        for (int y=0;y<height;y++)
            foreach (int x in new int[]{0,179,359}) {
                Color p=image.GetPixel(x,y), expected=Row(y);
                if (Math.Abs(p.R-expected.R)>2 || Math.Abs(p.G-expected.G)>2 || Math.Abs(p.B-expected.B)>2)
                    throw new Exception("Mismatched row "+y+" at "+x+": "+p+" expected "+expected);
            }
    }
}

public static class WindowsInput
{
    [StructLayout(LayoutKind.Sequential)] struct Rect { public int left, top, right, bottom; }
    [StructLayout(LayoutKind.Sequential)] struct Mouse { public int x, y, data, flags, time; public IntPtr extra; }
    [StructLayout(LayoutKind.Sequential)] struct Key { public ushort vk, scan; public uint flags, time; public IntPtr extra; }
    [StructLayout(LayoutKind.Explicit)] struct Payload {
        [FieldOffset(0)] public Mouse mouse;
        [FieldOffset(0)] public Key key;
    }
    [StructLayout(LayoutKind.Sequential)] struct Input { public uint type; public Payload payload; }
    [StructLayout(LayoutKind.Sequential)] struct TrayIcon { public int size; public IntPtr hwnd; public uint id; public Guid guid; }
    delegate bool EnumProc(IntPtr hwnd, IntPtr state);
    [DllImport("user32")] static extern bool EnumWindows(EnumProc call, IntPtr state);
    [DllImport("user32")] static extern bool EnumChildWindows(IntPtr hwnd, EnumProc call, IntPtr state);
    [DllImport("user32")] static extern bool GetWindowRect(IntPtr hwnd, out Rect rect);
    [DllImport("user32")] static extern bool GetClientRect(IntPtr hwnd, out Rect rect);
    [DllImport("user32")] static extern bool ClientToScreen(IntPtr hwnd, ref Point point);
    [DllImport("user32")] static extern int GetSystemMetrics(int index);
    [DllImport("user32")] public static extern bool IsWindowVisible(IntPtr hwnd);
    [DllImport("user32")] public static extern bool ShowWindow(IntPtr hwnd,int show);
    [DllImport("user32",CharSet=CharSet.Unicode)] static extern IntPtr FindWindowEx(IntPtr parent,IntPtr after,string cls,string title);
    public static IntPtr DesktopIcons() {
        IntPtr icons=IntPtr.Zero;
        EnumWindows((h,_) => {
            if (Class(h)!="Progman" && Class(h)!="WorkerW") return true;
            IntPtr view=FindWindowEx(h,IntPtr.Zero,"SHELLDLL_DefView",null);
            if (view!=IntPtr.Zero) icons=FindWindowEx(view,IntPtr.Zero,"SysListView32",null);
            return icons==IntPtr.Zero;
        },IntPtr.Zero);
        return icons;
    }
    [DllImport("user32")] static extern IntPtr WindowFromPoint(Point point);
    [DllImport("user32")] static extern IntPtr GetAncestor(IntPtr hwnd,uint flags);
    [DllImport("user32")] static extern uint GetWindowThreadProcessId(IntPtr hwnd, out int pid);
    [DllImport("user32", CharSet=CharSet.Unicode)] static extern int GetWindowText(IntPtr hwnd, StringBuilder text, int size);
    [DllImport("user32", CharSet=CharSet.Unicode)] static extern int GetClassName(IntPtr hwnd, StringBuilder text, int size);
    [DllImport("user32")] public static extern uint GetClipboardSequenceNumber();
    [DllImport("user32")] public static extern bool RegisterHotKey(IntPtr hwnd,int id,uint modifiers,uint key);
    [DllImport("user32")] public static extern bool UnregisterHotKey(IntPtr hwnd,int id);
    [DllImport("user32", SetLastError=true)] static extern IntPtr OpenInputDesktop(uint flags,bool inherit,uint access);
    [DllImport("user32", CharSet=CharSet.Unicode, SetLastError=true)] static extern IntPtr CreateDesktop(string name,IntPtr device,IntPtr mode,uint flags,uint access,IntPtr security);
    [DllImport("user32", SetLastError=true)] static extern bool SwitchDesktop(IntPtr desktop);
    [DllImport("user32")] static extern bool CloseDesktop(IntPtr desktop);
    // Makes Windows deny screen access for a moment. The caller must call RestoreDesktop in a finally block.
    public static IntPtr[] BlockDesktop() {
        var original=OpenInputDesktop(0,false,0x0100);
        var blocked=CreateDesktop("WinShotEvalBlocked",IntPtr.Zero,IntPtr.Zero,0,0x10000000,IntPtr.Zero);
        if (original==IntPtr.Zero || blocked==IntPtr.Zero || !SwitchDesktop(blocked)) {
            if (blocked!=IntPtr.Zero) CloseDesktop(blocked);
            if (original!=IntPtr.Zero) CloseDesktop(original);
            throw new InvalidOperationException("Could not switch to a temporary desktop.");
        }
        return new[]{original,blocked};
    }
    public static void RestoreDesktop(IntPtr[] desktops) {
        var restored=SwitchDesktop(desktops[0]);
        CloseDesktop(desktops[1]);
        CloseDesktop(desktops[0]);
        if (!restored) throw new InvalidOperationException("Could not switch back to the original desktop.");
    }
    [DllImport("user32", SetLastError=true)] static extern uint SendInput(uint count, Input[] input, int size);
    [DllImport("user32")] static extern IntPtr SendMessageTimeout(IntPtr hwnd,uint msg,IntPtr wp,IntPtr lp,uint flags,uint ms,out IntPtr result);
    [DllImport("user32", CharSet=CharSet.Unicode, EntryPoint="SendMessageTimeoutW", ExactSpelling=true)]
    static extern IntPtr SendListText(IntPtr hwnd,uint msg,IntPtr index,StringBuilder text,uint flags,uint ms,out IntPtr result);
    [DllImport("user32")] static extern int GetMenuItemCount(IntPtr menu);
    [DllImport("user32")] static extern uint GetMenuState(IntPtr menu, uint item, uint flags);
    [DllImport("user32", CharSet=CharSet.Unicode)] static extern int GetMenuString(IntPtr menu,uint item,StringBuilder text,int size,uint flags);
    [DllImport("user32")] static extern bool GetMenuItemRect(IntPtr hwnd,IntPtr menu,uint item,out Rect rect);
    [DllImport("user32")] public static extern bool SetProcessDpiAwarenessContext(IntPtr value);
    [DllImport("user32")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32")] public static extern bool SetForegroundWindow(IntPtr hwnd);
    [DllImport("user32")] public static extern bool AllowSetForegroundWindow(int processId);
    [DllImport("user32")] public static extern bool IsWindow(IntPtr hwnd);
    [DllImport("user32")] public static extern IntPtr GetDlgItem(IntPtr dialog, int id);
    [DllImport("user32")] public static extern IntPtr GetWindow(IntPtr hwnd, uint command);
    [DllImport("user32")] public static extern uint GetDpiForWindow(IntPtr hwnd);
    [DllImport("user32")] public static extern uint GetDoubleClickTime();
    [DllImport("user32")] public static extern bool GetLayeredWindowAttributes(IntPtr hwnd,out int color,out byte alpha,out int flags);
    [DllImport("user32")] static extern bool PostMessage(IntPtr hwnd,uint msg,IntPtr wp,IntPtr lp);
    [DllImport("shell32")] static extern int Shell_NotifyIconGetRect(ref TrayIcon icon,out Rect rect);
    [DllImport("user32")] static extern IntPtr FindWindow(string cls,string title);
    [DllImport("dwmapi")] static extern int DwmGetWindowAttribute(IntPtr hwnd,int attribute,out int value,int size);

    [DllImport("user32", CharSet=CharSet.Unicode)] public static extern IntPtr GetProp(IntPtr hwnd,string name);
    public static void Close(IntPtr hwnd) { PostMessage(hwnd,0x10,IntPtr.Zero,IntPtr.Zero); }
    public static bool IsWindowAt(IntPtr hwnd,int x,int y) {
        return GetAncestor(WindowFromPoint(new Point(x,y)),2)==hwnd; // GA_ROOT
    }
    public static int ListBoxCount(IntPtr hwnd) {
        IntPtr result;
        return SendMessageTimeout(hwnd,0x18B,IntPtr.Zero,IntPtr.Zero,2,500,out result)!=IntPtr.Zero ?
            result.ToInt32() : 0; // LB_GETCOUNT
    }
    public static string[] ListBoxItems(IntPtr hwnd) {
        int count=ListBoxCount(hwnd);
        var items=new string[count];
        for (int i=0;i<count;i++) {
            IntPtr length;
            if (SendMessageTimeout(hwnd,0x18A,new IntPtr(i),IntPtr.Zero,2,500,out length)==IntPtr.Zero || length.ToInt32()<0)
                throw new InvalidOperationException("Could not read the registered-app list item length.");
            var text=new StringBuilder(length.ToInt32()+1);
            IntPtr copied;
            if (SendListText(hwnd,0x189,new IntPtr(i),text,2,500,out copied)==IntPtr.Zero || copied.ToInt32()<0)
                throw new InvalidOperationException("Could not read the registered-app list item.");
            items[i]=text.ToString();
        }
        return items;
    }
    public static int ProcessId(IntPtr hwnd) { int id; GetWindowThreadProcessId(hwnd,out id); return id; }
    public static IntPtr NativeHost() { return FindWindow("WinShotX.Native.Host",null); }
    public static bool PostTrayContextCallback(IntPtr host) {
        return PostMessage(host,0x8001,new IntPtr(1),new IntPtr(0x205));
    }
    public static IntPtr ShellTaskbar() { return FindWindow("Shell_TrayWnd",null); }
    public static bool IsPresented(IntPtr hwnd) {
        int cloaked;
        return IsWindowVisible(hwnd) &&
            (DwmGetWindowAttribute(hwnd,14,out cloaked,sizeof(int))!=0 || cloaked==0); // DWMWA_CLOAKED
    }
    public static Rectangle TrayBounds(IntPtr host) {
        var icon=new TrayIcon { size=Marshal.SizeOf(typeof(TrayIcon)),hwnd=host,id=1 };
        Rect r;
        return Shell_NotifyIconGetRect(ref icon,out r)==0 ? ToRectangle(r) : Rectangle.Empty;
    }
    public static string[] PngChunks(string path) {
        var chunks=new List<string>();
        using (var reader=new System.IO.BinaryReader(System.IO.File.OpenRead(path))) {
            if (BitConverter.ToUInt64(reader.ReadBytes(8),0)!=0x0A1A0A0D474E5089UL)
                throw new InvalidOperationException("Invalid PNG signature.");
            while (reader.BaseStream.Position<reader.BaseStream.Length) {
                var length=reader.ReadBytes(4);
                if (BitConverter.IsLittleEndian) Array.Reverse(length);
                var size=BitConverter.ToUInt32(length,0);
                chunks.Add(Encoding.ASCII.GetString(reader.ReadBytes(4)));
                reader.BaseStream.Seek(size+4L,System.IO.SeekOrigin.Current);
            }
        }
        return chunks.ToArray();
    }
    public static Rectangle FindColor(Rectangle area,int rgb) {
        using (var image=Screenshot(area)) {
            int left=image.Width,top=image.Height,right=-1,bottom=-1;
            for (int y=0;y<image.Height;y++) for (int x=0;x<image.Width;x++) {
                if ((image.GetPixel(x,y).ToArgb()&0xffffff)!=rgb) continue;
                left=Math.Min(left,x); top=Math.Min(top,y);
                right=Math.Max(right,x); bottom=Math.Max(bottom,y);
            }
            return right<0 ? Rectangle.Empty : Rectangle.FromLTRB(area.X+left,area.Y+top,area.X+right+1,area.Y+bottom+1);
        }
    }
    public static bool SameImagePixels(string first, string second) {
        using (var expected=new Bitmap(first))
        using (var actual=new Bitmap(second)) {
            if (expected.Size!=actual.Size) return false;
            for (int y=0;y<expected.Height;y++)
                for (int x=0;x<expected.Width;x++)
                    if (expected.GetPixel(x,y).ToArgb()!=actual.GetPixel(x,y).ToArgb()) return false;
            return true;
        }
    }
    public static string Title(IntPtr h) { var b=new StringBuilder(512); GetWindowText(h,b,b.Capacity); return b.ToString(); }
    public static string ControlText(IntPtr h) {
        var text=new StringBuilder(8192);
        IntPtr count;
        SendListText(h,0x000D,(IntPtr)text.Capacity,text,2,500,out count);
        return text.ToString();
    }
    public static string Class(IntPtr h) { var b=new StringBuilder(256); GetClassName(h,b,b.Capacity); return b.ToString(); }
    public static IntPtr[] Windows(int owner, string cls, string title) {
        var found=new List<IntPtr>();
        EnumWindows((h,_) => {
            int pid; GetWindowThreadProcessId(h,out pid);
            if ((owner==0 || pid==owner) && IsWindowVisible(h) && (String.IsNullOrEmpty(cls) || Class(h)==cls) &&
                (String.IsNullOrEmpty(title) || Title(h)==title)) found.Add(h);
            return true;
        },IntPtr.Zero);
        return found.ToArray();
    }
    public static string[] ChildClasses(IntPtr parent) {
        var children=new List<string>();
        EnumChildWindows(parent,(h,_) => { children.Add(Class(h)); return true; },IntPtr.Zero);
        return children.ToArray();
    }
    public static IntPtr VisibleChild(IntPtr parent, string cls) {
        var child=IntPtr.Zero;
        EnumChildWindows(parent,(h,_) => {
            if (!IsWindowVisible(h) || Class(h)!=cls) return true;
            child=h;
            return false;
        },IntPtr.Zero);
        return child;
    }
    public static Rectangle Bounds(IntPtr hwnd, bool client) {
        Rect r;
        if (!client && GetWindowRect(hwnd,out r)) return ToRectangle(r);
        if (client && GetClientRect(hwnd,out r)) {
            var p=new Point();
            if (ClientToScreen(hwnd,ref p)) return new Rectangle(p.X,p.Y,r.right,r.bottom);
        }
        throw new InvalidOperationException("Window no longer has a screen rectangle.");
    }
    static Rectangle ToRectangle(Rect r) { return Rectangle.FromLTRB(r.left,r.top,r.right,r.bottom); }
    [DllImport("user32",EntryPoint="GetWindowLongPtrW")]
    static extern IntPtr WindowStyle(IntPtr hwnd,int field);
    public static bool IsTopmost(IntPtr window) { return (WindowStyle(window,-20).ToInt64()&8)!=0; }
    public static bool MenuRowEnabled(IntPtr popup,uint index) {
        return (GetMenuState(Menu(popup),index,0x400)&3)==0;
    }

    static IntPtr Menu(IntPtr hwnd) {
        IntPtr menu;
        SendMessageTimeout(hwnd,0x1E1,IntPtr.Zero,IntPtr.Zero,2,500,out menu); // MN_GETHMENU
        if (menu==IntPtr.Zero) throw new InvalidOperationException("No Win32 menu handle for the live popup.");
        return menu;
    }
    public static string[] MenuRows(IntPtr hwnd) {
        var menu=Menu(hwnd);
        int count=GetMenuItemCount(menu);
        if (count<1) throw new InvalidOperationException("Unable to read live Win32 menu items.");
        var rows=new string[count];
        for (uint i=0;i<rows.Length;++i) {
            var text=new StringBuilder(256);
            GetMenuString(menu,i,text,text.Capacity,0x400);
            rows[i]=(GetMenuState(menu,i,0x400)&0x800)!=0 ? "---" : text.ToString();
        }
        return rows;
    }
    [DllImport("user32")] static extern uint GetMenuItemID(IntPtr menu,int position);
    public static uint[] MenuIds(IntPtr hwnd) {
        var menu=Menu(hwnd);
        var ids=new uint[Math.Max(0,GetMenuItemCount(menu))];
        for (int i=0;i<ids.Length;++i) ids[i]=GetMenuItemID(menu,i);
        return ids;
    }
    public static void ChooseMenuRow(IntPtr popup,uint index) {
        Rect r;
        if (!GetMenuItemRect(popup,Menu(popup),index,out r)) throw new InvalidOperationException("No screen rectangle for menu row.");
        Click((r.left+r.right)/2,(r.top+r.bottom)/2,false);
    }
    static void Send(params Input[] inputs) {
        if (SendInput((uint)inputs.Length,inputs,Marshal.SizeOf(typeof(Input)))!=inputs.Length)
            throw new Win32Exception(Marshal.GetLastWin32Error(),"SendInput did not deliver every event.");
    }
    static Input MouseInput(int flags,int data=0,int x=0,int y=0) {
        return new Input { payload=new Payload { mouse=new Mouse { x=x,y=y,flags=flags,data=data } } };
    }
    static Input KeyInput(ushort vk,uint flags,ushort scan=0) {
        // Navigation keys use the extended scan code so Shift does not turn them into numpad digits.
        if (vk>=0x21 && vk<=0x28 || vk==0x2D || vk==0x2E) flags|=1;
        return new Input { type=1,payload=new Payload { key=new Key { vk=vk,flags=flags,scan=scan } } };
    }
    public static void Move(int x,int y) {
        var left=GetSystemMetrics(76); var top=GetSystemMetrics(77);
        double w=GetSystemMetrics(78),h=GetSystemMetrics(79);
        Send(MouseInput(0xC001,0,(int)((x-left+.5)*65536/w),(int)((y-top+.5)*65536/h)));
    }
    public static void Click(int x,int y,bool right) {
        Move(x,y); Thread.Sleep(40);
        Send(MouseInput(right ? 8 : 2),MouseInput(right ? 16 : 4));
    }
    public static void HoldModifierAndPress(ushort modifier,ushort key) {
        Send(KeyInput(modifier,0));
        try { Thread.Sleep(60); Press(key); Thread.Sleep(70); }
        finally { Send(KeyInput(modifier,2)); }
    }
    public static void SetKey(ushort key,bool held) { Send(KeyInput(key,held ? 0u : 2u)); }
    [DllImport("user32",SetLastError=true)]
    static extern bool SetWindowPos(IntPtr hwnd,IntPtr after,int x,int y,int w,int h,uint flags);
    public static bool Resize(IntPtr hwnd,int width,int height) {
        return SetWindowPos(hwnd,IntPtr.Zero,0,0,width,height,0x16);
    }
    public static void ModifiedClick(int x,int y,ushort modifier) {
        Send(KeyInput(modifier,0));
        try { Click(x,y,false); }
        finally { Send(KeyInput(modifier,2)); }
    }
    public static void HoverMenuRow(IntPtr popup,uint index) {
        Rect item;
        if (!GetMenuItemRect(popup,Menu(popup),index,out item))
            throw new InvalidOperationException("No screen rectangle for menu row.");
        Move((item.left+item.right)/2,(item.top+item.bottom)/2);
    }
    public static void DoubleClick(int x,int y) { Click(x,y,false); Thread.Sleep(90); Click(x,y,false); }
    public static void Drag(int x,int y,int endX,int endY) {
        Move(x,y); Thread.Sleep(90); Send(MouseInput(2));
        try { for (int i=1;i<=8;i++) { Move(x+(endX-x)*i/8,y+(endY-y)*i/8); Thread.Sleep(20); } }
        finally { Send(MouseInput(4)); }
    }
    public static Task DropFile(int x,int y,int endX,int endY) {
        return Task.Run(() => {
            Move(x,y); Thread.Sleep(100); Send(MouseInput(2));
            try {
                Move(x-8,y-8);
                Thread.Sleep(400);
                for (int i=1;i<=8;i++) { Move(x+(endX-x)*i/8,y+(endY-y)*i/8); Thread.Sleep(40); }
                Thread.Sleep(400);
            } finally { Send(MouseInput(4)); }
        });
    }
    public static void Wheel(int delta,bool ctrl) {
        if (ctrl) Send(KeyInput(0x11,0));
        try { Send(MouseInput(0x800,delta)); }
        finally { if (ctrl) Send(KeyInput(0x11,2)); }
    }
    public static void Press(params ushort[] keys) {
        var input=new List<Input>();
        foreach (var key in keys) input.Add(KeyInput(key,0));
        for (int i=keys.Length-1;i>=0;--i) input.Add(KeyInput(keys[i],2));
        Send(input.ToArray());
    }
    public static void Type(string text) {
        foreach (var c in text) Send(KeyInput(0,4,c),KeyInput(0,6,c));
    }
    public static Bitmap Screenshot(Rectangle r) {
        var image=new Bitmap(r.Width,r.Height,PixelFormat.Format24bppRgb);
        using (var graphics=Graphics.FromImage(image)) graphics.CopyFromScreen(r.Location,Point.Empty,r.Size,CopyPixelOperation.SourceCopy);
        return image;
    }
}
