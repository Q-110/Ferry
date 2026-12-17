using System.Collections.ObjectModel;
using System.ComponentModel;
using System.IO;
using System.Runtime.CompilerServices;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using Ferry.App.Infrastructure;
using Ferry.Core.Files;
using Ferry.Core.Protocol;
using Ferry.Core.Storage;
using QRCoder;

namespace Ferry.App.ViewModels;

/**
 * Windows 主界面状态与操作
 */
public sealed class MainViewModel : INotifyPropertyChanged
{
    private static readonly TimeSpan OperationErrorLifetime =
        TimeSpan.FromSeconds(8);
    private readonly FerryServices _services;
    private readonly Action _retryServer;
    private readonly TimeProvider _clock;
    private readonly Func<IReadOnlyList<string>?> _filePicker;
    private string _serverStatusText = "正在启动";
    private string _serverDetail = string.Empty;
    private string _connectionStatusText = "尚未配对";
    private string _connectionDetail = string.Empty;
    private string _pairedDeviceText = string.Empty;
    private string _clipboardSummary = "等待复制";
    private string _clipboardDetail = string.Empty;
    private string _inboxDirectory = string.Empty;
    private string _errorMessage = string.Empty;
    private string _operationError = string.Empty;
    private string _pairingFeedback = string.Empty;
    private string _operationErrorRuntimeMessage = string.Empty;
    private DateTimeOffset _operationErrorShownAtUtc;
    private ImageSource? _pairingQr;
    private bool _isPaired;
    private bool _canPair;
    private bool _canUnpair;
    private bool _startAtLogin;
    private bool _hasOffer;
    private Guid _lastClipboardId;
    private ClipboardOrigin? _lastClipboardOrigin;
    private string _transferSignature = string.Empty;
    private readonly HashSet<Guid> _pendingTransferIds = [];
    private bool _suppressSettings;
    private bool _isEnqueuingFiles;

    public MainViewModel(
        FerryServices services,
        Action retryServer,
        TimeProvider? clock = null,
        Func<IReadOnlyList<string>?>? filePicker = null)
    {
        _services = services;
        _retryServer = retryServer;
        _clock = clock ?? TimeProvider.System;
        _filePicker = filePicker ?? PickFilesWithDialog;
        _services.Runtime.SystemClipboardChanged +=
            OnSystemClipboardChanged;
        Refresh();
    }

    public event PropertyChangedEventHandler? PropertyChanged;

    public ObservableCollection<TransferRow> Transfers
    {
        get;
    } = [];

    public bool CanChooseFiles
    {
        get
        {
            return !_isEnqueuingFiles;
        }
    }

    public string ServerStatusText
    {
        get => _serverStatusText;
        private set => SetField(ref _serverStatusText, value);
    }

    public string ServerDetail
    {
        get => _serverDetail;
        private set => SetField(ref _serverDetail, value);
    }

    public string ConnectionStatusText
    {
        get => _connectionStatusText;
        private set => SetField(ref _connectionStatusText, value);
    }

    public string ConnectionDetail
    {
        get => _connectionDetail;
        private set => SetField(ref _connectionDetail, value);
    }

    public string PairedDeviceText
    {
        get => _pairedDeviceText;
        private set => SetField(ref _pairedDeviceText, value);
    }

    public string ClipboardSummary
    {
        get => _clipboardSummary;
        private set => SetField(ref _clipboardSummary, value);
    }

    public string ClipboardDetail
    {
        get => _clipboardDetail;
        private set => SetField(ref _clipboardDetail, value);
    }

    public string InboxDirectory
    {
        get => _inboxDirectory;
        private set => SetField(ref _inboxDirectory, value);
    }

    public string ErrorMessage
    {
        get => _errorMessage;
        private set
        {
            if (SetField(ref _errorMessage, value))
            {
                OnPropertyChanged(nameof(HasError));
            }
        }
    }

    public bool HasError
    {
        get
        {
            return !string.IsNullOrWhiteSpace(ErrorMessage);
        }
    }

    public string PairingFeedback
    {
        get => _pairingFeedback;
        private set => SetField(ref _pairingFeedback, value);
    }

    public ImageSource? PairingQr
    {
        get => _pairingQr;
        private set
        {
            if (SetField(ref _pairingQr, value))
            {
                OnPropertyChanged(nameof(HasPairingQr));
            }
        }
    }

    public bool HasPairingQr
    {
        get
        {
            return PairingQr is not null;
        }
    }

    public bool IsPaired
    {
        get => _isPaired;
        private set => SetField(ref _isPaired, value);
    }

    public bool CanPair
    {
        get => _canPair;
        private set => SetField(ref _canPair, value);
    }

    public bool CanUnpair
    {
        get => _canUnpair;
        private set => SetField(ref _canUnpair, value);
    }

