#!/usr/bin/env bash
# The silent frames `SilentFrames` holds: an encoder's output for no input, one frame (TrueHD: one
# major sync's period of access units) for each format and channel layout, made by Homebrew's FFmpeg
# (9.0.2 made the committed ones) from `anullsrc` at 48 kHz. Every frame after the encoder's first two
# is the same, so the fourth is taken. Prints the Swift string literals to paste into
# `Sources/AetherEngine/Audio/Passthrough/SilentFrames.swift`, and writes one second of FFmpeg's own
# silent TrueHD stream for each layout into the test clips, which the re-timed loop is checked against
# byte for byte. Run again only to change a frame.
#
#   Dolby Digital Plus 5.1, 768 kb/s     the silence measured on a soundbar, from cold included
#   Dolby Digital Plus stereo, 192 kb/s
#   Dolby Digital 5.1, 640 kb/s          measured
#   Dolby Digital stereo, 192 kb/s
#   DTS core 5.1, 1,509 kb/s, 512 samples measured (in front of DTS-HD MA too)
#   TrueHD 5.1 and stereo                16 units, from a major sync to the next; never heard
#
# Usage: ./Scripts/make-silent-frames.sh   (needs ffmpeg and python3: brew install ffmpeg)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CLIPS="$ROOT/Tests/AetherEngineTests/PassthroughClips"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
ff() { ffmpeg -hide_banner -loglevel fatal -y "$@"; }
ff -f lavfi -i "anullsrc=r=48000:cl=5.1" -t 2 -c:a eac3 -b:a 768k -f eac3 "$WORK/eac3-51"
ff -f lavfi -i "anullsrc=r=48000:cl=stereo" -t 2 -c:a eac3 -b:a 192k -f eac3 "$WORK/eac3-stereo"
ff -f lavfi -i "anullsrc=r=48000:cl=5.1" -t 2 -c:a ac3 -b:a 640k -f ac3 "$WORK/ac3-51"
ff -f lavfi -i "anullsrc=r=48000:cl=stereo" -t 2 -c:a ac3 -b:a 192k -f ac3 "$WORK/ac3-stereo"
ff -f lavfi -i "anullsrc=r=48000:cl=5.1" -t 2 -c:a dca -strict -2 -b:a 1509k -f dts "$WORK/dts-51"
ff -f lavfi -i "anullsrc=r=48000:cl=5.1" -t 2 -c:a truehd -strict -2 -f truehd "$WORK/truehd-51"
ff -f lavfi -i "anullsrc=r=48000:cl=stereo" -t 2 -c:a truehd -strict -2 -f truehd "$WORK/truehd-stereo"
python3 - "$WORK" "$CLIPS" <<'PY'
import base64, sys
work, clips = sys.argv[1], sys.argv[2]

AC3_KBPS = [32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384, 448, 512, 576, 640]

def dolby(data):
    # E-AC-3 says its length (frmsiz, 16-bit words less one); AC-3 at 48 kHz is two words a kb/s of
    # the rate its frmsizecod names.
    out, at = [], 0
    while at + 6 <= len(data):
        assert data[at:at + 2] == b'\x0b\x77'
        if data[at + 5] >> 3 > 10:
            size = (((data[at + 2] & 7) << 8 | data[at + 3]) + 1) * 2
        else:
            assert data[at + 4] >> 6 == 0, '48 kHz'
            size = AC3_KBPS[(data[at + 4] & 0x3F) >> 1] * 4
        out.append(data[at:at + size]); at += size
    return out

def dts(data):
    out, at = [], 0
    while at + 10 <= len(data):
        assert data[at:at + 4] == b'\x7f\xfe\x80\x01'
        size = (((data[at + 5] << 16 | data[at + 6] << 8 | data[at + 7]) >> 4) & 0x3FFF) + 1
        out.append(data[at:at + size]); at += size
    return out

def units(data):
    out, at = [], 0
    while at + 4 <= len(data):
        size = ((data[at] << 8 | data[at + 1]) & 0xFFF) * 2
        out.append(data[at:at + size]); at += size
    return out

def literal(name, frame, note):
    text = base64.b64encode(frame).decode()
    lines = '\n'.join('        ' + text[i:i + 96] for i in range(0, len(text), 96))
    print(f'    // {name}: {note}, {len(frame)} bytes\n{lines}\n')

for name, split in (('eac3-51', dolby), ('eac3-stereo', dolby), ('ac3-51', dolby), ('ac3-stereo', dolby), ('dts-51', dts)):
    frames = split(open(f'{work}/{name}', 'rb').read())
    assert all(f == frames[3] for f in frames[3:-1]), f'{name}: the encoder\'s frames differ after the third'
    literal(name, frames[3], 'the fourth frame')

for name in ('truehd-51', 'truehd-stereo'):
    stream = open(f'{work}/{name}', 'rb').read()
    found = units(stream)
    majors = [k for k, u in enumerate(found) if u[4:8] == b'\xf8\x72\x6f\xba']
    assert majors[:4] == [0, 16, 32, 48], f'{name}: a major sync every 16 units'
    literal(name, b''.join(found[32:48]), 'units 32 to 47, from the third major sync')
    second = sum(len(u) for u in found[:1200])
    open(f'{clips}/silence-{name}.thd', 'wb').write(stream[:second])
    print(f'    // wrote silence-{name}.thd: FFmpeg\'s first 1,200 units (one second), {second} bytes\n')
PY
