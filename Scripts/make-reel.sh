#!/bin/sh
# Renders the README's video with the demo app, offscreen, and encodes it as a looping MP4 and an animated WebP.
# Usage: Scripts/make-reel.sh <output directory>. Needs Xcode, xcodegen, ffmpeg and Python with Pillow.
set -eu
out=${1:?usage: $0 <output directory>}
mkdir -p "$out"
out=$(cd "$out" && pwd)
cd "$(dirname "$0")/../Demo"
fps=60
fade=0.6 # Reel.fade

xcodegen generate --quiet
xcodebuild build -quiet -project DEChart.xcodeproj -scheme DEChart -configuration Release \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath "$out/build" CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM=
"$out/build/Build/Products/Release/DEChart.app/Contents/MacOS/DEChart" --replay --render-reel "$out/frames"

# Blend the end into the start, then start after that blend: the loop has no seam.
count=$(ls "$out/frames" | wc -l)
length=$(echo "$count / $fps" | bc -l)
loop="[0]split[a][b];[a]trim=start=$fade,setpts=PTS-STARTPTS[body];[b]trim=end=$fade,setpts=PTS-STARTPTS[head];\
[body][head]xfade=transition=fade:duration=$fade:offset=$(echo "$length - 2 * $fade" | bc -l)"
ffmpeg -v error -y -framerate $fps -i "$out/frames/frame_%05d.png" -filter_complex "$loop,format=yuv420p" \
    -c:v libx264 -preset slow -crf 18 -color_primaries bt709 -color_trc bt709 -colorspace bt709 -movflags +faststart "$out/reel.mp4"

mkdir -p "$out/small"
ffmpeg -v error -y -i "$out/reel.mp4" -vf "fps=${WEBP_FPS:-15},scale=${WEBP_WIDTH:-880}:-1:flags=lanczos" "$out/small/%05d.png"
python3 - "$out" "${WEBP_FPS:-15}" "${WEBP_QUALITY:-40}" <<'PY'
import sys
from pathlib import Path
from PIL import Image
out, fps, quality = Path(sys.argv[1]), float(sys.argv[2]), int(sys.argv[3])
frames = [Image.open(p).convert("RGB") for p in sorted((out / "small").glob("*.png"))]
frames[0].save(out / "reel.webp", save_all=True, append_images=frames[1:], duration=round(1000 / fps), loop=0, quality=quality, method=4)
PY
ls -l "$out/reel.mp4" "$out/reel.webp"