    public bool StartAtLogin
    {
        get => _startAtLogin;
        set
        {
            if (_startAtLogin == value)
            {
                return;
            }

            if (_suppressSettings)
            {
                SetField(ref _startAtLogin, value);
                return;
            }

            try
            {
                _services.ApplicationSettings.StartAtLogin = value;
                SetField(ref _startAtLogin, value);
            }
            catch (Exception exception)
            {
                ErrorMessage = "保存登录启动设置失败：" + exception.Message;
                OnPropertyChanged();
            }
        }
    }

    public void Refresh()
    {
        var runtime = _services.Runtime.GetSnapshot();
        var paired = _services.Pairing.GetPairedDevice();
        IsPaired = paired is not null;
        CanUnpair = paired is not null;
        CanPair = runtime.ServerState == "running" && paired is null;
        PairedDeviceText = paired is null
            ? string.Empty
            : $"{paired.DeviceName} · {paired.PairedAtUtc.ToLocalTime():yyyy-MM-dd HH:mm}";
        var runtimeError = runtime.ErrorMessage ?? string.Empty;
        if (!string.IsNullOrEmpty(_operationError) &&
            (runtimeError != _operationErrorRuntimeMessage ||
             _clock.GetUtcNow() - _operationErrorShownAtUtc >= OperationErrorLifetime))
        {
            _operationError = string.Empty;
        }

        ErrorMessage = string.IsNullOrEmpty(_operationError)
            ? runtimeError
            : _operationError;

        if (runtime.ServerState == "running")
        {
            ServerStatusText = "服务在线";
            ServerDetail = runtime.ServerBaseUrl ?? string.Empty;
        }
        else if (runtime.ServerState == "stopped")
        {
            ServerStatusText = "服务未就绪";
            ServerDetail = string.Empty;
        }
        else
        {
            ServerStatusText = "正在启动";
            ServerDetail = string.Empty;
        }

        if (paired is null)
        {
            ConnectionStatusText = "尚未配对";
            ConnectionDetail = string.Empty;
        }
        else if (runtime.LastPath is null)
        {
            ConnectionStatusText = "等待 iPhone 连接";
            ConnectionDetail = string.Empty;
        }
        else
        {
            ConnectionStatusText = runtime.LastPath.Kind switch
            {
                PathKind.Direct => "Tailscale 直连",
                PathKind.Derp => runtime.LastPath.Relay is null
                    ? "DERP 中继"
                    : $"DERP 中继 · {runtime.LastPath.Relay}",
                PathKind.PeerRelay => "Peer Relay 中继",
                _ => "无法确认直连路径"
            };
            ConnectionDetail = runtime.LastSeenAtUtc is null
                ? string.Empty
                : "最近连接 " +
                  runtime.LastSeenAtUtc.Value
                      .ToLocalTime()
                      .ToString("HH:mm:ss");
        }

        RefreshPairing(paired);
        RefreshClipboard();
        RefreshTransfers();
        var inbox = _services.Settings.InboxDirectory;
        InboxDirectory = inbox;
        _suppressSettings = true;
        try
        {
            StartAtLogin = _services.ApplicationSettings.StartAtLogin;
        }
        finally
        {
            _suppressSettings = false;
        }
    }

    public void GeneratePairing()
    {
        var baseUrl = _services.Runtime.GetSnapshot().ServerBaseUrl;
        if (string.IsNullOrWhiteSpace(baseUrl))
        {
            PairingFeedback = "等待 Tailscale 服务就绪后生成配对二维码";
            return;
        }

        try
        {
            var offer = _services.Pairing.CreateOffer(baseUrl);
            _hasOffer = true;
            PairingQr = CreateQrImage(offer.PairingUri);
            PairingFeedback =
                $"配对码有效期至 {offer.ExpiresAtUtc.ToLocalTime():HH:mm}";
        }
        catch (Exception exception)
        {
            PairingFeedback = "生成配对二维码失败：" + exception.Message;
            PairingQr = null;
        }
    }

    public void Unpair()
    {
        _services.Pairing.Unpair();
        _services.Runtime.ResetConnection();
        _hasOffer = false;
        PairingQr = null;
        PairingFeedback = "已解除配对";
        Refresh();
    }

    public void ChooseInboxDirectory()
    {
        using var dialog = new System.Windows.Forms.FolderBrowserDialog
        {
            Description = "选择 Ferry 收件目录",
            UseDescriptionForTitle = true,
            SelectedPath = _services.Settings.InboxDirectory,
            ShowNewFolderButton = true
        };
        if (dialog.ShowDialog() == System.Windows.Forms.DialogResult.OK)
        {
            _services.Settings.SetInboxDirectory(dialog.SelectedPath);
            InboxDirectory = dialog.SelectedPath;
        }
    }

