using System.Net.Http.Json;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;
using MediaBrowser.Common.Api;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Extensions.Logging;

namespace Jellyfin.Plugin.GetIplayer;

public record VideoRequest(string? Url, string? Quality, int? Limit);

/// <summary>A download in MeTube, which identifies it by its address.</summary>
public record Video(
    string Url,
    string? Title,
    string? Quality,
    string? Status,
    double? Percent,
    double? Eta,
    double? Size,
    string? Error,
    [property: JsonPropertyName("msg")] string? Message);

public record VideoList(IReadOnlyList<Video> Queue, IReadOnlyList<Video> Pending, IReadOnlyList<Video> Done);

/// <summary>Passes the video downloads page's requests to MeTube, which only Jellyfin can reach.</summary>
[ApiController]
[Authorize(Policy = Policies.RequiresElevation)]
[Route("GetIplayer/Videos")]
public partial class VideosController(ILogger<VideosController> logger) : ControllerBase
{
    private static readonly string[] _qualities = ["best", "1080", "720", "480"];

    [HttpGet]
    public Task<ActionResult> List(CancellationToken cancellationToken) =>
        SendAsync(HttpMethod.Get, "history", null, body => Ok(Tidy(body.Deserialize<VideoList>(JsonSerializerOptions.Web)!)), cancellationToken);

    [HttpPost]
    public async Task<ActionResult> Add([FromBody] VideoRequest video, CancellationToken cancellationToken)
    {
        if (!Uri.TryCreate(video.Url?.Trim(), UriKind.Absolute, out var url) || url.Scheme is not ("http" or "https"))
        {
            return Problem("Enter the full address of a video, starting with https://", statusCode: StatusCodes.Status400BadRequest);
        }

        if (!_qualities.Contains(video.Quality) || video.Limit is not (>= 1 and <= 500))
        {
            return Problem("The quality or the number of videos is not valid", statusCode: StatusCodes.Status400BadRequest);
        }

        var download = new
        {
            url = url.AbsoluteUri,
            download_type = "video",
            format = "any",
            quality = video.Quality,
            playlist_item_limit = video.Limit
        };
        return await SendAsync(HttpMethod.Post, "add", download, _ => NoContent(), cancellationToken).ConfigureAwait(false);
    }

    /// <summary>Cancels a download, or takes a finished one off the list. Its file stays.</summary>
    [HttpDelete]
    public Task<ActionResult> Remove([FromQuery] string url, [FromQuery] bool done, CancellationToken cancellationToken) =>
        SendAsync(HttpMethod.Post, "delete", new { ids = new[] { url }, where = done ? "done" : "queue" }, _ => NoContent(), cancellationToken);

    // "ERROR: [site] id: Reason (caused by ...)" is yt-dlp's way of saying "Reason".
    [GeneratedRegex(@"^(?:ERROR: )?(?:\[[^\]]+\] (?:\S+: )?)?|\s*\(caused by .*$|; please report this issue on .*$", RegexOptions.Singleline)]
    private static partial Regex Wrapping();

    private static string? Tidy(string? message) => message is null ? null : Wrapping().Replace(message, string.Empty);

    private static VideoList Tidy(VideoList videos) => videos with
    {
        Done = videos.Done.Select(v => v with { Error = Tidy(v.Error), Message = Tidy(v.Message) }).ToList()
    };

    private async Task<ActionResult> SendAsync(
        HttpMethod method, string path, object? content, Func<JsonElement, ActionResult> onSuccess, CancellationToken cancellationToken)
    {
        var address = Plugin.Instance?.Configuration.VideosUrl.Trim().TrimEnd('/');
        if (string.IsNullOrEmpty(address))
        {
            return Problem("Set the video downloader's address in the get_iplayer plugin settings", statusCode: StatusCodes.Status409Conflict);
        }

        // Adding a video waits for the site it is on, and a playlist takes longer.
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        timeout.CancelAfter(TimeSpan.FromSeconds(path == "add" ? 90 : 15));
        try
        {
            using var request = new HttpRequestMessage(method, $"{address}/{path}")
            {
                Content = content is null ? null : JsonContent.Create(content)
            };
            using var response = await LocalHttp.Client.SendAsync(request, timeout.Token).ConfigureAwait(false);
            response.EnsureSuccessStatusCode();
            // MeTube sends some JSON as text/plain.
            var body = JsonSerializer.Deserialize<JsonElement>(
                await response.Content.ReadAsStringAsync(timeout.Token).ConfigureAwait(false));
            if (body.TryGetProperty("status", out var status) && status.GetString() == "error")
            {
                var message = body.TryGetProperty("msg", out var msg) ? msg.GetString() : null;
                return Problem(Tidy(message) ?? "The video could not be added", statusCode: StatusCodes.Status422UnprocessableEntity);
            }

            return onSuccess(body);
        }
        catch (OperationCanceledException) when (!cancellationToken.IsCancellationRequested)
        {
            return Problem("The video downloader is taking a long time. Check the list before trying again.", statusCode: StatusCodes.Status504GatewayTimeout);
        }
        catch (Exception ex) when (ex is HttpRequestException or JsonException or UriFormatException or InvalidOperationException)
        {
            logger.LogError(ex, "Could not use the video downloader at {Address}", address);
            return Problem("Jellyfin can't reach the video downloader. Check its address in the get_iplayer plugin settings.", statusCode: StatusCodes.Status502BadGateway);
        }
    }
}
