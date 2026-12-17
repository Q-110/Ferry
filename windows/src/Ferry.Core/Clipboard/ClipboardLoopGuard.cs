namespace Ferry.Core.Clipboard;

/**
 * 抑制 Ferry 自己写入后收到的一次剪贴板变化
 */
public sealed class ClipboardLoopGuard
{
    private readonly TimeSpan _validity;
    private uint? _suppressedSequence;
    private DateTimeOffset _expiresAtUtc;

    public ClipboardLoopGuard(TimeSpan? validity = null)
    {
        _validity = validity ?? TimeSpan.FromSeconds(10);
    }

    public void SuppressSequence(
        uint sequence,
        DateTimeOffset nowUtc)
    {
        lock (this)
        {
            _suppressedSequence = sequence;
            _expiresAtUtc = nowUtc.Add(_validity);
        }
    }

    public bool ShouldIgnore(
        uint sequence,
        DateTimeOffset nowUtc)
    {
        lock (this)
        {
            if (_suppressedSequence != sequence)
            {
                if (_suppressedSequence is not null &&
                    nowUtc > _expiresAtUtc)
                {
                    _suppressedSequence = null;
                }

                return false;
            }

            if (nowUtc <= _expiresAtUtc)
            {
                return true;
            }

            _suppressedSequence = null;
            return false;
        }
    }
}
