using MediaBrowser.Common.Configuration;
using MediaBrowser.Controller.Entities;
using MediaBrowser.Controller.Library;
using MediaBrowser.Controller.Resolvers;
using MediaBrowser.Model.Configuration;
using MediaBrowser.Model.Entities;
using MediaBrowser.Model.IO;
using Microsoft.Extensions.Logging;

namespace Jellyfin.Plugin.GetIplayer;

/// <summary>
/// Gives the Films and Videos folders libraries of their own. They are inside the folders of
/// the TV library, and Jellyfin ignores a library folder inside another library's. So their
/// libraries use links to them, kept with Jellyfin's data.
/// </summary>
public class OwnLibraries(
    ILibraryManager libraryManager,
    ILibraryMonitor libraryMonitor,
    IApplicationPaths paths,
    ILogger<OwnLibraries> logger)
{
    // Made along with the folder. Jellyfin ignores a library folder with nothing in it.
    private const string Marker = "about-this-folder.txt";

    private const string Videos = "Videos";

    // Each folder's name is also its library's.
    private static readonly Dictionary<string, CollectionTypeOptions> _types = new()
    {
        ["Films"] = CollectionTypeOptions.movies,
        [Videos] = CollectionTypeOptions.homevideos
    };

    private static readonly TimeSpan _videosInterval = TimeSpan.FromMinutes(2);

    private readonly Dictionary<string, HashSet<string>> _videos = [];
    private DateTime _videosChecked;
    private volatile IReadOnlyDictionary<string, string>? _links;

    /// <summary>Gets each folder that has a library of its own, and the link to it.</summary>
    public IReadOnlyDictionary<string, string> Links => _links ??= _types.Keys
        .Select(name => new DirectoryInfo(LinkFolder(name)))
        .Where(folder => folder.Exists)
        .SelectMany(folder => folder.EnumerateDirectories())
        .Where(link => link.LinkTarget is not null)
        .ToDictionary(link => link.LinkTarget!, link => link.FullName, StringComparer.Ordinal);

    /// <summary>Gets the path that Jellyfin knows a file by.</summary>
    public string InLibrary(string file)
    {
        foreach (var (folder, link) in Links)
        {
            if (file.StartsWith(folder + "/", StringComparison.Ordinal))
            {
                return link + file[folder.Length..];
            }
        }

        return file;
    }

    /// <summary>
    /// Adds new folders to their libraries. Each is only added once, so an administrator
    /// can rename a library, or remove it for good.
    /// </summary>
    public async Task AddNewAsync()
    {
        foreach (var outer in libraryManager.GetVirtualFolders())
        {
            foreach (var location in outer.Locations.Select(l => l.TrimEnd('/')))
            {
                foreach (var name in _types.Keys)
                {
                    var folder = Path.Combine(location, name);
                    if (!Links.ContainsKey(folder) && File.Exists(Path.Combine(folder, Marker)))
                    {
                        await AddAsync(name, folder, outer.LibraryOptions).ConfigureAwait(false);
                    }
                }
            }
        }
    }

    /// <summary>
    /// Tells Jellyfin about videos that came or went. It can't see files arriving in remote storage,
    /// and unlike programmes from iPlayer, videos have no request that says when to look.
    /// </summary>
    public void ReportVideos()
    {
        if (DateTime.UtcNow - _videosChecked < _videosInterval)
        {
            return;
        }

        _videosChecked = DateTime.UtcNow;
        foreach (var folder in Links.Keys.Where(f => Path.GetFileName(f) == Videos))
        {
            try
            {
                var files = Directory.EnumerateFiles(folder, "*", SearchOption.AllDirectories).ToHashSet(StringComparer.Ordinal);

                // Without this file the storage is away, and the videos aren't really gone.
                if (!files.Remove(Path.Combine(folder, Marker)))
                {
                    continue;
                }

                var known = _videos.GetValueOrDefault(folder, []);
                var changed = files.Except(known).Where(f => libraryManager.FindByPath(InLibrary(f), false) is null)
                    .Concat(known.Except(files));
                foreach (var file in changed)
                {
                    libraryMonitor.ReportFileSystemChanged(InLibrary(file));
                }

                _videos[folder] = files;
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
            {
                logger.LogDebug(ex, "Could not look for videos in {Folder}", folder);
            }
        }
    }

    private string LinkFolder(string name) => Path.Combine(paths.DataPath, $"get_iplayer-{name.ToLowerInvariant()}");

    private async Task AddAsync(string name, string folder, LibraryOptions outer)
    {
        var link = Path.Combine(LinkFolder(name), folder.Trim('/').Replace('/', '_'));
        var known = Links.Where(l => Path.GetFileName(l.Key) == name).Select(l => l.Value).ToHashSet(StringComparer.Ordinal);
        Directory.CreateDirectory(LinkFolder(name));
        Directory.CreateSymbolicLink(link, folder);
        _links = null;
        try
        {
            var path = new MediaPathInfo(link);
            var library = libraryManager.GetVirtualFolders().FirstOrDefault(l => l.Locations.Any(known.Contains));
            if (library is not null)
            {
                libraryManager.AddMediaPath(library.Name, path);
                libraryManager.QueueLibraryScan();
            }
            else if (known.Count == 0)
            {
                var options = new LibraryOptions
                {
                    PathInfos = [path],
                    EnableRealtimeMonitor = outer.EnableRealtimeMonitor,
                    PreferredMetadataLanguage = outer.PreferredMetadataLanguage,
                    MetadataCountryCode = outer.MetadataCountryCode,
                    EnableEmbeddedTitles = name == Videos // Their file names have IDs in.
                };
                await libraryManager.AddVirtualFolder(name, _types[name], options, true).ConfigureAwait(false);
            }

            logger.LogInformation("{Name} in {Folder} are now in a library of their own", name, folder);
        }
        catch
        {
            // Tried again at the next check.
            Directory.Delete(link);
            _links = null;
            throw;
        }
    }
}

/// <summary>Keeps those folders out of the libraries around them, where they would be listed as a show.</summary>
public class OwnLibrariesIgnoreRule(OwnLibraries libraries) : IResolverIgnoreRule
{
    public bool ShouldIgnore(FileSystemMetadata fileInfo, BaseItem? parent) =>
        fileInfo.IsDirectory && libraries.Links.ContainsKey(fileInfo.FullName);
}
