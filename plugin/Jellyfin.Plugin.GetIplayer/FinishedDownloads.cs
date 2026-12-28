using MediaBrowser.Controller.Entities;
using MediaBrowser.Controller.Library;
using MediaBrowser.Model.Entities;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Logging;

namespace Jellyfin.Plugin.GetIplayer;

/// <summary>
/// Gets finished requests into the library, then moves each requester's favourite from the
/// iPlayer channel to the library's copy. When something moves downloads to another folder
/// later, the request stays open until the moved copy has the favourite too.
/// </summary>
public class FinishedDownloads(
    BridgeClient bridge,
    OwnLibraries libraries,
    ILibraryManager libraryManager,
    ILibraryMonitor libraryMonitor,
    IUserDataManager userDataManager,
    IUserManager userManager,
    ILogger<FinishedDownloads> logger) : BackgroundService
{
    private static readonly TimeSpan _interval = TimeSpan.FromSeconds(30);

    // Longer than Jellyfin waits before acting on a change, because asking again restarts its wait.
    private static readonly TimeSpan _retryScan = TimeSpan.FromMinutes(10);

    private static readonly TimeSpan _refreshWait = TimeSpan.FromMinutes(2);

    private readonly Dictionary<string, DateTime> _scanned = [];
    private readonly HashSet<(string File, Guid UserId)> _favourited = [];
    private string? _folders;

    protected override async Task ExecuteAsync(CancellationToken stoppingToken)
    {
        var failing = false;
        using var timer = new PeriodicTimer(_interval);
        while (await timer.WaitForNextTickAsync(stoppingToken).ConfigureAwait(false))
        {
            if (!BridgeClient.IsConfigured)
            {
                continue;
            }

            try
            {
                await CheckAsync(stoppingToken).ConfigureAwait(false);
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

    private async Task CheckAsync(CancellationToken cancellationToken)
    {
        await libraries.AddNewAsync().ConfigureAwait(false);
        libraries.ReportVideos();

        var final = Plugin.Instance?.Configuration.LibraryFolder?.Trim().TrimEnd('/') ?? string.Empty;
        var folders = libraryManager.GetVirtualFolders().SelectMany(f => f.Locations).Select(l => l.TrimEnd('/')).ToList();
        if (final.Length > 0)
        {
            folders.Add(final);
        }

        folders = folders.Distinct().ToList();
        var description = $"{string.Join(", ", folders)} (final folder: {(final.Length > 0 ? final : "not set")})";
        if (description != _folders)
        {
            logger.LogInformation("Looking for finished downloads in {Folders}", description);
            _folders = description;
        }

        foreach (var request in await bridge.GetRequestsAsync(cancellationToken).ConfigureAwait(false))
        {
            if (request is { Status: "completed", Path: { } path })
            {
                try
                {
                    await HandleAsync(request, folders.Select(f => Path.Combine(f, path)).ToList(), final, cancellationToken)
                        .ConfigureAwait(false);
                }
                catch (Exception ex) when (ex is not HttpRequestException && !cancellationToken.IsCancellationRequested)
                {
                    // One bad download mustn't hold up the rest.
                    logger.LogError(ex, "Could not finish the request for {Path}", path);
                }
            }
        }
    }

    private async Task HandleAsync(BridgeRequest request, List<string> files, string final, CancellationToken cancellationToken)
    {
        var copies = files.Select(file => (File: file, Item: InLibrary(libraries.InLibrary(file)))).Where(c => c.Item is not null).ToList();
        if (copies.Count == 0)
        {
            return;
        }

        // Without a final folder nothing is expected to move.
        var moved = copies.Any(c => final.Length == 0 || c.File.StartsWith(final + "/", StringComparison.Ordinal));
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

            var done = moved;
            if (userManager.GetUserById(userId) is { } user)
            {
                // Seen with the favourite before and without it now, so the user has removed it.
                // A copy not seen before is new, or has been moved, and should get it.
                var waiting = programme is not null && userDataManager.GetUserData(user, programme)?.IsFavorite == true;
                if (!waiting && !moved && copies.All(c => userDataManager.GetUserData(user, c.Item!)?.IsFavorite != true)
                    && copies.Any(c => _favourited.Contains((c.File, userId))))
                {
                    done = true;
                }
                else
                {
                    foreach (var (file, item) in copies)
                    {
                        userDataManager.SetFavourite(user, item!, true);
                        if (_favourited.Add((file, userId)))
                        {
                            logger.LogInformation("{File} is ready for {User}", file, user.Username);
                        }
                    }

                    if (programme is not null)
                    {
                        // Not a change of mind, which would withdraw the request.
                        userDataManager.SetFavourite(user, programme, false, UserDataSaveReason.Import);
                    }
                }
            }
            else
            {
                done = true;
            }

            if (done)
            {
                await bridge.WithdrawAsync(request.Pid, userId, cancellationToken).ConfigureAwait(false);
                _favourited.RemoveWhere(f => f.UserId == userId && files.Contains(f.File));
            }
        }
    }

    // Gets a file's library item, or asks Jellyfin to add it.
    private BaseItem? InLibrary(string file)
    {
        // Until its first refresh an item can change the keys that its favourites are stored under.
        // Jellyfin doesn't record one while its online lookups fail, so don't wait for long.
        var item = Live(libraryManager.FindByPath(file, false));
        if (item is not null && (item.DateLastRefreshed != default || DateTime.UtcNow - item.DateLastSaved > _refreshWait))
        {
            _scanned.Remove(file);
            return item;
        }

        Scan(file);
        return null;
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
