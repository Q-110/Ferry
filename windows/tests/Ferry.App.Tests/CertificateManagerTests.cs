using System.Net;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using Ferry.App.Infrastructure;

namespace Ferry.App.Tests;

[Collection("FerryServer")]
public sealed class CertificateManagerTests
{
    [Fact]
    public async Task LoadedPemChain_IsServedAndBuildsAgainstTrustedRoot()
    {
        using var chain = TestCertificateChain.Create("localhost", validDays: 60);
        var root = TemporaryDirectory.Create("Certificates");
        try
        {
            var paths = new ApplicationPaths(
                Path.Combine(root.Path, "data"),
                Path.Combine(root.Path, "inbox"));
            Directory.CreateDirectory(paths.DataDirectory);
            Directory.CreateDirectory(
                Path.GetDirectoryName(paths.CertificatePath)!);
            await File.WriteAllTextAsync(
                paths.CertificatePath,
                chain.CertificatePem);
            await File.WriteAllTextAsync(paths.PrivateKeyPath, chain.KeyPem);

            using var services = new FerryServices(paths);
            Assert.Single(services.Certificates.CurrentChain);
            await using var host = new FerryServerHost();
            await host.StartAsync(
                new TailscaleEndpoint(
                    IPAddress.Loopback,
                    "localhost",
                    "https://localhost:47820"),
                services,
                services.Certificates,
                CancellationToken.None);
            try
            {
                var sentCertificateCount = 0;
                var trustedBuildPassed = false;
                var chainDiagnostics = string.Empty;
                using var handler = new HttpClientHandler
                {
                    ServerCertificateCustomValidationCallback =
                        (_, certificate, serverChain, _) =>
                        {
                            sentCertificateCount =
                                serverChain?.ChainElements.Count ?? 0;
                            using var customChain = new X509Chain();
                            customChain.ChainPolicy.TrustMode =
                                X509ChainTrustMode.CustomRootTrust;
                            customChain.ChainPolicy.CustomTrustStore.Add(
                                chain.RootCertificate);
                            customChain.ChainPolicy.RevocationMode =
                                X509RevocationMode.NoCheck;
                            customChain.ChainPolicy.ApplicationPolicy.Add(
                                new Oid("1.3.6.1.5.5.7.3.1"));
                            trustedBuildPassed = customChain.Build(
                                certificate!);
                            chainDiagnostics = string.Join(
                                "; ",
                                customChain.ChainStatus.Select(
                                    status =>
                                        $"{status.Status}: {status.StatusInformation}"));
                            return true;
                        }
                };
                using var client = new HttpClient(handler)
                {
                    BaseAddress = new Uri(
                        "https://localhost:47820/api/v1/")
                };

                var response = await client.GetAsync("health");

                response.EnsureSuccessStatusCode();
                Assert.True(
                    trustedBuildPassed,
                    $"证书链构建失败：{chainDiagnostics}；服务端发送 {sentCertificateCount} 张证书");
                Assert.True(sentCertificateCount >= 2);
            }
            finally
            {
                await host.StopAsync();
            }
        }
        finally
        {
            root.Dispose();
        }
    }

    [Fact]
    public async Task ExistingCertificate_IsReissuedWhenMagicDnsNameChanges()
    {
        using var oldChain = TestCertificateChain.Create(
            "old.tail.ts.net",
            validDays: 60);
        using var newChain = TestCertificateChain.Create(
            "new.tail.ts.net",
            validDays: 60);
        var root = TemporaryDirectory.Create("Certificates");
        try
        {
            var certificatePath = Path.Combine(root.Path, "selected.crt");
            var keyPath = Path.Combine(root.Path, "selected.key");
            await File.WriteAllTextAsync(
                certificatePath,
                oldChain.CertificatePem);
            await File.WriteAllTextAsync(keyPath, oldChain.KeyPem);
            var issuer = new FakeCertificateIssuer(
                (dnsName, targetCertificate, targetKey, _) =>
                {
                    File.WriteAllText(
                        targetCertificate,
                        newChain.CertificatePem);
                    File.WriteAllText(targetKey, newChain.KeyPem);
                    return Task.CompletedTask;
                });
            using var manager = new CertificateManager(
                certificatePath,
                keyPath,
                issuer,
                new ManualClock(DateTimeOffset.UtcNow));

            await manager.EnsureAsync(new TailscaleEndpoint(
                IPAddress.Loopback,
                "old.tail.ts.net",
                "https://old.tail.ts.net:47820"));
            Assert.Empty(issuer.RequestedDnsNames);

            await manager.EnsureAsync(new TailscaleEndpoint(
                IPAddress.Loopback,
                "new.tail.ts.net",
                "https://new.tail.ts.net:47820"));

            Assert.Equal(["new.tail.ts.net"], issuer.RequestedDnsNames);
            Assert.NotNull(manager.CurrentCertificate);
            Assert.True(manager.CurrentCertificate!.MatchesHostname(
                "new.tail.ts.net"));
            Assert.Single(manager.CurrentChain);
        }
        finally
        {
            root.Dispose();
        }
    }

