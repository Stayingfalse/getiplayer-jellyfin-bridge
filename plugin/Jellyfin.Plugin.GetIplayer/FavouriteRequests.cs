using System.Threading.Channels;
using Jellyfin.Data;
using Jellyfin.Database.Implementations.Entities;
using Jellyfin.Database.Implementations.Enums;
using MediaBrowser.Controller.Entities;
using MediaBrowser.Controller.Library;
using MediaBrowser.Model.Entities;
using Microsoft.Extensions.Caching.Memory;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Logging;

namespace Jellyfin.Plugin.GetIplayer;

/// <summary>Turns favourites in the iPlayer channel into requests and follows, and back.</summary>
public class FavouriteRequests(
    BridgeClient bridge,
    ILibraryManager libraryManager,
    IUserDataManager userDataManager,
    IUserManager userManager,
    IMemoryCache memoryCache,
    ILogger<FavouriteRequests> logger) : BackgroundService
{
    // Handled one at a time, so quick changes of mind reach the bridge in order.
    private readonly Channel<Change> _changes = Channel.CreateUnbounded<Change>();

    private sealed record Change(Guid UserId, BaseItem Item, bool Wanted);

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
            && e.Item.ChannelId == libraryManager.GetNewItemId(
                "Channel " + IplayerChannel.ChannelName, typeof(MediaBrowser.Controller.Channels.Channel)))
        {
            _changes.Writer.TryWrite(new Change(e.UserId, e.Item, e.UserData.IsFavorite));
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
            if (IplayerChannel.ProgrammePid(change.Item.ExternalId) is { } pid)
            {
                await (change.Wanted
                    ? bridge.RequestAsync(pid, user.Id, user.Username, cancellationToken)
                    : bridge.WithdrawAsync(pid, user.Id, cancellationToken)).ConfigureAwait(false);

                // Jellyfin remembers which notice to play under this key.
                memoryCache.Remove(change.Item.ExternalId);
            }
            else if (IplayerChannel.ShowName(change.Item.ExternalId) is { } show)
            {
                // Following downloads every episode, so it is for administrators.
                if (change.Wanted && !user.HasPermission(PermissionKind.IsAdministrator))
                {
                    logger.LogInformation("{User} can't follow {Name}: not an administrator", user.Username, change.Item.Name);
                    ClearFavourite(change, user);
                    return;
                }

                await (change.Wanted
                    ? bridge.FollowAsync(show, user.Id, user.Username, cancellationToken)
                    : bridge.UnfollowAsync(show, user.Id, cancellationToken)).ConfigureAwait(false);
            }
            else
            {
                return;
            }

            logger.LogInformation(
                "{User} {Action} {Name}", user.Username, change.Wanted ? "asked for" : "no longer wants", change.Item.Name);
        }
        catch (Exception ex) when (!cancellationToken.IsCancellationRequested)
        {
            logger.LogError(ex, "Could not pass on {User}'s change to {Name}", user.Username, change.Item.Name);
            if (change.Wanted)
            {
                ClearFavourite(change, user);
            }
        }
    }

    // A heart that stays on would look like a request that worked.
    private void ClearFavourite(Change change, User user)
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
            logger.LogError(ex, "Could not clear the favourite on {Name}", change.Item.Name);
        }
    }
}
