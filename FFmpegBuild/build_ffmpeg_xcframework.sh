#!/bin/bash
# 构建 BearDemo 使用的精简 FFmpeg xcframework（FFmpeg 9.0.3，LGPL 2.1+）
# 仅内置编解码器 + Apple VideoToolbox 硬件编码，不含 GPL 组件（x264/x265 等）。
# 用法：./build_ffmpeg_xcframework.sh [--only macos|ios|simulator]

set -euo pipefail

VERSION="9.0.3"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
WORK_DIR="${TMPDIR:-/tmp}/bear-ffmpeg-build"
SOURCE_ARCHIVE="$WORK_DIR/ffmpeg-$VERSION.tar.xz"
OUTPUT_XCFRAMEWORK="$SCRIPT_DIR/../Vendor/FFmpeg.xcframework"
ONLY=""
FORCE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --only) ONLY="$2"; shift 2 ;;
    --force) FORCE=1; shift ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

mkdir -p "$WORK_DIR"

if [[ ! -f "$SOURCE_ARCHIVE" ]]; then
  echo "Downloading FFmpeg $VERSION..."
  curl -L --fail -o "$SOURCE_ARCHIVE" "https://ffmpeg.org/releases/ffmpeg-$VERSION.tar.xz"
fi

build_slice() {
  local name="$1"
  local sdk="$2"
  local min_flag="$3"
  local arch="$4"
  local src="$WORK_DIR/src-$name"
  local out="$WORK_DIR/out-$name"

  if [[ -n "$ONLY" && "$ONLY" != "$name" ]]; then
    return
  fi

  if [[ -z "$FORCE" && -f "$WORK_DIR/slice-$name/libffmpeg.a" ]]; then
    echo "=== Reusing built slice: $name ==="
    return
  fi

  echo "=== Building slice: $name ($sdk, $arch) ==="
  rm -rf "$src" "$out"
  mkdir -p "$src"
  tar -xf "$SOURCE_ARCHIVE" -C "$src" --strip-components=1
  cd "$src"

  local cross_flags=""
  local vt_flags=""
  if [[ "$name" != "macos" ]]; then
    cross_flags="--enable-cross-compile"
  fi
  # iOS 模拟器 SDK 缺少 VTDecompressionSessionDecodeFrame，无法启用 VideoToolbox；
  # 模拟器改用内置 mpeg4 编码器，真机与 macOS 使用 h264_videotoolbox。
  if [[ "$name" != "simulator" ]]; then
    vt_flags="--enable-videotoolbox --enable-audiotoolbox"
  fi

  ./configure \
    --prefix="$out" \
    $cross_flags \
    --arch="$arch" --target-os=darwin \
    --cc="xcrun -sdk $sdk clang" \
    --cxx="xcrun -sdk $sdk clang++" \
    --sysroot="$(xcrun --sdk "$sdk" --show-sdk-path)" \
    --extra-cflags="-arch $arch $min_flag" \
    --extra-ldflags="-arch $arch $min_flag" \
    --enable-static --disable-shared --enable-pic \
    --disable-programs --disable-doc --disable-debug --disable-autodetect \
    --disable-avdevice --disable-x86asm --enable-small --enable-zlib \
    $vt_flags \
    --enable-swscale --enable-swresample --enable-avfilter --enable-network \
    --disable-everything \
    --enable-decoder=h264,hevc,mpeg4,aac,mp3,png,mjpeg,gif,flac,alac,pcm_s16le \
    --enable-encoder=h264_videotoolbox,hevc_videotoolbox,mpeg4,aac,png,mjpeg,gif,flac,pcm_s16le \
    --enable-parser=h264,hevc,aac,mp3,mpeg4,mjpeg,png,flac \
    --enable-demuxer=mov,mp4,m4a,matroska,webm,flv,mpegts,hls,image2,image2pipe,mp3,concat,wav,avi,ogg \
    --enable-muxer=mp4,mov,matroska,webm,flv,mpegts,hls,image2,gif,mp3,wav,ipod,framecrc,null,md5 \
    --enable-protocol=file,http,https,hls,data,pipe,concat \
    --enable-bsf=h264_mp4toannexb,hevc_mp4toannexb,extract_extradata \
    --enable-filter=null,anull,scale,crop,pad,fps,format,transpose,overlay,hflip,vflip,rotate,setpts,trim,concat,split,volume,atempo,aresample,asetnsamples,amix,pan,anullsrc,color,testsrc2,palettegen,paletteuse,drawbox,hue,thumbnail,loudnorm,alimiter,acrossfade,afade,fade,lut \
    >"$WORK_DIR/configure-$name.log" 2>&1 || { tail -40 "$WORK_DIR/configure-$name.log"; exit 1; }

  make -j"$(sysctl -n hw.ncpu)" >"$WORK_DIR/make-$name.log" 2>&1 || { tail -40 "$WORK_DIR/make-$name.log"; exit 1; }
  make install >"$WORK_DIR/install-$name.log" 2>&1

  # 合并 7 个静态库为一个，并整理头文件
  local slice_dir="$WORK_DIR/slice-$name"
  rm -rf "$slice_dir"
  mkdir -p "$slice_dir/include"
  libtool -static -o "$slice_dir/libffmpeg.a" \
    "$out/lib/"libavcodec.a \
    "$out/lib/"libavformat.a \
    "$out/lib/"libavutil.a \
    "$out/lib/"libavfilter.a \
    "$out/lib/"libswscale.a \
    "$out/lib/"libswresample.a
  for lib in libavcodec libavformat libavutil libavfilter libswscale libswresample; do
    mkdir -p "$slice_dir/include/$lib"
    cp "$src/$lib/"*.h "$slice_dir/include/$lib/"
  done
  echo "Built $slice_dir/libffmpeg.a"
}

