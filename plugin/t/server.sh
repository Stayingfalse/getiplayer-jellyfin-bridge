#!/usr/bin/env bash
# Runs the built plugin in a real Jellyfin against the real bridge, on a network
# without internet access. Needs Docker, curl, jq and a Release build.
# KEEP=1 leaves the containers running and prints Jellyfin's address.
set -euo pipefail

jellyfin_image=${JELLYFIN_IMAGE:-lscr.io/linuxserver/jellyfin:12.4ubu2604-ls65}
bridge_image=${BRIDGE_IMAGE:-ghcr.io/thespad/get_iplayer:v3.37-spad91}
root=$(cd "$(dirname "$0")/../.." && pwd)
build=$root/plugin/Jellyfin.Plugin.GetIplayer/bin/Release/net10.0
key=test-key-0123456789abcdef
id=plugin-test-$$
bridge=media_get-iplayer-$$ # Easypanel's names have an underscore too
work=$(mktemp -d)
cleanup() {
    rm -rf "$work"
    [[ -n ${KEEP:-} ]] && return
    docker rm -f -v "$id" "$bridge" >/dev/null 2>&1 || true
    docker network rm "$id" >/dev/null 2>&1 || true
}
trap cleanup EXIT

docker network create --internal "$id" >/dev/null

mkdir -p "$work/bridge/custom-services.d" "$work/bridge/opt/jellyfin-bridge" "$work/bridge/config/.get_iplayer"
cp "$root/bridge/custom-services.d/jellyfin-bridge" "$work/bridge/custom-services.d/"
cp "$root/bridge/bridge.pl" "$work/bridge/opt/jellyfin-bridge/"
now=$(date +%s)
{
    echo '#index|type|name|episode|seriesnum|episodenum|pid|channel|available|expires|duration|desc|web|thumbnail|timeadded'
    echo "1|tv|Hey Duggee: Series 3|The Tidy Up Badge|3|4|b0000001|CBeebies|2026-12-20T10:00:00Z|1800000000|420|Tidy|||$now|"
    echo "2|tv|Hey Duggee: Series 3|The Café & Tea Badge|3|5|b0000002|CBeebies|2026-12-21T10:00:00Z|1800000000|420|Tea|||$now|"
    echo "3|tv|Q&A + 100% Live?|Special|||b0000003|BBC One|2026-12-22T10:00:00Z|1800000000|3600|Odd name|||$now|"
    echo "4|tv|Paddington 2|-|||b0000004|BBC One|2026-12-22T10:00:00Z|1800000000|6000|Bear|||$now|"
    for ((i = 0; i < ${SHOWS:-501}; i++)); do
        printf '%d|tv|Show %04d|One|||c%07d|BBC Two|2026-12-22T10:00:00Z|1800000000|1800|Filler|||%d|\n' $((i + 5)) "$i" "$i" "$now"
    done
} >"$work/bridge/config/.get_iplayer/tv.cache"
docker create --name "$bridge" --network "$id" -e BRIDGE_API_KEY=$key "$bridge_image" >/dev/null
tar -C "$work/bridge" --owner=0 --group=0 -cf - . | docker cp - "$bridge:/"

mkdir -p "$work/jellyfin/config/data/plugins/get_iplayer" "$work/jellyfin/data/archive/tv/Old_Show" "$work/jellyfin/data/iplayer/Other_Show"
# Jellyfin ignores a library folder with nothing in it.
cp "$build/notices/failed.mp4" "$work/jellyfin/data/archive/tv/Old_Show/Old_Show-s01e01-Pilot.mp4"
cp "$build/notices/failed.mp4" "$work/jellyfin/data/iplayer/Other_Show/Other_Show-s01e01-Pilot.mp4"
cp -r "$build/Jellyfin.Plugin.GetIplayer.dll" "$build/notices" "$work/jellyfin/config/data/plugins/get_iplayer/"
docker create --name "$id" --network "$id" --memory "${MEMORY:-3g}" "$jellyfin_image" >/dev/null
tar -C "$work/jellyfin" --owner=911 --group=911 -cf - config/data data | docker cp - "$id:/"
docker start "$bridge" "$id" >/dev/null

