namespace Ferry.App.ViewModels;

/**
 * 文件队列界面行
 */
public sealed record TransferRow(
    Guid Id,
    string Name,
    string Direction,
    string Status,
    double Progress,
    bool CanCancel)
{
    public string ActionLabel
    {
        get => CanCancel ? "取消" : "移除";
    }
}
