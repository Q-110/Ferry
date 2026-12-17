using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using Ferry.Core.Domain;
using Ferry.Core.Protocol;
using Ferry.Core.Storage;

namespace Ferry.Core.Clipboard;

/**
 * 剪贴板载荷保护接口
 */
public interface IClipboardDataProtector
{
    long ProtectionThresholdBytes
    {
        get;
    }

    byte[] Protect(byte[] plaintext);

    byte[] Unprotect(byte[] protectedData);
}

/**
 * 写入本地剪贴板的单个表示
 */
public sealed record ClipboardCaptureRepresentation(
    string AssetId,
    string MediaType,
    byte[] Content);

/**
 * 剪贴板快照与资产存储
 */
public sealed partial class ClipboardService
{
    public const long MaxRepresentationBytes = 64L * 1024 * 1024;
    public const long MaxSnapshotBytes = 128L * 1024 * 1024;
    private const long MaximumStoredAssetBytes =
        MaxRepresentationBytes + 1024 * 1024;
    private static readonly HashSet<string> AllowedMediaTypes =
        new(StringComparer.OrdinalIgnoreCase)
        {
            "text/plain",
            "text/html",
            "text/rtf",
            "image/png"
        };

    private readonly SemaphoreSlim _completionGate = new(1, 1);
    private readonly FerryDatabase _database;
    private readonly string _rootDirectory;
    private readonly IClipboardDataProtector _protector;
    private readonly TimeProvider _clock;
    private long _localCaptureSequence;
    private long _latestObservedSequence;

    public ClipboardService(
        FerryDatabase database,
        string dataDirectory,
        IClipboardDataProtector protector,
        TimeProvider? clock = null)
    {
        _database = database;
        _rootDirectory = Path.Combine(dataDirectory, "clipboard");
        _protector = protector;
        _clock = clock ?? TimeProvider.System;
        _localCaptureSequence = _database.GetMaxCaptureSequence();
        _latestObservedSequence = _localCaptureSequence;
    }

    public event Action<Guid>? SnapshotCompleted;

    public ClipboardSnapshot CreateSnapshot(CreateClipboardRequest request)
    {
        return CreateSnapshot(request, captureSequence: 0);
    }

    private ClipboardSnapshot CreateSnapshot(
        CreateClipboardRequest request,
        long captureSequence)
    {
        ValidateRequest(request);
        var id = Guid.NewGuid();
        var entity = new ClipboardEntity(
            id,
            request.Origin,
            request.CreatedAtUtc.ToUniversalTime(),
            false,
            NormalizeSourceFileName(request.SourceFileName),
            request.Representations
                .Select(
                    representation => representation with
                    {
                        AssetId = representation.AssetId.ToLowerInvariant(),
                        MediaType = representation.MediaType.ToLowerInvariant(),
                        Sha256 = representation.Sha256.ToLowerInvariant()
                    })
                .ToArray(),
            captureSequence);
        _database.CreateClipboard(entity);
        return entity.ToSnapshot();
    }

    public ClipboardSnapshot? GetSnapshot(Guid id)
    {
        return _database.GetClipboard(id)?.ToSnapshot();
    }

    public ClipboardSnapshot? GetLatest(ClipboardOrigin origin)
    {
        return _database.GetLatestClipboard(origin)?.ToSnapshot();
    }

    public void ClearLatest(ClipboardOrigin origin)
    {
        _database.ClearLatestClipboard(origin);
    }

    /**
     * 列出指定来源最近若干条已完成的剪贴板快照
     */
    public IReadOnlyList<ClipboardSnapshot> ListRecent(
        ClipboardOrigin origin,
        int limit)
    {
        return _database.ListRecentClipboards(origin, limit)
            .Select(entity => entity.ToSnapshot())
            .ToArray();
    }

