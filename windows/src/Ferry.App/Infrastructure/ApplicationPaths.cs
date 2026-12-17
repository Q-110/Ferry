namespace Ferry.App.Infrastructure;

/**
 * Ferry 本机数据与默认收件路径
 */
public sealed class ApplicationPaths
{
    public ApplicationPaths()
        : this(
            Path.Combine(
                Environment.GetFolderPath(
                    Environment.SpecialFolder.LocalApplicationData),
                "Ferry"),
            Path.Combine(
                Environment.GetFolderPath(
                    Environment.SpecialFolder.UserProfile),
                "Downloads",
                "Ferry"))
    {
    }

    public ApplicationPaths(
        string dataDirectory,
        string defaultInboxDirectory)
    {
        DataDirectory = Path.GetFullPath(dataDirectory);
        DefaultInboxDirectory = Path.GetFullPath(defaultInboxDirectory);
        DatabasePath = Path.Combine(DataDirectory, "ferry.db");
        CertificatePath = Path.Combine(DataDirectory, "certs", "server.crt");
        PrivateKeyPath = Path.Combine(DataDirectory, "certs", "server.key");
    }

    public string DataDirectory
    {
        get;
    }

    public string DefaultInboxDirectory
    {
        get;
    }

    public string DatabasePath
    {
        get;
    }

    public string CertificatePath
    {
        get;
    }

    public string PrivateKeyPath
    {
        get;
    }
}
