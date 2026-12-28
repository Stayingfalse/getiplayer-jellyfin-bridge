# getiplayer-jellyfin-bridge

Lets Jellyfin users find BBC programmes and have get_iplayer download them.

| Part | Status |
| --- | --- |
| `bridge/`: JSON API that runs beside get_iplayer | Working |
| `plugin/`: Jellyfin 12.4 plugin (.NET 10) | Trial: browse, request and follow |

You need a UK IP address and a TV Licence to download from BBC iPlayer.

## How it fits together

The Jellyfin plugin calls the bridge, and the bridge drives get_iplayer through
its command line. get_iplayer's own queue and history remain the source of truth, so
its web UI keeps working. The bridge adds who asked for what.

- A request starts within about 10 seconds, unless get_iplayer is already busy.
- If a download fails, get_iplayer's hourly run retries it.
- Followed shows are picked up by the hourly run, starting with every matching
  episode in the index that hasn't been downloaded yet.
- get_iplayer does one run at a time. An hourly run that comes round during a bridge
  download is skipped until the next hour.
- Films are saved in `Films/<title>/` inside the output folder. The BBC's programme page
  says what is a film. If it can't be reached, or a film came from get_iplayer's own web
  page, the bridge moves the film there about five minutes after it has downloaded.
- A programme already in get_iplayer's history counts as completed, even if its file
  has since been deleted. The bridge won't download it again.

## Installing the bridge

