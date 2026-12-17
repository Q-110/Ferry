using System.Text;
using Ferry.Core.Clipboard;
using Ferry.Core.Domain;
using Ferry.Core.Protocol;

namespace Ferry.Core.Tests;

public sealed class ClipboardTests : IDisposable
{
    private readonly TestWorkspace _workspace = new();

    [Fact]
    public void HtmlWrapper_RoundTripsUtf8Fragment()
    {
        const string html = "<p>你好 “Ferry”</p>";
        var bytes = WindowsClipboardHtml.WrapFragment(html);

        var result = WindowsClipboardHtml.ExtractFragment(bytes);

        Assert.Equal(html, result);
    }

    [Fact]
    public void SensitiveMarkers_BlockCapture()
    {
        Assert.True(SensitiveClipboardPolicy.IsExcluded(
            new ClipboardPrivacyMarkers(true, 1, 1)));
        Assert.True(SensitiveClipboardPolicy.IsExcluded(
            new ClipboardPrivacyMarkers(false, 0, 1)));
        Assert.True(SensitiveClipboardPolicy.IsExcluded(
            new ClipboardPrivacyMarkers(false, 1, 0)));
        Assert.False(SensitiveClipboardPolicy.IsExcluded(
            new ClipboardPrivacyMarkers(false, 1, 1)));
    }

    [Fact]
    public void LoopGuard_IgnoresOnlyMatchingSequenceWithinWindow()
    {
        var start = new DateTimeOffset(2026, 12, 17, 8, 0, 0, TimeSpan.Zero);
        var guard = new ClipboardLoopGuard(TimeSpan.FromSeconds(5));
        guard.SuppressSequence(42, start);

        Assert.True(guard.ShouldIgnore(42, start.AddSeconds(1)));
        Assert.False(guard.ShouldIgnore(43, start.AddSeconds(1)));
        Assert.False(guard.ShouldIgnore(42, start.AddSeconds(6)));
    }

    [Fact]
    public async Task Snapshot_IsIdempotent_CompletesOnlyAfterAllAssets_AndKeepsHistory()
    {
        var protector = new TrackingProtector(threshold: 1024);
        var service = new ClipboardService(
            _workspace.Database,
            _workspace.DataDirectory,
            protector,
            _workspace.Clock);
        var completedIds = new List<Guid>();
        service.SnapshotCompleted += completedIds.Add;
        var text = Encoding.UTF8.GetBytes("第一段文字");
        var html = Encoding.UTF8.GetBytes("<b>第一段文字</b>");
        var request = Request(ClipboardOrigin.Windows, text, html);

        var created = service.CreateSnapshot(request);
        Assert.False(created.Complete);

        var afterText = await service.UploadAssetAsync(
            created.Id,
            "text-plain",
            new MemoryStream(text),
            CancellationToken.None);
        Assert.False(afterText.Complete);
        Assert.Empty(completedIds);

        var afterHtml = await service.UploadAssetAsync(
            created.Id,
            "text-html",
            new MemoryStream(html),
            CancellationToken.None);
        Assert.True(afterHtml.Complete);
        Assert.Single(completedIds);
        Assert.Equal(text, service.ReadAsset(created.Id, "text-plain"));
        Assert.NotNull(service.GetLatest(ClipboardOrigin.Windows));

        var duplicate = await service.UploadAssetAsync(
            created.Id,
            "text-html",
            new MemoryStream([1, 2, 3]),
            CancellationToken.None);
        Assert.True(duplicate.Complete);
        Assert.Single(completedIds);

        var nextText = Encoding.UTF8.GetBytes("第二段");
        var next = await service.SaveLocalAsync(
            ClipboardOrigin.Windows,
            _workspace.Clock.Now.AddSeconds(3),
            null,
            [
                new ClipboardCaptureRepresentation(
                    "text-plain",
                    "text/plain",
                    nextText)
            ]);

        Assert.Equal(next.Id, service.GetLatest(ClipboardOrigin.Windows)!.Id);
        Assert.NotNull(service.GetSnapshot(created.Id));
        Assert.Equal(
            text,
            service.ReadAsset(created.Id, "text-plain"));
        Assert.Equal(
            [next.Id, created.Id],
            service.ListRecent(ClipboardOrigin.Windows, 10)
                .Select(item => item.Id)
                .ToArray());
        Assert.Equal(3, protector.ProtectCalls);
    }

