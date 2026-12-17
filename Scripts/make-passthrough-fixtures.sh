#!/usr/bin/env bash
# The clips IEC61937PackerTests packs, and FFmpeg's own `spdif` muxer's packing of each, under
# ./Fixtures/ (gitignored): a synthetic 5.1 tone (one speaker at a time), one second of it per
# format, so the bytes are reproducible and copyright-clean. The engine's FFmpeg has no `spdif`
# muxer; Homebrew's does, which is what the tests compare against.
#
#   passthrough-eac3.mka   / .spdif   E-AC-3 5.1, the standard burst
#   passthrough-dts.mka    / .spdif   DTS core 5.1, type IV at 192 kHz (-dtshd_rate 192000)
#   passthrough-truehd.mka / .spdif   TrueHD 5.1, MAT at the standard spacing
#
# Usage: ./Scripts/make-passthrough-fixtures.sh   (needs ffmpeg on PATH: brew install ffmpeg)
set -euo pipefail
FIXTURES_DIR="$(cd "$(dirname "$0")/.." && pwd)/Fixtures"
mkdir -p "$FIXTURES_DIR"
ff() { ffmpeg -hide_banner -loglevel fatal -y "$@"; }
TONE="aevalsrc=0.25*sin(2*PI*440*t)*lt(mod(t\,6)\,1)|0.25*sin(2*PI*554*t)*between(mod(t\,6)\,1\,2)|0.25*sin(2*PI*659*t)*between(mod(t\,6)\,2\,3)|0.25*sin(2*PI*60*t)*between(mod(t\,6)\,3\,4)|0.25*sin(2*PI*880*t)*between(mod(t\,6)\,4\,5)|0.25*sin(2*PI*1109*t)*gte(mod(t\,6)\,5):s=48000:c=5.1:d=1"
ff -f lavfi -i "$TONE" -c:a eac3 -b:a 640k "$FIXTURES_DIR/passthrough-eac3.mka"
ff -f lavfi -i "$TONE" -c:a dca -strict -2 -b:a 1509k "$FIXTURES_DIR/passthrough-dts.mka"
ff -f lavfi -i "$TONE" -c:a truehd -strict -2 "$FIXTURES_DIR/passthrough-truehd.mka"
ff -i "$FIXTURES_DIR/passthrough-eac3.mka" -c:a copy -f spdif "$FIXTURES_DIR/passthrough-eac3.spdif"
ff -i "$FIXTURES_DIR/passthrough-dts.mka" -c:a copy -f spdif -dtshd_rate 192000 "$FIXTURES_DIR/passthrough-dts.spdif"
ff -i "$FIXTURES_DIR/passthrough-truehd.mka" -c:a copy -f spdif "$FIXTURES_DIR/passthrough-truehd.spdif"
ls -l "$FIXTURES_DIR"/passthrough-*
