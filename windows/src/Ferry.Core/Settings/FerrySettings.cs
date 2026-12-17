using Ferry.Core.Storage;

namespace Ferry.Core.Settings;

/**
 * 应用可配置路径
 */
public interface IFerrySettings
{
    string InboxDirectory
    {
        get;
    }

    string DataDirectory
    {
        get;
    }

    void SetInboxDirectory(string path);
}

/**
 * 保存到 SQLite 的路径设置
 */
public sealed class StoredFerrySettings : IFerrySettings
{
    private const string InboxKey = "inbox_directory";
    private readonly FerryDatabase _database;
    private readonly string _defaultInbox;
    private readonly string _dataDirectory;

    public StoredFerrySettings(
        FerryDatabase database,
        string defaultInboxDirectory,
        string dataDirectory)
    {
        _database = database;
        _defaultInbox = defaultInboxDirectory;
        _dataDirectory = dataDirectory;
    }

    public string InboxDirectory
    {
        get
        {
            return _database.GetSetting(InboxKey, _defaultInbox);
        }
    }

    public string DataDirectory
    {
        get
        {
            return _dataDirectory;
        }
    }

    public void SetInboxDirectory(string path)
    {
        if (string.IsNullOrWhiteSpace(path) ||
            !Path.IsPathFullyQualified(path))
        {
            throw new ArgumentException("收件目录必须是完整路径", nameof(path));
        }

        _database.SetSetting(InboxKey, Path.GetFullPath(path));
    }
}
