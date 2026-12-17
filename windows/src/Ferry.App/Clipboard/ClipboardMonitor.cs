using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows.Threading;
using Ferry.Core.Clipboard;

namespace Ferry.App.Clipboard;

/**
 * 一次监听到的剪贴板内容
 */
public sealed record ClipboardCapture(
    IReadOnlyList<string> Files,
    IReadOnlyList<ClipboardCaptureRepresentation> Representations);

/**
 * Win32 剪贴板格式监听与原始表示读取
 */
public sealed class ClipboardMonitor : NativeWindow, IDisposable
{
    private const int WmClipboardUpdate = 0x031D;
    private const uint CfUnicodeText = 13;
    private const uint CfDib = 8;
    private const uint CfBitmap = 2;
    private const uint CfDibV5 = 17;
    private const uint CfHDrop = 15;
    private static readonly IntPtr HwndMessage = new(-3);
    private readonly ClipboardLoopGuard _loopGuard;
    private readonly TimeProvider _clock;
    private readonly DispatcherTimer _retryTimer;
    private uint? _pendingSequence;
    private uint? _lastHandledSequence;
    private int _pendingAttempt;
    private bool _disposed;

    public ClipboardMonitor(
        ClipboardLoopGuard loopGuard,
        TimeProvider? clock = null)
    {
        _loopGuard = loopGuard;
        _clock = clock ?? TimeProvider.System;
        CreateHandle(new CreateParams
        {
            Parent = HwndMessage
        });
        if (!AddClipboardFormatListener(Handle))
        {
            throw new Win32Exception(Marshal.GetLastWin32Error());
        }

        _retryTimer = new DispatcherTimer(
            DispatcherPriority.Background,
            Dispatcher.CurrentDispatcher);
        _retryTimer.Tick += OnRetryTimerTick;
    }

    public event Action<ClipboardCapture?>? Captured;

    public void Dispose()
    {
        if (_disposed)
        {
            return;
        }

        _disposed = true;
        _retryTimer.Stop();
        _retryTimer.Tick -= OnRetryTimerTick;
        RemoveClipboardFormatListener(Handle);
        DestroyHandle();
    }

    protected override void WndProc(ref System.Windows.Forms.Message message)
    {
        if (message.Msg == WmClipboardUpdate)
        {
            HandleClipboardUpdate();
        }

        base.WndProc(ref message);
    }

    private void HandleClipboardUpdate()
    {
        if (_disposed)
        {
            return;
        }

        var sequence = GetClipboardSequenceNumber();
        if (_loopGuard.ShouldIgnore(sequence, _clock.GetUtcNow()))
        {
            _lastHandledSequence = sequence;
            ResetRetry();
            return;
        }

        if (_lastHandledSequence == sequence)
        {
            return;
        }

        if (_pendingSequence == sequence && _retryTimer.IsEnabled)
        {
            return;
        }

        ResetRetry();
        _pendingSequence = sequence;
        TryCapture(sequence);
    }

    private void TryCapture(uint observedSequence)
    {
        if (_disposed || _pendingSequence != observedSequence)
        {
            return;
        }

        if (!OpenClipboard(IntPtr.Zero))
        {
            ScheduleRetry(observedSequence);
            return;
        }

        try
        {
            var actualSequence = GetClipboardSequenceNumber();
            if (_loopGuard.ShouldIgnore(actualSequence, _clock.GetUtcNow()) ||
                _lastHandledSequence == actualSequence)
            {
                _lastHandledSequence = actualSequence;
                ResetRetry();
                return;
            }

            _lastHandledSequence = actualSequence;
            ResetRetry();
            Captured?.Invoke(ReadClipboardWhileOpen());
        }
        finally
        {
            CloseClipboard();
        }
    }

    private void ScheduleRetry(uint sequence)
    {
        _pendingAttempt++;
        var delay = ClipboardRetryPolicy.GetDelay(_pendingAttempt);
        if (delay is null)
        {
            ResetRetry();
            return;
        }

        _pendingSequence = sequence;
        _retryTimer.Stop();
        _retryTimer.Interval = delay.Value;
        _retryTimer.Start();
    }