    /**
     * 读取剪贴板快照中的纯文本预览 非文本返回 null 失败也返回 null
     */
    public string? GetTextPreview(Guid id)
    {
        try
        {
            var snapshot = RequireSnapshot(id);
            var text = snapshot.Representations.FirstOrDefault(
                item => string.Equals(
                    item.MediaType,
                    "text/plain",
                    StringComparison.OrdinalIgnoreCase));
            if (text is null || text.Length > MaxRepresentationBytes)
            {
                return null;
            }

            var content = ReadAsset(id, text.AssetId);
            var value = Encoding.UTF8.GetString(content);
            return value.Length <= 500
                ? value
                : value[..500] + "…";
        }
        catch
        {
            return null;
        }
    }

    /**
     * 删除单条剪贴板快照 仅限指定来源 不存在或来源不符返回 false
     */
    public bool DeleteSnapshot(
        Guid id,
        ClipboardOrigin origin)
    {
        var snapshot = _database.GetClipboard(id);
        if (snapshot is null || snapshot.Origin != origin)
        {
            return false;
        }

        DeleteSnapshot(id);
        return true;
    }

    /**
     * 清空指定来源的全部剪贴板快照
     */
    public void ClearHistory(ClipboardOrigin origin)
    {
        foreach (var id in _database.ListClipboardIds(origin))
        {
            DeleteSnapshot(id);
        }
    }

    public void ObserveCaptureSequence(long sequence)
    {
        if (sequence <= 0)
        {
            return;
        }

        while (true)
        {
            var current = Volatile.Read(ref _latestObservedSequence);
            if (current >= sequence)
            {
                return;
            }

            if (Interlocked.CompareExchange(
                ref _latestObservedSequence,
                sequence,
                current) == current)
            {
                return;
            }
        }
    }

    public async Task<ClipboardSnapshot> UploadAssetAsync(
        Guid id,
        string assetId,
        Stream input,
        CancellationToken cancellationToken)
    {
        var snapshot = RequireSnapshot(id);
        var representation = snapshot.Representations.FirstOrDefault(
            item => string.Equals(
                item.AssetId,
                assetId,
                StringComparison.OrdinalIgnoreCase));
        if (representation is null)
        {
            throw new ApiException(404, "asset_not_found", "剪贴板表示不存在");
        }

        if (representation.Length > MaxRepresentationBytes)
        {
            throw ClipboardTooLarge();
        }

        if (snapshot.Complete)
        {
            return snapshot.ToSnapshot();
        }

        var directory = GetSnapshotDirectory(id);
        Directory.CreateDirectory(directory);
        var assetPath = GetAssetPath(id, representation.AssetId);
        if (!File.Exists(assetPath))
        {
            var rawPath = Path.Combine(
                directory,
                $".upload-{Guid.NewGuid():N}.raw");
            var storedPath = Path.Combine(
                directory,
                $".stored-{Guid.NewGuid():N}.tmp");
            try
            {
                var digest = await ReceiveVerifiedAsync(
                    input,
                    representation.Length,
                    rawPath,
                    cancellationToken);
                if (!string.Equals(
                    digest,
                    representation.Sha256,
                    StringComparison.OrdinalIgnoreCase))
                {
                    throw new ApiException(
                        400,
                        "checksum_mismatch",
                        "剪贴板表示摘要不匹配");
                }

                await WriteStoredAssetAsync(
                    rawPath,
                    storedPath,
                    representation.Length,
                    cancellationToken);
                File.Move(storedPath, assetPath, overwrite: true);
            }
            finally
            {
                TryDelete(rawPath);
                TryDelete(storedPath);
            }
        }

        if (AllAssetsExist(snapshot) &&
            await CompleteIfReadyAsync(id))
        {
            return snapshot.ToSnapshot() with
            {
                Complete = true
            };
        }

        return RequireSnapshot(id).ToSnapshot();
    }

