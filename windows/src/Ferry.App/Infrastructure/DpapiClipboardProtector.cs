using System.ComponentModel;
using System.Runtime.InteropServices;
using Ferry.Core.Clipboard;

namespace Ferry.App.Infrastructure;

/**
 * 当前 Windows 用户范围的 DPAPI 剪贴板保护
 */
public sealed class DpapiClipboardProtector : IClipboardDataProtector
{
    private const uint CryptProtectUiForbidden = 0x1;

    public long ProtectionThresholdBytes
    {
        get
        {
            return 16L * 1024 * 1024;
        }
    }

    public byte[] Protect(byte[] plaintext)
    {
        return Transform(
            plaintext,
            protect: true);
    }

    public byte[] Unprotect(byte[] protectedData)
    {
        return Transform(
            protectedData,
            protect: false);
    }

    private static byte[] Transform(
        byte[] input,
        bool protect)
    {
        var inputPointer = Marshal.AllocHGlobal(Math.Max(1, input.Length));
        var output = new DataBlob();
        try
        {
            if (input.Length > 0)
            {
                Marshal.Copy(input, 0, inputPointer, input.Length);
            }

            var inputBlob = new DataBlob
            {
                Size = input.Length,
                Data = inputPointer
            };
            var succeeded = protect
                ? CryptProtectData(
                    ref inputBlob,
                    null,
                    IntPtr.Zero,
                    IntPtr.Zero,
                    IntPtr.Zero,
                    CryptProtectUiForbidden,
                    out output)
                : CryptUnprotectData(
                    ref inputBlob,
                    IntPtr.Zero,
                    IntPtr.Zero,
                    IntPtr.Zero,
                    IntPtr.Zero,
                    CryptProtectUiForbidden,
                    out output);
            if (!succeeded)
            {
                throw new Win32Exception(Marshal.GetLastWin32Error());
            }

            var result = new byte[output.Size];
            if (output.Size > 0)
            {
                Marshal.Copy(output.Data, result, 0, output.Size);
            }

            return result;
        }
        finally
        {
            if (input.Length > 0)
            {
                Marshal.Copy(new byte[input.Length], 0, inputPointer, input.Length);
            }

            Marshal.FreeHGlobal(inputPointer);
            if (output.Data != IntPtr.Zero)
            {
                LocalFree(output.Data);
            }
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct DataBlob
    {
        public int Size;
        public IntPtr Data;
    }

    [DllImport(
        "crypt32.dll",
        EntryPoint = "CryptProtectData",
        SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CryptProtectData(
        ref DataBlob dataIn,
        string? description,
        IntPtr optionalEntropy,
        IntPtr reserved,
        IntPtr prompt,
        uint flags,
        out DataBlob dataOut);

    [DllImport(
        "crypt32.dll",
        EntryPoint = "CryptUnprotectData",
        SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CryptUnprotectData(
        ref DataBlob dataIn,
        IntPtr description,
        IntPtr optionalEntropy,
        IntPtr reserved,
        IntPtr prompt,
        uint flags,
        out DataBlob dataOut);

    [DllImport("kernel32.dll")]
    private static extern IntPtr LocalFree(IntPtr memory);
}
