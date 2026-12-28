using MediaBrowser.Controller.Channels;
using MediaBrowser.Controller.Entities;
using MediaBrowser.Model.Channels;
using MediaBrowser.Model.Tasks;

namespace Jellyfin.Plugin.GetIplayer;

/// <summary>
/// Loads the list of shows ahead of visitors. Jellyfin saves every new show as an item,
/// which takes too long to do while someone waits.
/// </summary>
public class RefreshListings : IScheduledTask
{
    private readonly IChannelManager _channelManager;

    public RefreshListings(IChannelManager channelManager, ITaskManager taskManager)
    {
        _channelManager = channelManager;
        Plugin.Instance!.ConfigurationChanged += (_, _) => taskManager.QueueIfNotRunning<RefreshListings>();
    }

    public string Name => "Refresh BBC iPlayer listings";

    public string Key => "GetIplayerRefreshListings";

    public string Description => "Loads new programmes from get_iplayer into the BBC iPlayer channel.";

    public string Category => "get_iplayer";

    public async Task ExecuteAsync(IProgress<double> progress, CancellationToken cancellationToken)
    {
        if (!BridgeClient.IsConfigured)
        {
            return;
        }

        var channels = await _channelManager.GetChannelsInternalAsync(new ChannelQuery()).ConfigureAwait(false);
        var channel = channels.Items.First(c => c.Name == IplayerChannel.ChannelName);
        await _channelManager.GetChannelItemsInternal(
            new InternalItemsQuery { ChannelIds = [channel.Id] }, progress, cancellationToken).ConfigureAwait(false);
    }

    // Does nothing while Jellyfin's own three-hour cache is fresh.
    public IEnumerable<TaskTriggerInfo> GetDefaultTriggers() =>
    [
        new() { Type = TaskTriggerInfoType.StartupTrigger },
        new() { Type = TaskTriggerInfoType.IntervalTrigger, IntervalTicks = TimeSpan.FromHours(1).Ticks }
    ];
}