    public byte[] ReadAsset(
        Guid id,
        string assetId)
    {
        var snapshot = RequireSnapshot(id);
        if (!snapshot.Complete)
        {
            throw new ApiException(404, "asset_not_found", "剪贴板表示尚未就绪");
        }

        var representation = snapshot.Representations.FirstOrDefault(
            item => string.Equals(
                item.AssetId,
                assetId,
                StringComparison.OrdinalIgnoreCase));
        if (representation is null)
        {
            throw new ApiException(404, "asset_not_found", "剪贴板表示不存在");
        }

        if (representation.Length > MaxRepresentationBytes)
        {
            throw ClipboardTooLarge();
        }

        var path = GetAssetPath(id, representation.AssetId);
        if (!File.Exists(path))
        {
            throw new ApiException(404, "asset_not_found", "剪贴板表示文件不存在");
        }

        if (new FileInfo(path).Length > MaximumStoredAssetBytes)
        {
            throw new InvalidDataException("剪贴板文件超过允许大小");
        }

        var stored = File.ReadAllBytes(path);
        if (stored.Length == 0)
        {
            throw new InvalidDataException("剪贴板文件格式无效");
        }

        var content = stored[0] == 1
            ? _protector.Unprotect(stored[1..])
            : stored[1..];
        var digest = Convert.ToHexString(SHA256.HashData(content))
            .ToLowerInvariant();
        if (content.LongLength != representation.Length ||
            !string.Equals(digest, representation.Sha256, StringComparison.OrdinalIgnoreCase))
        {
            throw new InvalidDataException("剪贴板文件校验失败");
        }

        return content;
    }

    public IReadOnlyDictionary<string, byte[]> ReadAllAssets(Guid id)
    {
        var snapshot = RequireSnapshot(id);
        long totalLength = 0;
        foreach (var representation in snapshot.Representations)
        {
            if (representation.Length > MaxRepresentationBytes)
            {
                throw ClipboardTooLarge();
            }

            totalLength = checked(totalLength + representation.Length);
            if (totalLength > MaxSnapshotBytes)
            {
                throw ClipboardTooLarge();
            }
        }

        var result = new Dictionary<string, byte[]>(
            StringComparer.OrdinalIgnoreCase);
        foreach (var representation in snapshot.Representations)
        {
            result[representation.AssetId] = ReadAsset(id, representation.AssetId);
        }

        return result;
    }

    public async Task<ClipboardSnapshot> SaveLocalAsync(
        ClipboardOrigin origin,
        DateTimeOffset createdAtUtc,
        string? sourceFileName,
        IReadOnlyList<ClipboardCaptureRepresentation> representations,
        CancellationToken cancellationToken = default,
        long? captureSequence = null)
    {
        if (representations.Count == 0)
        {
            throw new ArgumentException("至少需要一个剪贴板表示", nameof(representations));
        }

        var request = new CreateClipboardRequest(
            origin,
            createdAtUtc,
            sourceFileName,
            representations
                .Select(
                    representation => new ClipboardRepresentation(
                        representation.AssetId,
                        representation.MediaType,
                        representation.Content.LongLength,
                        Convert.ToHexString(
                            SHA256.HashData(representation.Content))
                            .ToLowerInvariant()))
                .ToArray());
        var sequence = ReserveCaptureSequence(captureSequence);
        ObserveCaptureSequence(sequence);
        var snapshot = CreateSnapshot(request, sequence);
        try
        {
            foreach (var representation in representations)
            {
                await using var stream =
                    new MemoryStream(representation.Content, writable: false);
                snapshot = await UploadAssetAsync(
                    snapshot.Id,
                    representation.AssetId,
                    stream,
                    cancellationToken);
            }

            return snapshot;
        }
        catch
        {
            DeleteSnapshot(snapshot.Id);
            throw;
        }
    }

    public void DeleteSnapshot(Guid id)
    {
        _database.DeleteClipboard(id);
        TryDeleteDirectory(GetSnapshotDirectory(id));
    }

