namespace Ferry.Core.Clipboard;

/**
 * Windows 内容源在剪贴板上设置的隐私标记
 */
public sealed record ClipboardPrivacyMarkers(
    bool ExcludeFromMonitor,
    uint? CanIncludeInHistory,
    uint? CanUploadToCloud);

/**
 * 判断内容源是否禁止读取或持久化
 */
public static class SensitiveClipboardPolicy
{
    public static bool IsExcluded(ClipboardPrivacyMarkers markers)
    {
        if (markers.ExcludeFromMonitor)
        {
            return true;
        }

        if (markers.CanIncludeInHistory == 0)
        {
            return true;
        }

        return markers.CanUploadToCloud == 0;
    }
}
