using System.Windows.Threading;
using System.Threading.Channels;
using Ferry.App.Infrastructure;
using Ferry.Core.Clipboard;
using Ferry.Core.Protocol;

namespace Ferry.App.Clipboard;

/**
 * 桥接 Windows 剪贴板监听 手机剪贴板写入与文件队列
 */
public sealed class ClipboardCoordinator : IDisposable
{
    private sealed record QueuedClipboardCapture(
        long Sequence,
        ClipboardCapture? Capture);

    private readonly FerryServices _services;
    private readonly Dispatcher _dispatcher;
    private readonly ClipboardLoopGuard _loopGuard = new();
    private readonly ClipboardMonitor _monitor;
    private readonly ClipboardWriter _writer;
    private readonly Channel<QueuedClipboardCapture> _captures =
        Channel.CreateUnbounded<QueuedClipboardCapture>(
            new UnboundedChannelOptions
            {
                SingleReader = true,
                SingleWriter = true
            });
    private readonly CancellationTokenSource _shutdown = new();
    private readonly object _orderGate = new();
    private Task? _captureConsumer;
    private long _captureSequence;
    private bool _disposed;

    public ClipboardCoordinator(
        FerryServices services,
        Dispatcher dispatcher)
    {
        _services = services;
        _dispatcher = dispatcher;
        _monitor = new ClipboardMonitor(_loopGuard);
        _writer = new ClipboardWriter(_loopGuard);
    }

    public void Start()
    {
        _monitor.Captured += OnCaptured;
        _services.Clipboard.SnapshotCompleted += OnSnapshotCompleted;
        _captureConsumer = Task.Run(
            () => ConsumeCapturesAsync(_shutdown.Token));
    }

    public void Dispose()
    {
        if (_disposed)
        {
            return;
        }

        _disposed = true;
        _monitor.Captured -= OnCaptured;
        _services.Clipboard.SnapshotCompleted -= OnSnapshotCompleted;
        _monitor.Dispose();
        _shutdown.Cancel();
        _captures.Writer.TryComplete();
        var consumerStopped = true;
        if (_captureConsumer is not null)
        {
            consumerStopped = _captureConsumer.Wait(
                TimeSpan.FromSeconds(2));
            _captureConsumer = null;
        }

        if (consumerStopped)
        {
            _shutdown.Dispose();
        }
    }

    private void OnCaptured(ClipboardCapture? capture)
    {
        var queuedCapture =
            capture is null ||
            (capture.Files.Count == 0 &&
             capture.Representations.Count == 0)
                ? null
                : capture;
        long sequence;
        lock (_orderGate)
        {
            sequence = ++_captureSequence;
            _services.Clipboard.ObserveCaptureSequence(sequence);
            if (queuedCapture is null || queuedCapture.Files.Count > 0)
            {
                _services.Runtime.ClearSystemClipboardSnapshot();
            }
            _captures.Writer.TryWrite(new QueuedClipboardCapture(
                sequence,
                queuedCapture));
        }
    }

    private async Task ConsumeCapturesAsync(CancellationToken cancellationToken)
    {
        try
        {
            await foreach (var item in _captures.Reader.ReadAllAsync(
                cancellationToken))
            {
                try
                {
                    if (item.Capture is null)
                    {
                        lock (_orderGate)
                        {
                            if (item.Sequence == _captureSequence)
                            {
                                _services.Clipboard.ClearLatest(
                                    ClipboardOrigin.Windows);
                                _services.Runtime
                                    .ClearSystemClipboardSnapshot();
                            }
                        }

                        await _services.Files.ReplaceClipboardImagesAsync(
                            [],
                            cancellationToken);
                        continue;
                    }

                    if (item.Capture.Files.Count > 0)
                    {
                        lock (_orderGate)
                        {
                            if (item.Sequence == _captureSequence)
                            {
                                _services.Clipboard.ClearLatest(
                                    ClipboardOrigin.Windows);
                                _services.Runtime
                                    .ClearSystemClipboardSnapshot();
                            }
                        }

                        await _services.Files.ReplaceClipboardImagesAsync(
                            item.Capture.Files,
                            cancellationToken);
                        continue;
                    }

                    lock (_orderGate)
                    {
                        if (item.Sequence != _captureSequence)
                        {
                            continue;
                        }
                    }

                    await _services.Files.ReplaceClipboardImagesAsync(
                        [],
                        cancellationToken);
                    var now = DateTimeOffset.UtcNow;
                    var saved = await _services.Clipboard.SaveLocalAsync(
                        ClipboardOrigin.Windows,
                        now,
                        null,
                        item.Capture.Representations,
                        cancellationToken,
                        item.Sequence);
                    lock (_orderGate)
                    {
                        if (item.Sequence != _captureSequence)
                        {
                            var staleLatest = _services.Clipboard.GetLatest(
                                ClipboardOrigin.Windows);
                            if (staleLatest?.Id == saved.Id)
                            {
                                _services.Clipboard.DeleteSnapshot(saved.Id);
                            }

                            continue;
                        }

                        var latest = _services.Clipboard.GetLatest(
                            ClipboardOrigin.Windows);
                        if (latest is not null)
                        {
                            _services.Runtime.SetSystemClipboardSnapshot(
                                ClipboardOrigin.Windows,
                                latest.Id,
                                DateTimeOffset.UtcNow);
                        }
                    }
                }
                catch (OperationCanceledException)
                    when (cancellationToken.IsCancellationRequested)
                {
                    return;
                }
                catch (Exception exception)
                {
                    _services.Runtime.SetError(
                        "保存 Windows 剪贴板失败：" + exception.Message);
                }
            }
        }
        catch (OperationCanceledException)
            when (cancellationToken.IsCancellationRequested)
        {
        }
    }

    private void OnSnapshotCompleted(Guid id)
    {
        var snapshot = _services.Clipboard.GetSnapshot(id);
        if (snapshot is null ||
            snapshot.Origin != ClipboardOrigin.Iphone)
        {
            return;
        }

        if (_dispatcher.HasShutdownStarted)
        {
            return;
        }

        _dispatcher.BeginInvoke(
            DispatcherPriority.Normal,
            new Action(() =>
            {
                try
                {
                    var assets = _services.Clipboard.ReadAllAssets(id);
                    if (_writer.Write(assets))
                    {
                        _services.Runtime.SetSystemClipboardSnapshot(
                            ClipboardOrigin.Iphone,
                            id,
                            DateTimeOffset.UtcNow);
                    }
                }
                catch (Exception exception)
                {
                    _services.Runtime.SetError(
                        "写入 Windows 剪贴板失败：" + exception.Message);
                }
            }));
    }
}