    public async Task ChooseFilesToSendAsync()
    {
        if (_isEnqueuingFiles)
        {
            SetOperationError("正在加入文件，请稍候");
            return;
        }

        var filePaths = _filePicker();
        if (filePaths is { Count: > 0 })
        {
            await EnqueueSelectedFilesAsync(filePaths);
        }
    }

    public async Task EnqueueSelectedFilesAsync(
        IReadOnlyList<string> filePaths)
    {
        if (filePaths.Count == 0)
        {
            return;
        }

        if (_isEnqueuingFiles)
        {
            SetOperationError("正在加入文件，请稍候");
            return;
        }

        _isEnqueuingFiles = true;
        OnPropertyChanged(nameof(CanChooseFiles));
        ClearOperationError();
        var failures = new List<string>();
        try
        {
            foreach (var path in filePaths)
            {
                try
                {
                    await _services.Files.EnqueueSelectedAsync(path);
                }
                catch (Exception exception)
                {
                    failures.Add(
                        Path.GetFileName(path) + "：" + exception.Message);
                }
            }
        }
        finally
        {
            _isEnqueuingFiles = false;
            OnPropertyChanged(nameof(CanChooseFiles));
            if (failures.Count > 0)
            {
                var prefix = failures.Count == filePaths.Count
                    ? "加入文件失败："
                    : "部分文件加入失败：";
                SetOperationError(prefix + string.Join("；", failures));
            }

            _transferSignature = "refresh";
            Refresh();
        }
    }

    public async Task HandleTransferActionAsync(Guid id)
    {
        if (!_pendingTransferIds.Add(id))
        {
            return;
        }

        ClearOperationError();
        var action = "移除";
        try
        {
            var transfer = _services.Database.GetTransfer(id);
            if (transfer is null)
            {
                return;
            }

            if (transfer.State == TransferState.Uploading)
            {
                action = "取消";
                await _services.Files.CancelAsync(id);
            }
            else
            {
                await _services.Files.RemoveFromQueueAsync(id);
            }
        }
        catch (Exception exception)
        {
            SetOperationError(action + "文件失败：" + exception.Message);
        }
        finally
        {
            _pendingTransferIds.Remove(id);
            _transferSignature = "refresh";
            Refresh();
        }
    }

