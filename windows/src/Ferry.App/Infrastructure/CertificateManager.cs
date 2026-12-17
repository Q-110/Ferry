using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;

namespace Ferry.App.Infrastructure;

/**
 * 证书签发失败且当前没有可用证书
 */
public sealed class CertificateFailureException : Exception
{
    public CertificateFailureException(
        CertificateFailureKind kind,
        string message,
        DateTimeOffset nextRetryAtUtc,
        Exception? innerException = null)
        : base(message, innerException)
    {
        Kind = kind;
        NextRetryAtUtc = nextRetryAtUtc;
    }

    public CertificateFailureKind Kind
    {
        get;
    }

    public DateTimeOffset NextRetryAtUtc
    {
        get;
    }
}

/**
 * Tailscale Let's Encrypt 证书链申请 续期与加载
 */
public sealed class CertificateManager : IDisposable
{
    private static readonly TimeSpan RenewBefore = TimeSpan.FromDays(30);
    private static readonly TimeSpan[] ConfigurationBackoff =
    [
        TimeSpan.FromMinutes(5),
        TimeSpan.FromMinutes(10),
        TimeSpan.FromMinutes(30),
        TimeSpan.FromHours(1)
    ];
    private static readonly TimeSpan[] TransientBackoff =
    [
        TimeSpan.FromSeconds(30),
        TimeSpan.FromMinutes(1),
        TimeSpan.FromMinutes(2),
        TimeSpan.FromMinutes(5),
        TimeSpan.FromMinutes(10)
    ];
    private static readonly X509Certificate2Collection EmptyChain = [];
    private readonly SemaphoreSlim _operationGate = new(1, 1);
    private readonly object _stateGate = new();
    private readonly List<LoadedCertificate> _retired = [];
    private readonly string _certificatePath;
    private readonly string _keyPath;
    private readonly ICertificateIssuer _issuer;
    private readonly TimeProvider _clock;
    private LoadedCertificate? _current;
    private int _failureCount;
    private DateTimeOffset? _retryAfterUtc;
    private CertificateFailureKind? _lastFailureKind;
    private string? _lastFailureMessage;

    public CertificateManager(
        string certificatePath,
        string keyPath,
        ICertificateIssuer issuer,
        TimeProvider? clock = null)
    {
        _certificatePath = certificatePath;
        _keyPath = keyPath;
        _issuer = issuer;
        _clock = clock ?? TimeProvider.System;
        TryLoadExistingForName(expectedDnsName: null);
    }

    public X509Certificate2? CurrentCertificate
    {
        get
        {
            lock (_stateGate)
            {
                return _current?.Leaf;
            }
        }
    }

    public X509Certificate2Collection CurrentChain
    {
        get
        {
            lock (_stateGate)
            {
                return _current?.Chain ?? EmptyChain;
            }
        }
    }

    public async Task<string?> EnsureAsync(
        TailscaleEndpoint endpoint,
        CancellationToken cancellationToken = default)
    {
        await _operationGate.WaitAsync(cancellationToken);
        try
        {
            return await EnsureCoreAsync(
                endpoint,
                cancellationToken);
        }
        finally
        {
            _operationGate.Release();
        }
    }

    public void ResetBackoff()
    {
        lock (_stateGate)
        {
            _failureCount = 0;
            _retryAfterUtc = null;
            _lastFailureKind = null;
            _lastFailureMessage = null;
        }
    }

    public void Dispose()
    {
        lock (_stateGate)
        {
            _current?.Dispose();
            _current = null;
            foreach (var retired in _retired)
            {
                retired.Dispose();
            }

            _retired.Clear();
        }

        _operationGate.Dispose();
    }

