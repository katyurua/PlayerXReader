#!/usr/bin/env bash
set -euo pipefail

# 交叉编译高性能全静态 libsmb2.a + FFmpeg 9.1 (.a) 到 Android NDK 预编译目录：
#   android/app/src/main/cpp/prebuilt/<ABI>/{include,lib}
#
# 性能优先策略：
#   - 升级至最新稳定版 FFmpeg 9.1 (n9.1 "Gauss")；
#   - 移除 --enable-small，全程启用 -O3 优化与内置全量 demuxer/decoder/parser/bsf；
#   - 全静态链接进单个 libsmb2_ffmpeg_avio.so，配合 --gc-sections 自动裁剪未用符号，
#     避免 Android 版本化 SONAME (.so.63) 与 jniLibs 遗漏传递依赖问题。

ABI="${1:-arm64-v8a}"
API="${ANDROID_API:-24}"
FFMPEG_BRANCH="${FFMPEG_BRANCH:-n9.1}"
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR="${ROOT_DIR}/app/src/main/cpp/prebuilt/${ABI}"
WORK_DIR="${ROOT_DIR}/.build_smb2_ffmpeg_${ABI}"

if [[ -z "${ANDROID_NDK_HOME:-}" ]]; then
  for candidate in \
    "${ANDROID_SDK_ROOT:-}/ndk" \
    "${ANDROID_HOME:-}/ndk" \
    "/usr/local/lib/android/sdk/ndk"; do
    if [[ -d "${candidate}" ]]; then
      LATEST_NDK="$(ls -1 "${candidate}" | sort -V | tail -n 1 || true)"
      if [[ -n "${LATEST_NDK}" && -d "${candidate}/${LATEST_NDK}" ]]; then
        ANDROID_NDK_HOME="${candidate}/${LATEST_NDK}"
        break
      fi
    fi
  done
fi

if [[ -z "${ANDROID_NDK_HOME:-}" || ! -d "${ANDROID_NDK_HOME}" ]]; then
  echo "ERROR: ANDROID_NDK_HOME is not set or does not exist" >&2
  exit 1
fi

HOST_OS="$(uname -s | tr '[:upper:]' '[:lower:]')"
case "${HOST_OS}" in
  linux) HOST_TAG="linux-x86_64" ;;
  darwin)
    if [[ -d "${ANDROID_NDK_HOME}/toolchains/llvm/prebuilt/darwin-arm64" ]]; then
      HOST_TAG="darwin-arm64"
    else
      HOST_TAG="darwin-x86_64"
    fi
    ;;
  *) echo "Unsupported host OS: ${HOST_OS}" >&2; exit 1 ;;
esac

TOOLCHAIN="${ANDROID_NDK_HOME}/toolchains/llvm/prebuilt/${HOST_TAG}"
JOBS="$(command -v nproc >/dev/null 2>&1 && nproc || sysctl -n hw.ncpu 2>/dev/null || echo 4)"

mkdir -p "${OUT_DIR}/include" "${OUT_DIR}/lib" "${WORK_DIR}"

echo "==> NDK: ${ANDROID_NDK_HOME}"
echo "==> ABI: ${ABI} (API ${API}, jobs=${JOBS}, FFmpeg=${FFMPEG_BRANCH})"
echo "==> Output dir: ${OUT_DIR}"

# -----------------------------------------------------------------------------
# 1. 构建高性能静态 libsmb2.a (-O3)
# -----------------------------------------------------------------------------
echo "==> Building static libsmb2 (${ABI}, -O3)..."
if [[ ! -d "${WORK_DIR}/libsmb2" ]]; then
  git clone --depth 1 https://github.com/sahlberg/libsmb2.git "${WORK_DIR}/libsmb2"
fi

cmake -S "${WORK_DIR}/libsmb2" -B "${WORK_DIR}/libsmb2-build" \
  -DCMAKE_TOOLCHAIN_FILE="${ANDROID_NDK_HOME}/build/cmake/android.toolchain.cmake" \
  -DANDROID_ABI="${ABI}" \
  -DANDROID_PLATFORM="android-${API}" \
  -DCMAKE_INSTALL_PREFIX="${OUT_DIR}" \
  -DBUILD_SHARED_LIBS=OFF \
  -DENABLE_EXAMPLES=OFF \
  -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_C_FLAGS_RELEASE="-O3 -DNDEBUG -fPIC"
cmake --build "${WORK_DIR}/libsmb2-build" -j"${JOBS}"
cmake --install "${WORK_DIR}/libsmb2-build"

# -----------------------------------------------------------------------------
# 2. 构建高性能静态 FFmpeg 9.1 (全内置解复用/解码/解析器/缩放, 无 --enable-small)
# -----------------------------------------------------------------------------
echo "==> Building performance-tuned static FFmpeg ${FFMPEG_BRANCH} (${ABI}, -O3)..."
if [[ ! -d "${WORK_DIR}/ffmpeg" ]]; then
  git clone --depth 1 --branch "${FFMPEG_BRANCH}" https://github.com/FFmpeg/FFmpeg.git "${WORK_DIR}/ffmpeg"
fi

case "${ABI}" in
  arm64-v8a)
    FF_ARCH="aarch64"
    TRIPLE="aarch64-linux-android"
    EXTRA_ASM_FLAGS="--enable-asm --enable-neon"
    ;;
  armeabi-v7a)
    FF_ARCH="arm"
    TRIPLE="armv7a-linux-androideabi"
    EXTRA_ASM_FLAGS="--enable-neon --disable-asm"
    ;;
  *)
    echo "Unsupported ABI: ${ABI}" >&2
    exit 1
    ;;
esac

cd "${WORK_DIR}/ffmpeg"
./configure \
  --prefix="${OUT_DIR}" \
  --target-os=android \
  --arch="${FF_ARCH}" \
  --enable-cross-compile \
  --cc="${TOOLCHAIN}/bin/${TRIPLE}${API}-clang" \
  --cxx="${TOOLCHAIN}/bin/${TRIPLE}${API}-clang++" \
  --ar="${TOOLCHAIN}/bin/llvm-ar" \
  --nm="${TOOLCHAIN}/bin/llvm-nm" \
  --ranlib="${TOOLCHAIN}/bin/llvm-ranlib" \
  --strip="${TOOLCHAIN}/bin/llvm-strip" \
  --enable-static \
  --disable-shared \
  --disable-programs \
  --disable-doc \
  --disable-avdevice \
  --disable-encoders \
  --disable-muxers \
  --disable-network \
  --disable-debug \
  --enable-avformat \
  --enable-avcodec \
  --enable-avutil \
  --enable-swscale \
  --enable-pic \
  ${EXTRA_ASM_FLAGS} \
  --extra-cflags="-O3 -fPIC -DNDEBUG -ffunction-sections -fdata-sections" \
  --extra-ldflags="-Wl,--gc-sections"

make -j"${JOBS}"
make install

echo "==> Installed static libs for ${ABI}:"
ls -lh "${OUT_DIR}/lib/"
