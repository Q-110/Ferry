using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
using Ferry.Core.Clipboard;

namespace Ferry.App.Clipboard;

/**
 * 将手机剪贴板表示写入 Windows 系统剪贴板
 */
public sealed class ClipboardWriter
{
    private const uint CfUnicodeText = 13;
    private const uint CfDib = 8;
    private const uint CfDibV5 = 17;
    private const uint GlobalMemoryMoveable = 0x0002;
    private readonly ClipboardLoopGuard _loopGuard;
    private readonly TimeProvider _clock;

    public ClipboardWriter(
        ClipboardLoopGuard loopGuard,
        TimeProvider? clock = null)
    {
        _loopGuard = loopGuard;
        _clock = clock ?? TimeProvider.System;
    }

    public bool Write(IReadOnlyDictionary<string, byte[]> assets)
    {
        var formats = new List<(uint Format, byte[] Data)>();
        if (assets.TryGetValue("text-plain", out var plain))
        {
            var text = Encoding.UTF8.GetString(plain);
            var unicode = Encoding.Unicode.GetBytes(text + "\0");
            formats.Add((CfUnicodeText, unicode));
        }

        if (assets.TryGetValue("text-html", out var html))
        {
            var format = RegisterClipboardFormat("HTML Format");
            if (format != 0)
            {
                formats.Add((
                    format,
                    WindowsClipboardHtml.WrapFragment(
                        Encoding.UTF8.GetString(html))));
            }
        }

        if (assets.TryGetValue("text-rtf", out var rtf))
        {
            var format = RegisterClipboardFormat("Rich Text Format");
            if (format != 0 && rtf.Length > 0)
            {
                formats.Add((
                    format,
                    rtf.Append((byte)0).ToArray()));
            }
        }

        if (assets.TryGetValue("image-png", out var png) &&
            png.Length > 0)
        {
            var pngFormat = RegisterClipboardFormat("PNG");
            if (pngFormat != 0)
            {
                formats.Add((pngFormat, png));
            }

            formats.Add((CfDibV5, ClipboardImageCodec.PngToDibV5(png)));
            if (!ClipboardImageCodec.HasTransparency(png))
            {
                formats.Add((CfDib, ClipboardImageCodec.PngToDib(png)));
            }
        }

        if (formats.Count == 0)
        {
            return false;
        }

        if (!TryOpenClipboard())
        {
            throw new Win32Exception("无法打开 Windows 剪贴板");
        }

        var allocated = new List<(uint Format, IntPtr Handle)>();
        try
        {
            foreach (var item in formats)
            {
                allocated.Add((
                    item.Format,
                    AllocateGlobal(item.Data)));
            }

            if (!EmptyClipboard())
            {
                throw new Win32Exception(
                    Marshal.GetLastWin32Error(),
                    "清空 Windows 剪贴板失败");
            }
            for (var index = 0; index < allocated.Count; index++)
            {
                var item = allocated[index];
                if (SetClipboardData(item.Format, item.Handle) == IntPtr.Zero)
                {
                    throw new Win32Exception(
                        Marshal.GetLastWin32Error(),
                        "写入 Windows 剪贴板失败");
                }

                allocated[index] = (item.Format, IntPtr.Zero);
            }
        }
        finally
        {
            foreach (var item in allocated)
            {
                if (item.Handle != IntPtr.Zero)
                {
                    GlobalFree(item.Handle);
                }
            }

            CloseClipboard();
        }

        var sequence = GetClipboardSequenceNumber();
        _loopGuard.SuppressSequence(
            sequence,
            _clock.GetUtcNow());
        return true;
    }

    private static IntPtr AllocateGlobal(byte[] data)
    {
        if ((ulong)data.Length > uint.MaxValue)
        {
            throw new InvalidDataException("剪贴板数据超过单格式大小限制");
        }

        var handle = GlobalAlloc(
            GlobalMemoryMoveable,
            (UIntPtr)(uint)Math.Max(1, data.Length));
        if (handle == IntPtr.Zero)
        {
            throw new OutOfMemoryException("无法分配剪贴板内存");
        }

        var pointer = GlobalLock(handle);
        if (pointer == IntPtr.Zero)
        {
            GlobalFree(handle);
            throw new Win32Exception("无法锁定剪贴板内存");
        }

        try
        {
            if (data.Length > 0)
            {
                Marshal.Copy(data, 0, pointer, data.Length);
            }
        }
        finally
        {
            GlobalUnlock(handle);
        }

        return handle;
    }

    private static bool TryOpenClipboard()
    {
        for (var attempt = 0; attempt < 10; attempt++)
        {
            if (OpenClipboard(IntPtr.Zero))
            {
                return true;
            }

            Thread.Sleep(25);
        }

        return false;
    }

    [DllImport(
        "user32.dll",
        EntryPoint = "OpenClipboard",
        SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool OpenClipboard(IntPtr owner);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CloseClipboard();

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool EmptyClipboard();

    [DllImport("user32.dll", SetLastError = true)]
    private static extern IntPtr SetClipboardData(
        uint format,
        IntPtr memory);

    [DllImport("user32.dll")]
    private static extern uint GetClipboardSequenceNumber();

    [DllImport(
        "user32.dll",
        CharSet = CharSet.Unicode,
        EntryPoint = "RegisterClipboardFormatW")]
    private static extern uint RegisterClipboardFormat(string name);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr GlobalAlloc(
        uint flags,
        UIntPtr bytes);

    [DllImport("kernel32.dll")]
    private static extern IntPtr GlobalLock(IntPtr memory);

    [DllImport("kernel32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GlobalUnlock(IntPtr memory);

    [DllImport("kernel32.dll")]
    private static extern IntPtr GlobalFree(IntPtr memory);
}
