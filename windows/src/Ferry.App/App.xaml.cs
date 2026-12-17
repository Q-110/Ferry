using System.Windows;
using Ferry.App.Clipboard;
using Ferry.App.Infrastructure;

namespace Ferry.App;

/**
 * WPF 应用入口与后台生命周期
 */
public partial class App : System.Windows.Application
{
    private const string SingleInstanceMutexName =
        @"Local\Ferry.SingleInstance";
    private const string ShowWindowEventName =
        @"Local\Ferry.ShowWindow";
    private FerryServices? _services;
    private ServerSupervisor? _supervisor;
    private ClipboardCoordinator? _coordinator;
    private TrayIconService? _tray;
    private MainWindow? _mainWindow;
    private Mutex? _instanceMutex;
    private EventWaitHandle? _showEvent;
    private ManualResetEvent? _shutdownEvent;
    private Task? _instanceListener;
    private bool _exiting;
    private bool _disposed;

    protected override void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);
        var background = e.Args.Any(
            argument => string.Equals(
                argument,
                "--background",
                StringComparison.OrdinalIgnoreCase));
        _instanceMutex = new Mutex(
            initiallyOwned: true,
            SingleInstanceMutexName,
            out var isFirstInstance);
        if (!isFirstInstance)
        {
            _instanceMutex.Dispose();
            _instanceMutex = null;
            if (!background)
            {
                SignalRunningInstance();
            }

            Shutdown(0);
            return;
        }

        try
        {
            _showEvent = new EventWaitHandle(
                initialState: false,
                EventResetMode.AutoReset,
                ShowWindowEventName);
            _shutdownEvent = new ManualResetEvent(false);
            _services = new FerryServices(new ApplicationPaths());
            _services.ApplicationSettings.InitializeStartupRegistration();
            _supervisor = new ServerSupervisor(_services);
            _supervisor.Start();
            _coordinator = new ClipboardCoordinator(
                _services,
                Dispatcher);
            _coordinator.Start();
            _mainWindow = new MainWindow(
                _services,
                _supervisor.RequestImmediateCheck);
            MainWindow = _mainWindow;
            _tray = new TrayIconService();
            _tray.OpenRequested += () =>
                Dispatcher.BeginInvoke(_mainWindow.ShowFromTray);
            _tray.ExitRequested += () =>
                Dispatcher.BeginInvoke(RequestExitAsync);
            _mainWindow.HideRequested += () => _mainWindow.Hide();
            StartInstanceListener();
            if (!background)
            {
                _mainWindow.Show();
            }
        }
        catch (Exception exception)
        {
            System.Windows.MessageBox.Show(
                "Ferry 启动失败：" + exception.Message,
                "Ferry",
                MessageBoxButton.OK,
                MessageBoxImage.Error);
            Shutdown(1);
        }
    }

    protected override void OnExit(ExitEventArgs e)
    {
        DisposeResources();
        base.OnExit(e);
    }

    private async void RequestExitAsync()
    {
        if (_exiting)
        {
            return;
        }

        _exiting = true;
        if (_mainWindow is not null)
        {
            _mainWindow.AllowClose = true;
        }

        await DisposeResourcesAsync();
        Shutdown();
    }

    private async Task DisposeResourcesAsync()
    {
        if (_disposed)
        {
            return;
        }

        _disposed = true;
        StopInstanceListener();
        _tray?.Dispose();
        _coordinator?.Dispose();
        if (_supervisor is not null)
        {
            await _supervisor.DisposeAsync();
        }

        _services?.Dispose();
    }

    private void DisposeResources()
    {
        if (_disposed)
        {
            return;
        }

        _disposed = true;
        StopInstanceListener();
        _tray?.Dispose();
        _coordinator?.Dispose();
        if (_supervisor is not null)
        {
            Task.Run(async () => await _supervisor.DisposeAsync())
                .GetAwaiter()
                .GetResult();
        }

        _services?.Dispose();
    }

    private void StartInstanceListener()
    {
        var showEvent = _showEvent ??
            throw new InvalidOperationException("单实例事件尚未创建");
        var shutdownEvent = _shutdownEvent ??
            throw new InvalidOperationException("单实例退出事件尚未创建");
        _instanceListener = Task.Run(() =>
        {
            var handles = new WaitHandle[]
            {
                showEvent,
                shutdownEvent
            };
            while (true)
            {
                var signaled = WaitHandle.WaitAny(handles);
                if (signaled == 1)
                {
                    return;
                }

                Dispatcher.BeginInvoke(
                    () => _mainWindow?.ShowFromTray());
            }
        });
    }

    private void StopInstanceListener()
    {
        _shutdownEvent?.Set();
        if (_instanceListener is not null)
        {
            _instanceListener.Wait(TimeSpan.FromSeconds(2));
            _instanceListener = null;
        }

        _showEvent?.Dispose();
        _showEvent = null;
        _shutdownEvent?.Dispose();
        _shutdownEvent = null;
        _instanceMutex?.Dispose();
        _instanceMutex = null;
    }

    private static void SignalRunningInstance()
    {
        try
        {
            using var showEvent =
                EventWaitHandle.OpenExisting(ShowWindowEventName);
            showEvent.Set();
        }
        catch
        {
        }
    }
}
