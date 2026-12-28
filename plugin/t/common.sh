# Starts Jellyfin with the built plugin, and the bridge, for the tests here.
jellyfin_image=${JELLYFIN_IMAGE:-lscr.io/linuxserver/jellyfin:12.4ubu2604-ls65}
bridge_image=${BRIDGE_IMAGE:-ghcr.io/thespad/get_iplayer:v3.37-spad91}
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
build=$root/plugin/Jellyfin.Plugin.GetIplayer/bin/Release/net10.0
key=test-key-0123456789abcdef
id=plugin-test-$$
bridge=media_get-iplayer-$$ # Easypanel's names have an underscore too
work=$(mktemp -d)
cleanup() {
    rm -rf "$work"
    [[ -n ${KEEP:-} ]] && return
    docker rm -f -v "$id" "$bridge" "$id-metube" >/dev/null 2>&1 || true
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
