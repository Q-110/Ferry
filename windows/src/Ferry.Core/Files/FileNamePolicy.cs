using System.Text;

namespace Ferry.Core.Files;

/**
 * 接收文件名清理与重名处理
 */
public static class FileNamePolicy
{
    private static readonly HashSet<string> ReservedNames =
        new(StringComparer.OrdinalIgnoreCase)
        {
            "CON",
            "PRN",
            "AUX",
            "NUL",
            "COM1",
            "COM2",
            "COM3",
            "COM4",
            "COM5",
            "COM6",
            "COM7",
            "COM8",
            "COM9",
            "LPT1",
            "LPT2",
            "LPT3",
            "LPT4",
            "LPT5",
            "LPT6",
            "LPT7",
            "LPT8",
            "LPT9"
        };

    public static string Sanitize(string? requestedName)
    {
        var name = requestedName ?? string.Empty;
        name = name.Replace('\\', '/');
        var lastSlash = name.LastIndexOf('/');
        if (lastSlash >= 0)
        {
            name = name[(lastSlash + 1)..];
        }

        var invalid = Path.GetInvalidFileNameChars();
        var builder = new StringBuilder(name.Length);
        foreach (var character in name)
        {
            if (character < 32 || invalid.Contains(character))
            {
                builder.Append('_');
            }
            else
            {
                builder.Append(character);
            }
        }

        name = builder.ToString().Trim().TrimEnd('.', ' ');
        if (name.Length == 0)
        {
            name = "file";
        }

        var stem = Path.GetFileNameWithoutExtension(name);
        if (ReservedNames.Contains(stem))
        {
            name = "_" + name;
        }

        if (name.Length > 240)
        {
            var extension = Path.GetExtension(name);
            if (extension.Length > 40)
            {
                extension = string.Empty;
            }

            var stemLength = 240 - extension.Length;
            name = name[..stemLength] + extension;
        }

        return name;
    }

    public static string GetUniquePath(
        string directory,
        string fileName)
    {
        var candidate = Path.Combine(directory, fileName);
        if (!File.Exists(candidate) && !Directory.Exists(candidate))
        {
            return candidate;
        }

        var stem = Path.GetFileNameWithoutExtension(fileName);
        var extension = Path.GetExtension(fileName);
        for (var suffix = 1; suffix < int.MaxValue; suffix++)
        {
            candidate = Path.Combine(
                directory,
                $"{stem} ({suffix}){extension}");
            if (!File.Exists(candidate) && !Directory.Exists(candidate))
            {
                return candidate;
            }
        }

        throw new IOException("无法生成不重名的目标路径");
    }
}