base=http://$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$id"):8096
token=
api() { # method path [json]
    curl -sS --noproxy '*' --max-time 60 -X "$1" "$base$2" \
        -H "Authorization: MediaBrowser Client=\"test\", Device=\"test\", DeviceId=\"test\", Version=\"1\"${token:+, Token=\"$token\"}" \
        ${3:+-H 'Content-Type: application/json' -d "$3"}
}
bridge_api() { docker exec "$bridge" curl -sS -H "X-Api-Key: $key" "http://localhost:1936/api/v1$1"; }
check() {
    if [[ $2 == *"$3"* ]]; then
        echo "ok - $1"
    else
        echo "NOT OK - $1: expected '$3' in: ${2:0:600}"
        docker logs "$id" 2>&1 | grep -iE 'iplayer|\[ERR\]|exception' | tail -20
        exit 1
    fi
}
eventually() { # description expected command...
    local result
    for ((try = 0; try < ${tries:-40}; try++)); do
        result=$("${@:3}" 2>&1) || true
        [[ $result == *"$2"* ]] && break
        sleep 0.25
    done
    check "$1" "$result" "$2"
}
login() { api POST /Users/AuthenticateByName "{\"Username\":\"$1\",\"Pw\":\"test-password\"}"; }
channel() { api GET "/Channels" | jq -r '.Items[] | select(.Name == "BBC iPlayer") | .Id'; }
items() { api GET "/Channels/$channel/Items?userId=$user${1:+&folderId=$1}"; }
named() { jq -r --arg name "$1" '.Items[] | select(.Name == $name) | .Id'; }
favourite() { api GET "/Items/$1?userId=$user" | jq -r '"favourite=\(.UserData.IsFavorite)"'; }

for _ in {1..120}; do
    [[ $(api GET /Startup/User 2>/dev/null) == '{"Name"'* ]] && break # HTML while it starts
    sleep 0.5
done
api POST /Startup/User '{"Name":"admin","Password":"test-password"}'
api POST /Startup/Complete
auth=$(login admin)
token=$(jq -r .AccessToken <<<"$auth")
user=$(jq -r .User.Id <<<"$auth")
admin=$user admin_token=$token

plugin=7a4c0a52-6a0e-4f0b-9c55-3f1f6f0c8d21
check "plugin loads" "$(api GET /Plugins | jq -c '.[] | select(.Name == "get_iplayer") | .Status')" '"Active"'
check "settings page is served" "$(api GET '/web/ConfigurationPage?name=get_iplayer')" GetIplayerConfigPage
check "channel is hidden until configured" "$(api GET "/Channels?userId=$user" | jq -c '.Items | length')" 0
api POST "/Plugins/$plugin/Configuration" "{\"BridgeUrl\":\"http://$bridge:1936/\",\"ApiKey\":\"$key\",\"LibraryFolder\":\"/data/archive\"}"
api POST /System/Configuration "$(api GET /System/Configuration | jq -c '.LibraryMonitorDelay = 2')"
api POST "/Library/VirtualFolders?name=TV&collectionType=tvshows&paths=/data/archive/tv&paths=/data/iplayer&refreshLibrary=true" '{"LibraryOptions":{}}'

films_folder() { docker exec -u abc "$id" sh -c "mkdir -p $1/Films && echo x >$1/Films/about-this-folder.txt"; }
films_folder /data/iplayer
films_folder /data/archive/tv

# Everything below runs as an ordinary user.
ann=$(api POST /Users/New '{"Name":"ann","Password":"test-password"}' | jq -r .Id)
auth=$(login ann)
token=$(jq -r .AccessToken <<<"$auth")
user=$ann
check "channel appears for an ordinary user" "$(api GET "/Channels?userId=$user")" "BBC iPlayer"
channel=$(channel)

