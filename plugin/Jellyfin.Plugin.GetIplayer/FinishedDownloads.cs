using MediaBrowser.Controller.Entities;
using MediaBrowser.Controller.Library;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Logging;

namespace Jellyfin.Plugin.GetIplayer;

/// <summary>
/// Gets finished requests into the library, then moves each requester's favourite from
/// the iPlayer channel to the library's copy.
/// </summary>
public class FinishedDownloads(
    BridgeClient bridge,
    ILibraryManager libraryManager,
    ILibraryMonitor libraryMonitor,
    IUserDataManager userDataManager,
    IUserManager userManager,
    ILogger<FinishedDownloads> logger) : BackgroundService
{
    private static readonly TimeSpan _interval = TimeSpan.FromSeconds(30);

    // Longer than Jellyfin waits before acting on a change, because asking again restarts its wait.
    private static readonly TimeSpan _retryScan = TimeSpan.FromMinutes(10);

    private readonly Dictionary<string, DateTime> _scanned = [];

    protected override async Task ExecuteAsync(CancellationToken stoppingToken)
    {
        var failing = false;
        using var timer = new PeriodicTimer(_interval);
        while (await timer.WaitForNextTickAsync(stoppingToken).ConfigureAwait(false))
        {
            var folder = Plugin.Instance?.Configuration.LibraryFolder.Trim();
            if (!BridgeClient.IsConfigured || string.IsNullOrEmpty(folder))
            {
                continue;
            }

            try
            {
                foreach (var request in await bridge.GetRequestsAsync(stoppingToken).ConfigureAwait(false))
                {
                    if (request is { Status: "completed", Path: { } path })
                    {
                        await HandleAsync(request, Path.Combine(folder, path), stoppingToken).ConfigureAwait(false);
                    }
                }

                failing = false;
            }
            catch (Exception ex) when (!stoppingToken.IsCancellationRequested)
            {
                // Once per outage, not twice a minute.
                if (!failing)
                {
                    logger.LogError(ex, "Could not check for finished downloads");
                }

                failing = true;
            }
        }
    }

    private async Task HandleAsync(BridgeRequest request, string file, CancellationToken cancellationToken)
    {
        // Until its first refresh an item can change the keys that its favourites are stored under.
        var item = Live(libraryManager.FindByPath(file, false));
        if (item is null || item.DateLastRefreshed == default)
        {
            Scan(file);
            return;
        }

        var programme = Live(libraryManager.GetItemList(new InternalItemsQuery
        {
            ChannelIds = [IplayerChannel.ItemId(libraryManager)],
            ExternalId = IplayerChannel.ProgrammeId(request.Pid)
        }).FirstOrDefault());

        foreach (var requester in request.Users)
        {
            if (!Guid.TryParse(requester.Id, out var userId))
            {
                continue;
            }

            if (userManager.GetUserById(userId) is { } user)
            {
                userDataManager.SetFavourite(user, item, true);
                if (programme is not null)
                {
                    userDataManager.SetFavourite(user, programme, false);
                }

                logger.LogInformation("{Name} is ready for {User}", item.Name, user.Username);
            }

            // Marks this request as dealt with, even if there was no favourite left to clear.
            await bridge.WithdrawAsync(request.Pid, userId, cancellationToken).ConfigureAwait(false);
        }

        _scanned.Remove(file);
    }

    // Queries return copies. Favourites changed on a copy don't show until Jellyfin restarts.
    private BaseItem? Live(BaseItem? item) => item is null ? null : libraryManager.GetItemById(item.Id);

    private void Scan(string file)
    {
        var now = DateTime.UtcNow;
        if (File.Exists(file) && (!_scanned.TryGetValue(file, out var last) || now - last > _retryScan))
        {
            logger.LogInformation("Asking Jellyfin to add {File}", file);
            _scanned[file] = now;
            libraryMonitor.ReportFileSystemChanged(file);
        }
    }
}
