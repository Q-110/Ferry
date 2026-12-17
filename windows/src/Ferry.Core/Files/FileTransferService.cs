using System.Security.Cryptography;
using System.Text.RegularExpressions;
using Ferry.Core.Domain;
using Ferry.Core.Protocol;
using Ferry.Core.Settings;
using Ferry.Core.Storage;

namespace Ferry.Core.Files;

/**
 * 可下载的原始分块信息
 */
public sealed record OutgoingChunkInfo(
    string SourcePath,
    long Offset,
    long Length,
    string Sha256);

/**
 * 文件传输清单 分块续传与原子落盘
 */
public sealed partial class FileTransferService
{
    private const long SpaceReserveBytes = 64L * 1024 * 1024;
    private readonly object _stateGate = new();
    private readonly object _nameGate = new();
    private readonly SemaphoreSlim _outboundGate = new(1, 1);
    private readonly SemaphoreSlim _createGate = new(1, 1);
    private readonly Dictionary<string, SemaphoreSlim> _chunkGates = new();
    private readonly Dictionary<Guid, AsyncTransferLock> _transferLocks = new();
    private readonly FerryDatabase _database;
    private readonly IFerrySettings _settings;
    private readonly IDiskSpaceInspector _spaceInspector;
    private readonly TimeProvider _clock;
    private readonly string _stagingRoot;

    public FileTransferService(
        FerryDatabase database,
        IFerrySettings settings,
        IDiskSpaceInspector? spaceInspector = null,
        TimeProvider? clock = null)
    {
        _database = database;
        _settings = settings;
        _spaceInspector = spaceInspector ?? new DriveDiskSpaceInspector();
        _clock = clock ?? TimeProvider.System;
        _stagingRoot = Path.Combine(settings.DataDirectory, "transfers");
        CleanupOrphanedTransfers();
    }

    public IReadOnlyList<FileTransfer> ListTransfers()
    {
        return _database.ListTransfers()
            .Select(transfer => transfer.ToDto())
            .ToArray();
    }

    public FileTransfer GetTransfer(Guid id)
    {
        return RequireTransfer(id).ToDto();
    }

    public async Task<FileTransfer> EnqueueOutboundAsync(
        string sourcePath,
        CancellationToken cancellationToken = default)
    {
        return await EnqueueAsync(
            sourcePath,
            TransferSourceKind.Clipboard,
            cancellationToken);
    }

    public async Task<FileTransfer> EnqueueSelectedAsync(
        string sourcePath,
        CancellationToken cancellationToken = default)
    {
        return await EnqueueAsync(
            sourcePath,
            TransferSourceKind.Selected,
            cancellationToken);
    }

    private async Task<FileTransfer> EnqueueAsync(
        string sourcePath,
        TransferSourceKind sourceKind,
        CancellationToken cancellationToken)
    {
        await _outboundGate.WaitAsync(cancellationToken);
        try
        {
            return await EnqueueOutboundCoreAsync(
                sourcePath,
                sourceKind,
                cancellationToken);
        }
        finally
        {
            _outboundGate.Release();
        }
    }

    public async Task<IReadOnlyList<FileTransfer>> ReplaceClipboardImagesAsync(
        IReadOnlyList<string> sourcePaths,
        CancellationToken cancellationToken = default)
    {
        await _outboundGate.WaitAsync(cancellationToken);
        try
        {
            var previousImageIds = _database.ListTransfers()
                .Where(
                    transfer =>
                        transfer.Direction == TransferDirection.ToIphone &&
                        transfer.SourceKind == TransferSourceKind.Clipboard &&
                        transfer.State != TransferState.Completed &&
                        transfer.MediaType.StartsWith(
                            "image/",
                            StringComparison.OrdinalIgnoreCase))
                .Select(transfer => transfer.Id)
                .ToArray();
            foreach (var previousId in previousImageIds)
            {
                await DeleteAsync(previousId);
            }

            var result = new List<FileTransfer>(sourcePaths.Count);
            foreach (var sourcePath in sourcePaths)
            {
                cancellationToken.ThrowIfCancellationRequested();
                result.Add(await EnqueueOutboundCoreAsync(
                    sourcePath,
                    TransferSourceKind.Clipboard,
                    cancellationToken));
            }

            return result;
        }
        finally
        {
            _outboundGate.Release();
        }
    }

