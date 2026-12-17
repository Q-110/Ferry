using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;

namespace Ferry.App.Clipboard;

/**
 * Windows 位图与 PNG 的无损像素转换
 */
public static class ClipboardImageCodec
{
    public static byte[]? DibToPng(byte[] dib)
    {
        try
        {
            if (!TryBuildBitmapFile(dib, out var bitmapFile))
            {
                return null;
            }

            using var input = new MemoryStream(bitmapFile, writable: false);
            using var bitmap = new Bitmap(input);
            using var output = new MemoryStream();
            bitmap.Save(output, ImageFormat.Png);
            return output.ToArray();
        }
        catch
        {
            return null;
        }
    }

    public static byte[]? BitmapHandleToPng(IntPtr bitmapHandle)
    {
        try
        {
            using var image = Image.FromHbitmap(bitmapHandle);
            using var output = new MemoryStream();
            image.Save(output, ImageFormat.Png);
            return output.ToArray();
        }
        catch
        {
            return null;
        }
    }

    public static byte[] PngToDibV5(byte[] png)
    {
        using var input = new MemoryStream(png, writable: false);
        using var original = new Bitmap(input);
        if (original.Width <= 0 || original.Height <= 0)
        {
            throw new InvalidDataException("图片尺寸无效");
        }

        Bitmap? converted = null;
        var working = original;
        if (original.PixelFormat != PixelFormat.Format32bppArgb)
        {
            converted = new Bitmap(
                original.Width,
                original.Height,
                PixelFormat.Format32bppArgb);
            using var graphics = Graphics.FromImage(converted);
            graphics.CompositingMode =
                System.Drawing.Drawing2D.CompositingMode.SourceCopy;
            graphics.InterpolationMode =
                System.Drawing.Drawing2D.InterpolationMode.NearestNeighbor;
            graphics.PixelOffsetMode =
                System.Drawing.Drawing2D.PixelOffsetMode.Half;
            graphics.DrawImageUnscaled(original, 0, 0);
            working = converted;
        }

        var width = working.Width;
        var height = working.Height;
        var rowBytes = checked(width * 4);
        var pixelBytes = checked((long)rowBytes * height);
        if (pixelBytes > uint.MaxValue)
        {
            throw new InvalidDataException("图片过大，无法写入剪贴板位图");
        }

        var rectangle = new Rectangle(0, 0, width, height);
        var data = working.LockBits(
            rectangle,
            ImageLockMode.ReadOnly,
            PixelFormat.Format32bppArgb);
        try
        {
            using var output = new MemoryStream(
                checked(124 + (int)pixelBytes));
            using var writer = new BinaryWriter(output);
            writer.Write((uint)124);
            writer.Write(width);
            writer.Write(height);
            writer.Write((ushort)1);
            writer.Write((ushort)32);
            writer.Write((uint)3);
            writer.Write((uint)pixelBytes);
            writer.Write(0);
            writer.Write(0);
            writer.Write((uint)0);
            writer.Write((uint)0);
            writer.Write((uint)0x00FF0000);
            writer.Write((uint)0x0000FF00);
            writer.Write((uint)0x000000FF);
            writer.Write((uint)0xFF000000);
            writer.Write((uint)0x73524742);
            writer.Write(new byte[36]);
            writer.Write(new byte[12]);
            writer.Write((uint)4);
            writer.Write((uint)0);
            writer.Write((uint)0);
            writer.Write((uint)0);

            var row = new byte[rowBytes];
            for (var rowIndex = height - 1; rowIndex >= 0; rowIndex--)
            {
                Marshal.Copy(
                    IntPtr.Add(data.Scan0, checked(rowIndex * data.Stride)),
                    row,
                    0,
                    rowBytes);
                writer.Write(row);
            }

            writer.Flush();
            return output.ToArray();
        }
        finally
        {
            working.UnlockBits(data);
            converted?.Dispose();
        }
    }