    [Fact]
    public async Task Upload_WrongChecksum_DoesNotCompleteSnapshot()
    {
        var service = new ClipboardService(
            _workspace.Database,
            _workspace.DataDirectory,
            new TrackingProtector(1024),
            _workspace.Clock);
        var request = Request(
            ClipboardOrigin.Iphone,
            Encoding.UTF8.GetBytes("right"));
        var created = service.CreateSnapshot(request);

        var exception = await Assert.ThrowsAsync<ApiException>(
            () => service.UploadAssetAsync(
                created.Id,
                "text-plain",
                new MemoryStream(Encoding.UTF8.GetBytes("wrong")),
                CancellationToken.None));

        Assert.Equal("checksum_mismatch", exception.Code);
        Assert.False(service.GetSnapshot(created.Id)!.Complete);
        Assert.Null(service.GetLatest(ClipboardOrigin.Iphone));
    }

    [Fact]
    public async Task ConcurrentLocalSnapshots_HigherSequenceWinsWhenOlderFinishesLast()
    {
        var protector = new BlockingProtector("older");
        var service = new ClipboardService(
            _workspace.Database,
            _workspace.DataDirectory,
            protector,
            _workspace.Clock);
        var completed = new List<Guid>();
        service.SnapshotCompleted += completed.Add;
        var start = _workspace.Clock.Now;

        var olderTask = service.SaveLocalAsync(
            ClipboardOrigin.Windows,
            start,
            null,
            [Representation("older")],
            captureSequence: 1);
        await protector.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5));
        var newer = await service.SaveLocalAsync(
            ClipboardOrigin.Windows,
            start.AddSeconds(1),
            null,
            [Representation("newer")],
            captureSequence: 2);
        protector.Release.TrySetResult();
        var older = await olderTask;

        Assert.True(older.Complete);
        Assert.Equal(newer.Id, service.GetLatest(ClipboardOrigin.Windows)!.Id);
        Assert.Null(service.GetSnapshot(older.Id));
        Assert.Equal([newer.Id], completed);
        Assert.Equal(
            "newer"u8.ToArray(),
            service.ReadAsset(newer.Id, "text-plain"));
    }

    [Fact]
    public async Task ObservedNewerCapture_PreventsOlderSnapshotFromPublishingEarly()
    {
        var protector = new BlockingProtector("newer");
        var service = new ClipboardService(
            _workspace.Database,
            _workspace.DataDirectory,
            protector,
            _workspace.Clock);
        var completed = new List<Guid>();
        service.SnapshotCompleted += completed.Add;
        var start = _workspace.Clock.Now;

        var newerTask = service.SaveLocalAsync(
            ClipboardOrigin.Windows,
            start.AddSeconds(1),
            null,
            [Representation("newer")],
            captureSequence: 2);
        await protector.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5));
        var older = await service.SaveLocalAsync(
            ClipboardOrigin.Windows,
            start,
            null,
            [Representation("older")],
            captureSequence: 1);

        Assert.True(older.Complete);
        Assert.Null(service.GetLatest(ClipboardOrigin.Windows));
        Assert.Null(service.GetSnapshot(older.Id));
        Assert.Empty(completed);

        protector.Release.TrySetResult();
        var newer = await newerTask;
        Assert.Equal(newer.Id, service.GetLatest(ClipboardOrigin.Windows)!.Id);
        Assert.Equal([newer.Id], completed);
    }

    [Fact]
    public void CreateSnapshot_RejectsRepresentationOverClipboardLimit()
    {
        var service = new ClipboardService(
            _workspace.Database,
            _workspace.DataDirectory,
            new TrackingProtector(1024),
            _workspace.Clock);
        var oversized = new CreateClipboardRequest(
            ClipboardOrigin.Iphone,
            DateTimeOffset.UtcNow,
            null,
            [
                new ClipboardRepresentation(
                    "image-png",
                    "image/png",
                    ClipboardService.MaxRepresentationBytes + 1,
                    new string('a', 64))
            ]);

        var exception = Assert.Throws<ApiException>(
            () => service.CreateSnapshot(oversized));

        Assert.Equal(413, exception.StatusCode);
        Assert.Equal("clipboard_too_large", exception.Code);
    }

    [Fact]
    public async Task History_KeepsTenMostRecent_AndDeleteRestoresLatest()
    {
        var service = new ClipboardService(
            _workspace.Database,
            _workspace.DataDirectory,
            new TrackingProtector(1024),
            _workspace.Clock);
        var start = _workspace.Clock.Now;
        var snapshots = new List<ClipboardSnapshot>();
        for (var index = 0; index < 12; index++)
        {
            snapshots.Add(await service.SaveLocalAsync(
                ClipboardOrigin.Windows,
                start.AddSeconds(index),
                null,
                [Representation($"text-{index}")]));
        }

        var recent = service.ListRecent(ClipboardOrigin.Windows, 10);
        Assert.Equal(10, recent.Count);
        Assert.Equal(snapshots[^1].Id, recent[0].Id);
        Assert.Equal(snapshots[^10].Id, recent[^1].Id);
        Assert.Null(service.GetSnapshot(snapshots[0].Id));
        Assert.Equal(
            "text-11",
            service.GetTextPreview(snapshots[^1].Id));
        Assert.True(service.DeleteSnapshot(
            snapshots[^1].Id,
            ClipboardOrigin.Windows));
        Assert.Equal(
            snapshots[^2].Id,
            service.GetLatest(ClipboardOrigin.Windows)!.Id);
        Assert.Equal(
            "text-10",
            service.GetTextPreview(snapshots[^2].Id));

        service.ClearHistory(ClipboardOrigin.Windows);
        Assert.Empty(service.ListRecent(ClipboardOrigin.Windows, 10));
        Assert.Null(service.GetLatest(ClipboardOrigin.Windows));
    }

    private static ClipboardCaptureRepresentation Representation(string text)
    {
        return new ClipboardCaptureRepresentation(
            "text-plain",
            "text/plain",
            Encoding.UTF8.GetBytes(text));
    }

    private static CreateClipboardRequest Request(
        ClipboardOrigin origin,
        params byte[][] contents)
    {
        var mediaTypes = new[] { "text/plain", "text/html" };
        var assetIds = new[] { "text-plain", "text-html" };
        return new CreateClipboardRequest(
            origin,
            new DateTimeOffset(2026, 12, 17, 8, 0, 0, TimeSpan.Zero),
            null,
            contents
                .Select(
                    (content, index) => new ClipboardRepresentation(
                        assetIds[index],
                        mediaTypes[index],
                        content.Length,
                        TestHashes.Sha256(content)))
                .ToArray());
    }

    public void Dispose()
    {
        _workspace.Dispose();
    }

    private sealed class TrackingProtector : IClipboardDataProtector
    {
        public TrackingProtector(long threshold)
        {
            ProtectionThresholdBytes = threshold;
        }

        public int ProtectCalls
        {
            get;
            private set;
        }

        public long ProtectionThresholdBytes
        {
            get;
        }

        public byte[] Protect(byte[] plaintext)
        {
            ProtectCalls++;
            return plaintext.Reverse().ToArray();
        }

        public byte[] Unprotect(byte[] protectedData)
        {
            return protectedData.Reverse().ToArray();
        }
    }

    private sealed class BlockingProtector : IClipboardDataProtector
    {
        private readonly string _blockedText;

        public BlockingProtector(string blockedText)
        {
            _blockedText = blockedText;
        }

        public TaskCompletionSource Entered
        {
            get;
        } = new(TaskCreationOptions.RunContinuationsAsynchronously);

        public TaskCompletionSource Release
        {
            get;
        } = new(TaskCreationOptions.RunContinuationsAsynchronously);

        public long ProtectionThresholdBytes
        {
            get
            {
                return 1024;
            }
        }

        public byte[] Protect(byte[] plaintext)
        {
            if (string.Equals(
                Encoding.UTF8.GetString(plaintext),
                _blockedText,
                StringComparison.Ordinal))
            {
                Entered.TrySetResult();
                Release.Task.GetAwaiter().GetResult();
            }

            return plaintext;
        }

        public byte[] Unprotect(byte[] protectedData)
        {
            return protectedData;
        }
    }
}
