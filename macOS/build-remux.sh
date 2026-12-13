#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
export MACOSX_DEPLOYMENT_TARGET=14.5
rev=434eb352e9cdb22d54aa8ed1e6621d0d35721050
arch=arm64
folder=build/remux
if [[ "${1:-}" == host ]]; then
  arch=$(uname -m)
  folder=build/remux-host
fi
mkdir -p "$folder"
cd "$folder"
if [[ -f ready && "$(cat ready)" == "$rev" && -x ffmpeg && -s source.tar.gz ]]; then exit 0; fi
flags=(--disable-x86asm)
if [[ "$arch" != "$(uname -m)" ]]; then
  flags+=(--target-os=darwin --arch="$arch" --enable-cross-compile --disable-asm
    --cc=clang --sysroot="$(xcrun --sdk macosx --show-sdk-path)"
    --extra-cflags="-target $arch-apple-macos14.5" --extra-ldflags="-target $arch-apple-macos14.5")
fi
curl -fsSL --retry 3 "https://codeload.github.com/FFmpeg/FFmpeg/tar.gz/$rev" -o source.tar.gz
tar -xzf source.tar.gz
cd "FFmpeg-$rev"
./configure "${flags[@]}" --disable-autodetect --disable-network --disable-doc --disable-debug \
  --disable-ffplay --disable-ffprobe --disable-everything --enable-protocol=file \
  --enable-demuxer=mpegts,mov,aac,mp3 --enable-muxer=mp4 \
  --enable-parser=h264,hevc,aac,aac_latm,mpegaudio,ac3 \
  --enable-decoder=h264,hevc,aac,mp3,ac3,eac3 \
  --enable-bsf=aac_adtstoasc,extract_extradata,h264_mp4toannexb,hevc_mp4toannexb \
  --extra-cflags=-mmacosx-version-min=14.5 --extra-ldflags=-mmacosx-version-min=14.5
make -j"$(sysctl -n hw.ncpu)" ffmpeg > ../make.log
cp ffmpeg COPYING.LGPLv2.1 ..
cd ..
if [[ "$arch" == "$(uname -m)" ]]; then ./ffmpeg -version; fi
test "$(xcrun lipo -archs ffmpeg)" = "$arch"
xcrun vtool -show-build ffmpeg | grep -E 'minos 14\.5(\.0)?$'
echo "$rev" > ready

