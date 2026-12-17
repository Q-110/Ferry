using System.Security.Cryptography;
using Ferry.Core.Files;
using Ferry.Core.Storage;
using Ferry.Core.Settings;

namespace Ferry.Core.Tests;

/**
 * 测试用临时目录
 */
public sealed class TemporaryDirectory : IDisposable
{
    public TemporaryDirectory()
    {
        Path = System.IO.Path.Combine(
            System.IO.Path.GetTempPath(),
            "Ferry.Tests",
            Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(Path);
    }

    public string Path
    {
        get;
    }

    public void Dispose()
    {
        try
        {
            if (Directory.Exists(Path))
            {
                Directory.Delete(Path, recursive: true);
            }
        }
        catch
        {
        }
    }
}

/**
 * 可手动推进的测试时钟
 */
public sealed class ManualTimeProvider : TimeProvider
{
    public ManualTimeProvider(DateTimeOffset now)
    {
        Now = now;
    }

    public DateTimeOffset Now
    {
        get;
        set;
    }

    public override DateTimeOffset GetUtcNow()
    {
        return Now;
    }
}

/**
 * 可控磁盘空间检查器
 */
public sealed class FixedDiskSpaceInspector : IDiskSpaceInspector
{
    public long AvailableBytes
    {
        get;
        set;
    } = long.MaxValue / 4;

    public long GetAvailableBytes(string path)
    {
        return AvailableBytes;
    }
}

/**
 * 测试服务组合
 */
public sealed class TestWorkspace : IDisposable
{
    public TestWorkspace()
    {
        Directory = new TemporaryDirectory();
        DataDirectory = Path.Combine(Directory.Path, "data");
        InboxDirectory = Path.Combine(Directory.Path, "inbox");
        DatabasePath = Path.Combine(DataDirectory, "ferry.db");
        System.IO.Directory.CreateDirectory(DataDirectory);
        Database = new FerryDatabase(DatabasePath);
        Settings = new StoredFerrySettings(
            Database,
            InboxDirectory,
            DataDirectory);
        Space = new FixedDiskSpaceInspector();
        Clock = new ManualTimeProvider(
            new DateTimeOffset(2026, 12, 17, 8, 0, 0, TimeSpan.Zero));
        Files = new FileTransferService(
            Database,
            Settings,
            Space,
            Clock);
    }

    public TemporaryDirectory Directory
    {
        get;
    }

    public string DataDirectory
    {
        get;
    }

    public string InboxDirectory
    {
        get;
    }

    public string DatabasePath
    {
        get;
    }

    public FerryDatabase Database
    {
        get;
    }

    public StoredFerrySettings Settings
    {
        get;
    }

    public FixedDiskSpaceInspector Space
    {
        get;
    }

    public ManualTimeProvider Clock
    {
        get;
    }

    public FileTransferService Files
    {
        get;
    }

    public void Dispose()
    {
        Database.Dispose();
        Directory.Dispose();
    }
}

/**
 * 测试摘要辅助
 */
public static class TestHashes
{
    public static string Sha256(byte[] bytes)
    {
        return Convert.ToHexString(SHA256.HashData(bytes))
            .ToLowerInvariant();
    }
}
