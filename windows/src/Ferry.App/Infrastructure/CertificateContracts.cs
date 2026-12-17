namespace Ferry.App.Infrastructure;

/**
 * 证书签发错误分类
 */
public enum CertificateFailureKind
{
    Configuration,
    Transient
}

/**
 * Tailscale 证书签发错误
 */
public sealed class CertificateIssuanceException : Exception
{
    public CertificateIssuanceException(
        CertificateFailureKind kind,
        string message,
        Exception? innerException = null)
        : base(message, innerException)
    {
        Kind = kind;
    }

    public CertificateFailureKind Kind
    {
        get;
    }
}

/**
 * 证书签发接口
 */
public interface ICertificateIssuer
{
    Task IssueCertificateAsync(
        string dnsName,
        string certificatePath,
        string keyPath,
        CancellationToken cancellationToken = default);
}

/**
 * Tailscale 证书错误分类器
 */
public static class CertificateFailureClassifier
{
    private static readonly string[] ConfigurationMarkers =
    [
        "not enabled",
        "isn't enabled",
        "is not enabled",
        "https certificates",
        "magicdns",
        "permission denied",
        "access is denied",
        "access denied",
        "forbidden",
        "unauthorized",
        "not allowed",
        "does not support getting tls certs",
        "invalid domain",
        "not a valid domain",
        "tailscale client was not found"
    ];

    public static CertificateFailureKind Classify(string? detail)
    {
        var text = detail ?? string.Empty;
        return ConfigurationMarkers.Any(
            marker => text.Contains(
                marker,
                StringComparison.OrdinalIgnoreCase))
            ? CertificateFailureKind.Configuration
            : CertificateFailureKind.Transient;
    }
}
