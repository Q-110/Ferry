namespace Ferry.Core.Files;

/**
 * 支持异步等待的传输读写锁
 */
internal sealed class AsyncTransferLock
{
    private readonly SemaphoreSlim _turnstile = new(1, 1);
    private readonly SemaphoreSlim _resource = new(1, 1);
    private readonly SemaphoreSlim _readerGate = new(1, 1);
    private int _readers;

    public async Task<IDisposable> AcquireReadAsync(
        CancellationToken cancellationToken)
    {
        await _turnstile.WaitAsync(cancellationToken);
        try
        {
            await _readerGate.WaitAsync(cancellationToken);
            try
            {
                if (_readers == 0)
                {
                    await _resource.WaitAsync(cancellationToken);
                }

                _readers++;
            }
            finally
            {
                _readerGate.Release();
            }
        }
        finally
        {
            _turnstile.Release();
        }

        return new Lease(ReleaseRead);
    }

    public async Task<IDisposable> AcquireWriteAsync(
        CancellationToken cancellationToken)
    {
        await _turnstile.WaitAsync(cancellationToken);
        try
        {
            await _resource.WaitAsync(cancellationToken);
        }
        catch
        {
            _turnstile.Release();
            throw;
        }

        return new Lease(() =>
        {
            _resource.Release();
            _turnstile.Release();
        });
    }

    private void ReleaseRead()
    {
        _readerGate.Wait();
        try
        {
            _readers--;
            if (_readers == 0)
            {
                _resource.Release();
            }
        }
        finally
        {
            _readerGate.Release();
        }
    }

    private sealed class Lease : IDisposable
    {
        private Action? _release;

        public Lease(Action release)
        {
            _release = release;
        }

        public void Dispose()
        {
            Interlocked.Exchange(ref _release, null)?.Invoke();
        }
    }
}