    private async Task<FileTransfer> EnqueueOutboundCoreAsync(
        string sourcePath,
        TransferSourceKind sourceKind,
        CancellationToken cancellationToken)
    {
        var fullPath = Path.GetFullPath(sourcePath);
        if (!File.Exists(fullPath))
        {
            throw new FileNotFoundException("待发送文件不存在", fullPath);
        }

        var fileInfo = new FileInfo(fullPath);
        var computed = await FileHasher.ComputeAsync(
            fullPath,
            ChunkPlanner.DefaultChunkSize,
            cancellationToken);
        var now = _clock.GetUtcNow();
        var transfer = new TransferEntity(
            Guid.NewGuid(),
            TransferDirection.ToIphone,
            TransferState.Ready,
            FileNamePolicy.Sanitize(fileInfo.Name),
            MediaTypeMap.FromPath(fullPath),
            computed.Length,
            fileInfo.LastWriteTimeUtc,
            computed.Sha256,
            ChunkPlanner.DefaultChunkSize,
            computed.ChunkHashes,
            [],
            now,
            fullPath,
            null,
            null,
            sourceKind);
        _database.CreateTransfer(transfer);
        _database.AddEvent(EventTypes.File, transfer.Id, now);
        return transfer.ToDto();
    }

    public async Task<FileTransfer> CreateIncomingAsync(
        CreateFileRequest request,
        CancellationToken cancellationToken = default)
    {
        if (request.Direction != TransferDirection.ToWindows)
        {
            throw new ApiException(
                400,
                "invalid_direction",
                "手机只能创建发往 Windows 的文件清单");
        }

        ValidateCreateRequest(request);
        var normalizedName = FileNamePolicy.Sanitize(request.Name);
        var mediaType = string.IsNullOrWhiteSpace(request.MediaType)
            ? "application/octet-stream"
            : request.MediaType.Trim().ToLowerInvariant();
        await _createGate.WaitAsync(cancellationToken);
        try
        {
            var transferId = Guid.NewGuid();
            var inbox = EnsureInbox();
            var partialDirectory = Path.Combine(inbox, ".ferry-part");
            EnsurePartialDirectory(partialDirectory);
            var partialPath = Path.Combine(
                partialDirectory,
                transferId.ToString("N") + ".partial");
            EnsureIncomingSpace(request.Length);
            var now = _clock.GetUtcNow();
            var transfer = new TransferEntity(
                transferId,
                TransferDirection.ToWindows,
                TransferState.Uploading,
                normalizedName,
                mediaType,
                request.Length,
                request.LastModifiedUtc.ToUniversalTime(),
                request.Sha256.ToLowerInvariant(),
                request.ChunkSize,
                request.ChunkHashes
                    .Select(hash => hash.ToLowerInvariant())
                    .ToArray(),
                [],
                now,
                null,
                partialPath,
                null,
                TransferSourceKind.Remote);
            _database.CreateTransfer(transfer);
            _database.AddEvent(EventTypes.File, transfer.Id, now);
            return transfer.ToDto();
        }
        finally
        {
            _createGate.Release();
        }
    }

