using System.Net;
using System.Net.Http.Json;
using System.Text.Json;
using System.Text.Json.Serialization;
using MediaBrowser.Common.Net;

namespace Jellyfin.Plugin.GetIplayer;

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
    string? Thumbnail,
    string? Status);

public record BridgeUser(string Id, string Name);

public record BridgeRequest(string Pid, string Status, string? Path, IReadOnlyList<BridgeUser> Users);

public record BridgeDownload(string Pid);

public record BridgeFollow(string Id, string Type, string Show);

/// <summary>Calls the bridge that runs beside get_iplayer.</summary>
public class BridgeClient(IHttpClientFactory httpClientFactory)
{
    private const int PageSize = 500;

    public static bool IsConfigured =>
        Plugin.Instance?.Configuration is { BridgeUrl.Length: > 0, ApiKey.Length: > 0 };

    /// <summary>Gets every programme, or those of one show.</summary>
    public Task<IReadOnlyList<BridgeProgramme>> GetProgrammesAsync(string? show, CancellationToken cancellationToken) =>
        GetAllAsync<BridgeProgramme>(
            "programmes", show is null ? "type=tv" : $"show={Uri.EscapeDataString(show)}", cancellationToken);

    /// <summary>Gets where a programme's download has got to, or null if nobody has asked for it.</summary>
    public async Task<string?> GetStatusAsync(string pid, CancellationToken cancellationToken)
    {
        try
        {
            using var body = await GetAsync($"programmes/{Uri.EscapeDataString(pid)}", cancellationToken).ConfigureAwait(false);
            return body.Deserialize<BridgeProgramme>(JsonSerializerOptions.Web)?.Status;
        }
        catch (HttpRequestException ex) when (ex.StatusCode == HttpStatusCode.NotFound)
        {
            // It has left iPlayer's listings, but may have been downloaded before that.
            var history = await GetAllAsync<BridgeDownload>("history", string.Empty, cancellationToken).ConfigureAwait(false);
            if (history.Any(d => d.Pid == pid))
            {
                return "completed";
            }

            var requests = await GetRequestsAsync(cancellationToken).ConfigureAwait(false);
            return requests.FirstOrDefault(r => r.Pid == pid)?.Status;
        }
    }

    public Task<IReadOnlyList<BridgeRequest>> GetRequestsAsync(CancellationToken cancellationToken) =>
        GetAllAsync<BridgeRequest>("requests", string.Empty, cancellationToken);

    public Task RequestAsync(string pid, Guid userId, string userName, CancellationToken cancellationToken) =>
        PostAsync("requests", pid, userId, userName, cancellationToken);

    public Task WithdrawAsync(string pid, Guid userId, CancellationToken cancellationToken) =>
        DeleteAsync("requests", pid, userId, cancellationToken);

    public async Task FollowAsync(string show, Guid userId, string userName, CancellationToken cancellationToken)
    {
        // The bridge identifies a show by one of its programmes.
        var programmes = await GetProgrammesAsync(show, cancellationToken).ConfigureAwait(false);
        var pid = programmes.FirstOrDefault()?.Pid
            ?? throw new InvalidOperationException("The show has no programmes on iPlayer now");
        await PostAsync("follows", pid, userId, userName, cancellationToken).ConfigureAwait(false);
    }

    public async Task UnfollowAsync(string show, Guid userId, CancellationToken cancellationToken)
    {
        var follows = await GetAllAsync<BridgeFollow>("follows", $"user={userId:N}", cancellationToken).ConfigureAwait(false);
        foreach (var follow in follows.Where(f => f.Type == "tv" && f.Show.Equals(show, StringComparison.OrdinalIgnoreCase)))
        {
            await DeleteAsync("follows", follow.Id, userId, cancellationToken).ConfigureAwait(false);
        }
    }

    private async Task PostAsync(string path, string pid, Guid userId, string userName, CancellationToken cancellationToken)
    {
        var body = JsonContent.Create(new { pid, user = new { id = userId.ToString("N"), name = userName } });
        using var response = await SendAsync(HttpMethod.Post, path, body, cancellationToken).ConfigureAwait(false);
        await EnsureSuccessAsync(response, cancellationToken).ConfigureAwait(false);
    }

    // Already gone counts as deleted.
    private async Task DeleteAsync(string kind, string id, Guid userId, CancellationToken cancellationToken)
    {
        var path = $"{kind}/{Uri.EscapeDataString(id)}?user={userId:N}";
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
        // The bridge drops idle connections, and one can go just as it is reused.
        request.Headers.ConnectionClose = true;
        request.Headers.Add("X-Api-Key", configuration.ApiKey.Trim());

        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        timeout.CancelAfter(TimeSpan.FromSeconds(30));
        return await httpClientFactory.CreateClient(NamedClient.Default)
            .SendAsync(request, timeout.Token).ConfigureAwait(false);
    }
}
