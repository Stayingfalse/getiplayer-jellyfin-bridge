#!/usr/bin/env bash
# Runs the video downloads page's API in a real Jellyfin against a real MeTube, on a
# network without internet access. Needs the same as server.sh.
set -euo pipefail

. "$(dirname "$0")/common.sh"

metube=$id-metube
docker run -d --name "$metube" --network "$id" -e ALLOW_PRIVATE_ADDRESSES=true \
    --tmpfs /state -e STATE_DIR=/state/metube -e TEMP_DIR=/state/temp -e PUID=911 -e PGID=911 \
    -e 'YTDL_OPTIONS={"updatetime": false, "postprocessors": [{"key": "FFmpegVideoRemuxer", "preferedformat": "mp4>mp4/m4a>m4a/mkv"}, {"key": "FFmpegMetadata"}]}' \
    -e 'OUTPUT_TEMPLATE=%(title).120B [%(id)s].%(ext)s' "${METUBE_IMAGE:-ghcr.io/alexta69/metube:2026.12.25}" >/dev/null
docker exec "$metube" mkdir /tmp/site
docker cp "$build/notices/failed.mp4" "$metube:/tmp/site/clip.mp4"
docker exec -d "$metube" python3 -m http.server 8000 -d /tmp/site
clip=http://$metube:8000/clip.mp4

videos() { api "$1" "/GetIplayer/Videos${2:-}" "${3:-}"; }
code() { # token method [json]
    curl -sS --noproxy '*' -o /dev/null -w '%{http_code}' -X "$2" "$base/GetIplayer/Videos" \
        ${1:+-H "Authorization: MediaBrowser Token=\"$1\""} ${3:+-H 'Content-Type: application/json' -d "$3"}
}
ask() { jq -nc --arg url "$1" --arg quality "${2:-best}" --argjson limit "${3:-10}" '{Url: $url, Quality: $quality, Limit: $limit}'; }

check "page is served" "$(api GET '/web/ConfigurationPage?name=get_iplayer_videos')" GetIplayerVideosPage
check "page is in the dashboard's menu" "$(api GET '/web/ConfigurationPages?enableInMainMenu=true')" '"DisplayName":"Video downloads"'
check "but the Settings button opens the settings, as the first page there" \
    "$(api GET '/web/ConfigurationPages?enableInMainMenu=true' | jq -c '[.[].Name]')" '["get_iplayer","get_iplayer_videos"]'
check "says when it isn't set up" "$(videos GET)" "Set the video downloader's address"
settings() { api POST "/Plugins/$plugin/Configuration" "{\"VideosUrl\":\"$1\"}"; }
settings "http://$metube:8081/"
eventually "list starts empty" '{"Queue":[],"Pending":[],"Done":[]}' videos GET

api POST /Users/New '{"Name":"ann","Password":"test-password"}' >/dev/null
ann=$(login ann | jq -r .AccessToken)
check "nobody else can list" "$(code '' GET)" 401
check "nor can an ordinary user" "$(code "$ann" GET)" 403
check "or add" "$(code "$ann" POST "$(ask "$clip")")" 403
check "or remove" "$(code "$ann" DELETE)" 403