    public async Task<FileTransfer> UploadChunkAsync(
        Guid id,
        int index,
        Stream input,
        CancellationToken cancellationToken = default)
    {
        var gate = GetChunkGate(id, index);
        await gate.WaitAsync(cancellationToken);
        IDisposable lease;
        try
        {
            lease = await GetTransferLock(id).AcquireReadAsync(
                cancellationToken);
        }
        catch
        {
            gate.Release();
            throw;
        }

        try
        {
            var transfer = RequireTransfer(id);
            if (transfer.Direction != TransferDirection.ToWindows)
            {
                throw new ApiException(400, "invalid_direction", "该传输不接受上传分块");
            }

            var expectedLength = ChunkPlanner.ChunkLength(
                transfer.Length,
                transfer.ChunkSize,
                index);
            if (transfer.State == TransferState.Completed)
            {
                return transfer.ToDto();
            }

            if (transfer.State != TransferState.Uploading)
            {
                throw new ApiException(409, "transfer_not_uploading", "传输已取消或已失败");
            }

            if (transfer.CompletedChunks.Contains(index))
            {
                return transfer.ToDto();
            }

            var directory = GetChunksDirectory(id);
            Directory.CreateDirectory(directory);
            EnsureStagingSpace(expectedLength);
            var incomingPath = Path.Combine(
                directory,
                $".chunk-{index}-{Guid.NewGuid():N}.incoming");
            var finalPath = GetChunkPath(id, index);
            try
            {
                try
                {
                    var received = await ReceiveChunkAsync(
                        input,
                        expectedLength,
                        incomingPath,
                        cancellationToken);
                    if (received.Length != expectedLength ||
                        !string.Equals(
                            received.Sha256,
                            transfer.ChunkHashes[index],
                            StringComparison.OrdinalIgnoreCase))
                    {
                        throw new ApiException(
                            400,
                            "checksum_mismatch",
                            "文件分块长度或摘要不匹配");
                    }

                    try
                    {
                        File.Move(incomingPath, finalPath, overwrite: true);
                    }
                    catch (IOException exception)
                    {
                        throw StorageWriteException.From(exception);
                    }
                    var committed = false;
                    try
                    {
                        lock (_stateGate)
                        {
                            transfer = RequireTransfer(id);
                            if (transfer.State != TransferState.Uploading)
                            {
                                throw new ApiException(
                                    409,
                                    "transfer_not_uploading",
                                    "传输已取消或已失败");
                            }

                            var completed = transfer.CompletedChunks
                                .Append(index)
                                .Distinct()
                                .Order()
                                .ToArray();
                            transfer = transfer with
                            {
                                CompletedChunks = completed
                            };
                            _database.UpdateTransfer(transfer);
                            committed = true;
                            return transfer.ToDto();
                        }
                    }
                    finally
                    {
                        if (!committed)
                        {
                            TryDeleteFile(finalPath);
                        }
                    }
                }
                catch (StorageWriteException)
                    when (!cancellationToken.IsCancellationRequested)
                {
                    throw new ApiException(
                        507,
                        "insufficient_storage",
                        "写入文件分块时存储空间不足");
                }
            }
            finally
            {
                TryDeleteFile(incomingPath);
                TryDeleteEmptyDirectory(directory);
            }
        }
        finally
        {
            lease.Dispose();
            gate.Release();
        }
    }

