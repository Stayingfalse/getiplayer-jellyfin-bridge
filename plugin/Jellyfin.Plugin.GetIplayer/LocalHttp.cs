namespace Jellyfin.Plugin.GetIplayer;

internal static class LocalHttp
{
    /// <summary>
    /// Gets a client that opens a connection for every request. The bridge closes connections without
    /// announcing it, so a request on a reused one can be lost. Asking for "Connection: close" makes
    /// that worse, because .NET reuses the connection unless the answer has the header too.
    /// </summary>
    public static HttpClient Client { get; } = new(new SocketsHttpHandler { PooledConnectionLifetime = TimeSpan.Zero })
    {
        Timeout = Timeout.InfiniteTimeSpan // Callers set their own.
    };
}