listed() { items '' | jq -c '.TotalRecordCount'; }
start=$SECONDS
for _ in {1..200}; do [[ $(listed) == $((${SHOWS:-501} + 3)) ]] && break; sleep 0.4; done
top=$(items '')
check "lists shows and films together, loaded in the background" "$(jq '.Items | length' <<<"$top")" "$((${SHOWS:-501} + 3))"
echo "# ${SHOWS:-501} shows took $((SECONDS - start))s"
check "a film is a programme, not a folder" "$(jq -c '.Items[] | select(.Name == "Paddington 2") | .IsFolder' <<<"$top")" false
odd=$(named 'Q&A + 100% Live?' <<<"$top")
check "copes with awkward names" "$(items "$odd" | jq -c '[.Items[].Name]')" '["Special"]'
duggee=$(named 'Hey Duggee' <<<"$top")
programmes=$(items "$duggee")
check "lists programmes" "$(jq -c '[.Items[].Name] | sort' <<<"$programmes")" '["S03E04 The Tidy Up Badge","S03E05 The Café & Tea Badge"]'

api POST "/UserFavoriteItems/$duggee?userId=$user" >/dev/null
eventually "an ordinary user can't follow a show" "favourite=false" favourite "$duggee"
eventually "and that is logged" "ann can't follow Hey Duggee" docker logs "$id"
check "so nothing is followed" "$(bridge_api /follows)" '"total":0'
ann_token=$token token=$admin_token
api POST "/UserFavoriteItems/$duggee?userId=$admin" >/dev/null
eventually "an administrator can" '"show":"Hey Duggee"' bridge_api /follows
check "and keeps the favourite" "$(user=$admin favourite "$duggee")" "favourite=true"
api DELETE "/UserFavoriteItems/$duggee?userId=$admin" >/dev/null
eventually "and can stop" '"total":0' bridge_api /follows
token=$ann_token

tidy=$(named 'S03E04 The Tidy Up Badge' <<<"$programmes")

