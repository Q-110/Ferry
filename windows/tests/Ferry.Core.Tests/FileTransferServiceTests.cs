using Ferry.Core.Domain;
using Ferry.Core.Files;
using Ferry.Core.Protocol;
using Ferry.Core.Storage;

namespace Ferry.Core.Tests;

public sealed class FileTransferServiceTests : IDisposable
{
    private readonly TestWorkspace _workspace = new();

    [Fact]
    public async Task IncomingUpload_ResumesOutOfOrder_IsIdempotent_AndCompletesAtomically()
    {
        var content = "0123456789"u8.ToArray();
        var request = CreateRequest(
            content,
            "sample.bin",
            new DateTimeOffset(
                2025,
                3,
                4,
                5,
                6,
                7,
                TimeSpan.Zero),
            chunkSize: 4);
        var created = await _workspace.Files.CreateIncomingAsync(request);
        if (OperatingSystem.IsWindows())
        {
            Assert.True(
                File.GetAttributes(
                    Path.Combine(
                        _workspace.InboxDirectory,
                        ".ferry-part"))
                    .HasFlag(FileAttributes.Hidden));
        }

        var afterTwo = await Upload(
            created.Id,
            2,
            content.AsSpan(8, 2).ToArray());
        Assert.Equal([2], afterTwo.CompletedChunks);

        await Upload(created.Id, 0, content.AsSpan(0, 4).ToArray());
        var duplicate = await _workspace.Files.UploadChunkAsync(
            created.Id,
            0,
            new MemoryStream([9, 9]),
            CancellationToken.None);
        Assert.Equal([0, 2], duplicate.CompletedChunks);

        var beforeLast = await Upload(
            created.Id,
            1,
            content.AsSpan(4, 4).ToArray());
        Assert.Equal([0, 1, 2], beforeLast.CompletedChunks);
        Assert.Equal(TransferState.Uploading, beforeLast.State);
        Assert.False(File.Exists(Path.Combine(_workspace.InboxDirectory, "sample.bin")));

        var completed = await _workspace.Files.CompleteAsync(created.Id);
        var destination = Path.Combine(_workspace.InboxDirectory, "sample.bin");

        Assert.Equal(TransferState.Completed, completed.State);
        Assert.Equal(content, await File.ReadAllBytesAsync(destination));
        Assert.Equal(
            request.LastModifiedUtc.UtcDateTime,
            File.GetLastWriteTimeUtc(destination));
        Assert.False(
            Directory.Exists(Path.Combine(
                _workspace.DataDirectory,
                "transfers",
                created.Id.ToString("N"))));
        var repeated = await _workspace.Files.CompleteAsync(created.Id);
        Assert.Equal(completed.Id, repeated.Id);
        Assert.Equal(completed.State, repeated.State);
        Assert.Equal(completed.CompletedChunks, repeated.CompletedChunks);
    }

    [Fact]
    public async Task Complete_AfterInboxSettingChange_StaysAtomicInOriginalInbox()
    {
        var content = "abcdefgh"u8.ToArray();
        var request = CreateRequest(content, "original.bin", chunkSize: 4);
        var created = await _workspace.Files.CreateIncomingAsync(request);
        await Upload(created.Id, 0, "abcd"u8.ToArray());
        var secondInbox = Path.Combine(
            _workspace.Directory.Path,
            "second-inbox");
        _workspace.Settings.SetInboxDirectory(secondInbox);
        await Upload(created.Id, 1, "efgh"u8.ToArray());

        var completed = await _workspace.Files.CompleteAsync(created.Id);

        Assert.Equal(TransferState.Completed, completed.State);
        Assert.True(File.Exists(Path.Combine(
            _workspace.InboxDirectory,
            "original.bin")));
        Assert.False(File.Exists(Path.Combine(
            secondInbox,
            "original.bin")));
    }

    [Fact]
    public async Task Complete_DuplicateName_AppendsSuffixWithoutOverwrite()
    {
        var first = await CreateAndComplete("same.txt", "first"u8.ToArray());
        var second = await CreateAndComplete("same.txt", "second"u8.ToArray());

        Assert.Equal("same.txt", first.Name);
        Assert.Equal("same.txt", second.Name);
        Assert.Equal(
            "first",
            await File.ReadAllTextAsync(
                Path.Combine(_workspace.InboxDirectory, "same.txt")));
        Assert.Equal(
            "second",
            await File.ReadAllTextAsync(
                Path.Combine(_workspace.InboxDirectory, "same (1).txt")));
    }

