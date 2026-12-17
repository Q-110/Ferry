namespace Ferry.Core.Files;

/**
 * 磁盘可用空间检查接口
 */
public interface IDiskSpaceInspector
{
    long GetAvailableBytes(string path);
}

/**
 * 基于目标盘的系统可用空间检查
 */
public sealed class DriveDiskSpaceInspector : IDiskSpaceInspector
{
    public long GetAvailableBytes(string path)
    {
        var root = Path.GetPathRoot(Path.GetFullPath(path));
        if (string.IsNullOrWhiteSpace(root))
        {
            throw new IOException("无法确定目标磁盘");
        }

        return new DriveInfo(root).AvailableFreeSpace;
    }
}
