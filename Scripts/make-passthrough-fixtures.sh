#!/usr/bin/env bash
# The clips IEC61937PackerTests packs, committed under Tests/AetherEngineTests/PassthroughClips/, and
# what FFmpeg's own `spdif` muxer makes of each, kept as its SHA-256 and size (spdif.sha256) rather
# than the bytes. Half a second of a synthetic 5.1 tone per format, so they are small, reproducible
# and copyright-clean. The engine's FFmpeg has no `spdif` muxer; Homebrew's does. Run again only when
# a clip changes; the tests fail, never skip, without them.
#
#   passthrough-ac3.mka      AC-3 5.1 (FFmpeg packs it at the 48 kHz period; ours is that burst
#                            followed by zeros to four times the period)
#   passthrough-eac3.mka     E-AC-3 5.1, the standard burst
#   passthrough-dts.mka      DTS core 5.1, type IV at 192 kHz (-dtshd_rate 192000)
#   passthrough-dtshd.mka    the same core with a 2,000-byte DTS-HD extension substream after each
#                            frame (a header and zeros: synthetic, FFmpeg can't encode DTS-HD), so
#                            each burst carries the whole HD frame; packed at -dtshd_rate 192000
#                            (two channels) and 768000 (eight: passthrough-dtshd@768000)
#   passthrough-truehd.mka   TrueHD 5.1, MAT at the standard spacing
#
# Usage: ./Scripts/make-passthrough-fixtures.sh   (needs ffmpeg and python3: brew install ffmpeg)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CLIPS="$ROOT/Tests/AetherEngineTests/PassthroughClips"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$CLIPS"
ff() { ffmpeg -hide_banner -loglevel fatal -y "$@"; }
TONE="aevalsrc=0.25*sin(2*PI*440*t)|0.25*sin(2*PI*554*t)|0.25*sin(2*PI*659*t)|0.25*sin(2*PI*60*t)|0.25*sin(2*PI*880*t)|0.25*sin(2*PI*1109*t):s=48000:c=5.1:d=0.5"
ff -f lavfi -i "$TONE" -c:a ac3 -b:a 448k "$CLIPS/passthrough-ac3.mka"
ff -f lavfi -i "$TONE" -c:a eac3 -b:a 640k "$CLIPS/passthrough-eac3.mka"
ff -f lavfi -i "$TONE" -c:a dca -strict -2 -b:a 1509k "$CLIPS/passthrough-dts.mka"
ff -f lavfi -i "$TONE" -c:a truehd -strict -2 "$CLIPS/passthrough-truehd.mka"
# DTS-HD: each core frame followed by an extension substream (sync 64 58 20 25, an 8-bit header size
# of 16 and a 16-bit frame size), the rest zeros.
ff -i "$CLIPS/passthrough-dts.mka" -c:a copy -f dts "$WORK/core.dts"
python3 - "$WORK/core.dts" "$WORK/hd.dts" <<'PY'
import sys
core = open(sys.argv[1], 'rb').read()
out, i, ext = bytearray(), 0, 2000
# 35 bits (user 8, index 2, size type 1, header size - 1 in 8, frame size - 1 in 16), padded to 40.
header = ((15 << 16 | (ext - 1)) << 5).to_bytes(5, 'big')
while i + 8 <= len(core):
    assert core[i:i + 4] == b'\x7f\xfe\x80\x01'
    size = ((core[i + 5] << 16 | core[i + 6] << 8 | core[i + 7]) >> 4 & 0x3FFF) + 1
    out += core[i:i + size] + (b'\x64\x58\x20\x25' + header).ljust(ext, b'\0')
    i += size
open(sys.argv[2], 'wb').write(out)
PY
ff -i "$WORK/hd.dts" -c:a copy "$CLIPS/passthrough-dtshd.mka"
: > "$CLIPS/spdif.sha256"
for name in ac3 eac3 dts dtshd truehd; do
  rate=()
  case $name in dts|dtshd) rate=(-dtshd_rate 192000) ;; esac
  ff -i "$CLIPS/passthrough-$name.mka" -c:a copy -f spdif ${rate[@]+"${rate[@]}"} "$WORK/$name.spdif"
  echo "$(shasum -a 256 "$WORK/$name.spdif" | cut -d' ' -f1) $(stat -f%z "$WORK/$name.spdif") passthrough-$name" >> "$CLIPS/spdif.sha256"
done
# DTS-HD on eight channels: the same clip at the rate that fills eight channels at 192 kHz.
ff -i "$CLIPS/passthrough-dtshd.mka" -c:a copy -f spdif -dtshd_rate 768000 "$WORK/dtshd-768000.spdif"
echo "$(shasum -a 256 "$WORK/dtshd-768000.spdif" | cut -d' ' -f1) $(stat -f%z "$WORK/dtshd-768000.spdif") passthrough-dtshd@768000" >> "$CLIPS/spdif.sha256"
ls -l "$CLIPS"
cat "$CLIPS/spdif.sha256"