It needs the [thespad/get_iplayer](https://github.com/thespad/docker-get_iplayer) image,
which already contains everything it uses. Mount two files, owned by root:

| File | Mount path |
| --- | --- |
| `bridge/bridge.pl` | `/opt/jellyfin-bridge/bridge.pl` |
| `bridge/custom-services.d/jellyfin-bridge` | `/custom-services.d/jellyfin-bridge` |

Restart the container. The bridge listens on port 1936. Keep that port on the private
container network; Jellyfin is the only thing that needs it.

The API key is generated on first start in `/config/jellyfin-bridge/api_key`.

| Variable | Default | Purpose |
| --- | --- | --- |
| `BRIDGE_API_KEY` | generated | Use your own key, at least 16 characters |
| `BRIDGE_PORT` | `1936` | Port to listen on |
| `BRIDGE_DOWNLOADS` | `/downloads` | get_iplayer's output folder; paths are reported relative to it |
| `BRIDGE_LOG_LEVEL` | `info` | `debug`, `info`, `warn`, `error` or `fatal` |

## The Jellyfin plugin

It adds a "BBC iPlayer" channel that lists every show, with its programmes inside, next to
films and other one-offs. Any user who can see it can add a programme to their favourites
to request it. Removing the favourite
withdraws the request, unless the download has already started.

- If the bridge can't take a request, the favourite is cleared and the reason is logged.
- A download that fails later keeps its favourite, because get_iplayer retries it.
- When a requested download finishes, the plugin adds it to the library, makes it a
  favourite for everyone who asked, and clears the favourite in the channel. If it is moved
  to the final folder later, the favourite follows it there.
  Shows downloaded by following aren't made favourites.
- Films get a library of their own, called Films. The plugin sets it up when it sees the
  bridge's `Films` folder in a library, and adds the one in the final folder when that
  appears. Its paths are links in Jellyfin's data folder, because Jellyfin doesn't allow a
  library folder inside another one. You can rename the library. If you delete it, it stays
  deleted; delete `data/get_iplayer-films` in Jellyfin's config folder to get it back.
- Playing a programme in the channel shows a short video saying where its download has got
  to and what to do. Watch the programme itself in your library once downloaded.
  `plugin/notices.js` makes the videos.
- Administrators can favourite a show to follow it. That downloads every episode on
  iPlayer now, as well as new ones. For anyone else the favourite clears itself.
- Listings refresh every three hours or so, in the background. The first time takes a
  minute or more, and the list fills up as it goes.
- An empty list usually means Jellyfin can't reach the bridge or the key is wrong. The
  "Refresh BBC iPlayer listings" task in Jellyfin's dashboard shows the error.

To install it, open Plugins in Jellyfin's dashboard and add this repository:

```
https://raw.githubusercontent.com/Stayingfalse/getiplayer-jellyfin-bridge/main/plugin/dist/manifest.json
```

Install get_iplayer from the catalogue and restart Jellyfin. Then enter the bridge's
address and API key in the plugin's settings. The channel stays hidden until both are set.
get_iplayer's output folder must be part of a Jellyfin library. If something moves downloads
elsewhere later, add that folder to a library too and enter it as the final folder, as
Jellyfin sees it, such as `/data/archive/tv`. The folders inside must keep the same names.

To publish a new version, raise `<Version>` in the project file, run `plugin/package.sh`
(needs the .NET 10 SDK, jq and zip), then commit and push `plugin/dist`. Jellyfin offers it
as an update straight away. The address includes the branch name, which is also set in
`package.sh`.

### Videos from other sites

Administrators can also download videos by pasting a link, on the "Video downloads" page in
the dashboard's menu. [MeTube](https://github.com/alexta69/metube) does the downloading. Run it
where only Jellyfin can reach it, because it has no login, and enter its address in the
plugin's settings. These environment variables matter:

```
YTDL_OPTIONS={"updatetime": false, "impersonate": "chrome", "postprocessors": [{"key": "FFmpegVideoRemuxer", "preferedformat": "mp4>mp4/m4a>m4a/mkv"}, {"key": "FFmpegMetadata"}]}
OUTPUT_TEMPLATE=%(title).120B [%(id)s].%(ext)s
STATE_DIR=/state/metube
TEMP_DIR=/state/temp
```

`YTDL_OPTIONS` gives files the date they were downloaded, gets Dailymotion's higher qualities,
turns anything that isn't MP4 or M4A into MKV, and puts the title in
the file, where Jellyfin reads it. `OUTPUT_TEMPLATE` stops a video being
skipped because another has the same title. The two folders keep MeTube's working files away
from the videos, so they need a volume at `/state`.

To see the videos in Jellyfin, have MeTube save them to a folder called `Videos`, inside a
folder that a library already has, and put a file called `about-this-folder.txt` in it. It
gets a library of its own in the same way as films, and so does a `Videos` folder in the
final folder. Its links are in `data/get_iplayer-videos`. A video that is moved to the final
folder counts as a new one, so it loses its watched mark and favourite.

## API

Send the key as `X-Api-Key`. Everything is under `/api/v1`. Lists take `limit` (up to
500) and `offset`, and errors look like `{"error": "..."}`.

| Call | Purpose |
| --- | --- |
| `GET /health` | Is it up? No key needed |
| `GET /status` | Index size and age, current download |
| `GET /channels` | Channels with programme counts |
| `GET /shows` | Shows, with `q`, `channel` and `type` (`tv` or `radio`) |
| `GET /programmes`, `GET /programmes/{pid}` | Episodes, with the same filters plus `show` |
| `GET /requests`, `GET /requests/{pid}` | Requests and their progress; filter with `user` |
| `POST /requests` | `{"pid": "...", "user": {"id": "...", "name": "..."}}`. Repeat it to retry a failure |
| `DELETE /requests/{pid}?user={id}` | Withdraw; cancelled once nobody wants it |
| `GET /follows`, `POST /follows` | Follow the show a `pid` belongs to; same body as requests |
| `DELETE /follows/{id}?user={id}` | Stop following |
| `GET /history?since={epoch}` | Finished downloads |

A request is `queued`, `downloading`, `completed`, `failed` or `removed` (taken out of
the queue somewhere else). The bridge trusts the `user` it is given, so the caller must
be the one to authenticate people.

## Tests

```shell
prove bridge/t          # needs Mojolicious
bridge/t/image.sh       # needs Docker; runs in the real image without a network
plugin/t/server.sh      # needs Docker, jq and a Release build; real Jellyfin and bridge
plugin/t/videos.sh      # the same, with a real MeTube
```
