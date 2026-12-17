using System.ComponentModel;
using System.IO;
using System.Windows;
using System.Windows.Threading;
using Ferry.App.Infrastructure;
using Ferry.App.ViewModels;

namespace Ferry.App;

/**
 * Ferry 中文主窗口与定时刷新
 */
public partial class MainWindow : Window
{
    private readonly MainViewModel _viewModel;
    private readonly DispatcherTimer _refreshTimer;

    public MainWindow(
        FerryServices services,
        Action retryServer)
    {
        InitializeComponent();
        _viewModel = new MainViewModel(services, retryServer);
        DataContext = _viewModel;
        _refreshTimer = new DispatcherTimer(
            TimeSpan.FromMilliseconds(500),
            DispatcherPriority.Background,
            (_, _) => _viewModel.Refresh(),
            Dispatcher);
        _refreshTimer.Start();
    }

    public event Action? HideRequested;

    public bool AllowClose
    {
        get;
        set;
    }

    public void ShowFromTray()
    {
        Show();
        if (WindowState == WindowState.Minimized)
        {
            WindowState = WindowState.Normal;
        }

        Activate();
        Topmost = true;
        Topmost = false;
        Focus();
    }

    private void GeneratePairing_Click(
        object sender,
        RoutedEventArgs e)
    {
        _viewModel.GeneratePairing();
    }

    private void Unpair_Click(
        object sender,
        RoutedEventArgs e)
    {
        var result = System.Windows.MessageBox.Show(
            this,
            "解除配对后，当前 iPhone 将无法连接，是否继续？",
            "Ferry",
            MessageBoxButton.YesNo,
            MessageBoxImage.Question);
        if (result == MessageBoxResult.Yes)
        {
            _viewModel.Unpair();
        }
    }

    private void ChooseInbox_Click(
        object sender,
        RoutedEventArgs e)
    {
        _viewModel.ChooseInboxDirectory();
    }

    private void Window_DragEnter(
        object sender,
        System.Windows.DragEventArgs e)
    {
        if (e.Data.GetDataPresent(System.Windows.DataFormats.FileDrop) &&
            _viewModel.CanChooseFiles)
        {
            e.Effects = System.Windows.DragDropEffects.Copy;
        }
        else
        {
            e.Effects = System.Windows.DragDropEffects.None;
        }

        e.Handled = true;
    }

    private async void Window_Drop(
        object sender,
        System.Windows.DragEventArgs e)
    {
        if (!e.Data.GetDataPresent(System.Windows.DataFormats.FileDrop))
        {
            return;
        }

        var paths = (e.Data.GetData(System.Windows.DataFormats.FileDrop) as string[])
            ?.Where(File.Exists)
            .ToArray();
        if (paths is { Length: > 0 })
        {
            await _viewModel.EnqueueSelectedFilesAsync(paths);
        }
    }

    private async void ChooseFiles_Click(
        object sender,
        RoutedEventArgs e)
    {
        await _viewModel.ChooseFilesToSendAsync();
    }

    private async void TransferAction_Click(
        object sender,
        RoutedEventArgs e)
    {
        if (sender is FrameworkElement { Tag: TransferRow row })
        {
            await _viewModel.HandleTransferActionAsync(row.Id);
        }
    }

    private void OpenInbox_Click(
        object sender,
        RoutedEventArgs e)
    {
        _viewModel.OpenInboxDirectory();
    }

    private void RetryServer_Click(
        object sender,
        RoutedEventArgs e)
    {
        _viewModel.RetryServer();
    }

    private void Window_Closing(
        object? sender,
        CancelEventArgs e)
    {
        if (AllowClose)
        {
            return;
        }

        e.Cancel = true;
        HideRequested?.Invoke();
    }

    private void Window_Closed(
        object? sender,
        EventArgs e)
    {
        _refreshTimer.Stop();
    }
}
