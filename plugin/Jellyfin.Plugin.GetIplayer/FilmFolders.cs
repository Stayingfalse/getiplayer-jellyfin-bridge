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
/// Gives the bridge's Films folders a library of their own. They are inside the folders of
/// the TV library, and Jellyfin ignores a library folder inside another library's. So the
/// films library uses links to them, kept with Jellyfin's data.
/// </summary>
public class FilmFolders(ILibraryManager libraryManager, IApplicationPaths paths, ILogger<FilmFolders> logger)
{
    // Both made by the bridge.
    private const string FolderName = "Films";
    private const string Marker = "about-this-folder.txt";

    private readonly string _linkFolder = Path.Combine(paths.DataPath, "get_iplayer-films");
    private volatile IReadOnlyDictionary<string, string>? _links;

    /// <summary>Gets each Films folder and the link to it.</summary>
    public IReadOnlyDictionary<string, string> Links => _links ??= Directory.Exists(_linkFolder)
        ? new DirectoryInfo(_linkFolder).EnumerateDirectories()
            .Where(link => link.LinkTarget is not null)
            .ToDictionary(link => link.LinkTarget!, link => link.FullName, StringComparer.Ordinal)
        : new Dictionary<string, string>();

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
    /// Adds new Films folders to the library. Each is only added once, so an administrator
    /// can rename the library, or remove it for good.
    /// </summary>
    public async Task AddNewAsync()
    {
        foreach (var outer in libraryManager.GetVirtualFolders())
        {
            foreach (var location in outer.Locations.Select(l => l.TrimEnd('/')))
            {
                var folder = Path.Combine(location, FolderName);
                if (!Links.ContainsKey(folder) && File.Exists(Path.Combine(folder, Marker)))
                {
                    await AddAsync(folder, outer.LibraryOptions).ConfigureAwait(false);
                }
            }
        }
    }

    private async Task AddAsync(string folder, LibraryOptions outer)
    {
        var link = Path.Combine(_linkFolder, folder.Trim('/').Replace('/', '_'));
        var known = Links.Values.ToHashSet(StringComparer.Ordinal);
        Directory.CreateDirectory(_linkFolder);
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
                    MetadataCountryCode = outer.MetadataCountryCode
                };
                await libraryManager.AddVirtualFolder(FolderName, CollectionTypeOptions.movies, options, true).ConfigureAwait(false);
            }

            logger.LogInformation("Films in {Folder} are now in a library of their own", folder);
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

/// <summary>Keeps the Films folders out of the libraries around them, where they would be listed as a show.</summary>
public class FilmFoldersIgnoreRule(FilmFolders films) : IResolverIgnoreRule
{
    public bool ShouldIgnore(FileSystemMetadata fileInfo, BaseItem? parent) =>
        fileInfo.IsDirectory && films.Links.ContainsKey(fileInfo.FullName);
}
