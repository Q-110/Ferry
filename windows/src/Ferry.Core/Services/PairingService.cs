using Ferry.Core.Domain;
using Ferry.Core.Protocol;
using Ferry.Core.Security;
using Ferry.Core.Storage;

namespace Ferry.Core.Services;

/**
 * 配对码与设备令牌状态
 */
public sealed record PairingOffer(
    string Code,
    DateTimeOffset ExpiresAtUtc,
    string PairingUri);

/**
 * 单设备配对流程
 */
public sealed class PairingService
{
    private readonly object _gate = new();
    private readonly FerryDatabase _database;
    private readonly TimeProvider _clock;
    private readonly TimeSpan _offerLifetime;
    private PairingOffer? _activeOffer;
    private long _revision;

    public PairingService(
        FerryDatabase database,
        TimeProvider? clock = null,
        TimeSpan? offerLifetime = null)
    {
        _database = database;
        _clock = clock ?? TimeProvider.System;
        _offerLifetime = offerLifetime ?? TimeSpan.FromMinutes(5);
    }

    public PairingOffer CreateOffer(string serverBaseUrl)
    {
        if (string.IsNullOrWhiteSpace(serverBaseUrl))
        {
            throw new InvalidOperationException("Tailscale 连接尚未就绪");
        }

        var now = _clock.GetUtcNow();
        var code = TokenTools.CreatePairingCode();
        var expiresAt = now.Add(_offerLifetime);
        var uri =
            $"ferry://pair?url={Uri.EscapeDataString(serverBaseUrl.TrimEnd('/'))}&code={code}";
        var offer = new PairingOffer(code, expiresAt, uri);
        lock (_gate)
        {
            _activeOffer = offer;
        }

        return offer;
    }

    public PairingOffer? GetActiveOffer()
    {
        lock (_gate)
        {
            if (_activeOffer is null ||
                _clock.GetUtcNow() > _activeOffer.ExpiresAtUtc)
            {
                _activeOffer = null;
                return null;
            }

            return _activeOffer;
        }
    }

    public PairResponse CompletePairing(PairRequest request)
    {
        if (request.DeviceId == Guid.Empty)
        {
            throw new ApiException(400, "invalid_device", "设备标识无效");
        }

        var deviceName = request.DeviceName?.Trim() ?? string.Empty;
        if (deviceName.Length == 0 || deviceName.Length > 80)
        {
            throw new ApiException(400, "invalid_device", "设备名称必须为一到八十个字符");
        }

        if (request.Code is null || request.Code.Length != 8)
        {
            throw new ApiException(401, "invalid_pairing", "配对码无效或已过期");
        }

        var now = _clock.GetUtcNow();
        PairResponse response;
        lock (_gate)
        {
            if (_activeOffer is null ||
                now > _activeOffer.ExpiresAtUtc ||
                !TokenTools.FixedTimeEquals(
                    request.Code.ToUpperInvariant(),
                    _activeOffer.Code))
            {
                throw new ApiException(401, "invalid_pairing", "配对码无效或已过期");
            }

            _activeOffer = null;
            var token = TokenTools.CreateToken();
            var tokenHash = TokenTools.Hash(token);
            var device = new PairedDevice(
                request.DeviceId,
                deviceName,
                tokenHash,
                now);
            _database.SavePairedDevice(device);
            _revision++;
            response = new PairResponse(
                token,
                ServerId(),
                Environment.MachineName,
                now);
        }

        return response;
    }

    public PairedDevice? GetPairedDevice()
    {
        return _database.GetPairedDevice();
    }

    public bool ValidateToken(string? token)
    {
        return ValidateTokenAndGetRevision(token, out _);
    }

    public bool ValidateTokenAndGetRevision(
        string? token,
        out long revision)
    {
        revision = 0;
        if (string.IsNullOrWhiteSpace(token))
        {
            return false;
        }

        lock (_gate)
        {
            var paired = _database.GetPairedDevice();
            if (paired is null)
            {
                return false;
            }

            var suppliedHash = TokenTools.Hash(token);
            if (!TokenTools.FixedTimeEquals(
                suppliedHash,
                paired.TokenHash))
            {
                return false;
            }

            revision = _revision;
            return true;
        }
    }

    public long GetRevision()
    {
        lock (_gate)
        {
            return _revision;
        }
    }

    public void Unpair()
    {
        lock (_gate)
        {
            _activeOffer = null;
            _database.ClearPairedDevice();
            _revision++;
        }
    }

    public Guid ServerId()
    {
        var stored = _database.GetSetting("server_id", string.Empty);
        if (Guid.TryParse(stored, out var id))
        {
            return id;
        }

        id = Guid.NewGuid();
        _database.SetSetting("server_id", id.ToString("D"));
        return id;
    }
}
