using System.Net;
using System.Net.Http.Json;
using System.Text.Json;
using System.Text.Json.Serialization;
using MediaBrowser.Common.Net;

namespace Jellyfin.Plugin.GetIplayer;

public record BridgeChannel(string Channel, int Programmes);

public record BridgeShow(string Show, int Episodes, string? Thumbnail);

public record BridgeProgramme(
    string Pid,
    string Show,
    string Name,
    string? Episode,
    int? Season,
    int? Number,
    DateTime? Available,
    [property: JsonPropertyName("expires_at")] long? ExpiresAt,
    long? Seconds,
    string? Description,
    string? Thumbnail);

/// <summary>Calls the bridge that runs beside get_iplayer.</summary>
public class BridgeClient(IHttpClientFactory httpClientFactory)
{
    private const int PageSize = 500;

    public static bool IsConfigured =>
        Plugin.Instance?.Configuration is { BridgeUrl.Length: > 0, ApiKey.Length: > 0 };

    public async Task<IReadOnlyList<BridgeChannel>> GetChannelsAsync(CancellationToken cancellationToken)
    {
        using var body = await GetAsync("channels", cancellationToken).ConfigureAwait(false);
        return Read<BridgeChannel>(body, "channels");
    }

    public Task<IReadOnlyList<BridgeShow>> GetShowsAsync(string channel, CancellationToken cancellationToken) =>
        GetAllAsync<BridgeShow>("shows", $"channel={Uri.EscapeDataString(channel)}", cancellationToken);

    public Task<IReadOnlyList<BridgeProgramme>> GetProgrammesAsync(string channel, string show, CancellationToken cancellationToken) =>
        GetAllAsync<BridgeProgramme>(
            "programmes",
            $"channel={Uri.EscapeDataString(channel)}&show={Uri.EscapeDataString(show)}",
            cancellationToken);

    public async Task RequestAsync(string pid, Guid userId, string userName, CancellationToken cancellationToken)
    {
        var body = JsonContent.Create(new { pid, user = new { id = userId.ToString("N"), name = userName } });
        using var response = await SendAsync(HttpMethod.Post, "requests", body, cancellationToken).ConfigureAwait(false);
        await EnsureSuccessAsync(response, cancellationToken).ConfigureAwait(false);
    }

    public async Task WithdrawAsync(string pid, Guid userId, CancellationToken cancellationToken)
    {
        var path = $"requests/{Uri.EscapeDataString(pid)}?user={userId:N}";
        using var response = await SendAsync(HttpMethod.Delete, path, null, cancellationToken).ConfigureAwait(false);
        if (response.StatusCode != HttpStatusCode.NotFound)
        {
            await EnsureSuccessAsync(response, cancellationToken).ConfigureAwait(false);
        }
    }

    private static List<T> Read<T>(JsonDocument body, string key) =>
        body.RootElement.GetProperty(key).Deserialize<List<T>>(JsonSerializerOptions.Web) ?? [];

    private static async Task EnsureSuccessAsync(HttpResponseMessage response, CancellationToken cancellationToken)
    {
        if (!response.IsSuccessStatusCode)
        {
            var text = await response.Content.ReadAsStringAsync(cancellationToken).ConfigureAwait(false);
            throw new HttpRequestException(
                $"The get_iplayer bridge answered {(int)response.StatusCode}: {text}", null, response.StatusCode);
        }
    }

    private async Task<IReadOnlyList<T>> GetAllAsync<T>(string key, string filter, CancellationToken cancellationToken)
    {
        var items = new List<T>();
        while (true)
        {
            var path = $"{key}?{filter}&limit={PageSize}&offset={items.Count}";
            using var body = await GetAsync(path, cancellationToken).ConfigureAwait(false);
            var page = Read<T>(body, key);
            items.AddRange(page);
            if (page.Count == 0 || items.Count >= body.RootElement.GetProperty("total").GetInt32())
            {
                return items;
            }
        }
    }

    private async Task<JsonDocument> GetAsync(string path, CancellationToken cancellationToken)
    {
        using var response = await SendAsync(HttpMethod.Get, path, null, cancellationToken).ConfigureAwait(false);
        await EnsureSuccessAsync(response, cancellationToken).ConfigureAwait(false);
        var stream = await response.Content.ReadAsStreamAsync(cancellationToken).ConfigureAwait(false);
        return await JsonDocument.ParseAsync(stream, default, cancellationToken).ConfigureAwait(false);
    }

    private async Task<HttpResponseMessage> SendAsync(
        HttpMethod method, string path, HttpContent? content, CancellationToken cancellationToken)
    {
        if (!IsConfigured)
        {
            throw new InvalidOperationException("Set the bridge address and API key in the get_iplayer plugin settings");
        }

        var configuration = Plugin.Instance!.Configuration;
        var address = $"{configuration.BridgeUrl.Trim().TrimEnd('/')}/api/v1/{path}";
        using var request = new HttpRequestMessage(method, address) { Content = content };
        request.Headers.Add("X-Api-Key", configuration.ApiKey.Trim());

        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        timeout.CancelAfter(TimeSpan.FromSeconds(30));
        return await httpClientFactory.CreateClient(NamedClient.Default)
            .SendAsync(request, timeout.Token).ConfigureAwait(false);
    }
}