    [Fact]
    public async Task TransientFailure_BacksOffAndManualResetRetriesImmediately()
    {
        using var chain = TestCertificateChain.Create(
            "pc.tail.ts.net",
            validDays: 60);
        var root = TemporaryDirectory.Create("Certificates");
        try
        {
            var start = DateTimeOffset.UtcNow;
            var clock = new ManualClock(start);
            var attempts = 0;
            var issuer = new FakeCertificateIssuer(
                (_, targetCertificate, targetKey, _) =>
                {
                    attempts++;
                    if (attempts <= 2)
                    {
                        throw new CertificateIssuanceException(
                            CertificateFailureKind.Transient,
                            "ACME endpoint timed out");
                    }

                    File.WriteAllText(
                        targetCertificate,
                        chain.CertificatePem);
                    File.WriteAllText(targetKey, chain.KeyPem);
                    return Task.CompletedTask;
                });
            using var manager = new CertificateManager(
                Path.Combine(root.Path, "server.crt"),
                Path.Combine(root.Path, "server.key"),
                issuer,
                clock);
            var endpoint = new TailscaleEndpoint(
                IPAddress.Loopback,
                "pc.tail.ts.net",
                "https://pc.tail.ts.net:47820");

            var first = await Assert.ThrowsAsync<CertificateFailureException>(
                () => manager.EnsureAsync(endpoint));
            Assert.Equal(CertificateFailureKind.Transient, first.Kind);
            Assert.Equal(start.AddSeconds(30), first.NextRetryAtUtc);
            Assert.Equal(1, attempts);

            clock.Now = start.AddSeconds(29);
            await Assert.ThrowsAsync<CertificateFailureException>(
                () => manager.EnsureAsync(endpoint));
            Assert.Equal(1, attempts);

            clock.Now = start.AddSeconds(30);
            var second = await Assert.ThrowsAsync<CertificateFailureException>(
                () => manager.EnsureAsync(endpoint));
            Assert.Equal(start.AddSeconds(90), second.NextRetryAtUtc);
            Assert.Equal(2, attempts);

            manager.ResetBackoff();
            await manager.EnsureAsync(endpoint);

            Assert.Equal(3, attempts);
            Assert.NotNull(manager.CurrentCertificate);
        }
        finally
        {
            root.Dispose();
        }
    }

    [Fact]
    public async Task ConfigurationFailure_IsClassifiedAndUsesLongBackoff()
    {
        var root = TemporaryDirectory.Create("Certificates");
        try
        {
            var start = DateTimeOffset.UtcNow;
            var clock = new ManualClock(start);
            var attempts = 0;
            var issuer = new FakeCertificateIssuer(
                (_, _, _, _) =>
                {
                    attempts++;
                    throw new CertificateIssuanceException(
                        CertificateFailureKind.Configuration,
                        "HTTPS certificates are not enabled");
                });
            using var manager = new CertificateManager(
                Path.Combine(root.Path, "server.crt"),
                Path.Combine(root.Path, "server.key"),
                issuer,
                clock);
            var endpoint = new TailscaleEndpoint(
                IPAddress.Loopback,
                "pc.tail.ts.net",
                "https://pc.tail.ts.net:47820");

            var failure = await Assert.ThrowsAsync<CertificateFailureException>(
                () => manager.EnsureAsync(endpoint));

            Assert.Equal(CertificateFailureKind.Configuration, failure.Kind);
            Assert.Contains("配置", failure.Message);
            Assert.Equal(start.AddMinutes(5), failure.NextRetryAtUtc);
            clock.Now = start.AddMinutes(1);
            await Assert.ThrowsAsync<CertificateFailureException>(
                () => manager.EnsureAsync(endpoint));
            Assert.Equal(1, attempts);

            manager.ResetBackoff();
            await Assert.ThrowsAsync<CertificateFailureException>(
                () => manager.EnsureAsync(endpoint));
            Assert.Equal(2, attempts);
        }
        finally
        {
            root.Dispose();
        }
    }

