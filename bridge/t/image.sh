#!/usr/bin/env bash
# Runs the bridge in the real get_iplayer image, installed as the README says,
# with a made-up index and no network. Needs Docker.
set -euo pipefail

image=${1:-ghcr.io/thespad/get_iplayer:v3.37-spad91}
bridge=$(cd "$(dirname "$0")/.." && pwd)
name=bridge-image-test-$$
trap 'docker rm -f "$name" >/dev/null 2>&1' EXIT

docker create --name "$name" --network none "$image" >/dev/null
# Copied rather than mounted, so the files are owned by root as the image requires.
work=$(mktemp -d)
mkdir -p "$work/custom-services.d" "$work/opt/jellyfin-bridge" "$work/config/.get_iplayer"
cp "$bridge/custom-services.d/jellyfin-bridge" "$work/custom-services.d/"
cp "$bridge/bridge.pl" "$work/opt/jellyfin-bridge/"
{
    echo '#index|type|name|episode|seriesnum|episodenum|pid|channel|available|expires|duration|desc|web|thumbnail|timeadded'
    echo "1|tv|Hey Duggee: Series 3|The Tidy Up Badge|3|4|b0000001|CBeebies|2026-12-20T10:00:00Z|1800000000|420|Tidy|||$(date +%s)|"
} >"$work/config/.get_iplayer/tv.cache"
tar -C "$work" --owner=0 --group=0 -cf - . | docker cp - "$name:/"
rm -rf "$work"
docker start "$name" >/dev/null

api() {
    docker exec "$name" bash -c '
        key=$(cat /config/jellyfin-bridge/api_key)
        curl -sS --max-time 10 -H "X-Api-Key: $key" -X "$1" ${3:+--json "$3"} "http://localhost:1936/api/v1$2"' _ "$@"
}
check() {
    if [[ $2 == *"$3"* ]]; then echo "ok - $1"; else echo "NOT OK - $1: $2"; docker logs "$name" | tail -20; exit 1; fi
}
user='"user":{"id":"ann1","name":"Ann"}'

for _ in {1..40}; do
    docker exec "$name" curl -sf http://localhost:1936/api/v1/health >/dev/null 2>&1 && break
    sleep 0.5
done
check "service starts" "$(docker exec "$name" curl -s http://localhost:1936/api/v1/health)" '"ok":true'
check "runs unprivileged with a private key" "$(docker exec "$name" stat -c '%a %U' /config/jellyfin-bridge/api_key)" "600 abc"
check "reads the index" "$(api GET /programmes)" '"show":"Hey Duggee"'
check "saves a follow" "$(api POST /follows "{\"pid\":\"b0000001\",$user}")" '"id":"JF_Hey_Duggee_'
check "get_iplayer matches the follow" \
    "$(docker exec -u abc "$name" bash -c 'cd /config/.get_iplayer/pvr && /app/get_iplayer/get_iplayer --pvr-single JF_* --test --expiry 99999999' 2>&1)" \
    "1 matching programmes"
# Opened before the download starts, and left idle.
docker exec -d "$name" bash -c '
    exec 3<>/dev/tcp/localhost/1936
    printf "GET /api/v1/health HTTP/1.1\r\nHost: x\r\n\r\n" >&3
    timeout 12 cat <&3 >/dev/null && touch /tmp/closed'
sleep 0.5
check "queues a request" "$(api POST /requests "{\"pid\":\"b0000001\",$user}")" '"status":"'
check "starts it" "$(sleep 1; api GET /status)" '"downloading":"b0000001"'
sleep 8
check "drops idle connections during a download" \
    "$(api GET /status) $(docker exec "$name" ls /tmp)" '"downloading":"b0000001"'
check "and clients can tell" "$(docker exec "$name" ls /tmp)" closed
for _ in {1..90}; do
    result=$(api GET /requests/b0000001)
    [[ $result == *'"status":"failed"'* ]] && break
    sleep 0.5
done
check "reports failure without a network" "$result" "No programmes are available"
check "stays queued for the hourly run" "$(docker exec "$name" ls /config/.get_iplayer/pvr)" ONCE_b0000001
