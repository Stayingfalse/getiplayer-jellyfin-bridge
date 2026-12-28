#!/usr/bin/env bash
# Builds the plugin and writes the zip and Jellyfin's manifest.json to plugin/dist.
# Jellyfin installs from there once they are pushed. Pass another download address
# to test locally.
set -euo pipefail

cd "$(dirname "$0")"
project=Jellyfin.Plugin.GetIplayer
version=$(sed -n 's:.*<Version>\(.*\)</Version>.*:\1:p' $project/$project.csproj)
repo=Stayingfalse/getiplayer-jellyfin-bridge
branch=claude/youthful-sagan-s6zne2
url=${1:-https://raw.githubusercontent.com/$repo/$branch/plugin/dist}
zip=get_iplayer_$version.zip

dotnet build -c Release $project
rm -rf dist
mkdir dist
(cd $project/bin/Release/net10.0 && zip -qr "$OLDPWD/dist/$zip" $project.dll notices)
jq -n --arg version "$version" --arg source "$url/$zip" --arg changes "https://github.com/$repo/commits/$branch/plugin" \
    --arg checksum "$(md5sum "dist/$zip" | cut -d' ' -f1)" --arg timestamp "$(date -u +%FT%TZ)" '[{
        guid: "7a4c0a52-6a0e-4f0b-9c55-3f1f6f0c8d21",
        name: "get_iplayer",
        overview: "Browse BBC iPlayer and request downloads",
        description: "Adds a BBC iPlayer channel. Favourite a programme to have get_iplayer download it. Needs the bridge from the same repository, a UK IP address and a TV Licence.",
        owner: "Stayingfalse",
        category: "Channels",
        versions: [{
            version: $version, changelog: $changes, targetAbi: "12.4.0.0",
            sourceUrl: $source, checksum: $checksum, timestamp: $timestamp
        }]
    }]' >dist/manifest.json
ls -l dist
