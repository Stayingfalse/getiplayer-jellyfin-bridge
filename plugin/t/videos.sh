#!/usr/bin/env bash
# Runs the video downloads page's API in a real Jellyfin against a real MeTube, on a
# network without internet access. Needs the same as server.sh.
set -euo pipefail

. "$(dirname "$0")/common.sh"

metube=$id-metube
docker run -d --name "$metube" --network "$id" -e ALLOW_PRIVATE_ADDRESSES=true \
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

docker stop -t 1 "$metube" >/dev/null
check "says when MeTube is down" "$(videos GET)" "can't reach the video downloader"
[[ -z ${KEEP:-} ]] || { docker start "$metube" >/dev/null; docker exec -d "$metube" python3 -m http.server 8000 -d /tmp/site; echo "# $base $clip"; }
