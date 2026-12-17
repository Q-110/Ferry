using System.Security.Cryptography;

namespace Ferry.Core.Files;

/**
 * 文件整文件与分块摘要
 */
public sealed record FileDigest(
    long Length,
    string Sha256,
    IReadOnlyList<string> ChunkHashes);

/**
 * 流式摘要计算
 */
public static class FileHasher
{
    public static async Task<FileDigest> ComputeAsync(
        string path,
        int chunkSize,
        CancellationToken cancellationToken = default)
    {
        await using var stream = new FileStream(
            path,
            FileMode.Open,
            FileAccess.Read,
            FileShare.Read,
            1024 * 1024,
            FileOptions.Asynchronous |
            FileOptions.SequentialScan);
        var length = stream.Length;
        using var wholeHash = IncrementalHash.CreateHash(
            HashAlgorithmName.SHA256);
        var hashes = new List<string>();
        var buffer = new byte[1024 * 1024];
        long remaining = length;
        while (remaining > 0)
        {
            var expectedChunk = (int)Math.Min(chunkSize, remaining);
            using var chunkHash = IncrementalHash.CreateHash(
                HashAlgorithmName.SHA256);
            var chunkRemaining = expectedChunk;
            while (chunkRemaining > 0)
            {
                var wanted = Math.Min(buffer.Length, chunkRemaining);
                var read = await stream.ReadAsync(
                    buffer.AsMemory(0, wanted),
                    cancellationToken);
                if (read == 0)
                {
                    throw new IOException("读取文件时提前到达末尾");
                }

                chunkHash.AppendData(buffer, 0, read);
                wholeHash.AppendData(buffer, 0, read);
                chunkRemaining -= read;
                remaining -= read;
            }

            hashes.Add(Convert.ToHexString(chunkHash.GetHashAndReset())
                .ToLowerInvariant());
        }

        if (stream.Position != length)
        {
            throw new IOException("计算摘要期间文件长度发生变化");
        }

        return new FileDigest(
            length,
            Convert.ToHexString(wholeHash.GetHashAndReset())
                .ToLowerInvariant(),
            hashes);
    }
}
