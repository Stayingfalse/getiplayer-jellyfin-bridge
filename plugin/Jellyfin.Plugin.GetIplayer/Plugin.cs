using MediaBrowser.Common.Configuration;
using MediaBrowser.Common.Plugins;
using MediaBrowser.Controller;
using MediaBrowser.Controller.Channels;
using MediaBrowser.Controller.Plugins;
using MediaBrowser.Model.Plugins;
using MediaBrowser.Model.Serialization;
using Microsoft.Extensions.DependencyInjection;

namespace Jellyfin.Plugin.GetIplayer;

public class PluginConfiguration : BasePluginConfiguration
{
    public string BridgeUrl { get; set; } = string.Empty;

    public string ApiKey { get; set; } = string.Empty;

    /// <summary>Gets or sets the folder that downloads are moved to later, as Jellyfin sees it, if any.</summary>
    public string LibraryFolder { get; set; } = string.Empty;

    /// <summary>Gets or sets the address of MeTube, which downloads videos from other sites, if it is used.</summary>
    public string VideosUrl { get; set; } = string.Empty;
}

public class Plugin : BasePlugin<PluginConfiguration>, IHasWebPages
{
    public Plugin(IApplicationPaths applicationPaths, IXmlSerializer xmlSerializer)
        : base(applicationPaths, xmlSerializer)
    {
        Instance = this;
    }

    public static Plugin? Instance { get; private set; }

    public override string Name => "get_iplayer";

    public override string Description => "Browse BBC iPlayer and request downloads through get_iplayer.";

    public override Guid Id => Guid.Parse("7a4c0a52-6a0e-4f0b-9c55-3f1f6f0c8d21");

    public IEnumerable<PluginPageInfo> GetPages() =>
    [
        // Jellyfin's Settings button opens the plugin's first page in the menu, so this must be there, and first.
        new PluginPageInfo
        {
            Name = Name,
            DisplayName = "get_iplayer settings",
            EmbeddedResourcePath = $"{GetType().Namespace}.configPage.html",
            EnableInMainMenu = true,
            MenuIcon = "settings"
        },
        new PluginPageInfo
        {
            Name = "get_iplayer_videos",
            DisplayName = "Video downloads",
            EmbeddedResourcePath = $"{GetType().Namespace}.videosPage.html",
            EnableInMainMenu = true,
            MenuIcon = "download"
        }
    ];
}

public class ServiceRegistrator : IPluginServiceRegistrator
{
    public void RegisterServices(IServiceCollection serviceCollection, IServerApplicationHost applicationHost)
    {
        serviceCollection.AddSingleton<BridgeClient>();
        serviceCollection.AddSingleton<OwnLibraries>();
        serviceCollection.AddSingleton<IChannel, IplayerChannel>();
        serviceCollection.AddHostedService<FavouriteRequests>();
        serviceCollection.AddHostedService<FinishedDownloads>();
    }
}
