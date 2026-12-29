#!/bin/bash
# Installs Studio from its disk image into a temporary folder, starts it and checks that it listens for phones with TLS.
set -euo pipefail
dmg=$1 arch=$2 dir=$(mktemp -d)
hdiutil attach -quiet -nobrowse -mountpoint "$dir/mnt" "$dmg"
ditto "$dir/mnt/DenCam Studio.app" "$dir/DenCam Studio.app"
hdiutil detach -quiet "$dir/mnt"
test "$(uname -m)" = "$arch"
"$dir/DenCam Studio.app/Contents/MacOS/DenCam Studio" > "$dir/log" 2>&1 &
app=$!
trap 'kill $app 2>/dev/null || true' EXIT
for _ in $(seq 30); do
  kill -0 $app || { cat "$dir/log"; echo "Studio ended by itself"; exit 1; }
  if openssl s_client -connect 127.0.0.1:47800 < /dev/null 2> /dev/null | grep -q "BEGIN CERTIFICATE"; then
    sleep 5; kill -0 $app; echo "ok: Studio runs on $(sw_vers -productVersion) $arch and answers phones"; exit 0
  fi
  sleep 1
done
cat "$dir/log"; echo "Studio never answered on port 47800"; exit 1
