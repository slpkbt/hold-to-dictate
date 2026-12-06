using System.Runtime.InteropServices;
using System.Windows.Automation;

namespace HoldToDictate.WindowsApp;

internal static class Native
{
    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool RegisterHotKey(nint window, int id, uint modifiers, uint key);
    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool UnregisterHotKey(nint window, int id);
    [DllImport("user32.dll")]
    private static extern short GetAsyncKeyState(int key);
    [DllImport("user32.dll")]
    private static extern nint GetForegroundWindow();
    [DllImport("user32.dll")]
    public static extern uint GetClipboardSequenceNumber();
    [DllImport("user32.dll")]
    private static extern uint GetWindowThreadProcessId(nint hwnd, out uint process);
    [DllImport("user32.dll", SetLastError = true)]
    private static extern uint SendInput(uint count, [In] Input[] data, int size);
    [DllImport("user32.dll")]
    private static extern bool SetWindowPos(nint window, nint after, int x, int y, int width, int height, uint flags);
    [DllImport("user32.dll")]
    private static extern bool GetWindowRect(nint window, out WindowRect rect);
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool CredRead(string target, uint type, uint flags, out nint credential);
    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern void CredFree(nint credential);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct GenericCredential
    {
        public uint Flags, Type;
        public string TargetName, Comment;
        public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
        public uint CredentialBlobSize;
        public nint CredentialBlob;
        public uint Persist, AttributeCount;
        public nint Attributes;
        public string TargetAlias, UserName;
    }

    public static byte[]? ReadGenericCredential(string target)
    {
        if (!CredRead(target, 1, 0, out nint pointer)) return null;
        try
        {
            var cred = Marshal.PtrToStructure<GenericCredential>(pointer);
            if (cred.CredentialBlob == 0 || cred.CredentialBlobSize == 0 || cred.CredentialBlobSize > 1_048_576)
                return null;
            var bytes = new byte[cred.CredentialBlobSize];
            Marshal.Copy(cred.CredentialBlob, bytes, 0, bytes.Length);
            return bytes;
        }
        finally
        {
            CredFree(pointer);
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct WindowRect { public int Left, Top, Right, Bottom; }

    public static System.Drawing.Rectangle WindowBounds(nint window) =>
        GetWindowRect(window, out var rect)
            ? System.Drawing.Rectangle.FromLTRB(rect.Left, rect.Top, rect.Right, rect.Bottom)
            : throw new InvalidOperationException("Could not read window bounds.");

    public static void MoveWindowWithoutActivation(nint window, int x, int y) =>
        _ = SetWindowPos(window, 0, x, y, 0, 0, 0x0001 | 0x0004 | 0x0010); // NOSIZE | NOZORDER | NOACTIVATE

    public static bool Down(int key) => (GetAsyncKeyState(key) & 0x8000) != 0;
    public static bool AnyModifier => Down(0x11) || Down(0x10) || Down(0x12) || Down(0x5B) || Down(0x5C);
    public static nint Foreground => GetForegroundWindow();

    internal sealed record Target(nint Window, int Process, int[] RuntimeId)
    {
        public static Target? Capture(nint window)
        {
            if (window == 0 || window != Foreground) return null;
            try
            {
                _ = GetWindowThreadProcessId(window, out uint pid);
                var element = AutomationElement.FocusedElement;
                if (element is null || element.Current.IsPassword || !element.Current.IsEnabled
                    || !element.Current.HasKeyboardFocus || element.Current.ProcessId != (int)pid
                    || pid == Environment.ProcessId || !IsEditable(element))
                    return null;
                var id = element.GetRuntimeId();
                return window == Foreground && id is { Length: > 0 } ? new(window, (int)pid, id) : null;
            }
            catch (Exception e) when (e is InvalidOperationException or COMException or TimeoutException)
            {
                return null;
            }
        }

        private static bool IsEditable(AutomationElement element)
        {
            var control = element.Current.ControlType;
            if (control != ControlType.Edit && control != ControlType.Document) return false;
            if (element.TryGetCurrentPattern(ValuePattern.Pattern, out var value))
                return !((ValuePattern)value).Current.IsReadOnly;
            return element.TryGetCurrentPattern(TextPattern.Pattern, out var text)
                && ((TextPattern)text).DocumentRange.GetAttributeValue(TextPattern.IsReadOnlyAttribute) is false;
        }

        public bool IsStillFocused()
        {
            var current = Capture(Window);
            return current is not null && current.Process == Process && RuntimeId.SequenceEqual(current.RuntimeId);
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct KeyInput
    {
        public ushort Key, Scan;
        public uint Flags, Time;
        public nuint Extra;
    }
    // SendInput requires the size of the full Win32 union (40 bytes on x64).
    [StructLayout(LayoutKind.Sequential)]
    private struct MouseInput
    {
        public int X, Y;
        public uint MouseData, Flags, Time;
        public nuint Extra;
    }
    [StructLayout(LayoutKind.Explicit)]
    private struct InputUnion
    {
        [FieldOffset(0)] public KeyInput Keyboard;
        [FieldOffset(0)] public MouseInput Mouse;
    }
    [StructLayout(LayoutKind.Sequential)]
    private struct Input
    {
        public uint Type;
        public InputUnion Data;
    }

    private static Input Key(ushort code, bool up) => new()
    {
        Type = 1, Data = new() { Keyboard = new() { Key = code, Flags = up ? 2u : 0u } }
    };

    internal static bool HasExpectedInputLayout => Marshal.SizeOf<Input>() == (Environment.Is64BitProcess ? 40 : 28);

    public static bool Paste()
    {
        Input[] input = [Key(0x11, false), Key(0x56, false), Key(0x56, true), Key(0x11, true)];
        var sent = SendInput((uint)input.Length, input, Marshal.SizeOf<Input>());
        if (sent > 0 && sent < input.Length)
        {
            Input[] undo = [Key(0x56, true), Key(0x11, true)];
            _ = SendInput((uint)undo.Length, undo, Marshal.SizeOf<Input>());
        }
        return sent == input.Length;
    }
}