    private void OnRetryTimerTick(object? sender, EventArgs e)
    {
        _retryTimer.Stop();
        if (_pendingSequence is uint sequence)
        {
            TryCapture(sequence);
        }
    }

    private void ResetRetry()
    {
        _retryTimer.Stop();
        _pendingSequence = null;
        _pendingAttempt = 0;
    }

    private static ClipboardCapture? ReadClipboardWhileOpen()
    {
        var htmlFormat = RegisterClipboardFormat("HTML Format");
        var rtfFormat = RegisterClipboardFormat("Rich Text Format");
        var pngFormat = RegisterClipboardFormat("PNG");
        var historyFormat = RegisterClipboardFormat(
            "CanIncludeInClipboardHistory");
        var cloudFormat = RegisterClipboardFormat(
            "CanUploadToCloudClipboard");
        var exclusionFormat = RegisterClipboardFormat(
            "ExcludeClipboardContentFromMonitorProcessing");
        var viewerIgnoreFormat = RegisterClipboardFormat(
            "Clipboard Viewer Ignore");
        var markers = new ClipboardPrivacyMarkers(
            (exclusionFormat != 0 &&
             IsClipboardFormatAvailable(exclusionFormat)) ||
            (viewerIgnoreFormat != 0 &&
             IsClipboardFormatAvailable(viewerIgnoreFormat)),
            ReadUInt32Format(historyFormat),
            ReadUInt32Format(cloudFormat));
        if (SensitiveClipboardPolicy.IsExcluded(markers))
        {
            return null;
        }

        var files = ReadDroppedFiles();
        if (files.Count > 0)
        {
            return new ClipboardCapture(files, []);
        }

        var representations =
            new List<ClipboardCaptureRepresentation>();
        var unicodeText = ReadFormatBytes(CfUnicodeText);
        if (unicodeText is not null)
        {
            var text = Encoding.Unicode
                .GetString(unicodeText)
                .TrimEnd('\0');
            var nullIndex = text.IndexOf('\0');
            if (nullIndex >= 0)
            {
                text = text[..nullIndex];
            }

            representations.Add(new ClipboardCaptureRepresentation(
                "text-plain",
                "text/plain",
                Encoding.UTF8.GetBytes(text)));
        }

        var htmlBytes = htmlFormat == 0
            ? null
            : ReadFormatBytes((uint)htmlFormat);
        if (htmlBytes is not null && htmlBytes.Length > 0)
        {
            var fragment = WindowsClipboardHtml.ExtractFragment(htmlBytes);
            representations.Add(new ClipboardCaptureRepresentation(
                "text-html",
                "text/html",
                Encoding.UTF8.GetBytes(fragment)));
        }

        var rtfBytes = rtfFormat == 0
            ? null
            : ReadFormatBytes((uint)rtfFormat);
        if (rtfBytes is not null && rtfBytes.Length > 0)
        {
            representations.Add(new ClipboardCaptureRepresentation(
                "text-rtf",
                "text/rtf",
                TrimTrailingNull(rtfBytes)));
        }

        byte[]? pngBytes = pngFormat == 0
            ? null
            : ReadFormatBytes((uint)pngFormat);
        if (pngBytes is null || pngBytes.Length == 0)
        {
            var hasDib =
                IsClipboardFormatAvailable(CfDibV5) ||
                IsClipboardFormatAvailable(CfDib);
            var dib = ReadFormatBytes(CfDibV5) ??
                ReadFormatBytes(CfDib);
            if (dib is not null)
            {
                pngBytes = ClipboardImageCodec.DibToPng(dib);
            }
            else if (!hasDib)
            {
                pngBytes = ReadBitmapFallback();
            }
        }

        if (pngBytes is { Length: > 0 })
        {
            representations.Add(new ClipboardCaptureRepresentation(
                "image-png",
                "image/png",
                pngBytes));
        }

        return new ClipboardCapture([], representations);
    }

