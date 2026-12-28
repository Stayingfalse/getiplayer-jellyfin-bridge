using System.Threading.Channels;
using MediaBrowser.Controller.Entities;
using MediaBrowser.Controller.Library;
using MediaBrowser.Model.Entities;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Logging;

namespace Jellyfin.Plugin.GetIplayer;

/// <summary>Turns favourites in the iPlayer channel into requests, and back.</summary>
public class FavouriteRequests(
    BridgeClient bridge,
    ILibraryManager libraryManager,
    IUserDataManager userDataManager,
    IUserManager userManager,
    ILogger<FavouriteRequests> logger) : BackgroundService
{
    // Handled one at a time, so quick changes of mind reach the bridge in order.
    private readonly Channel<Change> _changes = Channel.CreateUnbounded<Change>();

    private sealed record Change(string Pid, Guid UserId, BaseItem Item, bool Wanted);

    protected override async Task ExecuteAsync(CancellationToken stoppingToken)
    {
        userDataManager.UserDataSaved += OnUserDataSaved;
        try
        {
            await foreach (var change in _changes.Reader.ReadAllAsync(stoppingToken).ConfigureAwait(false))
            {
                await HandleAsync(change, stoppingToken).ConfigureAwait(false);
            }
        }
        finally
        {
            userDataManager.UserDataSaved -= OnUserDataSaved;
        }
    }

    private void OnUserDataSaved(object? sender, UserDataSaveEventArgs e)
    {
        // Jellyfin also uses this reason for ratings; the bridge ignores repeats.
        if (e.SaveReason == UserDataSaveReason.UpdateUserRating
            && IplayerChannel.ProgrammePid(e.Item.ExternalId) is { } pid
            && e.Item.ChannelId == libraryManager.GetNewItemId(
                "Channel " + IplayerChannel.ChannelName, typeof(MediaBrowser.Controller.Channels.Channel)))
        {
            _changes.Writer.TryWrite(new Change(pid, e.UserId, e.Item, e.UserData.IsFavorite));
        }
    }

    private async Task HandleAsync(Change change, CancellationToken cancellationToken)
    {
        var user = userManager.GetUserById(change.UserId);
        if (user is null)
        {
            return;
        }

        try
        {
            if (change.Wanted)
            {
                await bridge.RequestAsync(change.Pid, user.Id, user.Username, cancellationToken).ConfigureAwait(false);
                logger.LogInformation("{User} requested {Name} ({Pid})", user.Username, change.Item.Name, change.Pid);
            }
            else
            {
                await bridge.WithdrawAsync(change.Pid, user.Id, cancellationToken).ConfigureAwait(false);
                logger.LogInformation("{User} withdrew {Name} ({Pid})", user.Username, change.Item.Name, change.Pid);
            }
        }
        catch (Exception ex) when (!cancellationToken.IsCancellationRequested)
        {
            logger.LogError(ex, "Could not pass on {User}'s change to {Name} ({Pid})", user.Username, change.Item.Name, change.Pid);
            if (change.Wanted)
            {
                ClearFavourite(change, user);
            }
        }
    }

    // A heart that stays on would look like a request that worked.
    private void ClearFavourite(Change change, Jellyfin.Database.Implementations.Entities.User user)
    {
        try
        {
            if (userDataManager.GetUserData(user, change.Item) is { IsFavorite: true } data)
            {
                data.IsFavorite = false;
                userDataManager.SaveUserData(user, change.Item, data, UserDataSaveReason.UpdateUserRating, CancellationToken.None);
            }
        }
        catch (Exception ex)
        {
            logger.LogError(ex, "Could not clear the favourite on {Pid}", change.Pid);
        }
    }
}