plays() { api POST "/Items/$1/PlaybackInfo?userId=$user" '{}' | jq -r '.MediaSources[0] | "\(.Path) \(.SupportsDirectPlay)"'; }
check "playing a programme explains how to request it" "$(plays "$tidy")" "/not-requested.mp4 true"
check "and the video can be streamed" "$(api GET "/Videos/$tidy/stream?static=true&mediaSourceId=${tidy//-/}" | cmp - "$build/notices/not-requested.mp4" && echo same)" same
api POST "/UserFavoriteItems/$tidy?userId=$user" >/dev/null
eventually "a favourite becomes a request" '"pid":"b0000001"' bridge_api /requests
check "with the user's name" "$(bridge_api /requests)" "{\"id\":\"$ann\",\"name\":\"ann\"}"
check "playing it now says it is on its way" "$(plays "$tidy")" "/on-its-way.mp4 "
# get_iplayer gives up quickly without a network; until then it can't be cancelled.
for _ in {1..100}; do [[ $(bridge_api /requests) == *'"failed"'* ]] && break; sleep 0.3; done
api DELETE "/UserFavoriteItems/$tidy?userId=$user" >/dev/null
eventually "removing the favourite withdraws it" '"total":0' bridge_api /requests

# A download that finishes, stays in the download folder for a while, then is archived.
api POST "/UserFavoriteItems/$tidy?userId=$user" >/dev/null
eventually "a request can be made again" '"pid":"b0000001"' bridge_api /requests
file=Hey_Duggee/Hey_Duggee-s03e04-The_Tidy_Up_Badge.mp4
finish() { docker exec -u abc "$bridge" sh -c "echo '$1|Hey Duggee: Series 3|$2|tv|$now|hd|/downloads/$3|original|420|Tidy|CBeebies||||||$4|3|' >>/config/.get_iplayer/download_history"; }
put() { docker exec -u abc "$id" sh -c "mkdir -p '${1%/*}' && cp /config/data/plugins/get_iplayer/notices/downloaded.mp4 '$1'"; }
finish b0000001 'The Tidy Up Badge' "$file" 4
check "nothing changes before the file is there" "$(bridge_api /requests) $(favourite "$tidy")" "\"path\":\"${file/\//\\/}\""
put "/data/iplayer/$file"
in_library() { api GET "/Items?userId=$user&recursive=true&includeItemTypes=Episode&fields=Path" | jq -c '.Items[] | [.Id, .Path, .UserData.IsFavorite]'; }
tries=240 eventually "the download is added to the library with the favourite" "\"/data/iplayer/$file\",true]" in_library
eventually "the favourite leaves the channel" "favourite=false" favourite "$tidy"
eventually "playing it in the channel points to the library" "/downloaded.mp4" plays "$tidy"
check "the request stays open until it is archived" "$(bridge_api /requests)" '"total":1'
docker exec -u abc "$id" mkdir -p "/data/archive/tv/${file%/*}"
docker exec -u abc "$id" mv "/data/iplayer/$file" "/data/archive/tv/$file"
tries=240 eventually "the archived copy gets the favourite" "\"/data/archive/tv/$file\",true]" in_library
eventually "and the request is closed" '"total":0' bridge_api /requests

# Films have a library of their own, on folders inside the TV library's.
libraries() { token=$admin_token api GET /Library/VirtualFolders | jq -c '.[] | [.Name, .CollectionType, (.Locations | length)]'; }
eventually "films get a library, with the archive in it" '["Films","movies",2]' libraries
film=$(named 'Paddington 2' <<<"$top")
file='Films/Paddington 2/Paddington 2 b0000004.mp4'
api POST "/UserFavoriteItems/$film?userId=$user" >/dev/null
eventually "a film can be requested" '"pid":"b0000004"' bridge_api /requests
finish b0000004 'x' "$file" ''
put "/data/iplayer/$file"
links=/config/data/data/get_iplayer-films
films() { api GET "/Items?userId=$user&recursive=true&includeItemTypes=Movie&fields=Path" | jq -c '.Items[] | [.Name, .Path, .UserData.IsFavorite]'; }
tries=700 eventually "it is a film in the library, with the favourite, though online lookups fail" "[\"Paddington 2\",\"$links/data_iplayer_$file\",true]" films
docker exec -u abc "$id" sh -c "mkdir -p '/data/archive/tv/${file%/*}' && mv '/data/iplayer/$file' '/data/archive/tv/$file'"
tries=700 eventually "and so is the archived copy" "[\"Paddington 2\",\"$links/data_archive_tv_$file\",true]" films
token=$admin_token
api POST /Library/Refresh
sleep 8
shows=$(api GET "/Items?recursive=true&includeItemTypes=Series,Episode&fields=Path" | jq -c '[.Items[] | [.Name, .Path]]')
check "the TV library still has its shows" "$shows" "Old_Show"
check "but not the films" "$(grep -c Films <<<"$shows" || true)" 0
token=$ann_token

# Removing the favourite before it is archived.
tea=$(named 'S03E05 The Café & Tea Badge' <<<"$programmes")
api POST "/UserFavoriteItems/$tea?userId=$user" >/dev/null
eventually "another request" '"pid":"b0000002"' bridge_api /requests
file=Hey_Duggee/Hey_Duggee-s03e05-The_Cafe_Tea_Badge.mp4
finish b0000002 'The Café & Tea Badge' "$file" 5
put "/data/iplayer/$file"
tries=240 eventually "is ready too" "\"/data/iplayer/$file\",true]" in_library
copy=$(in_library | jq -r --arg path "/data/iplayer/$file" 'select(.[1] == $path)[0]')
api DELETE "/UserFavoriteItems/$copy?userId=$user" >/dev/null
tries=160 eventually "removing the library's favourite closes the request" '"total":0' bridge_api /requests
check "and it stays removed" "$(favourite "$copy")" "favourite=false"

# A programme that has left the listings.
docker exec "$bridge" sed -i '/b0000001/d' /config/.get_iplayer/tv.cache
docker restart -t 1 "$id" >/dev/null # Forgets which notice to play.
for _ in {1..120}; do [[ $(api GET "/Channels?userId=$user" 2>/dev/null) == *"BBC iPlayer"* ]] && break; sleep 0.5; done
eventually "a download that has left iPlayer still points to the library" "/downloaded.mp4" plays "$tidy"

docker stop -t 1 "$bridge" >/dev/null
api POST "/UserFavoriteItems/$tea?userId=$user" >/dev/null
eventually "a request that fails clears the favourite" "favourite=false" favourite "$tea"
eventually "and is logged" "Could not pass on ann's change" docker logs "$id"
check "playing without the bridge says so" "$(plays "$tea")" "/unavailable.mp4"

[[ -n ${KEEP:-} ]] && echo "# $base network=$id"
exit 0