    public static byte[] PngToDib(byte[] png)
    {
        using var input = new MemoryStream(png, writable: false);
        using var original = new Bitmap(input);
        using var converted = original.Clone(
            new Rectangle(0, 0, original.Width, original.Height),
            PixelFormat.Format24bppRgb);
        var width = converted.Width;
        var height = converted.Height;
        var rowBytes = checked(((width * 3 + 3) / 4) * 4);
        var pixelBytes = checked((long)rowBytes * height);
        if (pixelBytes > uint.MaxValue)
        {
            throw new InvalidDataException("图片过大，无法写入剪贴板位图");
        }

        var data = converted.LockBits(
            new Rectangle(0, 0, width, height),
            ImageLockMode.ReadOnly,
            PixelFormat.Format24bppRgb);
        try
        {
            using var output = new MemoryStream(
                checked(40 + (int)pixelBytes));
            using var writer = new BinaryWriter(output);
            writer.Write((uint)40);
            writer.Write(width);
            writer.Write(height);
            writer.Write((ushort)1);
            writer.Write((ushort)24);
            writer.Write((uint)0);
            writer.Write((uint)pixelBytes);
            writer.Write(0);
            writer.Write(0);
            writer.Write((uint)0);
            writer.Write((uint)0);
            var row = new byte[rowBytes];
            for (var rowIndex = height - 1; rowIndex >= 0; rowIndex--)
            {
                Marshal.Copy(
                    IntPtr.Add(data.Scan0, checked(rowIndex * data.Stride)),
                    row,
                    0,
                    width * 3);
                if (rowBytes > width * 3)
                {
                    Array.Clear(row, width * 3, rowBytes - width * 3);
                }

                writer.Write(row);
            }

            writer.Flush();
            return output.ToArray();
        }
        finally
        {
            converted.UnlockBits(data);
        }
    }

    public static bool HasTransparency(byte[] png)
    {
        using var input = new MemoryStream(png, writable: false);
        using var original = new Bitmap(input);
        Bitmap? converted = null;
        var working = original;
        if (original.PixelFormat != PixelFormat.Format32bppArgb)
        {
            converted = new Bitmap(
                original.Width,
                original.Height,
                PixelFormat.Format32bppArgb);
            using var graphics = Graphics.FromImage(converted);
            graphics.CompositingMode =
                System.Drawing.Drawing2D.CompositingMode.SourceCopy;
            graphics.DrawImageUnscaled(original, 0, 0);
            working = converted;
        }

        try
        {
            var data = working.LockBits(
                new Rectangle(0, 0, working.Width, working.Height),
                ImageLockMode.ReadOnly,
                PixelFormat.Format32bppArgb);
            try
            {
                var row = new byte[working.Width * 4];
                for (var rowIndex = 0; rowIndex < working.Height; rowIndex++)
                {
                    Marshal.Copy(
                        IntPtr.Add(data.Scan0, rowIndex * data.Stride),
                        row,
                        0,
                        row.Length);
                    for (var offset = 3; offset < row.Length; offset += 4)
                    {
                        if (row[offset] != 255)
                        {
                            return true;
                        }
                    }
                }

                return false;
            }
            finally
            {
                working.UnlockBits(data);
            }
        }
        finally
        {
            converted?.Dispose();
        }
    }

    private static bool TryBuildBitmapFile(
        byte[] dib,
        out byte[] bitmapFile)
    {
        bitmapFile = [];
        if (dib.Length < 40)
        {
            return false;
        }

        var headerSize = BitConverter.ToInt32(dib, 0);
        var bitCount = BitConverter.ToUInt16(dib, 14);
        var compression = BitConverter.ToUInt32(dib, 16);
        if (headerSize < 40 || headerSize > dib.Length)
        {
            return false;
        }

        long extra = 0;
        if (headerSize == 40 && compression == 3)
        {
            extra = 12;
        }

        if (bitCount <= 8)
        {
            var colors = BitConverter.ToUInt32(dib, 32);
            if (colors == 0)
            {
                colors = 1u << bitCount;
            }

            extra += checked(colors * 4L);
        }

        var pixelOffset = checked(14L + headerSize + extra);
        if (pixelOffset > dib.Length || dib.Length > int.MaxValue)
        {
            return false;
        }

        bitmapFile = new byte[checked(14 + dib.Length)];
        bitmapFile[0] = (byte)'B';
        bitmapFile[1] = (byte)'M';
        BitConverter.TryWriteBytes(
            bitmapFile.AsSpan(2, 4),
            bitmapFile.Length);
        BitConverter.TryWriteBytes(
            bitmapFile.AsSpan(10, 4),
            (int)pixelOffset);
        Buffer.BlockCopy(dib, 0, bitmapFile, 14, dib.Length);
        return true;
    }
}