    public async Task<FileTransfer> CompleteAsync(
        Guid id,
        CancellationToken cancellationToken = default)
    {
        using var lease = await GetTransferLock(id).AcquireWriteAsync(
            cancellationToken);
        var transfer = RequireTransfer(id);
        if (transfer.State == TransferState.Completed)
        {
            return transfer.ToDto();
        }

        if (transfer.Direction == TransferDirection.ToIphone)
        {
            if (transfer.State is TransferState.Canceled or TransferState.Failed)
            {
                throw new ApiException(409, "transfer_not_completable", "传输状态不能完成");
            }

            return MarkCompletedReceipt(transfer);
        }

        if (transfer.State != TransferState.Uploading)
        {
            throw new ApiException(409, "transfer_not_completable", "传输状态不能完成");
        }

        var expectedChunks = ChunkPlanner.Count(
            transfer.Length,
            transfer.ChunkSize);
        var hasAllChunks =
            transfer.CompletedChunks.Count == expectedChunks &&
            Enumerable.Range(0, expectedChunks)
                .All(index => File.Exists(GetChunkPath(id, index)));
        if (!hasAllChunks)
        {
            throw new ApiException(422, "chunks_incomplete", "文件分块尚未全部上传");
        }

        EnsureAssemblySpace(transfer);
        var partialPath = transfer.DestinationPath ??
            throw new InvalidOperationException("接收文件临时路径缺失");
        Directory.CreateDirectory(Path.GetDirectoryName(partialPath)!);
        string? movedDestination = null;
        try
        {
            var assembled = await AssembleAsync(
                transfer,
                partialPath,
                cancellationToken);
            if (assembled.Length != transfer.Length ||
                !string.Equals(
                    assembled.Sha256,
                    transfer.Sha256,
                    StringComparison.OrdinalIgnoreCase))
            {
                MarkFailed(transfer, "整文件摘要或长度不匹配");
                throw new ApiException(
                    422,
                    "checksum_mismatch",
                    "整文件摘要或长度不匹配");
            }

            var partialDirectory = Path.GetDirectoryName(partialPath) ??
                throw new InvalidOperationException("接收文件临时目录缺失");
            var inbox = Path.GetDirectoryName(partialDirectory) ??
                throw new InvalidOperationException("收件目录缺失");
            Directory.CreateDirectory(inbox);
            EnsurePartialDirectory(partialDirectory);
            File.SetLastWriteTimeUtc(
                partialPath,
                transfer.LastModifiedUtc.UtcDateTime);
            string destination;
            lock (_nameGate)
            {
                destination = FileNamePolicy.GetUniquePath(
                    inbox,
                    transfer.Name);
                File.Move(partialPath, destination, overwrite: false);
                movedDestination = destination;
            }

            var stateSaved = false;
            try
            {
                lock (_stateGate)
                {
                    transfer = transfer with
                    {
                        State = TransferState.Completed,
                        DestinationPath = destination,
                        Error = null
                    };
                    _database.UpdateTransfer(transfer);
                    stateSaved = true;
                    _database.AddEvent(
                        EventTypes.File,
                        transfer.Id,
                        _clock.GetUtcNow());
                }
            }
            finally
            {
                if (!stateSaved && movedDestination is not null)
                {
                    TryDeleteFile(movedDestination);
                }
            }

            TryDeleteDirectory(GetChunksDirectory(id));
            TryDeleteEmptyDirectory(partialDirectory);
            return transfer.ToDto();
        }
        catch (ApiException)
        {
            TryDeleteFile(partialPath);
            TryDeleteEmptyDirectory(
                Path.GetDirectoryName(partialPath) ??
                string.Empty);
            throw;
        }
        catch (OperationCanceledException)
        {
            TryDeleteFile(partialPath);
            TryDeleteEmptyDirectory(
                Path.GetDirectoryName(partialPath) ??
                string.Empty);
            throw;
        }
        catch (IOException) when (!cancellationToken.IsCancellationRequested)
        {
            TryDeleteFile(partialPath);
            TryDeleteEmptyDirectory(
                Path.GetDirectoryName(partialPath) ??
                string.Empty);
            throw new ApiException(
                507,
                "insufficient_storage",
                "拼装文件时存储空间不足");
        }
    }

    public async Task<FileTransfer> CancelAsync(Guid id)
    {
        using var lease = await GetTransferLock(id).AcquireWriteAsync(
            CancellationToken.None);
        var transfer = RequireTransfer(id);
        if (transfer.State == TransferState.Completed)
        {
            return transfer.ToDto();
        }

        if (transfer.State == TransferState.Canceled)
        {
            return transfer.ToDto();
        }

        transfer = transfer with
        {
            State = TransferState.Canceled,
            Error = null
        };
        _database.UpdateTransfer(transfer);
        _database.AddEvent(
            EventTypes.File,
            transfer.Id,
            _clock.GetUtcNow());
        CleanupTransferFiles(transfer);
        return transfer.ToDto();
    }

    public async Task DeleteAsync(Guid id)
    {
        using var lease = await GetTransferLock(id).AcquireWriteAsync(
            CancellationToken.None);
        var transfer = RequireTransfer(id);
        if (transfer.Direction == TransferDirection.ToWindows &&
            transfer.State != TransferState.Completed)
        {
            transfer = transfer with
            {
                State = TransferState.Canceled
            };
            _database.UpdateTransfer(transfer);
        }

        CleanupTransferFiles(transfer);
        if (transfer.Direction == TransferDirection.ToWindows &&
            transfer.State == TransferState.Completed &&
            !string.IsNullOrWhiteSpace(transfer.DestinationPath))
        {
            TryDeleteFile(transfer.DestinationPath);
        }

        _database.DeleteTransfer(id);
        _database.AddEvent(
            EventTypes.File,
            id,
            _clock.GetUtcNow());
    }

    public async Task RemoveFromQueueAsync(Guid id)
    {
        using var lease = await GetTransferLock(id).AcquireWriteAsync(
            CancellationToken.None);
        var transfer = RequireTransfer(id);
        CleanupTransferFiles(transfer);
        _database.DeleteTransfer(id);
        _database.AddEvent(
            EventTypes.File,
            id,
            _clock.GetUtcNow());
    }

