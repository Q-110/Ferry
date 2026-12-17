using System.Drawing;
using System.Windows.Forms;

namespace Ferry.App.Infrastructure;

/**
 * Windows 托盘图标与菜单
 */
public sealed class TrayIconService : IDisposable
{
    private readonly MemoryStream _iconStream;
    private readonly Icon _icon;
    private readonly NotifyIcon _notifyIcon;

    public TrayIconService()
    {
        var resource = System.Windows.Application.GetResourceStream(
            new Uri(
                "pack://application:,,,/Ferry;component/Assets/icon.ico",
                UriKind.Absolute)) ??
            throw new InvalidOperationException("无法加载 Ferry 托盘图标");
        using var source = resource.Stream;
        _iconStream = new MemoryStream();
        source.CopyTo(_iconStream);
        _iconStream.Position = 0;
        _icon = new Icon(_iconStream);
        var menu = new ContextMenuStrip();
        var open = new ToolStripMenuItem("打开 Ferry");
        open.Click += (_, _) => OpenRequested?.Invoke();
        var exit = new ToolStripMenuItem("退出");
        exit.Click += (_, _) => ExitRequested?.Invoke();
        menu.Items.Add(open);
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add(exit);
        _notifyIcon = new NotifyIcon
        {
            Icon = _icon,
            Text = "Ferry",
            Visible = true,
            ContextMenuStrip = menu
        };
        _notifyIcon.DoubleClick += (_, _) => OpenRequested?.Invoke();
    }

    public event Action? OpenRequested;

    public event Action? ExitRequested;

    public void Dispose()
    {
        _notifyIcon.Visible = false;
        _notifyIcon.Dispose();
        _icon.Dispose();
        _iconStream.Dispose();
    }
}
