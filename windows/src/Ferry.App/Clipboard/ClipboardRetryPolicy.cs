namespace Ferry.App.Clipboard;

/**
 * 打开系统剪贴板失败时的有限退避策略
 */
public static class ClipboardRetryPolicy
{
    private static readonly TimeSpan[] Delays =
    [
        TimeSpan.FromMilliseconds(50),
        TimeSpan.FromMilliseconds(100),
        TimeSpan.FromMilliseconds(200),
        TimeSpan.FromMilliseconds(400),
        TimeSpan.FromMilliseconds(800)
    ];

    public static TimeSpan? GetDelay(int retryNumber)
    {
        if (retryNumber < 1 || retryNumber > Delays.Length)
        {
            return null;
        }

        return Delays[retryNumber - 1];
    }
}