    public OutgoingChunkInfo GetChunkForDownload(
        Guid id,
        int index)
    {
        var transfer = RequireTransfer(id);
        if (transfer.Direction != TransferDirection.ToIphone)
        {
            throw new ApiException(400, "invalid_direction", "该传输不提供下载分块");
        }

        if (transfer.State is TransferState.Canceled or TransferState.Failed)
        {
            throw new ApiException(409, "transfer_unavailable", "文件传输已不可用");
        }

        var length = ChunkPlanner.ChunkLength(
            transfer.Length,
            transfer.ChunkSize,
            index);
        var sourcePath = transfer.SourcePath;
        if (string.IsNullOrWhiteSpace(sourcePath) ||
            !File.Exists(sourcePath))
        {
            MarkFailedUnconditionally(transfer, "源文件已不存在");
            throw new ApiException(404, "source_missing", "源文件已不存在");
        }

        var actualLength = new FileInfo(sourcePath).Length;
        if (actualLength != transfer.Length)
        {
            MarkFailedUnconditionally(transfer, "源文件长度已变化");
            throw new ApiException(409, "source_changed", "源文件长度已变化");
        }

        return new OutgoingChunkInfo(
            sourcePath,
            ChunkPlanner.ChunkOffset(transfer.ChunkSize, index),
            length,
            transfer.ChunkHashes[index]);
    }

    private FileTransfer MarkCompletedReceipt(TransferEntity transfer)
    {
        lock (_stateGate)
        {
            transfer = transfer with
            {
                State = TransferState.Completed,
                Error = null
            };
            _database.UpdateTransfer(transfer);
            _database.AddEvent(
                EventTypes.File,
                transfer.Id,
                _clock.GetUtcNow());
            return transfer.ToDto();
        }
    }

    private void MarkFailed(
        TransferEntity transfer,
        string error)
    {
        lock (_stateGate)
        {
            transfer = transfer with
            {
                State = TransferState.Failed,
                Error = error
            };
            _database.UpdateTransfer(transfer);
            _database.AddEvent(
                EventTypes.File,
                transfer.Id,
                _clock.GetUtcNow());
        }
    }

    private void MarkFailedUnconditionally(
        TransferEntity transfer,
        string error)
    {
        lock (_stateGate)
        {
            var current = _database.GetTransfer(transfer.Id);
            if (current is null ||
                current.State is TransferState.Canceled or TransferState.Failed)
            {
                return;
            }

            current = current with
            {
                State = TransferState.Failed,
                Error = error
            };
            _database.UpdateTransfer(current);
            _database.AddEvent(
                EventTypes.File,
                current.Id,
                _clock.GetUtcNow());
        }
    }

    private static async Task<(long Length, string Sha256)> ReceiveChunkAsync(
        Stream input,
        long expectedLength,
        string path,
        CancellationToken cancellationToken)
    {
        using var hash = IncrementalHash.CreateHash(
            HashAlgorithmName.SHA256);
        FileStream output;
        try
        {
            output = new FileStream(
                path,
                new FileStreamOptions
                {
                    Mode = FileMode.CreateNew,
                    Access = FileAccess.Write,
                    Share = FileShare.None,
                    Options = FileOptions.Asynchronous,
                    PreallocationSize = expectedLength
                });
        }
        catch (IOException exception)
        {
            throw StorageWriteException.From(exception);
        }

        long total = 0;
        await using (output)
        {
            var buffer = new byte[1024 * 1024];
            while (true)
            {
                var read = await input.ReadAsync(
                    buffer,
                    cancellationToken);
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
                        "文件分块长度超过清单声明");
                }

                hash.AppendData(buffer, 0, read);
                try
                {
                    await output.WriteAsync(
                        buffer.AsMemory(0, read),
                        cancellationToken);
                }
                catch (IOException exception)
                {
                    throw StorageWriteException.From(exception);
                }
            }