    [Fact]
    public async Task Complete_WholeDigestMismatch_MarksFailedAndNeverPublishesFile()
    {
        var content = "hello world"u8.ToArray();
        var wrongHash = content.Length >= 2
            ? Convert.ToHexString(
                System.Security.Cryptography.SHA256.HashData("other"u8))
                .ToLowerInvariant()
            : new string('0', 64);
        var request = CreateRequest(
            content,
            "bad.bin",
            chunkSize: 5,
            wholeHash: wrongHash);
        var transfer = await _workspace.Files.CreateIncomingAsync(request);
        for (var index = 0; index < request.ChunkHashes.Count; index++)
        {
            var start = index * request.ChunkSize;
            var count = Math.Min(
                request.ChunkSize,
                content.Length - start);
            await Upload(
                transfer.Id,
                index,
                content.AsSpan(start, count).ToArray());
        }

        var exception = await Assert.ThrowsAsync<ApiException>(
            () => _workspace.Files.CompleteAsync(transfer.Id));

        Assert.Equal(422, exception.StatusCode);
        var current = _workspace.Files.GetTransfer(transfer.Id);
        Assert.Equal(TransferState.Failed, current.State);
        Assert.False(
            File.Exists(Path.Combine(_workspace.InboxDirectory, "bad.bin")));
        var partialDirectory = Path.Combine(
            _workspace.InboxDirectory,
            ".ferry-part");
        Assert.True(
            !Directory.Exists(partialDirectory) ||
            Directory.GetFiles(partialDirectory).Length == 0);
    }

    [Fact]
    public async Task UploadChunk_WrongDigest_IsRejectedAndCanRetryCorrectBytes()
    {
        var content = "abcdefgh"u8.ToArray();
        var request = CreateRequest(content, "retry.bin", chunkSize: 4);
        var transfer = await _workspace.Files.CreateIncomingAsync(request);

        var exception = await Assert.ThrowsAsync<ApiException>(
            () => Upload(transfer.Id, 0, "xxxx"u8.ToArray()));

        Assert.Equal(400, exception.StatusCode);
        Assert.Empty(_workspace.Files.GetTransfer(transfer.Id).CompletedChunks);
        var retried = await Upload(
            transfer.Id,
            0,
            "abcd"u8.ToArray());
        Assert.Equal([0], retried.CompletedChunks);
    }

    [Fact]
    public async Task Cancel_RemovesTemporaryChunks_AndBlocksFurtherUploads()
    {
        var request = CreateRequest("abcdef"u8.ToArray(), "cancel.bin", chunkSize: 3);
        var transfer = await _workspace.Files.CreateIncomingAsync(request);
        await Upload(transfer.Id, 0, "abc"u8.ToArray());
        var directory = Path.Combine(
            _workspace.DataDirectory,
            "transfers",
            transfer.Id.ToString("N"));
        Assert.True(Directory.Exists(directory));

        var canceled = await _workspace.Files.CancelAsync(transfer.Id);

        Assert.Equal(TransferState.Canceled, canceled.State);
        Assert.False(Directory.Exists(directory));
        var exception = await Assert.ThrowsAsync<ApiException>(
            () => Upload(transfer.Id, 1, "def"u8.ToArray()));
        Assert.Equal(409, exception.StatusCode);
    }

    [Fact]
    public async Task Delete_WaitsForInFlightUpload_AndLeavesNoResidue()
    {
        var request = CreateRequest(
            "abcdefgh"u8.ToArray(),
            "concurrent.bin",
            chunkSize: 4);
        var transfer = await _workspace.Files.CreateIncomingAsync(request);
        var blockingStream = new BlockingReadStream("abcd"u8.ToArray());
        var uploadTask = _workspace.Files.UploadChunkAsync(
            transfer.Id,
            0,
            blockingStream,
            CancellationToken.None);
        await blockingStream.Entered.Task.WaitAsync(
            TimeSpan.FromSeconds(5));

        var deleteTask = _workspace.Files.DeleteAsync(transfer.Id);
        await Task.Delay(100);
        Assert.False(deleteTask.IsCompleted);

        blockingStream.Release.TrySetResult();
        await uploadTask.WaitAsync(TimeSpan.FromSeconds(5));
        await deleteTask.WaitAsync(TimeSpan.FromSeconds(5));

        Assert.Throws<ApiException>(
            () => _workspace.Files.GetTransfer(transfer.Id));
        var stagingDirectory = Path.Combine(
            _workspace.DataDirectory,
            "transfers",
            transfer.Id.ToString("N"));
        Assert.False(Directory.Exists(stagingDirectory));
        var partialDirectory = Path.Combine(
            _workspace.InboxDirectory,
            ".ferry-part");
        Assert.True(
            !Directory.Exists(partialDirectory) ||
            Directory.GetFiles(partialDirectory).Length == 0);
    }

