#!/bin/sh
set -eu

BASE_URL="https://static.palera.in"
VERSIONS="1800 1900 2000"

for ver in $VERSIONS; do
    url="$BASE_URL/bootstrap-$ver.tar.zst"
    out="bootstrap_${ver}.tar.zst"
    tmp="${out}.part"
    echo "Downloading $url"
    curl -fL --retry 3 --output "$tmp" "$url"
    mv "$tmp" "$out"
done

echo "All rootful bootstraps downloaded."
