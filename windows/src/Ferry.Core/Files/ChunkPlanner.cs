using Ferry.Core.Domain;

namespace Ferry.Core.Files;

/**
 * 文件分块规划与长度计算
 */
public static class ChunkPlanner
{
    public const int DefaultChunkSize = 32 * 1024 * 1024;
    public const int MaximumChunkSize = 64 * 1024 * 1024;

    public static int Count(long length, int chunkSize)
    {
        ValidateChunkSize(chunkSize);
        if (length < 0)
        {
            throw new ApiException(400, "invalid_file", "文件长度不能小于零");
        }

        if (length == 0)
        {
            return 0;
        }

        try
        {
            return checked((int)((length + chunkSize - 1) / chunkSize));
        }
        catch (OverflowException)
        {
            throw new ApiException(
                400,
                "invalid_manifest",
                "文件分块数量超出支持范围");
        }
    }

    public static long ChunkLength(
        long totalLength,
        int chunkSize,
        int index)
    {
        var count = Count(totalLength, chunkSize);
        if (index < 0 || index >= count)
        {
            throw new ApiException(404, "chunk_not_found", "分块不存在");
        }

        var offset = checked((long)index * chunkSize);
        return Math.Min(chunkSize, totalLength - offset);
    }

    public static long ChunkOffset(int chunkSize, int index)
    {
        return checked((long)chunkSize * index);
    }

    public static void ValidateManifest(
        long length,
        int chunkSize,
        IReadOnlyList<string> chunkHashes)
    {
        var expected = Count(length, chunkSize);
        if (chunkHashes.Count != expected)
        {
            throw new ApiException(
                400,
                "invalid_manifest",
                "分块摘要数量与文件长度不匹配");
        }
    }

    private static void ValidateChunkSize(int chunkSize)
    {
        if (chunkSize <= 0 || chunkSize > MaximumChunkSize)
        {
            throw new ApiException(
                400,
                "invalid_chunk_size",
                "分块大小必须在 1 字节到 64 MiB 之间");
        }
    }
}