    private async Task<string?> EnsureCoreAsync(
        TailscaleEndpoint endpoint,
        CancellationToken cancellationToken)
    {
        var now = _clock.GetUtcNow();
        var expectedDnsName = endpoint.DnsName.TrimEnd('.');
        var existing = TryLoadExistingForName(expectedDnsName);
        if (existing is not null &&
            existing.NotAfter.ToUniversalTime() >
            now.UtcDateTime.Add(RenewBefore))
        {
            ResetBackoff();
            return null;
        }

        var backoff = GetActiveBackoff(now);
        if (backoff is not null)
        {
            return BackoffOrThrow(
                backoff,
                existing,
                now);
        }

        var tempCertificate = _certificatePath + ".renewal.crt";
        var tempKey = _keyPath + ".renewal.key";
        var directory = Path.GetDirectoryName(_certificatePath) ??
            throw new InvalidOperationException("证书目录无效");
        TryDeleteFile(tempCertificate);
        TryDeleteFile(tempKey);
        try
        {
            Directory.CreateDirectory(directory);
            await _issuer.IssueCertificateAsync(
                expectedDnsName,
                tempCertificate,
                tempKey,
                cancellationToken);
            var bundle = LoadCertificate(
                tempCertificate,
                tempKey,
                expectedDnsName);
            try
            {
                if (bundle.Leaf.NotAfter.ToUniversalTime() <=
                    now.UtcDateTime.AddDays(1))
                {
                    throw new InvalidDataException(
                        "Tailscale 返回的证书有效期过短");
                }

                File.Move(
                    tempCertificate,
                    _certificatePath,
                    overwrite: true);
                File.Move(
                    tempKey,
                    _keyPath,
                    overwrite: true);
                ReplaceCurrent(bundle);
                bundle = null!;
            }
            finally
            {
                bundle?.Dispose();
            }

            ResetBackoff();
            return null;
        }
        catch (OperationCanceledException)
            when (cancellationToken.IsCancellationRequested)
        {
            throw;
        }
        catch (Exception exception)
        {
            var kind = exception is CertificateIssuanceException issuance
                ? issuance.Kind
                : CertificateFailureKind.Transient;
            var failure = RecordFailure(
                kind,
                exception.Message,
                now);
            var fallback = existing ??
                TryLoadExistingForName(expectedDnsName);
            var message = FormatFailure(
                kind,
                exception.Message,
                failure.NextRetryAtUtc);
            if (fallback is not null &&
                fallback.NotAfter.ToUniversalTime() > now.UtcDateTime)
            {
                return message;
            }

            throw new CertificateFailureException(
                kind,
                message,
                failure.NextRetryAtUtc,
                exception);
        }
        finally
        {
            TryDeleteFile(tempCertificate);
            TryDeleteFile(tempKey);
        }
    }

    private string? BackoffOrThrow(
        FailureState failure,
        X509Certificate2? existing,
        DateTimeOffset now)
    {
        var message = FormatFailure(
            failure.Kind,
            failure.Message,
            failure.NextRetryAtUtc);
        if (existing is not null &&
            existing.NotAfter.ToUniversalTime() > now.UtcDateTime)
        {
            return message;
        }

        throw new CertificateFailureException(
            failure.Kind,
            message,
            failure.NextRetryAtUtc);
    }

    private FailureState? GetActiveBackoff(DateTimeOffset now)
    {
        lock (_stateGate)
        {
            if (_retryAfterUtc is null ||
                _lastFailureKind is null ||
                now >= _retryAfterUtc.Value)
            {
                return null;
            }

            return new FailureState(
                _lastFailureKind.Value,
                _lastFailureMessage ?? "证书签发失败",
                _retryAfterUtc.Value);
        }
    }

    private FailureState RecordFailure(
        CertificateFailureKind kind,
        string message,
        DateTimeOffset now)
    {
        lock (_stateGate)
        {
            _failureCount++;
            _lastFailureKind = kind;
            _lastFailureMessage = message;
            var schedule = kind == CertificateFailureKind.Configuration
                ? ConfigurationBackoff
                : TransientBackoff;
            var delay = schedule[Math.Min(
                _failureCount - 1,
                schedule.Length - 1)];
            _retryAfterUtc = now.Add(delay);
            return new FailureState(
                kind,
                message,
                _retryAfterUtc.Value);
        }
    }

    private X509Certificate2? TryLoadExistingForName(string? expectedDnsName)
    {
        lock (_stateGate)
        {
            var now = _clock.GetUtcNow().UtcDateTime;
            if (_current is not null &&
                _current.Leaf.NotAfter.ToUniversalTime() > now &&
                MatchesName(_current.Leaf, expectedDnsName))
            {
                return _current.Leaf;
            }

            if (!File.Exists(_certificatePath) ||
                !File.Exists(_keyPath))
            {
                return null;
            }

            try
            {
                var loaded = LoadCertificate(
                    _certificatePath,
                    _keyPath,
                    expectedDnsName);
                if (loaded.Leaf.NotAfter.ToUniversalTime() <= now)
                {
                    loaded.Dispose();
                    return null;
                }

                ReplaceCurrentLocked(loaded);
                return loaded.Leaf;
            }
            catch
            {
                return null;
            }
        }
    }

    private void ReplaceCurrent(LoadedCertificate bundle)
    {
        lock (_stateGate)
        {
            ReplaceCurrentLocked(bundle);
        }
    }

    private void ReplaceCurrentLocked(LoadedCertificate bundle)
    {
        if (_current is not null)
        {
            _retired.Add(_current);
        }

        _current = bundle;
    }

