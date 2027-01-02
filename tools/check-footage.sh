#!/bin/bash
# Decodes every clip of an event or session folder and measures gaps inside and between files. Needs ffmpeg.
#   ./tools/check-footage.sh "/Volumes/SSD/DenCam/2026-12-28 19.30 Perth DJ Hub"
set -euo pipefail
if [ -d "${1:-}/Original files" ]; then
  bad=0
  for set in "$1/Original files"/*/; do [ -d "$set/cameras" ] && { echo "$(basename "$set")"; "$0" "${set%/}" || bad=1; }; done
  exit $bad
fi
[ -d "${1:-}/cameras" ] || { sed -n '2,3p' "$0" | sed 's/^# *//'; exit 2; }
command -v ffprobe > /dev/null || { echo "Install ffmpeg first" >&2; exit 2; }
bad=0
for camera in "$1"/cameras/*/; do
  frames=0 seconds=0 slow=0 errors=0 count=0 gaps=0
  for f in "$camera"*.mp4; do
    [ -e "$f" ] || continue
    count=$((count + 1))
    [ -z "$(ffmpeg -v error -i "$f" -fps_mode passthrough -enc_time_base demux -f null - 2>&1 < /dev/null | head -1)" ] || { errors=$((errors + 1)); echo "  does not decode cleanly: $f"; }
    # Frame spacing above 1.5 times the median counts as missing frames.
    read -r n s m < <(ffprobe -v error -select_streams v:0 -show_entries packet=pts_time -of csv=p=0 "$f" | tr -d , | sort -n |
      awk 'NR>1{d[NR-1]=$1-p; o[NR-1]=$1-p} {p=$1} NR==1{a=$1} END{n=NR; k=asort_(o,n-1); for(i=1;i<n;i++) if(d[i]>1.5*k) miss+=int(d[i]/k+0.5)-1; printf "%d %.3f %d\n", n, p-a+k, miss+0}
           function asort_(v,c, i,j,t,g){ for(g=int(c/2);g>0;g=int(g/2)) for(i=g+1;i<=c;i++){t=v[i]; for(j=i;j>g&&v[j-g]>t;j-=g) v[j]=v[j-g]; v[j]=t} return v[int((c+1)/2)] }')
    frames=$((frames + n)) slow=$((slow + m)) seconds=$(awk "BEGIN{print $seconds + $s}")
  done
  [ -f "$camera/camera-manifest.json" ] && gaps=$(grep -oE '"gapBeforeUs": *-?[0-9]+' "$camera/camera-manifest.json" | grep -oE '[-0-9]+$' | awk '$1>20000{n++} END{print n+0}')
  printf '%-32s %3d files  %8.1f s  %7d frames  missing inside files: %d  gaps between files: %d  damaged: %d\n' "$(basename "$camera")" "$count" "$seconds" "$frames" "$slow" "$gaps" "$errors"
  [ "$slow" -gt $((frames / 1000)) ] || [ "$errors" -gt 0 ] || [ "$gaps" -gt 0 ] || [ "$count" -eq 0 ] && bad=1
done
[ "$bad" = 0 ] && echo PASS || { echo "Look at the lines above before you trust this camera"; exit 1; }
