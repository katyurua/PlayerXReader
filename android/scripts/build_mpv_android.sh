#!/usr/bin/env bash
set -euo pipefail

# Build mpv-android native libraries (libmpv.so + FFmpeg shared libs + headers)
# and stage them into PlayerXReader's jniLibs/ and cpp/prebuilt_mpv/.
#
# Usage:
#   bash android/scripts/build_mpv_android.sh [arm64-v8a] [armeabi-v7a]

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ANDROID_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
BUILD_DIR="${ANDROID_DIR}/mpv-buildscripts"
JNILIBS_DIR="${ANDROID_DIR}/app/src/main/jniLibs"
PREBUILT_MPV_DIR="${ANDROID_DIR}/app/src/main/cpp/prebuilt_mpv"

if [ $# -eq 0 ]; then
  ABIS=("arm64-v8a" "armeabi-v7a")
else
  ABIS=("$@")
fi

abi_to_mpv_arch() {
  case "$1" in
    arm64-v8a)   echo "arm64" ;;
    armeabi-v7a) echo "armv7l" ;;
    x86_64)      echo "x86_64" ;;
    x86)         echo "x86" ;;
    *)
      echo "Unsupported ABI: $1" >&2
      exit 1
      ;;
  esac
}

cd "${BUILD_DIR}"
chmod +x buildall.sh download.sh include/*.sh scripts/*.sh

if [[ -n "${ANDROID_HOME:-}" && -d "${ANDROID_HOME}" && ! -e sdk/android-sdk-linux ]]; then
  mkdir -p sdk
  ln -sv "${ANDROID_HOME}" sdk/android-sdk-linux
fi

if [[ ! -d sdk/android-ndk-r30 ]]; then
  echo "==> Downloading Android SDK/NDK for mpv-android..."
  IN_CI=1 bash ./include/download-sdk.sh
fi

if [[ ! -d deps/mpv ]]; then
  echo "==> Fetching mpv source..."
  mkdir -p deps/mpv
  wget -q --show-progress https://github.com/mpv-player/mpv/archive/master.tar.gz -O /tmp/mpv-master.tgz
  tar -xzf /tmp/mpv-master.tgz -C deps/mpv --strip-components=1
  rm -f /tmp/mpv-master.tgz
fi

if [[ ! -d deps/ffmpeg ]]; then
  echo "==> Downloading mpv-android dependencies..."
  IN_CI=1 bash ./include/download-deps.sh
fi

for abi in "${ABIS[@]}"; do
  mpv_arch="$(abi_to_mpv_arch "${abi}")"
  prefix="${BUILD_DIR}/prefix/${mpv_arch}"

  if [[ ! -f "${prefix}/lib/libmpv.so" ]]; then
    echo "==> Building mpv deps (${mpv_arch} / ${abi})..."
    bash ./buildall.sh --only-deps mpv --arch "${mpv_arch}"
    echo "==> Building mpv (${mpv_arch} / ${abi})..."
    bash ./buildall.sh -n mpv --arch "${mpv_arch}" || {
      build_log="deps/mpv/_build_${mpv_arch}/meson-logs/meson-log.txt"
      [[ -f "${build_log}" ]] && cat "${build_log}"
      exit 1
    }
  fi

  if [[ ! -f "${prefix}/lib/libmpv.so" ]]; then
    echo "ERROR: ${prefix}/lib/libmpv.so was not produced for ${abi} (${mpv_arch})." >&2
    build_log="deps/mpv/_build_${mpv_arch}/meson-logs/meson-log.txt"
    [[ -f "${build_log}" ]] && cat "${build_log}"
    exit 1
  fi

  echo "==> Staging ${abi} into jniLibs/ and prebuilt_mpv/..."
  rm -rf "${JNILIBS_DIR:?}/${abi}" "${PREBUILT_MPV_DIR:?}/${abi}"
  mkdir -p "${JNILIBS_DIR}/${abi}" "${PREBUILT_MPV_DIR}/${abi}/lib" "${PREBUILT_MPV_DIR}/${abi}/include"

  for so_name in libmpv.so libavcodec-mpv.so libavformat-mpv.so libavutil-mpv.so libavfilter-mpv.so libavdevice-mpv.so libswscale-mpv.so libswresample-mpv.so libpostproc-mpv.so; do
    if [[ -f "${prefix}/lib/${so_name}" ]]; then
      cp -fL "${prefix}/lib/${so_name}" "${JNILIBS_DIR}/${abi}/${so_name}"
      cp -fL "${prefix}/lib/${so_name}" "${PREBUILT_MPV_DIR}/${abi}/lib/${so_name}"
    fi
  done

  if [[ -d "${prefix}/include/mpv" ]]; then
    cp -rf "${prefix}/include/mpv" "${PREBUILT_MPV_DIR}/${abi}/include/"
  fi
  for inc in libavcodec libavutil libswscale; do
    if [[ -d "${prefix}/include/${inc}" ]]; then
      cp -rf "${prefix}/include/${inc}" "${PREBUILT_MPV_DIR}/${abi}/include/"
    fi
  done

  ls -lh "${JNILIBS_DIR}/${abi}/"
done