    [Fact]
    public async Task DatabaseFailureAfterChunkMove_RemovesMovedChunk()
    {
        var request = CreateRequest(
            "abcdefgh"u8.ToArray(),
            "failure.bin",
            chunkSize: 4);
        var transfer = await _workspace.Files.CreateIncomingAsync(request);
        var blockingStream = new BlockingReadStream("abcd"u8.ToArray());
        var uploadTask = _workspace.Files.UploadChunkAsync(
            transfer.Id,
            0,
            blockingStream,
            CancellationToken.None);
        await blockingStream.Entered.Task.WaitAsync(
            TimeSpan.FromSeconds(5));
        _workspace.Database.DeleteTransfer(transfer.Id);
        blockingStream.Release.TrySetResult();

        var exception = await Assert.ThrowsAsync<ApiException>(
            () => uploadTask.WaitAsync(TimeSpan.FromSeconds(5)));

        Assert.Equal(404, exception.StatusCode);
        var stagingDirectory = Path.Combine(
            _workspace.DataDirectory,
            "transfers",
            transfer.Id.ToString("N"));
        Assert.True(
            !Directory.Exists(stagingDirectory) ||
            Directory.GetFiles(stagingDirectory).Length == 0);
    }

    [Fact]
    public async Task StartupCleanup_RemovesOrphansAndReconcilesCompletedChunks()
    {
        var content = "abcdefgh"u8.ToArray();
        var request = CreateRequest(content, "resume.bin", chunkSize: 4);
        var transfer = await _workspace.Files.CreateIncomingAsync(request);
        await Upload(transfer.Id, 0, "abcd"u8.ToArray());
        var activeDirectory = Path.Combine(
            _workspace.DataDirectory,
            "transfers",
            transfer.Id.ToString("N"));
        var chunkZero = Path.Combine(activeDirectory, "chunk-00000000.part");
        var staleChunk = Path.Combine(activeDirectory, "chunk-00000001.part");
        var staleIncoming = Path.Combine(activeDirectory, ".stale.incoming");
        await File.WriteAllBytesAsync(staleChunk, "efgh"u8.ToArray());
        await File.WriteAllBytesAsync(staleIncoming, [1, 2, 3]);
        var activePartial = Path.Combine(
            _workspace.InboxDirectory,
            ".ferry-part",
            transfer.Id.ToString("N") + ".partial");
        await File.WriteAllBytesAsync(activePartial, "partial"u8.ToArray());
        var orphanPartial = Path.Combine(
            Path.GetDirectoryName(activePartial)!,
            "orphan.partial");
        await File.WriteAllBytesAsync(orphanPartial, "orphan"u8.ToArray());
        var orphanDirectory = Path.Combine(
            _workspace.DataDirectory,
            "transfers",
            Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(orphanDirectory);
        await File.WriteAllBytesAsync(
            Path.Combine(orphanDirectory, "chunk-00000000.part"),
            [9, 9, 9]);

        _ = new FileTransferService(
            _workspace.Database,
            _workspace.Settings,
            _workspace.Space,
            _workspace.Clock);

        Assert.False(Directory.Exists(orphanDirectory));
        Assert.False(File.Exists(staleChunk));
        Assert.False(File.Exists(staleIncoming));
        Assert.False(File.Exists(orphanPartial));
        Assert.True(File.Exists(activePartial));
        Assert.True(File.Exists(chunkZero));
        Assert.Equal(
            [0],
            _workspace.Files.GetTransfer(transfer.Id).CompletedChunks);

        File.Delete(chunkZero);
        _ = new FileTransferService(
            _workspace.Database,
            _workspace.Settings,
            _workspace.Space,
            _workspace.Clock);
        Assert.Empty(
            _workspace.Files.GetTransfer(transfer.Id).CompletedChunks);
    }

    [Fact]
    public async Task CreateIncoming_InsufficientSpace_Returns507WithoutAddingTransfer()
    {
        _workspace.Space.AvailableBytes = 8;
        var request = CreateRequest("small file"u8.ToArray(), "space.bin", chunkSize: 5);

        var exception = await Assert.ThrowsAsync<ApiException>(
            () => _workspace.Files.CreateIncomingAsync(request));

        Assert.Equal(507, exception.StatusCode);
        Assert.Equal("insufficient_storage", exception.Code);
        Assert.Empty(_workspace.Files.ListTransfers());
    }

    [Fact]
    public async Task OutgoingTransfer_ServesExactOffsets_AndCancelKeepsSource()
    {
        var source = Path.Combine(_workspace.Directory.Path, "source.bin");
        var content = Enumerable.Range(0, 91)
            .Select(value => (byte)value)
            .ToArray();
        await File.WriteAllBytesAsync(source, content);

        var queued = await _workspace.Files.EnqueueOutboundAsync(source);
        var firstChunk = _workspace.Files.GetChunkForDownload(queued.Id, 0);

        Assert.Equal(TransferDirection.ToIphone, queued.Direction);
        Assert.Equal(TransferState.Ready, queued.State);
        Assert.Equal(0, firstChunk.Offset);
        Assert.Equal(91, firstChunk.Length);
        Assert.Equal(TestHashes.Sha256(content), queued.Sha256);
        Assert.Single(queued.ChunkHashes);

        var canceled = await _workspace.Files.CancelAsync(queued.Id);
        Assert.Equal(TransferState.Canceled, canceled.State);
        Assert.True(File.Exists(source));
    }

    [Fact]
    public async Task OutgoingTransfer_SourceDeleted_MarksFailedAndRefusesChunk()
    {
        var source = Path.Combine(_workspace.Directory.Path, "gone.bin");
        await File.WriteAllBytesAsync(source, "gone"u8.ToArray());
        var queued = await _workspace.Files.EnqueueOutboundAsync(source);
        File.Delete(source);

        var exception = Assert.Throws<ApiException>(
            () => _workspace.Files.GetChunkForDownload(queued.Id, 0));

        Assert.Equal(404, exception.StatusCode);
        Assert.Equal(
            TransferState.Failed,
            _workspace.Files.GetTransfer(queued.Id).State);
    }

    [Fact]
    public async Task ReplaceClipboardImages_KeepsOnlyLatestImagesAndPreservesOtherFiles()
    {
        var document = Path.Combine(_workspace.Directory.Path, "notes.pdf");
        var selectedImage = Path.Combine(_workspace.Directory.Path, "selected.png");
        var selectedDocument = Path.Combine(_workspace.Directory.Path, "selected.pdf");
        var oldImage = Path.Combine(_workspace.Directory.Path, "171221.png");
        var latestImage = Path.Combine(_workspace.Directory.Path, "171242.png");
        var additionalImage = Path.Combine(_workspace.Directory.Path, "171243.png");
        await File.WriteAllBytesAsync(document, [1, 2]);
        await File.WriteAllBytesAsync(selectedImage, [9, 10]);
        await File.WriteAllBytesAsync(selectedDocument, [11, 12]);
        await File.WriteAllBytesAsync(oldImage, [3, 4]);
        await File.WriteAllBytesAsync(latestImage, [5, 6]);
        await File.WriteAllBytesAsync(additionalImage, [7, 8]);

        var firstSelected =
            await _workspace.Files.EnqueueSelectedAsync(selectedImage);
        var secondSelected =
            await _workspace.Files.EnqueueSelectedAsync(selectedDocument);
        var queuedDocument =
            await _workspace.Files.ReplaceClipboardImagesAsync([document]);
        var oldImageBatch =
            await _workspace.Files.ReplaceClipboardImagesAsync([oldImage]);
        var latestImageBatch =
            await _workspace.Files.ReplaceClipboardImagesAsync(
                [latestImage, additionalImage]);

        Assert.Single(queuedDocument);
        Assert.Single(oldImageBatch);
        Assert.Equal(2, latestImageBatch.Count);
        Assert.Equal(
            TransferSourceKind.Selected,
            _workspace.Database.GetTransfer(firstSelected.Id)?.SourceKind);
        Assert.Equal(
            TransferSourceKind.Selected,
            _workspace.Database.GetTransfer(secondSelected.Id)?.SourceKind);
        var expectedNames = new[]
            {
                document,
                selectedImage,
                selectedDocument,
                latestImage,
                additionalImage
            }
            .Select(Path.GetFileName)
            .OrderBy(name => name)
            .ToArray();
        Assert.Equal(
            expectedNames,
            _workspace.Files.ListTransfers()
                .Select(transfer => transfer.Name)
                .OrderBy(name => name)
                .ToArray());

        await _workspace.Files.ReplaceClipboardImagesAsync([]);
        Assert.Equal(
            new[]
                {
                    "notes.pdf",
                    "selected.pdf",
                    "selected.png"
                }
                .OrderBy(name => name)
                .ToArray(),
            _workspace.Files.ListTransfers()
                .Select(transfer => transfer.Name)
                .OrderBy(name => name)
                .ToArray());
    }

    [Fact]
    public async Task ReplaceClipboardImages_LeavesCompletedClipboardImageUntouched()
    {
        var oldImage = Path.Combine(_workspace.Directory.Path, "done.png");
        var latestImage = Path.Combine(_workspace.Directory.Path, "latest.png");
        await File.WriteAllBytesAsync(oldImage, [1, 2]);
        await File.WriteAllBytesAsync(latestImage, [3, 4]);

        var completed =
            (await _workspace.Files.ReplaceClipboardImagesAsync([oldImage]))
            .Single();
        await _workspace.Files.CompleteAsync(completed.Id);
        var latest =
            (await _workspace.Files.ReplaceClipboardImagesAsync([latestImage]))
            .Single();

        Assert.Equal(
            completed.Id,
            _workspace.Files.GetTransfer(completed.Id).Id);
        Assert.Equal(latest.Id, _workspace.Files.GetTransfer(latest.Id).Id);
    }

    [Fact]
    public async Task RemoveFromQueue_CompletedIncomingRecord_PreservesDeliveredFile()
    {
        var completed = await CreateAndComplete(
            "keep.txt",
            "keep me"u8.ToArray());
        var destination = Path.Combine(
            _workspace.InboxDirectory,
            completed.Name);
        var previousEvent = _workspace.Database.GetEventsAfter(0).Last().Id;

        await _workspace.Files.RemoveFromQueueAsync(completed.Id);

        Assert.False(File.Exists(Path.Combine(
            _workspace.DataDirectory,
            "transfers",
            completed.Id.ToString("N"),
            "assembled.tmp")));
        Assert.True(File.Exists(destination));
        Assert.Equal("keep me", await File.ReadAllTextAsync(destination));
        Assert.Throws<ApiException>(
            () => _workspace.Files.GetTransfer(completed.Id));
        var events = _workspace.Database.GetEventsAfter(previousEvent);
        Assert.Contains(
            events,
            item => item.EntityId == completed.Id);
    }

    [Fact]
    public async Task Delete_CompletedIncomingRecord_RemovesDeliveredFile()
    {
        var completed = await CreateAndComplete(
            "delete.txt",
            "delete me"u8.ToArray());
        var destination = Path.Combine(
            _workspace.InboxDirectory,
            completed.Name);

        await _workspace.Files.DeleteAsync(completed.Id);

        Assert.False(File.Exists(destination));
        Assert.Throws<ApiException>(
            () => _workspace.Files.GetTransfer(completed.Id));
    }

    [Fact]
    public async Task EmptyFile_CompletesWithoutChunks()
    {
        var request = CreateRequest([], "empty.txt", chunkSize: 4);
        var transfer = await _workspace.Files.CreateIncomingAsync(request);

        Assert.Empty(request.ChunkHashes);
        var completed = await _workspace.Files.CompleteAsync(transfer.Id);

        Assert.Equal(TransferState.Completed, completed.State);
        Assert.Empty(
            await File.ReadAllBytesAsync(
                Path.Combine(_workspace.InboxDirectory, "empty.txt")));
    }

    [Fact]
    public async Task Events_CursorAdvances_AndDoesNotRepeat()
    {
        var request = CreateRequest("event"u8.ToArray(), "event.txt", chunkSize: 8);
        var transfer = await _workspace.Files.CreateIncomingAsync(request);
        var first = _workspace.Database.GetEventsAfter(0);
        Assert.Single(first);
        Assert.Equal(transfer.Id, first[0].EntityId);

        var second = _workspace.Database.GetEventsAfter(first[^1].Id);
        Assert.Empty(second);

        await Upload(transfer.Id, 0, "event"u8.ToArray());
        await _workspace.Files.CompleteAsync(transfer.Id);
        var third = _workspace.Database.GetEventsAfter(first[^1].Id);
        Assert.Single(third);
        Assert.True(third[0].Id > first[0].Id);
    }

    [Fact]
    public void ChunkPlanner_HandlesFilesLargerThanFourGiB()
    {
        const long length = 5_000_000_000L;
        const int chunkSize = ChunkPlanner.DefaultChunkSize;
        var count = ChunkPlanner.Count(length, chunkSize);
        var lastLength = ChunkPlanner.ChunkLength(
            length,
            chunkSize,
            count - 1);

        Assert.Equal(150, count);
        Assert.Equal(length - (long)(count - 1) * chunkSize, lastLength);
        Assert.Equal(
            149L * chunkSize,
            ChunkPlanner.ChunkOffset(chunkSize, 149));
    }

    [Theory]
    [InlineData("../../evil.txt", "evil.txt")]
    [InlineData("CON", "_CON")]
    [InlineData("  name.  ", "name")]
    [InlineData("a/b\\c?.txt", "c_.txt")]
    [InlineData("   ", "file")]
    public void FileNamePolicy_SanitizesUntrustedNames(
        string input,
        string expected)
    {
        Assert.Equal(expected, FileNamePolicy.Sanitize(input));
    }

    public void Dispose()
    {
        _workspace.Dispose();
    }

    private async Task<FileTransfer> Upload(
        Guid id,
        int index,
        byte[] bytes)
    {
        return await _workspace.Files.UploadChunkAsync(
            id,
            index,
            new MemoryStream(bytes),
            CancellationToken.None);
    }

    private async Task<FileTransfer> CreateAndComplete(
        string name,
        byte[] content)
    {
        var request = CreateRequest(content, name, chunkSize: 4);
        var transfer = await _workspace.Files.CreateIncomingAsync(request);
        for (var index = 0; index < request.ChunkHashes.Count; index++)
        {
            var start = index * request.ChunkSize;
            var count = Math.Min(request.ChunkSize, content.Length - start);
            await Upload(
                transfer.Id,
                index,
                content.AsSpan(start, count).ToArray());
        }

        return await _workspace.Files.CompleteAsync(transfer.Id);
    }

    private static CreateFileRequest CreateRequest(
        byte[] content,
        string name,
        DateTimeOffset? lastModifiedUtc = null,
        int chunkSize = 32 * 1024 * 1024,
        string? wholeHash = null)
    {
        var chunkHashes = new List<string>();
        for (var offset = 0; offset < content.Length; offset += chunkSize)
        {
            chunkHashes.Add(TestHashes.Sha256(
                content.AsSpan(
                    offset,
                    Math.Min(chunkSize, content.Length - offset))
                    .ToArray()));
        }

        return new CreateFileRequest(
            TransferDirection.ToWindows,
            name,
            "application/octet-stream",
            content.LongLength,
            lastModifiedUtc ?? new DateTimeOffset(
                2026,
                12,
                17,
                8,
                0,
                0,
                TimeSpan.Zero),
            wholeHash ?? TestHashes.Sha256(content),
            chunkSize,
            chunkHashes);
    }

    private sealed class BlockingReadStream : Stream
    {
        private readonly byte[] _content;
        private int _position;

        public BlockingReadStream(byte[] content)
        {
            _content = content;
        }

        public TaskCompletionSource Entered
        {
            get;
        } = new(TaskCreationOptions.RunContinuationsAsynchronously);

        public TaskCompletionSource Release
        {
            get;
        } = new(TaskCreationOptions.RunContinuationsAsynchronously);

        public override bool CanRead => true;

        public override bool CanSeek => false;

        public override bool CanWrite => false;

        public override long Length => _content.Length;

        public override long Position
        {
            get => _position;
            set => throw new NotSupportedException();
        }

        public override async ValueTask<int> ReadAsync(
            Memory<byte> buffer,
            CancellationToken cancellationToken = default)
        {
            if (_position == 0)
            {
                Entered.TrySetResult();
                await Release.Task.WaitAsync(cancellationToken);
            }

            if (_position >= _content.Length)
            {
                return 0;
            }

            var count = Math.Min(
                buffer.Length,
                _content.Length - _position);
            _content.AsMemory(_position, count).CopyTo(buffer);
            _position += count;
            return count;
        }

        public override int Read(byte[] buffer, int offset, int count)
        {
            throw new NotSupportedException();
        }

        public override void Flush()
        {
        }

        public override long Seek(long offset, SeekOrigin origin)
        {
            throw new NotSupportedException();
        }

        public override void SetLength(long value)
        {
            throw new NotSupportedException();
        }

        public override void Write(byte[] buffer, int offset, int count)
        {
            throw new NotSupportedException();
        }
    }
}
