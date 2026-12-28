using Jellyfin.Database.Implementations.Entities;
using MediaBrowser.Controller.Entities;
using MediaBrowser.Controller.Library;
using MediaBrowser.Model.Entities;

namespace Jellyfin.Plugin.GetIplayer;

public static class UserDataExtensions
{
    public static void SetFavourite(
        this IUserDataManager userDataManager,
        User user,
        BaseItem item,
        bool favourite,
        UserDataSaveReason reason = UserDataSaveReason.UpdateUserRating)
    {
        if (userDataManager.GetUserData(user, item) is { } data && data.IsFavorite != favourite)
        {
            data.IsFavorite = favourite;
            userDataManager.SaveUserData(user, item, data, reason, CancellationToken.None);
        }
    }
}
