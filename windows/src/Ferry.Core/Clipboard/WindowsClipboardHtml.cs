using System.Globalization;
using System.Text;
using System.Text.RegularExpressions;

namespace Ferry.Core.Clipboard;

/**
 * Windows CF_HTML 与普通 HTML 片段之间的转换
 */
public static partial class WindowsClipboardHtml
{
    private const string HeaderFormat =
        "Version:0.9\r\n" +
        "StartHTML:{0:D10}\r\n" +
        "EndHTML:{1:D10}\r\n" +
        "StartFragment:{2:D10}\r\n" +
        "EndFragment:{3:D10}\r\n";

    private const string Prefix =
        "<html><body><!--StartFragment-->";

    private const string Suffix =
        "<!--EndFragment--></body></html>";

    public static string ExtractFragment(byte[] clipboardBytes)
    {
        var ascii = Encoding.ASCII.GetString(clipboardBytes);
        var startFragment = ReadOffset(ascii, "StartFragment");
        var endFragment = ReadOffset(ascii, "EndFragment");
        if (startFragment is not null &&
            endFragment is not null &&
            startFragment.Value >= 0 &&
            endFragment.Value >= startFragment.Value &&
            endFragment.Value <= clipboardBytes.Length)
        {
            return Encoding.UTF8.GetString(
                clipboardBytes,
                startFragment.Value,
                endFragment.Value - startFragment.Value)
                .TrimEnd('\0');
        }

        return Encoding.UTF8.GetString(clipboardBytes)
            .TrimEnd('\0');
    }

    public static byte[] WrapFragment(string html)
    {
        var fragment = Encoding.UTF8.GetBytes(html ?? string.Empty);
        var prefix = Encoding.UTF8.GetBytes(Prefix);
        var suffix = Encoding.UTF8.GetBytes(Suffix);
        var emptyHeader = string.Format(
            CultureInfo.InvariantCulture,
            HeaderFormat,
            0,
            0,
            0,
            0);
        var headerLength = Encoding.ASCII.GetByteCount(emptyHeader);
        var startHtml = headerLength;
        var startFragment = startHtml + prefix.Length;
        var endFragment = startFragment + fragment.Length;
        var endHtml = endFragment + suffix.Length;
        var header = Encoding.ASCII.GetBytes(string.Format(
            CultureInfo.InvariantCulture,
            HeaderFormat,
            startHtml,
            endHtml,
            startFragment,
            endFragment));
        var result = new byte[
            header.Length +
            prefix.Length +
            fragment.Length +
            suffix.Length];
        var offset = 0;
        Buffer.BlockCopy(header, 0, result, offset, header.Length);
        offset += header.Length;
        Buffer.BlockCopy(prefix, 0, result, offset, prefix.Length);
        offset += prefix.Length;
        Buffer.BlockCopy(fragment, 0, result, offset, fragment.Length);
        offset += fragment.Length;
        Buffer.BlockCopy(suffix, 0, result, offset, suffix.Length);
        return result;
    }

    private static int? ReadOffset(string header, string name)
    {
        var match = Regex.Match(
            header,
            $@"(?im)^{Regex.Escape(name)}:(\d+)");
        if (!match.Success ||
            !int.TryParse(
                match.Groups[1].Value,
                NumberStyles.None,
                CultureInfo.InvariantCulture,
                out var value))
        {
            return null;
        }

        return value;
    }
}
