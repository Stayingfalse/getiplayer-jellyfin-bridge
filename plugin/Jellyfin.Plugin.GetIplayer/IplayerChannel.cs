using System.Globalization;
using MediaBrowser.Controller.Channels;
using MediaBrowser.Controller.Library;
using MediaBrowser.Controller.Providers;
using MediaBrowser.Model.Channels;
using MediaBrowser.Model.Dto;
using MediaBrowser.Model.Entities;
using MediaBrowser.Model.MediaInfo;
using Microsoft.Extensions.Logging;

namespace Jellyfin.Plugin.GetIplayer;

/// <summary>The "BBC iPlayer" channel: shows, with their programmes inside, and one-offs such as films.</summary>
public class IplayerChannel(BridgeClient bridge, ILogger<IplayerChannel> logger) : IChannel, IRequiresMediaInfoCallback
{
    public const string ChannelName = "BBC iPlayer";

    // Item IDs. Jellyfin hands them back as folder IDs and as BaseItem.ExternalId.
    private const string ShowPrefix = "show|";
    private const string ProgrammePrefix = "programme|";

    public string Name => ChannelName;

    public string Description => "Add a programme to your favourites to download it. Administrators can follow a whole show the same way.";

    // Part of Jellyfin's cache key: change it when the listing's shape changes.
    public string DataVersion => "2";

    public string HomePageUrl => "https://www.bbc.co.uk/iplayer";

    public ChannelParentalRating ParentalRating => ChannelParentalRating.GeneralAudience;

    public static Guid ItemId(ILibraryManager libraryManager) =>
        libraryManager.GetNewItemId("Channel " + ChannelName, typeof(Channel));

    public static string ProgrammeId(string pid) => ProgrammePrefix + pid;

    public static string? ProgrammePid(string? externalId) =>
        Suffix(externalId, ProgrammePrefix);

    public static string? ShowName(string? externalId) => Suffix(externalId, ShowPrefix);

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
        IEnumerable<ChannelItemInfo> items;
        if (string.IsNullOrEmpty(query.FolderId))
        {
            var programmes = await bridge.GetProgrammesAsync(null, cancellationToken).ConfigureAwait(false);
            items = programmes.GroupBy(p => p.Show).Select(show => show.ToList() switch
            {
                [var only] when !HasEpisodeName(only) => Programme(only),
                var episodes => Folder(ShowPrefix + show.Key, show.Key, episodes.Select(Image).FirstOrDefault(i => i is not null))
            });
        }
        else if (ShowName(query.FolderId) is { } show)
        {
            var programmes = await bridge.GetProgrammesAsync(show, cancellationToken).ConfigureAwait(false);
            items = programmes.Select(Programme);
        }
        else
        {
            throw new ArgumentException($"Unknown folder: {query.FolderId}", nameof(query));
        }

        var list = items.ToList();
        return new ChannelItemResult { Items = list, TotalRecordCount = list.Count };
    }

    /// <summary>Plays a short video saying where the download has got to. Jellyfin keeps the answer for five minutes.</summary>
    public async Task<IEnumerable<MediaSourceInfo>> GetChannelItemMediaInfo(string id, CancellationToken cancellationToken)
    {
        if (ProgrammePid(id) is not { } pid)
        {
            return [];
        }

        string notice;
        try
        {
            notice = await bridge.GetStatusAsync(pid, cancellationToken).ConfigureAwait(false) switch
            {
                null => "not-requested",
                "completed" => "downloaded",
                "failed" => "failed",
                _ => "on-its-way"
            };
        }
        catch (Exception ex) when (!cancellationToken.IsCancellationRequested)
        {
            logger.LogError(ex, "Could not check the download of {Pid}", pid);
            notice = "unavailable";
        }

        return [Notice(notice)];
    }

    public Task<DynamicImageResponse> GetChannelImage(ImageType type, CancellationToken cancellationToken) =>
        Task.FromResult(new DynamicImageResponse { HasImage = false });

    public IEnumerable<ImageType> GetSupportedChannelImages() => [];

    private static string? Suffix(string? id, string prefix) =>
        id is not null && id.StartsWith(prefix, StringComparison.Ordinal) ? id[prefix.Length..] : null;

    // Describes the videos made by notices.js, which are installed beside the plugin.
    private static MediaSourceInfo Notice(string name) => new()
    {
        Name = "Not available yet",
        Path = Path.Combine(Path.GetDirectoryName(Plugin.Instance!.AssemblyFilePath)!, "notices", name + ".mp4"),
        Protocol = MediaProtocol.File,
        Container = "mp4",
        RunTimeTicks = TimeSpan.FromSeconds(15).Ticks,
        Bitrate = 200_000,
        MediaStreams =
        [
            new MediaStream
            {
                Index = 0, Type = MediaStreamType.Video, Codec = "h264", Profile = "Main", Level = 31, BitDepth = 8,
                PixelFormat = "yuv420p", Width = 1280, Height = 720, AverageFrameRate = 25, RealFrameRate = 25, IsDefault = true
            },
            new MediaStream
            {
                Index = 1, Type = MediaStreamType.Audio, Codec = "aac", Profile = "LC", Channels = 2, SampleRate = 48000, IsDefault = true
            }
        ]
    };

    // get_iplayer calls the episode "-" when a programme has only one title.
    private static bool HasEpisodeName(BridgeProgramme programme) => programme.Episode is not (null or "-");

    // The index has small pictures, and one stock picture for programmes without their own.
    private static string? Image(BridgeProgramme programme) =>
        programme.Thumbnail is null || programme.Thumbnail.Contains("/p01tqv8z.", StringComparison.Ordinal)
            ? null
            : programme.Thumbnail.Replace("/192xn/", "/480xn/", StringComparison.Ordinal);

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
            Id = ProgrammeId(programme.Pid),
            Name = number + (HasEpisodeName(programme) ? programme.Episode : programme.Name),
            Type = ChannelItemType.Media,
            MediaType = ChannelMediaType.Video,
            ContentType = ChannelMediaContentType.Clip,
            Overview = overview,
            ImageUrl = Image(programme),
            PremiereDate = available,
            DateCreated = available,
            RunTimeTicks = programme.Seconds * TimeSpan.TicksPerSecond
        };
    }
}