    private async Task<bool> CompleteIfReadyAsync(Guid id)
    {
        await _completionGate.WaitAsync();
        var completed = false;
        try
        {
            var entity = _database.GetClipboard(id);
            if (entity is null || entity.Complete)
            {
                return false;
            }

            if (!AllAssetsExist(entity))
            {
                return false;
            }

            var now = _clock.GetUtcNow();
            var previous = _database.GetLatestClipboard(entity.Origin);
            if (previous is not null &&
                previous.Id != id &&
                entity.CaptureSequence > 0 &&
                (previous.CaptureSequence > entity.CaptureSequence ||
                 Volatile.Read(ref _latestObservedSequence) >
                 entity.CaptureSequence))
            {
                DeleteSnapshot(id);
                return true;
            }

            if (previous is null &&
                entity.CaptureSequence > 0 &&
                Volatile.Read(ref _latestObservedSequence) >
                entity.CaptureSequence)
            {
                DeleteSnapshot(id);
                return true;
            }

            _database.CompleteClipboard(id, entity.Origin, now);
            foreach (var pruned in _database.PruneClipboards(
                entity.Origin,
                10))
            {
                TryDeleteDirectory(GetSnapshotDirectory(pruned));
            }

            completed = true;
        }
        finally
        {
            _completionGate.Release();
        }

        if (completed)
        {
            try
            {
                SnapshotCompleted?.Invoke(id);
            }
            catch
            {
            }
        }

        return false;
    }

    private async Task WriteStoredAssetAsync(
        string rawPath,
        string storedPath,
        long length,
        CancellationToken cancellationToken)
    {
        var protect = length <= _protector.ProtectionThresholdBytes;
        await using var output = new FileStream(
            storedPath,
            new FileStreamOptions
            {
                Mode = FileMode.CreateNew,
                Access = FileAccess.Write,
                Share = FileShare.None,
                Options = FileOptions.Asynchronous,
                PreallocationSize = length + 1
            });
        output.WriteByte(protect ? (byte)1 : (byte)0);
        if (protect)
        {
            var raw = await File.ReadAllBytesAsync(rawPath, cancellationToken);
            var protectedBytes = _protector.Protect(raw);
            await output.WriteAsync(protectedBytes, cancellationToken);
        }
        else
        {
            await using var source = new FileStream(
                rawPath,
                FileMode.Open,
                FileAccess.Read,
                FileShare.Read,
                1024 * 1024,
                FileOptions.Asynchronous | FileOptions.SequentialScan);
            await source.CopyToAsync(output, 1024 * 1024, cancellationToken);
        }

        await output.FlushAsync(cancellationToken);
        output.Flush(flushToDisk: true);
    }

    private static async Task<string> ReceiveVerifiedAsync(
        Stream input,
        long expectedLength,
        string path,
        CancellationToken cancellationToken)
    {
        using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        await using var output = new FileStream(
            path,
            new FileStreamOptions
            {
                Mode = FileMode.CreateNew,
                Access = FileAccess.Write,
                Share = FileShare.None,
                Options = FileOptions.Asynchronous,
                PreallocationSize = expectedLength
            });
        var buffer = new byte[1024 * 1024];
        long total = 0;
        while (true)
        {
            var read = await input.ReadAsync(buffer, cancellationToken);
            if (read == 0)
            {
                break;
            }

            total += read;
            if (total > expectedLength)
            {
                throw new ApiException(
                    400,
                    "invalid_length",
                    "剪贴板表示长度超过清单声明");
            }

            hash.AppendData(buffer, 0, read);
            await output.WriteAsync(buffer.AsMemory(0, read), cancellationToken);
        }

        await output.FlushAsync(cancellationToken);
        output.Flush(flushToDisk: true);
        if (total != expectedLength)
        {
            throw new ApiException(
                400,
                "invalid_length",
                "剪贴板表示长度与清单不匹配");
        }

        return Convert.ToHexString(hash.GetHashAndReset()).ToLowerInvariant();
    }