    private static IReadOnlyList<string> ReadDroppedFiles()
    {
        if (!IsClipboardFormatAvailable(CfHDrop))
        {
            return Array.Empty<string>();
        }

        var handle = GetClipboardData(CfHDrop);
        if (handle == IntPtr.Zero)
        {
            return Array.Empty<string>();
        }

        var count = DragQueryFile(handle, 0xFFFFFFFF, null, 0);
        var files = new List<string>();
        for (uint index = 0; index < count; index++)
        {
            var length = DragQueryFile(handle, index, null, 0);
            if (length == 0)
            {
                continue;
            }

            var buffer = new StringBuilder(checked((int)length + 1));
            if (DragQueryFile(handle, index, buffer, (uint)buffer.Capacity) > 0)
            {
                var path = buffer.ToString();
                if (File.Exists(path))
                {
                    files.Add(path);
                }
            }
        }

        return files;
    }

    private static byte[]? ReadBitmapFallback()
    {
        if (!IsClipboardFormatAvailable(CfBitmap))
        {
            return null;
        }

        var handle = GetClipboardData(CfBitmap);
        return handle == IntPtr.Zero
            ? null
            : ClipboardImageCodec.BitmapHandleToPng(handle);
    }

    private static uint? ReadUInt32Format(uint format)
    {
        if (format == 0 || !IsClipboardFormatAvailable(format))
        {
            return null;
        }

        var bytes = ReadFormatBytes(format);
        return bytes is { Length: >= 4 }
            ? BitConverter.ToUInt32(bytes, 0)
            : null;
    }

    private static byte[]? ReadFormatBytes(
        uint format,
        long maximumBytes = ClipboardService.MaxRepresentationBytes)
    {
        if (!IsClipboardFormatAvailable(format))
        {
            return null;
        }

        var handle = GetClipboardData(format);
        if (handle == IntPtr.Zero)
        {
            return null;
        }

        var size = GlobalSize(handle).ToUInt64();
        if (size > int.MaxValue ||
            size > (ulong)maximumBytes)
        {
            return null;
        }

        var pointer = GlobalLock(handle);
        if (pointer == IntPtr.Zero)
        {
            return null;
        }

        try
        {
            var bytes = new byte[(int)size];
            Marshal.Copy(pointer, bytes, 0, bytes.Length);
            return bytes;
        }
        finally
        {
            GlobalUnlock(handle);
        }
    }

    private static byte[] TrimTrailingNull(byte[] value)
    {
        var length = value.Length;
        while (length > 0 && value[length - 1] == 0)
        {
            length--;
        }

        return length == value.Length ? value : value[..length];
    }

    [DllImport(
        "user32.dll",
        EntryPoint = "AddClipboardFormatListener",
        SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool AddClipboardFormatListener(IntPtr window);

    [DllImport(
        "user32.dll",
        EntryPoint = "RemoveClipboardFormatListener",
        SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool RemoveClipboardFormatListener(IntPtr window);

    [DllImport("user32.dll")]
    private static extern uint GetClipboardSequenceNumber();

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
    private static extern IntPtr GetClipboardData(uint format);

    [DllImport(
        "user32.dll",
        EntryPoint = "IsClipboardFormatAvailable")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool IsClipboardFormatAvailable(uint format);

    [DllImport(
        "user32.dll",
        CharSet = CharSet.Unicode,
        EntryPoint = "RegisterClipboardFormatW")]
    private static extern uint RegisterClipboardFormat(string name);

    [DllImport("kernel32.dll")]
    private static extern UIntPtr GlobalSize(IntPtr memory);

    [DllImport("kernel32.dll")]
    private static extern IntPtr GlobalLock(IntPtr memory);

    [DllImport("kernel32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GlobalUnlock(IntPtr memory);

    [DllImport(
        "shell32.dll",
        CharSet = CharSet.Unicode,
        EntryPoint = "DragQueryFileW")]
    private static extern uint DragQueryFile(
        IntPtr drop,
        uint fileIndex,
        StringBuilder? fileName,
        uint length);
}
