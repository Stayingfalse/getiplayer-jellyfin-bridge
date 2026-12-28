using System.Globalization;
using MediaBrowser.Controller.Channels;
using MediaBrowser.Controller.Providers;
using MediaBrowser.Model.Channels;
using MediaBrowser.Model.Entities;

namespace Jellyfin.Plugin.GetIplayer;

/// <summary>The "BBC iPlayer" channel: BBC channels, then shows, then programmes.</summary>
public class IplayerChannel(BridgeClient bridge) : IChannel
{
    public const string ChannelName = "BBC iPlayer";

    // Item IDs. Jellyfin hands them back as folder IDs and as BaseItem.ExternalId.
    private const string ChannelPrefix = "channel|";
    private const string ShowPrefix = "show|";
    private const string ProgrammePrefix = "programme|";

    public string Name => ChannelName;

    public string Description => "Add a programme to your favourites to download it. Administrators can follow a whole show the same way.";

    // Part of Jellyfin's cache key: change it when the listing's shape changes.
    public string DataVersion => "1";

    public string HomePageUrl => "https://www.bbc.co.uk/iplayer";

    public ChannelParentalRating ParentalRating => ChannelParentalRating.GeneralAudience;

    public static string? ProgrammePid(string? externalId) =>
        externalId is not null && externalId.StartsWith(ProgrammePrefix, StringComparison.Ordinal)
            ? externalId[ProgrammePrefix.Length..]
            : null;

    public static (string Channel, string Show)? ShowFolder(string? externalId) =>
        externalId is not null
            && externalId.StartsWith(ShowPrefix, StringComparison.Ordinal)
            && externalId[ShowPrefix.Length..].Split('|', 2) is [var channel, var show]
            ? (channel, show)
            : null;

    public InternalChannelFeatures GetChannelFeatures() => new()
    {
        MediaTypes = [ChannelMediaType.Video],
        ContentTypes = [ChannelMediaContentType.Clip]
    };

    public bool IsEnabledFor(string userId) => BridgeClient.IsConfigured;

    // Errors are left to surface. Jellyfin would cache an empty list for hours and
    // delete the items missing from it.
    public async Task<ChannelItemResult> GetChannelItems(InternalChannelItemQuery query, CancellationToken cancellationToken)
    {
        var folder = query.FolderId;
        IEnumerable<ChannelItemInfo> items;
        if (string.IsNullOrEmpty(folder))
        {
            var channels = await bridge.GetChannelsAsync(cancellationToken).ConfigureAwait(false);
            items = channels.Select(c => Folder(ChannelPrefix + c.Channel, c.Channel, null));
        }
        else if (folder.StartsWith(ChannelPrefix, StringComparison.Ordinal))
        {
            var channel = folder[ChannelPrefix.Length..];
            var shows = await bridge.GetShowsAsync(channel, cancellationToken).ConfigureAwait(false);
            items = shows.Select(s => Folder($"{ShowPrefix}{channel}|{s.Show}", s.Show, s.Thumbnail));
        }
        else if (ShowFolder(folder) is { } show)
        {
            var programmes = await bridge.GetProgrammesAsync(show.Channel, show.Show, cancellationToken).ConfigureAwait(false);
            items = programmes.Select(Programme);
        }
        else
        {
            throw new ArgumentException($"Unknown folder: {folder}", nameof(query));
        }

        var list = items.ToList();
        return new ChannelItemResult { Items = list, TotalRecordCount = list.Count };
    }

    public Task<DynamicImageResponse> GetChannelImage(ImageType type, CancellationToken cancellationToken) =>
        Task.FromResult(new DynamicImageResponse { HasImage = false });

    public IEnumerable<ImageType> GetSupportedChannelImages() => [];

    private static ChannelItemInfo Folder(string id, string name, string? image) => new()
    {
        Id = id,
        Name = name,
        Type = ChannelItemType.Folder,
        FolderType = ChannelFolderType.Container,
        ImageUrl = image
    };

    // Clips, not episodes: Jellyfin would look episodes up online and offer them in Next Up.
    private static ChannelItemInfo Programme(BridgeProgramme programme)
    {
        var number = (programme.Season, programme.Number) switch
        {
            ({ } season, { } episode) => $"S{season:00}E{episode:00} ",
            (null, { } episode) => $"{episode}. ",
            _ => string.Empty
        };
        var overview = programme.Description ?? string.Empty;
        if (programme.ExpiresAt is { } expires)
        {
            var date = DateTimeOffset.FromUnixTimeSeconds(expires).ToString("d MMMM yyyy", CultureInfo.InvariantCulture);
            overview = $"{overview}\n\nOn iPlayer until {date}.".Trim();
        }

        var available = programme.Available?.ToUniversalTime();
        return new ChannelItemInfo
        {
            Id = ProgrammePrefix + programme.Pid,
            Name = number + (programme.Episode ?? programme.Name),
            Type = ChannelItemType.Media,
            MediaType = ChannelMediaType.Video,
            ContentType = ChannelMediaContentType.Clip,
            Overview = overview,
            ImageUrl = programme.Thumbnail,
            PremiereDate = available,
            DateCreated = available,
            RunTimeTicks = programme.Seconds * TimeSpan.TicksPerSecond
        };
    }
}