    private ClipboardEntity RequireSnapshot(Guid id)
    {
        return _database.GetClipboard(id) ??
            throw new ApiException(404, "clipboard_not_found", "剪贴板快照不存在");
    }

    private bool AllAssetsExist(ClipboardEntity snapshot)
    {
        return snapshot.Representations.All(
            representation => File.Exists(
                GetAssetPath(snapshot.Id, representation.AssetId)));
    }

    private bool AllAssetsExist(ClipboardSnapshot snapshot)
    {
        return snapshot.Representations.All(
            representation => File.Exists(
                GetAssetPath(snapshot.Id, representation.AssetId)));
    }

    private string GetSnapshotDirectory(Guid id)
    {
        return Path.Combine(_rootDirectory, id.ToString("N"));
    }

    private string GetAssetPath(
        Guid id,
        string assetId)
    {
        return Path.Combine(
            GetSnapshotDirectory(id),
            assetId.ToLowerInvariant() + ".bin");
    }

    private static string? NormalizeSourceFileName(string? name)
    {
        if (string.IsNullOrWhiteSpace(name))
        {
            return null;
        }

        return Ferry.Core.Files.FileNamePolicy.Sanitize(name);
    }

    private static void ValidateRequest(CreateClipboardRequest request)
    {
        if (request.Representations is null || request.Representations.Count == 0)
        {
            throw new ApiException(400, "invalid_clipboard", "剪贴板至少需要一个表示");
        }

        if (request.CreatedAtUtc == default)
        {
            throw new ApiException(400, "invalid_clipboard", "剪贴板创建时间无效");
        }

        var assetIds = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var mediaTypes = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        long totalLength = 0;
        foreach (var representation in request.Representations)
        {
            if (!AssetIdPattern().IsMatch(representation.AssetId) ||
                !assetIds.Add(representation.AssetId) ||
                !AllowedMediaTypes.Contains(representation.MediaType) ||
                !mediaTypes.Add(representation.MediaType) ||
                representation.Length < 0 ||
                !Sha256Pattern().IsMatch(representation.Sha256))
            {
                throw new ApiException(
                    400,
                    "invalid_clipboard",
                    "剪贴板表示元数据无效");
            }

            if (representation.Length > MaxRepresentationBytes)
            {
                throw ClipboardTooLarge();
            }

            totalLength = checked(totalLength + representation.Length);
            if (totalLength > MaxSnapshotBytes)
            {
                throw ClipboardTooLarge();
            }
        }
    }

    private long ReserveCaptureSequence(long? requested)
    {
        if (requested is null)
        {
            return Interlocked.Increment(ref _localCaptureSequence);
        }

        var sequence = requested.Value;
        while (true)
        {
            var current = Volatile.Read(ref _localCaptureSequence);
            if (current >= sequence)
            {
                return sequence;
            }

            if (Interlocked.CompareExchange(
                ref _localCaptureSequence,
                sequence,
                current) == current)
            {
                return sequence;
            }
        }
    }

    private static ApiException ClipboardTooLarge()
    {
        return new ApiException(
            413,
            "clipboard_too_large",
            "剪贴板单个表示不能超过 64 MiB 且总量不能超过 128 MiB");
    }

    private static void TryDelete(string path)
    {
        try
        {
            if (File.Exists(path))
            {
                File.Delete(path);
            }
        }
        catch
        {
        }
    }

    private static void TryDeleteDirectory(string path)
    {
        try
        {
            if (Directory.Exists(path))
            {
                Directory.Delete(path, recursive: true);
            }
        }
        catch
        {
        }
    }

    [GeneratedRegex("^[a-z0-9-]{1,64}$", RegexOptions.CultureInvariant)]
    private static partial Regex AssetIdPattern();

    [GeneratedRegex("^[0-9a-fA-F]{64}$", RegexOptions.CultureInvariant)]
    private static partial Regex Sha256Pattern();
}
