using System.Drawing;
using System.Drawing.Imaging;
using Ferry.App.Clipboard;
using Ferry.App.Infrastructure;

namespace Ferry.App.Tests;

public sealed class ClipboardCodecTests
{
    [Fact]
    public void DpapiProtector_RoundTripsCurrentUserPayload()
    {
        var protector = new DpapiClipboardProtector();
        var plaintext = "密文往返 Ferry 剪贴板"u8.ToArray();

        var protectedData = protector.Protect(plaintext);
        var unlocked = protector.Unprotect(protectedData);

        Assert.NotEqual(plaintext, protectedData);
        Assert.Equal(plaintext, unlocked);
        Assert.Equal(16L * 1024 * 1024, protector.ProtectionThresholdBytes);
    }

    [Fact]
    public void PngToDibV5_RoundTrip_PreservesPixelsAndAlpha()
    {
        using var source = new Bitmap(2, 2, PixelFormat.Format32bppArgb);
        source.SetPixel(0, 0, Color.FromArgb(128, 10, 20, 30));
        source.SetPixel(1, 0, Color.FromArgb(255, 200, 40, 5));
        source.SetPixel(0, 1, Color.FromArgb(0, 90, 80, 70));
        source.SetPixel(1, 1, Color.FromArgb(255, 1, 2, 3));
        using var pngStream = new MemoryStream();
        source.Save(pngStream, ImageFormat.Png);
        var png = pngStream.ToArray();

        var dib = ClipboardImageCodec.PngToDibV5(png);
        var restoredPng = ClipboardImageCodec.DibToPng(dib);

        Assert.NotNull(restoredPng);
        Assert.True(ClipboardImageCodec.HasTransparency(png));
        Assert.Equal(124 + 2 * 2 * 4, dib.Length);
        Assert.Equal(124u, BitConverter.ToUInt32(dib, 0));
        Assert.Equal(0x00FF0000u, BitConverter.ToUInt32(dib, 40));
        using var restored = new Bitmap(
            new MemoryStream(restoredPng!, writable: false));
        Assert.Equal(source.GetPixel(0, 0), restored.GetPixel(0, 0));
        Assert.Equal(source.GetPixel(1, 0), restored.GetPixel(1, 0));
        Assert.Equal(source.GetPixel(0, 1), restored.GetPixel(0, 1));
        Assert.Equal(source.GetPixel(1, 1), restored.GetPixel(1, 1));
    }

    [Fact]
    public void PngToDib_ProducesCompatibleRgbBitmap()
    {
        using var source = new Bitmap(3, 2, PixelFormat.Format24bppRgb);
        source.SetPixel(0, 0, Color.Red);
        source.SetPixel(2, 1, Color.Blue);
        using var pngStream = new MemoryStream();
        source.Save(pngStream, ImageFormat.Png);

        var dib = ClipboardImageCodec.PngToDib(pngStream.ToArray());
        var restored = ClipboardImageCodec.DibToPng(dib);

        Assert.NotNull(restored);
        Assert.False(ClipboardImageCodec.HasTransparency(pngStream.ToArray()));
        Assert.Equal(40, BitConverter.ToInt32(dib, 0));
        Assert.Equal(24, BitConverter.ToUInt16(dib, 14));
        using var bitmap = new Bitmap(
            new MemoryStream(restored!, writable: false));
        Assert.Equal(Color.Red.ToArgb(), bitmap.GetPixel(0, 0).ToArgb());
        Assert.Equal(Color.Blue.ToArgb(), bitmap.GetPixel(2, 1).ToArgb());
    }
}