    public void OpenInboxDirectory()
    {
        try
        {
            var inbox = _services.Settings.InboxDirectory;
            Directory.CreateDirectory(inbox);
            System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo
            {
                FileName = "explorer.exe",
                Arguments = $"\"{inbox}\"",
                UseShellExecute = true
            });
        }
        catch (Exception exception)
        {
            ErrorMessage = "打开收件目录失败：" + exception.Message;
        }
    }

    public void RetryServer()
    {
        _serverStatusText = "正在启动";
        OnPropertyChanged(nameof(ServerStatusText));
        _retryServer();
    }

    private void RefreshPairing(PairedDevice? paired)
    {
        if (paired is not null)
        {
            if (_hasOffer)
            {
                _hasOffer = false;
                PairingQr = null;
                PairingFeedback = "配对成功";
            }

            return;
        }

        if (_hasOffer && _services.Pairing.GetActiveOffer() is null)
        {
            _hasOffer = false;
            PairingQr = null;
            PairingFeedback = "配对码已过期，请重新生成";
        }
    }

    private void RefreshClipboard()
    {
        var runtime = _services.Runtime.GetSnapshot();
        var snapshotId = runtime.SystemClipboardSnapshotId;
        var origin = runtime.SystemClipboardOrigin;
        var snapshot = snapshotId is null
            ? null
            : _services.Clipboard.GetSnapshot(snapshotId.Value);
        if (snapshot is null || origin is null)
        {
            ClipboardSummary = "暂无复制内容";
            ClipboardDetail = string.Empty;
            _lastClipboardId = Guid.Empty;
            _lastClipboardOrigin = null;
            return;
        }

        if (_lastClipboardId != snapshot.Id ||
            _lastClipboardOrigin != origin)
        {
            _lastClipboardId = snapshot.Id;
            _lastClipboardOrigin = origin;
            ClipboardSummary = DescribeClipboard(snapshot);
        }

        var source = origin == ClipboardOrigin.Iphone
            ? "来自 iPhone · 已写入系统剪贴板"
            : "系统剪贴板 · Windows";
        var changedAt = runtime.SystemClipboardChangedAtUtc ??
            snapshot.CreatedAtUtc;
        ClipboardDetail = source + " · " +
            changedAt.ToLocalTime().ToString("HH:mm:ss");
    }

    private string DescribeClipboard(ClipboardSnapshot snapshot)
    {
        var names = new List<string>();
        if (snapshot.Representations.Any(
            item => item.MediaType == "text/plain"))
        {
            try
            {
                var text = System.Text.Encoding.UTF8.GetString(
                    _services.Clipboard.ReadAsset(snapshot.Id, "text-plain"));
                var compact = string.Join(
                    ' ',
                    text.Split(
                        ['\r', '\n', '\t'],
                        StringSplitOptions.RemoveEmptyEntries |
                        StringSplitOptions.TrimEntries));
                return compact.Length <= 80
                    ? compact
                    : compact[..80] + "…";
            }
            catch
            {
                names.Add("文本");
            }
        }

        if (snapshot.Representations.Any(
            item => item.MediaType is "text/html" or "text/rtf"))
        {
            names.Add("富文本");
        }

        if (snapshot.Representations.Any(item => item.MediaType == "image/png"))
        {
            names.Add("图片");
        }

        return names.Count == 0 ? "剪贴板内容" : string.Join(" · ", names);
    }

    private void RefreshTransfers()
    {
        var entities = _services.Database.ListTransfers();
        var signature = string.Join(
            "|",
            entities.Select(
                item =>
                    $"{item.Id:N}:{item.State}:{item.CompletedChunks.Count}:{item.Error}"));
        if (signature == _transferSignature)
        {
            return;
        }

        _transferSignature = signature;
        Transfers.Clear();
        foreach (var entity in entities
                     .Where(item => item.State != TransferState.Canceled)
                     .Take(12))
        {
            var total = ChunkPlanner.Count(
                entity.Length,
                entity.ChunkSize);
            var completed = entity.CompletedChunks.Count;
            var progress = entity.State switch
            {
                TransferState.Completed => 100d,
                TransferState.Uploading when total > 0 =>
                    100d * completed / total,
                _ => 0d
            };
            var direction = entity.Direction == TransferDirection.ToWindows
                ? "iPhone → Windows"
                : "Windows → iPhone";
            var status = entity.State switch
            {
                TransferState.Completed => "已完成",
                TransferState.Ready => "等待 iPhone",
                TransferState.Uploading when total > 0 =>
                    $"已接收 {completed} / {total}",
                TransferState.Uploading => "等待完成",
                TransferState.Failed => "失败 · " + (entity.Error ?? "未知原因"),
                _ => "已取消"
            };
            Transfers.Add(new TransferRow(
                entity.Id,
                entity.Name,
                direction,
                status,
                progress,
                entity.State == TransferState.Uploading));
        }
    }

    private void SetOperationError(string message)
    {
        _operationError = message;
        _operationErrorShownAtUtc = _clock.GetUtcNow();
        _operationErrorRuntimeMessage =
            _services.Runtime.GetSnapshot().ErrorMessage ?? string.Empty;
        ErrorMessage = message;
    }

    private void ClearOperationError()
    {
        _operationError = string.Empty;
        _operationErrorRuntimeMessage = string.Empty;
        _operationErrorShownAtUtc = default;
        var runtime = _services.Runtime.GetSnapshot();
        ErrorMessage = runtime.ErrorMessage ?? string.Empty;
    }

    private static IReadOnlyList<string>? PickFilesWithDialog()
    {
        var dialog = new Microsoft.Win32.OpenFileDialog
        {
            Title = "选择要发送到 iPhone 的文件",
            CheckFileExists = true,
            Multiselect = true
        };
        return dialog.ShowDialog() == true
            ? dialog.FileNames
            : null;
    }

    private static ImageSource CreateQrImage(string value)
    {
        using var data = QRCodeGenerator.GenerateQrCode(
            value,
            QRCodeGenerator.ECCLevel.Q);
        var bytes = new PngByteQRCode(data).GetGraphic(10);
        using var stream = new MemoryStream(bytes, writable: false);
        var image = new BitmapImage();
        image.BeginInit();
        image.CacheOption = BitmapCacheOption.OnLoad;
        image.StreamSource = stream;
        image.EndInit();
        image.Freeze();
        return image;
    }

    private void OnSystemClipboardChanged()
    {
        var application = System.Windows.Application.Current;
        if (application is null)
        {
            Refresh();
            return;
        }

        if (application.Dispatcher.CheckAccess())
        {
            Refresh();
        }
        else
        {
            application.Dispatcher.BeginInvoke(
                new Action(Refresh));
        }
    }

    private bool SetField<T>(
        ref T field,
        T value,
        [CallerMemberName] string? propertyName = null)
    {
        if (EqualityComparer<T>.Default.Equals(field, value))
        {
            return false;
        }

        field = value;
        OnPropertyChanged(propertyName);
        return true;
    }

    private void OnPropertyChanged(
        [CallerMemberName] string? propertyName = null)
    {
        PropertyChanged?.Invoke(
            this,
            new PropertyChangedEventArgs(propertyName));
    }
}
