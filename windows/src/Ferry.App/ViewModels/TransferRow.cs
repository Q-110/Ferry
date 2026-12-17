namespace Ferry.App.ViewModels;

/**
 * 文件队列界面行
 */
public sealed record TransferRow(
    string Name,
    string Direction,
    string Status,
    double Progress);
