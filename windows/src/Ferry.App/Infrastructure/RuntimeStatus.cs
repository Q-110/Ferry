using Ferry.Core.Protocol;

namespace Ferry.App.Infrastructure;

/**
 * 界面可见的运行状态快照
 */
public sealed record RuntimeStatusSnapshot(
    string ServerState,
    string? ServerBaseUrl,
    string? ErrorMessage,
    PathInfo? LastPath,
    DateTimeOffset? LastSeenAtUtc,
    ClipboardOrigin? SystemClipboardOrigin,
    Guid? SystemClipboardSnapshotId,
    DateTimeOffset? SystemClipboardChangedAtUtc);

/**
 * 服务与连接状态共享存储
 */
public sealed class RuntimeStatus
{
    private readonly object _gate = new();
    private RuntimeStatusSnapshot _snapshot = new(
        "starting",
        null,
        null,
        null,
        null,
        null,
        null,
        null);

    public event Action? SystemClipboardChanged;

    public RuntimeStatusSnapshot GetSnapshot()
    {
        lock (_gate)
        {
            return _snapshot;
        }
    }

    public void SetServerRunning(string baseUrl)
    {
        lock (_gate)
        {
            _snapshot = _snapshot with
            {
                ServerState = "running",
                ServerBaseUrl = baseUrl,
                ErrorMessage = null
            };
        }
    }

    public void SetServerStopped(string? errorMessage)
    {
        lock (_gate)
        {
            _snapshot = _snapshot with
            {
                ServerState = "stopped",
                ErrorMessage = errorMessage
            };
        }
    }

    public void SetError(string errorMessage)
    {
        lock (_gate)
        {
            _snapshot = _snapshot with
            {
                ErrorMessage = errorMessage
            };
        }
    }

    public void UpdatePath(
        PathInfo path,
        DateTimeOffset nowUtc)
    {
        lock (_gate)
        {
            _snapshot = _snapshot with
            {
                LastPath = path,
                LastSeenAtUtc = nowUtc,
                ErrorMessage = null
            };
        }
    }

    public void ResetConnection()
    {
        lock (_gate)
        {
            _snapshot = _snapshot with
            {
                LastPath = null,
                LastSeenAtUtc = null
            };
        }
    }

    public void SetSystemClipboardSnapshot(
        ClipboardOrigin origin,
        Guid snapshotId,
        DateTimeOffset changedAtUtc)
    {
        lock (_gate)
        {
            _snapshot = _snapshot with
            {
                SystemClipboardOrigin = origin,
                SystemClipboardSnapshotId = snapshotId,
                SystemClipboardChangedAtUtc = changedAtUtc
            };
        }

        SystemClipboardChanged?.Invoke();
    }

    public void ClearSystemClipboardSnapshot()
    {
        lock (_gate)
        {
            if (_snapshot.SystemClipboardSnapshotId is null)
            {
                return;
            }

            _snapshot = _snapshot with
            {
                SystemClipboardOrigin = null,
                SystemClipboardSnapshotId = null,
                SystemClipboardChangedAtUtc = null
            };
        }

        SystemClipboardChanged?.Invoke();
    }
}