    [Fact]
    public async Task RenewalFailure_KeepsUsableCertificateAndHonorsBackoff()
    {
        using var chain = TestCertificateChain.Create(
            "pc.tail.ts.net",
            validDays: 10);
        var root = TemporaryDirectory.Create("Certificates");
        try
        {
            var certificatePath = Path.Combine(root.Path, "server.crt");
            var keyPath = Path.Combine(root.Path, "server.key");
            await File.WriteAllTextAsync(
                certificatePath,
                chain.CertificatePem);
            await File.WriteAllTextAsync(keyPath, chain.KeyPem);
            var clock = new ManualClock(DateTimeOffset.UtcNow);
            var attempts = 0;
            var issuer = new FakeCertificateIssuer(
                (_, _, _, _) =>
                {
                    attempts++;
                    throw new CertificateIssuanceException(
                        CertificateFailureKind.Transient,
                        "temporary issuer outage");
                });
            using var manager = new CertificateManager(
                certificatePath,
                keyPath,
                issuer,
                clock);
            var endpoint = new TailscaleEndpoint(
                IPAddress.Loopback,
                "pc.tail.ts.net",
                "https://pc.tail.ts.net:47820");
            var originalThumbprint = manager.CurrentCertificate!.Thumbprint;

            var warning = await manager.EnsureAsync(endpoint);
            var secondWarning = await manager.EnsureAsync(endpoint);

            Assert.NotNull(warning);
            Assert.NotNull(secondWarning);
            Assert.Equal(1, attempts);
            Assert.Equal(
                originalThumbprint,
                manager.CurrentCertificate!.Thumbprint);
        }
        finally
        {
            root.Dispose();
        }
    }

    [Theory]
    [InlineData("HTTPS certificates are not enabled", CertificateFailureKind.Configuration)]
    [InlineData("500 Internal Server Error: your Tailscale account does not support getting TLS certs", CertificateFailureKind.Configuration)]
    [InlineData("MagicDNS must be enabled", CertificateFailureKind.Configuration)]
    [InlineData("permission denied", CertificateFailureKind.Configuration)]
    [InlineData("ACME endpoint timed out", CertificateFailureKind.Transient)]
    [InlineData("connection reset by peer", CertificateFailureKind.Transient)]
    public void FailureClassifier_DistinguishesConfigurationAndTransient(
        string detail,
        CertificateFailureKind expected)
    {
        Assert.Equal(expected, CertificateFailureClassifier.Classify(detail));
    }

    private sealed class FakeCertificateIssuer : ICertificateIssuer
    {
        private readonly Func<string, string, string, CancellationToken, Task> _issue;

        public FakeCertificateIssuer(
            Func<string, string, string, CancellationToken, Task> issue)
        {
            _issue = issue;
        }

        public List<string> RequestedDnsNames
        {
            get;
        } = [];

        public Task IssueCertificateAsync(
            string dnsName,
            string certificatePath,
            string keyPath,
            CancellationToken cancellationToken = default)
        {
            RequestedDnsNames.Add(dnsName);
            return _issue(
                dnsName,
                certificatePath,
                keyPath,
                cancellationToken);
        }
    }

    private sealed class ManualClock : TimeProvider
    {
        public ManualClock(DateTimeOffset now)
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

    private sealed class TemporaryDirectory : IDisposable
    {
        private TemporaryDirectory(string path)
        {
            Path = path;
        }

        public string Path
        {
            get;
        }

        public static TemporaryDirectory Create(string category)
        {
            var path = System.IO.Path.Combine(
                System.IO.Path.GetTempPath(),
                "Ferry.App.Tests.Certificates",
                category,
                Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(path);
            return new TemporaryDirectory(path);
        }

        public void Dispose()
        {
            try
            {
                Directory.Delete(Path, recursive: true);
            }
            catch
            {
            }
        }
    }

    private sealed class TestCertificateChain : IDisposable
    {
        private TestCertificateChain(
            string certificatePem,
            string keyPem,
            X509Certificate2 rootCertificate)
        {
            CertificatePem = certificatePem;
            KeyPem = keyPem;
            RootCertificate = rootCertificate;
        }

