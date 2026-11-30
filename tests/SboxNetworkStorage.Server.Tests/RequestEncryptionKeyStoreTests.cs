using System.IO;
using Microsoft.Extensions.Logging;
using SboxNetworkStorage.Infrastructure.NetworkStorage;

namespace SboxNetworkStorage.Server.Tests;

/// <summary>
/// Keyring file reload: every <c>Current()</c> sees the file as it is now (a rotation by another process is visible
/// to the next caller), the last good snapshot keeps serving when the file goes missing with one warning per
/// missing transition, and a store with no snapshot fails closed.
/// </summary>
public sealed class RequestEncryptionKeyStoreTests : IDisposable
{
    private static readonly DateTimeOffset Now = DateTimeOffset.UnixEpoch;

    private readonly string _folder = Path.Combine(Path.GetTempPath(), "sbox-ns-keystore-" + Guid.NewGuid().ToString("N"));
    private readonly string _keysPath;
    private readonly WarningCountingLogger _logger = new();

    public RequestEncryptionKeyStoreTests()
    {
        Directory.CreateDirectory(_folder);
        _keysPath = Path.Combine(_folder, "request_encryption_keys.json");
        RequestEncryptionKeyring.EnsureAndLoad(_keysPath, Now);
    }

    public void Dispose() => Directory.Delete(_folder, recursive: true);

    private RequestEncryptionKeyStore NewStore() => new(_keysPath, _logger);

    [Fact]
    public void Rotation_by_another_process_is_seen_on_the_next_call()
    {
        var store = NewStore();
        var before = store.Current();

        // Move the loaded write time into the past so the rotation's write is distinguishable on coarse file clocks.
        File.SetLastWriteTimeUtc(_keysPath, DateTime.UtcNow.AddMinutes(-1));
        store.Current();
        RequestEncryptionKeyring.Rotate(_keysPath, Now, graceSeconds: 0);

        var after = store.Current();
        Assert.NotEqual(before.Current.KeyId, after.Current.KeyId);
        Assert.Null(after.FindPrivate(before.Current.KeyId, Now));
    }

    [Fact]
    public void Missing_file_keeps_the_last_good_snapshot()
    {
        var store = NewStore();
        var loaded = store.Current();

        File.Delete(_keysPath);

        Assert.Same(loaded, store.Current());
        Assert.Equal(1, _logger.Warnings);
    }

    [Fact]
    public void Missing_file_warns_once_per_transition_not_per_check()
    {
        var store = NewStore();
        store.Current();
        var backup = File.ReadAllBytes(_keysPath);

        File.Delete(_keysPath);
        for (var check = 0; check < 3; check++)
        {
            store.Current();
        }

        Assert.Equal(1, _logger.Warnings);

        // Restored, then removed again: a new transition, so one more warning.
        File.WriteAllBytes(_keysPath, backup);
        store.Current();

        File.Delete(_keysPath);
        store.Current();

        Assert.Equal(2, _logger.Warnings);
    }

    [Fact]
    public void Missing_file_with_no_snapshot_fails_closed()
    {
        File.Delete(_keysPath);
        var store = NewStore();

        Assert.ThrowsAny<IOException>(() => store.Current());
        Assert.Equal(0, _logger.Warnings);
    }

    private sealed class WarningCountingLogger : ILogger<RequestEncryptionKeyStore>
    {
        public int Warnings { get; private set; }

        public IDisposable? BeginScope<TState>(TState state) where TState : notnull => null;

        public bool IsEnabled(LogLevel logLevel) => true;

        public void Log<TState>(LogLevel logLevel, EventId eventId, TState state, Exception? exception,
            Func<TState, Exception?, string> formatter)
        {
            if (logLevel == LogLevel.Warning) Warnings++;
        }
    }
}
