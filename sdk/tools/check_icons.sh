#!/bin/sh
# Checks the icon tool and the examples' icons: every examples/*/icon.pbm
# must be what the firmware reads (P4, 48x48), and icon.py must make one.
set -e
cd "$(dirname "$0")"
./icon.py --check ../examples/*/icon.pbm >/dev/null || { ./icon.py --check ../examples/*/icon.pbm; exit 1; }
if command -v ffmpeg >/dev/null 2>&1; then
  T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
  ffmpeg -v error -f lavfi -i "color=white:s=120x80,drawbox=x=20:y=10:w=80:h=60:color=black:t=8" \
         -frames:v 1 -y "$T/a.png"
  ./icon.py "$T/a.png" "$T/icon.pbm" --preview "$T/p.png" >/dev/null
  ./icon.py --check "$T/icon.pbm" >/dev/null
  n=$(wc -c < "$T/icon.pbm" | tr -d ' ')
  [ "$n" = "297" ] || { echo "icons: $n bytes instead of 297"; exit 1; }
fi
echo "icons: $(ls ../examples/*/icon.pbm | wc -l | tr -d ' ') example icons ok, icon.py ok"
