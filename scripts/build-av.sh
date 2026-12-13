#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
sdk=${1:-iphoneos}
rev=434eb352e9cdb22d54aa8ed1e6621d0d35721050
root="$PWD/build/av-$sdk"
if [[ -f "$root/ready" && "$(cat "$root/ready")" == "$rev" ]]; then exit 0; fi
mkdir -p "$root"
cd "$root"
curl --fail -sSL --retry 3 "https://codeload.github.com/FFmpeg/FFmpeg/tar.gz/$rev" -o source.tar.gz
tar -xzf source.tar.gz
cd "FFmpeg-$rev"
case "$sdk" in
  iphoneos) arch=arm64; target=arm64-apple-ios17.0 ;;
  macosx) arch=$(uname -m); target="$arch-apple-macos14.5" ;;
  *) exit 2 ;;
esac
export SDKROOT="$(xcrun --sdk "$sdk" --show-sdk-path)"
./configure --prefix="$root" --target-os=darwin --arch="$arch" --enable-cross-compile --disable-x86asm \
  --cc="$(xcrun --sdk "$sdk" -f clang)" --sysroot="$SDKROOT" \
  --extra-asflags="-target $target" --extra-cflags="-target $target" --extra-ldflags="-target $target" \
  --disable-autodetect --disable-network --disable-doc --disable-debug --disable-programs \
  --disable-avdevice --disable-avfilter --disable-swresample --disable-swscale \
  --disable-everything --enable-protocol=file --enable-demuxer=mpegts,mov,aac,mp3 \
  --enable-muxer=mp4 --enable-parser=h264,hevc,aac,aac_latm,mpegaudio,ac3 \
  --enable-decoder=h264,hevc,aac,mp3,ac3,eac3 \
  --enable-bsf=aac_adtstoasc,extract_extradata,h264_mp4toannexb,hevc_mp4toannexb
make -j"$(sysctl -n hw.ncpu)" install > ../make.log
cp COPYING.LGPLv2.1 "$root/"
cd ..
rm -rf "FFmpeg-$rev"
for lib in avformat avcodec avutil; do
  xcrun lipo "lib/lib$lib.a" -verify_arch "$arch"
done
echo "$rev" > ready
