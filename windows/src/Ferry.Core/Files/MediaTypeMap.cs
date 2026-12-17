namespace Ferry.Core.Files;

/**
 * 常见文件扩展名到媒体类型的映射
 */
public static class MediaTypeMap
{
    private static readonly Dictionary<string, string> Types =
        new(StringComparer.OrdinalIgnoreCase)
        {
            [".txt"] = "text/plain",
            [".md"] = "text/markdown",
            [".html"] = "text/html",
            [".htm"] = "text/html",
            [".rtf"] = "application/rtf",
            [".pdf"] = "application/pdf",
            [".jpg"] = "image/jpeg",
            [".jpeg"] = "image/jpeg",
            [".png"] = "image/png",
            [".heic"] = "image/heic",
            [".heif"] = "image/heif",
            [".gif"] = "image/gif",
            [".webp"] = "image/webp",
            [".mp4"] = "video/mp4",
            [".mov"] = "video/quicktime",
            [".m4v"] = "video/x-m4v",
            [".mp3"] = "audio/mpeg",
            [".m4a"] = "audio/mp4",
            [".zip"] = "application/zip",
            [".7z"] = "application/x-7z-compressed",
            [".rar"] = "application/vnd.rar",
            [".docx"] = "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
            [".xlsx"] = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
            [".pptx"] = "application/vnd.openxmlformats-officedocument.presentationml.presentation"
        };

    public static string FromPath(string path)
    {
        var extension = Path.GetExtension(path);
        return Types.TryGetValue(extension, out var mediaType)
            ? mediaType
            : "application/octet-stream";
    }
}