        public string CertificatePem
        {
            get;
        }

        public string KeyPem
        {
            get;
        }

        public X509Certificate2 RootCertificate
        {
            get;
        }

        public static TestCertificateChain Create(
            string dnsName,
            int validDays)
        {
            var now = DateTimeOffset.UtcNow;
            using var rootKey = RSA.Create(2048);
            var rootRequest = new CertificateRequest(
                "CN=Ferry Test Root",
                rootKey,
                HashAlgorithmName.SHA256,
                RSASignaturePadding.Pkcs1);
            rootRequest.CertificateExtensions.Add(
                new X509BasicConstraintsExtension(
                    certificateAuthority: true,
                    hasPathLengthConstraint: false,
                    pathLengthConstraint: 0,
                    critical: true));
            rootRequest.CertificateExtensions.Add(
                new X509KeyUsageExtension(
                    X509KeyUsageFlags.KeyCertSign |
                    X509KeyUsageFlags.CrlSign,
                    critical: true));
            using var rootCertificate = rootRequest.CreateSelfSigned(
                now.AddDays(-1),
                now.AddDays(365));

            using var intermediateKey = RSA.Create(2048);
            var intermediateRequest = new CertificateRequest(
                "CN=Ferry Test Intermediate",
                intermediateKey,
                HashAlgorithmName.SHA256,
                RSASignaturePadding.Pkcs1);
            intermediateRequest.CertificateExtensions.Add(
                new X509BasicConstraintsExtension(
                    certificateAuthority: true,
                    hasPathLengthConstraint: true,
                    pathLengthConstraint: 0,
                    critical: true));
            intermediateRequest.CertificateExtensions.Add(
                new X509KeyUsageExtension(
                    X509KeyUsageFlags.KeyCertSign |
                    X509KeyUsageFlags.CrlSign,
                    critical: true));
            using var unsignedIntermediate = intermediateRequest.Create(
                rootCertificate,
                now.AddDays(-1),
                now.AddDays(365),
                CreateSerialNumber());
            using var intermediateCertificate =
                unsignedIntermediate.CopyWithPrivateKey(intermediateKey);

            using var leafKey = RSA.Create(2048);
            var leafRequest = new CertificateRequest(
                $"CN={dnsName}",
                leafKey,
                HashAlgorithmName.SHA256,
                RSASignaturePadding.Pkcs1);
            leafRequest.CertificateExtensions.Add(
                new X509BasicConstraintsExtension(
                    certificateAuthority: false,
                    hasPathLengthConstraint: false,
                    pathLengthConstraint: 0,
                    critical: true));
            leafRequest.CertificateExtensions.Add(
                new X509KeyUsageExtension(
                    X509KeyUsageFlags.DigitalSignature |
                    X509KeyUsageFlags.KeyEncipherment,
                    critical: false));
            leafRequest.CertificateExtensions.Add(
                new X509EnhancedKeyUsageExtension(
                    [new Oid("1.3.6.1.5.5.7.3.1")],
                    critical: false));
            var alternativeNames = new SubjectAlternativeNameBuilder();
            alternativeNames.AddDnsName(dnsName);
            leafRequest.CertificateExtensions.Add(
                alternativeNames.Build());
            using var unsignedLeaf = leafRequest.Create(
                intermediateCertificate,
                now.AddDays(-1),
                now.AddDays(validDays),
                CreateSerialNumber());
            using var leafCertificate =
                unsignedLeaf.CopyWithPrivateKey(leafKey);

            var certificatePem =
                leafCertificate.ExportCertificatePem() +
                Environment.NewLine +
                intermediateCertificate.ExportCertificatePem();
            var rootPublic = X509CertificateLoader.LoadCertificate(
                rootCertificate.Export(X509ContentType.Cert));
            return new TestCertificateChain(
                certificatePem,
                leafKey.ExportPkcs8PrivateKeyPem(),
                rootPublic);
        }

        public void Dispose()
        {
            RootCertificate.Dispose();
        }

        private static byte[] CreateSerialNumber()
        {
            var serial = RandomNumberGenerator.GetBytes(16);
            serial[0] &= 0x7F;
            if (serial.All(value => value == 0))
            {
                serial[^1] = 1;
            }

            return serial;
        }
    }
}