check "refuses other kinds of address" "$(videos POST '' "$(ask file:///etc/passwd)")" 'starting with https://'
check "refuses an unknown quality" "$(videos POST '' "$(ask "$clip" 9000)")" 'is not valid'
check "refuses no limit" "$(videos POST '' "$(ask "$clip" best 0)")" 'is not valid'
check "adds a video" "$(code "$token" POST "$(ask "$clip")")" 204
check "nothing was refused quietly" "$(videos GET)" clip
finished() { videos GET | jq -c '.Done[] | [.Url, .Status, .Size > 0]'; }
eventually "downloads it" "[\"$clip\",\"finished\",true]" finished
file() { docker exec "$metube" sh -c 'ls /downloads'; }
check "to MeTube's folder" "$(file)" 'clip [clip].mp4'

check "passes on why a video can't be added" "$(videos POST '' "$(ask "http://$metube:8000/missing.mp4")")" '"detail":"Unable to download webpage: HTTP Error 404: File not found"'
videos DELETE "?done=true&url=$(jq -rn --arg url "$clip" '$url | @uri')"
check "removes it from the list" "$(finished | grep -c clip.mp4 || true)" 0
check "but keeps the file" "$(file)" 'clip [clip].mp4'


# The videos' library. Files are copied over as MeTube has them, because here it can't share Jellyfin's folder.
docker exec "$metube" sh -c 'ffmpeg -v error -i /tmp/site/clip.mp4 -t 1 -c:v libvpx -c:a libvorbis /tmp/site/other.webm'
videos POST '' "$(ask "http://$metube:8000/other.webm")"
eventually "other formats become mkv, which the mover knows" 'other [other].mkv' file
check "MeTube keeps nothing else there" "$(docker exec "$metube" ls -A /downloads | sort | tr '\n' '|')" 'clip [clip].mp4|other [other].mkv|'
api POST "/Plugins/$plugin/Configuration" "{\"BridgeUrl\":\"http://$bridge:1936/\",\"ApiKey\":\"$key\",\"LibraryFolder\":\"/data/archive/tv\",\"VideosUrl\":\"http://$metube:8081\"}"
api POST /System/Configuration "$(api GET /System/Configuration | jq -c '.LibraryMonitorDelay = 2')"
api POST "/Library/VirtualFolders?name=TV&collectionType=tvshows&paths=/data/archive/tv&paths=/data/iplayer&refreshLibrary=true" '{"LibraryOptions":{}}'
jf() { docker exec -u abc "$id" sh -c "$1"; }
jf 'mkdir /data/iplayer/Videos && echo x >/data/iplayer/Videos/about-this-folder.txt'
docker cp -q "$metube:/downloads/clip [clip].mp4" "$work/clip.mp4"
docker cp -q "$work/clip.mp4" "$id:/data/iplayer/Videos/A Clip [abc1].mp4"
libraries() { api GET /Library/VirtualFolders | jq -c '.[] | [.Name, .CollectionType, (.Locations | length)]'; }
library() { api GET "/Items?userId=$user&recursive=true&mediaTypes=Video&fields=Path" | jq -c '.Items[] | [.Name, .Path]'; }
links=/config/data/data/get_iplayer-videos
tries=200 eventually "videos get a library" '["Videos","homevideos",1]' libraries
tries=200 eventually "with the video, under its title" "[\"clip\",\"$links/data_iplayer_Videos/A Clip [abc1].mp4\"]" library
jf 'mkdir /data/iplayer/Videos/List && cp "/data/iplayer/Videos/A Clip [abc1].mp4" "/data/iplayer/Videos/List/Second [abc2].mp4"'
tries=700 eventually "a new one appears, in its playlist's folder" "\"$links/data_iplayer_Videos/List/Second [abc2].mp4\"" library
jf 'mkdir /data/archive/tv/Videos && cp /data/iplayer/Videos/about* /data/archive/tv/Videos/ && mv "/data/iplayer/Videos/A Clip [abc1].mp4" /data/archive/tv/Videos/'
tries=200 eventually "the archive joins the library" '["Videos","homevideos",2]' libraries
tries=200 eventually "with the video that moved there" "[\"clip\",\"$links/data_archive_tv_Videos/A Clip [abc1].mp4\"]" library
jf 'mkdir /data/archive/tv/Videos/List && mv "/data/iplayer/Videos/List/Second [abc2].mp4" /data/archive/tv/Videos/List/'
tries=700 eventually "and later ones" "\"$links/data_archive_tv_Videos/List/Second [abc2].mp4\"" library
listed() { library | grep -c 'Videos/' || true; }
tries=700 eventually "without the copies they were moved from" 2 listed
jf 'mv /data/archive/tv/Videos /data/archive/tv/away && mkdir /data/archive/tv/Videos'
sleep 130
check "storage being away for a while doesn't lose any" "$(listed)" 2
jf 'rmdir /data/archive/tv/Videos && mv /data/archive/tv/away /data/archive/tv/Videos'
api POST /Library/Refresh
sleep 8
check "each is listed once" "$(library | grep -c 'Videos/')" 2
check "and not as a show" "$(api GET '/Items?recursive=true&includeItemTypes=Series,Episode&fields=Path' | jq -c '[.Items[].Path]' | grep -c Videos || true)" 0

docker stop -t 1 "$metube" >/dev/null
check "says when MeTube is down" "$(videos GET)" "can't reach the video downloader"
[[ -z ${KEEP:-} ]] || { docker start "$metube" >/dev/null; docker exec -d "$metube" python3 -m http.server 8000 -d /tmp/site; echo "# $base $clip"; }