            try
            {
                await output.FlushAsync(cancellationToken);
                output.Flush(flushToDisk: true);
            }
            catch (IOException exception)
            {
                throw StorageWriteException.From(exception);
            }
        }

        return (
            total,
            Convert.ToHexString(hash.GetHashAndReset()).ToLowerInvariant());
    }

    private async Task<FileDigest> AssembleAsync(
        TransferEntity transfer,
        string partialPath,
        CancellationToken cancellationToken)
    {
        using var wholeHash = IncrementalHash.CreateHash(
            HashAlgorithmName.SHA256);
        await using var output = new FileStream(
            partialPath,
            new FileStreamOptions
            {
                Mode = FileMode.Create,
                Access = FileAccess.Write,
                Share = FileShare.None,
                Options = FileOptions.Asynchronous,
                PreallocationSize = transfer.Length
            });
        var buffer = new byte[1024 * 1024];
        long total = 0;
        var count = ChunkPlanner.Count(transfer.Length, transfer.ChunkSize);
        for (var index = 0; index < count; index++)
        {
            var expected = ChunkPlanner.ChunkLength(
                transfer.Length,
                transfer.ChunkSize,
                index);
            await using var chunk = new FileStream(
                GetChunkPath(transfer.Id, index),
                FileMode.Open,
                FileAccess.Read,
                FileShare.Read,
                1024 * 1024,
                FileOptions.Asynchronous | FileOptions.SequentialScan);
            long chunkTotal = 0;
            while (chunkTotal < expected)
            {
                var wanted = (int)Math.Min(buffer.Length, expected - chunkTotal);
                var read = await chunk.ReadAsync(
                    buffer.AsMemory(0, wanted),
                    cancellationToken);
                if (read == 0)
                {
                    break;
                }

                wholeHash.AppendData(buffer, 0, read);
                await output.WriteAsync(
                    buffer.AsMemory(0, read),
                    cancellationToken);
                chunkTotal += read;
                total += read;
            }

            if (chunkTotal != expected || chunk.Read(buffer, 0, 1) > 0)
            {
                throw new ApiException(
                    422,
                    "chunk_length_changed",
                    "文件分块长度发生变化");
            }
        }

        await output.FlushAsync(cancellationToken);
        output.Flush(flushToDisk: true);
        return new FileDigest(
            total,
            Convert.ToHexString(wholeHash.GetHashAndReset())
                .ToLowerInvariant(),
            []);
    }

    private void EnsureIncomingSpace(long length)
    {
        var inbox = Path.GetFullPath(_settings.InboxDirectory);
        var staging = Path.GetFullPath(_stagingRoot);
        var sameVolume = string.Equals(
            Path.GetPathRoot(inbox),
            Path.GetPathRoot(staging),
            StringComparison.OrdinalIgnoreCase);
        try
        {
            if (sameVolume)
            {
                var required = checked(length * 2 + SpaceReserveBytes);
                if (_spaceInspector.GetAvailableBytes(inbox) < required)
                {
                    throw InsufficientSpace();
                }
            }
            else
            {
                var required = checked(length + SpaceReserveBytes);
                if (_spaceInspector.GetAvailableBytes(inbox) < required ||
                    _spaceInspector.GetAvailableBytes(staging) < required)
                {
                    throw InsufficientSpace();
                }
            }
        }
        catch (OverflowException)
        {
            throw InsufficientSpace();
        }
    }

    private void EnsureAssemblySpace(TransferEntity transfer)
    {
        var partialPath = transfer.DestinationPath ??
            throw new InvalidOperationException("接收文件临时路径缺失");
        try
        {
            var required = checked(transfer.Length + SpaceReserveBytes);
            if (_spaceInspector.GetAvailableBytes(partialPath) < required)
            {
                throw InsufficientSpace();
            }
        }
        catch (OverflowException)
        {
            throw InsufficientSpace();
        }
    }

    private void EnsureStagingSpace(long length)
    {
        try
        {
            var required = checked(length + SpaceReserveBytes);
            if (_spaceInspector.GetAvailableBytes(_stagingRoot) < required)
            {
                throw InsufficientSpace();
            }
        }
        catch (OverflowException)
        {
            throw InsufficientSpace();
        }
    }

    private static ApiException InsufficientSpace()
    {
        return new ApiException(
            507,
            "insufficient_storage",
            "接收端可用空间不足");
    }

    private static void ValidateCreateRequest(CreateFileRequest request)
    {
        if (string.IsNullOrWhiteSpace(request.Name) ||
            request.Name.Length > 255 ||
            request.Length < 0 ||
            request.LastModifiedUtc == default ||
            request.MediaType?.Length > 127 ||
            string.IsNullOrWhiteSpace(request.Sha256) ||
            !Sha256Pattern().IsMatch(request.Sha256))
        {
            throw new ApiException(400, "invalid_manifest", "文件清单字段无效");
        }

        var chunkHashes = request.ChunkHashes ?? [];
        ChunkPlanner.ValidateManifest(
            request.Length,
            request.ChunkSize,
            chunkHashes);
        if (chunkHashes.Any(hash => !Sha256Pattern().IsMatch(hash)))
        {
            throw new ApiException(400, "invalid_manifest", "分块摘要格式无效");
        }
    }

    private TransferEntity RequireTransfer(Guid id)
    {
        return _database.GetTransfer(id) ??
            throw new ApiException(404, "transfer_not_found", "文件传输不存在");
    }

    private string EnsureInbox()
    {
        var inbox = _settings.InboxDirectory;
        Directory.CreateDirectory(inbox);
        return inbox;
    }

    private static void EnsurePartialDirectory(string path)
    {
        Directory.CreateDirectory(path);
        if (OperatingSystem.IsWindows() &&
            !File.GetAttributes(path).HasFlag(FileAttributes.Hidden))
        {
            File.SetAttributes(
                path,
                File.GetAttributes(path) | FileAttributes.Hidden);
        }
    }

    private string GetChunksDirectory(Guid id)
    {
        return Path.Combine(_stagingRoot, id.ToString("N"));
    }

    private string GetChunkPath(
        Guid id,
        int index)
    {
        return Path.Combine(
            GetChunksDirectory(id),
            $"chunk-{index:D8}.part");
    }

    private SemaphoreSlim GetChunkGate(
        Guid id,
        int index)
    {
        var key = $"{id:N}:{index}";
        lock (_chunkGates)
        {
            if (!_chunkGates.TryGetValue(key, out var gate))
            {
                gate = new SemaphoreSlim(1, 1);
                _chunkGates[key] = gate;
            }

            return gate;
        }
    }

    private AsyncTransferLock GetTransferLock(Guid id)
    {
        lock (_transferLocks)
        {
            if (!_transferLocks.TryGetValue(id, out var gate))
            {
                gate = new AsyncTransferLock();
                _transferLocks[id] = gate;
            }

            return gate;
        }
    }

    private void CleanupOrphanedTransfers()
    {
        var allTransfers = _database.ListTransfers();
        var activeTransfers = new Dictionary<Guid, TransferEntity>();
        foreach (var transfer in allTransfers
                     .Where(
                         item =>
                             item.Direction == TransferDirection.ToWindows &&
                             item.State == TransferState.Uploading))
        {
            var directory = GetChunksDirectory(transfer.Id);
            var kept = new List<int>();
            if (Directory.Exists(directory))
            {
                kept.AddRange(
                    transfer.CompletedChunks
                        .Distinct()
                        .Where(
                            index => File.Exists(
                                GetChunkPath(transfer.Id, index)))
                        .Order());
                var allowedFiles = kept
                    .Select(
                        index => $"chunk-{index:D8}.part")
                    .ToHashSet(StringComparer.OrdinalIgnoreCase);
                TryCleanupDirectoryEntries(
                    directory,
                    entry =>
                    {
                        if (File.Exists(entry) &&
                            allowedFiles.Contains(Path.GetFileName(entry)))
                        {
                            return;
                        }

                        if (Directory.Exists(entry))
                        {
                            TryDeleteDirectory(entry);
                        }
                        else
                        {
                            TryDeleteFile(entry);
                        }

                    });
            }

            var activeTransfer = transfer;
            if (!kept.SequenceEqual(activeTransfer.CompletedChunks))
            {
                activeTransfer = activeTransfer with
                {
                    CompletedChunks = kept
                };
                _database.UpdateTransfer(activeTransfer);
            }

            activeTransfers[activeTransfer.Id] = activeTransfer;
        }

        if (Directory.Exists(_stagingRoot))
        {
            TryCleanupDirectoryEntries(
                _stagingRoot,
                entry =>
                {
                    if (Directory.Exists(entry) &&
                        Guid.TryParseExact(
                            Path.GetFileName(entry),
                            "N",
                            out var id) &&
                        activeTransfers.ContainsKey(id))
                    {
                        return;
                    }

                    if (Directory.Exists(entry))
                    {
                        TryDeleteDirectory(entry);
                    }
                    else
                    {
                        TryDeleteFile(entry);
                    }

                });
        }

        var comparison = OperatingSystem.IsWindows()
            ? StringComparer.OrdinalIgnoreCase
            : StringComparer.Ordinal;
        var activePartials = new HashSet<string>(comparison);
        var partialDirectories = new HashSet<string>(comparison);
        foreach (var transfer in activeTransfers.Values)
        {
            if (string.IsNullOrWhiteSpace(transfer.DestinationPath))
            {
                continue;
            }

            var fullPath = Path.GetFullPath(transfer.DestinationPath);
            activePartials.Add(fullPath);
            var directory = Path.GetDirectoryName(fullPath);
            if (!string.IsNullOrWhiteSpace(directory))
            {
                partialDirectories.Add(directory);
            }
        }

        foreach (var transfer in allTransfers.Where(
                     item =>
                         item.Direction == TransferDirection.ToWindows &&
                         item.State != TransferState.Completed &&
                         !string.IsNullOrWhiteSpace(item.DestinationPath)))
        {
            var directory = Path.GetDirectoryName(
                Path.GetFullPath(transfer.DestinationPath!));
            if (!string.IsNullOrWhiteSpace(directory) &&
                string.Equals(
                    Path.GetFileName(directory.TrimEnd(
                        Path.DirectorySeparatorChar,
                        Path.AltDirectorySeparatorChar)),
                    ".ferry-part",
                    StringComparison.OrdinalIgnoreCase))
            {
                partialDirectories.Add(directory);
            }
        }

        partialDirectories.Add(Path.GetFullPath(
            Path.Combine(_settings.InboxDirectory, ".ferry-part")));
        foreach (var directory in partialDirectories)
        {
            if (!Directory.Exists(directory))
            {
                continue;
            }

            TryCleanupDirectoryEntries(
                directory,
                entry =>
                {
                    if (File.Exists(entry) &&
                        activePartials.Contains(Path.GetFullPath(entry)))
                    {
                        return;
                    }

                    if (Directory.Exists(entry))
                    {
                        TryDeleteDirectory(entry);
                    }
                    else
                    {
                        TryDeleteFile(entry);
                    }

                });
            TryDeleteEmptyDirectory(directory);
        }
    }

    private void CleanupTransferFiles(TransferEntity transfer)
    {
        TryDeleteDirectory(GetChunksDirectory(transfer.Id));
        if (transfer.Direction == TransferDirection.ToWindows &&
            !string.IsNullOrWhiteSpace(transfer.DestinationPath) &&
            transfer.State != TransferState.Completed)
        {
            TryDeleteFile(transfer.DestinationPath);
            TryDeleteEmptyDirectory(
                Path.GetDirectoryName(transfer.DestinationPath) ??
                string.Empty);
        }
    }

    private static void TryDeleteFile(string path)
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

    private static void TryCleanupDirectoryEntries(
        string directory,
        Action<string> cleanup)
    {
        try
        {
            foreach (var entry in Directory.EnumerateFileSystemEntries(directory))
            {
                try
                {
                    cleanup(entry);
                }
                catch
                {
                }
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

    private static void TryDeleteEmptyDirectory(string path)
    {
        try
        {
            if (!string.IsNullOrWhiteSpace(path) &&
                Directory.Exists(path) &&
                !Directory.EnumerateFileSystemEntries(path).Any())
            {
                Directory.Delete(path, recursive: false);
            }
        }
        catch
        {
        }
    }

    [GeneratedRegex("^[0-9a-fA-F]{64}$", RegexOptions.CultureInvariant)]
    private static partial Regex Sha256Pattern();

    private sealed class StorageWriteException : IOException
    {
        private StorageWriteException(IOException innerException)
            : base(innerException.Message, innerException)
        {
        }

        public static StorageWriteException From(IOException exception)
        {
            return exception as StorageWriteException ??
                new StorageWriteException(exception);
        }
    }
}