build_slice macos macosx "-mmacosx-version-min=13.0" arm64
build_slice ios iphoneos "-miphoneos-version-min=15.0" arm64
build_slice simulator iphonesimulator "-mios-simulator-version-min=15.0" arm64

if [[ -n "$ONLY" ]]; then
  echo "Done (only $ONLY). Skip xcframework assembly."
  exit 0
fi

echo "=== Assembling $OUTPUT_XCFRAMEWORK ==="
if [[ -d "$OUTPUT_XCFRAMEWORK" ]]; then
  mv "$OUTPUT_XCFRAMEWORK" "$WORK_DIR/FFmpeg.xcframework.old.$(date +%s)"
fi
xcodebuild -create-xcframework \
  -library "$WORK_DIR/slice-ios/libffmpeg.a" -headers "$WORK_DIR/slice-ios/include" \
  -library "$WORK_DIR/slice-simulator/libffmpeg.a" -headers "$WORK_DIR/slice-simulator/include" \
  -library "$WORK_DIR/slice-macos/libffmpeg.a" -headers "$WORK_DIR/slice-macos/include" \
  -output "$OUTPUT_XCFRAMEWORK"

# 生成 Swift 可用的 Clang module 映射
cat > "$OUTPUT_XCFRAMEWORK/macos-arm64/Headers/ffmpeg_umbrella.h" <<'EOF'
#ifndef FFMPEG_UMBRELLA_H
#define FFMPEG_UMBRELLA_H
#include "libavutil/avutil.h"
#include "libavutil/avconfig.h"
#include "libavutil/attributes.h"
#include "libavutil/channel_layout.h"
#include "libavutil/dict.h"
#include "libavutil/error.h"
#include "libavutil/frame.h"
#include "libavutil/imgutils.h"
#include "libavutil/opt.h"
#include "libavutil/pixdesc.h"
#include "libavutil/rational.h"
#include "libavutil/samplefmt.h"
#include "libavcodec/avcodec.h"
#include "libavcodec/codec.h"
#include "libavcodec/codec_id.h"
#include "libavcodec/codec_par.h"
#include "libavcodec/packet.h"
#include "libavformat/avformat.h"
#include "libavformat/avio.h"
#include "libavfilter/avfilter.h"
#include "libavfilter/buffersink.h"
#include "libavfilter/buffersrc.h"
#include "libswscale/swscale.h"
#include "libswresample/swresample.h"
#endif
EOF
cat > "$OUTPUT_XCFRAMEWORK/macos-arm64/Headers/module.modulemap" <<'EOF'
module FFmpeg [system] {
    umbrella header "ffmpeg_umbrella.h"
    export *
}
EOF
for d in ios-arm64 ios-arm64-simulator; do
  cp "$OUTPUT_XCFRAMEWORK/macos-arm64/Headers/ffmpeg_umbrella.h" "$OUTPUT_XCFRAMEWORK/$d/Headers/"
  cp "$OUTPUT_XCFRAMEWORK/macos-arm64/Headers/module.modulemap" "$OUTPUT_XCFRAMEWORK/$d/Headers/"
done

echo "Done: $OUTPUT_XCFRAMEWORK"