    private static LoadedCertificate LoadCertificate(
        string certificatePath,
        string keyPath,
        string? expectedDnsName)
    {
        var certificatePem = File.ReadAllText(certificatePath);
        var keyPem = File.ReadAllText(keyPath);
        var certificateBlocks = SplitCertificateBlocks(certificatePem);
        if (certificateBlocks.Count == 0)
        {
            throw new InvalidDataException("证书文件不包含 PEM 证书");
        }

        using var leafPem = X509Certificate2.CreateFromPem(
            certificateBlocks[0],
            keyPem);
        if (!leafPem.HasPrivateKey)
        {
            throw new InvalidOperationException("证书缺少私钥");
        }

        var pfxCollection = new X509Certificate2Collection();
        var extraCertificates = new List<X509Certificate2>();
        byte[] pfx;
        try
        {
            pfxCollection.Add(leafPem);
            foreach (var block in certificateBlocks.Skip(1))
            {
                var encoded = block
                    .Replace("-----BEGIN CERTIFICATE-----", string.Empty)
                    .Replace("-----END CERTIFICATE-----", string.Empty);
                var certificate = X509CertificateLoader.LoadCertificate(
                    Convert.FromBase64String(
                        encoded.Replace("\r", string.Empty)
                            .Replace("\n", string.Empty)));
                extraCertificates.Add(certificate);
                pfxCollection.Add(certificate);
            }

            pfx = pfxCollection.Export(X509ContentType.Pkcs12) ??
                throw new InvalidDataException("无法导出完整证书链");
        }
        finally
        {
            foreach (var certificate in extraCertificates)
            {
                certificate.Dispose();
            }
        }

        var imported = X509CertificateLoader.LoadPkcs12Collection(
            pfx,
            password: null,
            X509KeyStorageFlags.UserKeySet);
        var leaf = imported
            .Cast<X509Certificate2>()
            .FirstOrDefault(certificate => certificate.HasPrivateKey);
        if (leaf is null)
        {
            foreach (var certificate in imported)
            {
                certificate.Dispose();
            }

            throw new InvalidOperationException("PKCS#12 证书缺少私钥");
        }

        var chain = new X509Certificate2Collection();
        foreach (var certificate in imported)
        {
            if (!ReferenceEquals(certificate, leaf))
            {
                chain.Add(certificate);
            }
        }

        var bundle = new LoadedCertificate(leaf, chain);
        if (!MatchesName(leaf, expectedDnsName))
        {
            bundle.Dispose();
            throw new InvalidOperationException("证书域名与当前 MagicDNS 名称不匹配");
        }

        return bundle;
    }

    private static List<string> SplitCertificateBlocks(string pem)
    {
        const string begin = "-----BEGIN CERTIFICATE-----";
        const string end = "-----END CERTIFICATE-----";
        var blocks = new List<string>();
        var remaining = pem;
        while (true)
        {
            var start = remaining.IndexOf(
                begin,
                StringComparison.Ordinal);
            if (start < 0)
            {
                break;
            }

            var finish = remaining.IndexOf(
                end,
                start,
                StringComparison.Ordinal);
            if (finish < 0)
            {
                break;
            }

            finish += end.Length;
            blocks.Add(remaining[start..finish]);
            remaining = remaining[finish..];
        }

        return blocks;
    }

    private static bool MatchesName(
        X509Certificate2 certificate,
        string? expectedDnsName)
    {
        if (string.IsNullOrWhiteSpace(expectedDnsName))
        {
            return true;
        }

        return certificate.MatchesHostname(
            expectedDnsName.TrimEnd('.'));
    }

    private static string FormatFailure(
        CertificateFailureKind kind,
        string detail,
        DateTimeOffset nextRetryAtUtc)
    {
        if (detail.Contains(
            "does not support getting tls certs",
            StringComparison.OrdinalIgnoreCase))
        {
            return "证书配置需要处理：请在 Tailscale 管理后台打开 DNS 页面 " +
                "启用 MagicDNS 和 HTTPS Certificates 并确认发布提示 " +
                "然后点击重新检查";
        }

        var prefix = kind == CertificateFailureKind.Configuration
            ? "证书配置需要处理"
            : "证书服务暂时失败";
        return $"{prefix}：{detail}；下次自动重试 " +
            $"{nextRetryAtUtc.ToLocalTime():HH:mm:ss}";
    }

    private static void TryDeleteFile(string path)
    {
        try
        {
            if (File.Exists(path))
            {
                File.Delete(path);
            }
        }
        catch
        {
        }
    }

    private sealed record FailureState(
        CertificateFailureKind Kind,
        string Message,
        DateTimeOffset NextRetryAtUtc);

    private sealed class LoadedCertificate : IDisposable
    {
        public LoadedCertificate(
            X509Certificate2 leaf,
            X509Certificate2Collection chain)
        {
            Leaf = leaf;
            Chain = chain;
        }

        public X509Certificate2 Leaf
        {
            get;
        }

        public X509Certificate2Collection Chain
        {
            get;
        }

        public void Dispose()
        {
            Leaf.Dispose();
            foreach (var certificate in Chain)
            {
                certificate.Dispose();
            }

            Chain.Clear();
        }
    }
}
