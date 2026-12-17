using Ferry.Core.Clipboard;
using Ferry.Core.Files;
using Ferry.Core.Services;
using Ferry.Core.Settings;
using Ferry.Core.Storage;

namespace Ferry.App.Infrastructure;

/**
 * Ferry Windows 进程的共享服务集合
 */
public sealed class FerryServices : IDisposable
{
    public FerryServices(ApplicationPaths paths)
    {
        Paths = paths;
        Database = new FerryDatabase(paths.DatabasePath);
        Settings = new StoredFerrySettings(
            Database,
            paths.DefaultInboxDirectory,
            paths.DataDirectory);
        Pairing = new PairingService(Database);
        Clipboard = new ClipboardService(
            Database,
            paths.DataDirectory,
            new DpapiClipboardProtector());
        Files = new FileTransferService(
            Database,
            Settings);
        Tailscale = new TailscaleClient();
        Certificates = new CertificateManager(
            paths.CertificatePath,
            paths.PrivateKeyPath,
            Tailscale);
        Runtime = new RuntimeStatus();
        ApplicationSettings = new ApplicationSettings(Database);
    }

    public ApplicationPaths Paths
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

    public PairingService Pairing
    {
        get;
    }

    public ClipboardService Clipboard
    {
        get;
    }

    public FileTransferService Files
    {
        get;
    }

    public TailscaleClient Tailscale
    {
        get;
    }

    public CertificateManager Certificates
    {
        get;
    }

    public RuntimeStatus Runtime
    {
        get;
    }

    public ApplicationSettings ApplicationSettings
    {
        get;
    }

    public void Dispose()
    {
        Certificates.Dispose();
        Database.Dispose();
    }
}
