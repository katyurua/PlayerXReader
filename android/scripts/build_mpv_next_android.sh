#!/usr/bin/env bash
set -euo pipefail

# 基于 mpv-android (2026-09-17) buildscripts 编译新版 libmpv + libplacebo (gpu-next) + FFmpeg 9.1
# 以及 libplayer.so (mpv-android JNI 桥接库)，输出至:
#   android/app/src/main/jniLibs/<ABI>/
#
# 关键点：
#   - 必须把 libmpv.so 的全部 DT_NEEDED 非系统 .so 依赖（含 libplacebo/libass/dav1d/curl/freetype 等）
#     一并拷贝到 jniLibs/<ABI>/，否则 dlopen("libmpv.so") 会直接失败导致启动黑屏！

ABI="${1:-arm64-v8a}"
MPV_ANDROID_TAR="${2:-}"
FFMPEG_TAG="${FFMPEG_TAG:-n9.1}"
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
# 注意：目录名不能以 '.' 开头，否则 Gradle 会报错
WORK_DIR="${ROOT_DIR}/build_mpv_next_${ABI}"
OUT_DIR="${ROOT_DIR}/app/src/main/jniLibs/${ABI}"

case "${ABI}" in
  arm64-v8a)
    MPV_ARCH="arm64"
    PREFIX_SUB="prefix-arm64-v8a"
    ;;
  armeabi-v7a)
    MPV_ARCH="armv7l"
    PREFIX_SUB="prefix-armeabi-v7a"
    ;;
  *)
    echo "Unsupported ABI: ${ABI}" >&2
    exit 1
    ;;
esac

mkdir -p "${WORK_DIR}" "${OUT_DIR}"

if [[ -n "${MPV_ANDROID_TAR}" && -f "${MPV_ANDROID_TAR}" ]]; then
  echo "==> Extracting mpv-android archive: ${MPV_ANDROID_TAR}"
  tar -xf "${MPV_ANDROID_TAR}" -C "${WORK_DIR}" --strip-components=1
elif [[ ! -d "${WORK_DIR}/buildscripts" ]]; then
  echo "==> Cloning mpv-android repository..."
  git clone --depth 1 https://github.com/mpv-android/mpv-android.git "${WORK_DIR}"
fi

# 强制将 CI FFmpeg 版本升级到 n9.1
DEPINFO="${WORK_DIR}/buildscripts/include/depinfo.sh"
if [[ -f "${DEPINFO}" ]]; then
  sed -i.bak "s/^v_ci_ffmpeg=.*/v_ci_ffmpeg=${FFMPEG_TAG}/" "${DEPINFO}"
  rm -f "${DEPINFO}.bak"
  echo "==> Pinned FFmpeg in depinfo.sh to ${FFMPEG_TAG}"
fi

# 1. 修复 buildall.sh: loadarch() 里会 unset CFLAGS/CXXFLAGS，导致外部环境变量失效；
#    在 export AR=llvm-ar 之前显式注入 -O3 -fPIC
BUILDALL="${WORK_DIR}/buildscripts/buildall.sh"
if [[ -f "${BUILDALL}" ]]; then
  python3 - "${BUILDALL}" << 'PY'
import sys
from pathlib import Path
p = Path(sys.argv[1])
src = p.read_text(encoding='utf-8')
marker = 'export AR=llvm-ar'
if marker in src and 'export CFLAGS="-O3 -fPIC"' not in src:
    src = src.replace(
        marker,
        'export CFLAGS="-O3 -fPIC"\n\texport CXXFLAGS="-O3 -fPIC"\n\texport AR=llvm-ar',
        1,
    )
    p.write_text(src, encoding='utf-8')
    print("==> Patched buildall.sh to export CFLAGS/CXXFLAGS with -O3 -fPIC")
PY
fi

# 2. 彻底修复 mbedtls.sh: 直接把 -fPIC 绑到 CC 上并传给 make，任何 Makefile 都无法忽略
MBEDTLS_SCRIPT="${WORK_DIR}/buildscripts/scripts/mbedtls.sh"
if [[ -f "${MBEDTLS_SCRIPT}" ]]; then
  python3 - "${MBEDTLS_SCRIPT}" << 'PY'
import sys
from pathlib import Path
p = Path(sys.argv[1])
src = p.read_text(encoding='utf-8')
old = 'make -j$cores no_test'
new = 'CC="$CC -fPIC" CFLAGS="-O3 -fPIC" OFLAGS="-O3 -fPIC" LOCAL_CFLAGS="-fPIC" make -j$cores CC="$CC -fPIC" CFLAGS="-O3 -fPIC" OFLAGS="-O3 -fPIC" LOCAL_CFLAGS="-fPIC" SHARED=0 no_test'
if old in src:
    src = src.replace(old, new)
else:
    src = src.replace(
        'make ',
        'CC="$CC -fPIC" CFLAGS="-O3 -fPIC" OFLAGS="-O3 -fPIC" LOCAL_CFLAGS="-fPIC" make CC="$CC -fPIC" ',
        1,
    )
p.write_text(src, encoding='utf-8')
print("==> Patched mbedtls.sh")
PY
fi

# 3. 跳过 mpv-android.sh 中的 ./gradlew assembleDebug assembleRelease（我们只需要 ndk-build 产出的 .so）
MPV_ANDROID_SCRIPT="${WORK_DIR}/buildscripts/scripts/mpv-android.sh"
if [[ -f "${MPV_ANDROID_SCRIPT}" ]]; then
  python3 - "${MPV_ANDROID_SCRIPT}" << 'PY'
import sys
from pathlib import Path
p = Path(sys.argv[1])
src = p.read_text(encoding='utf-8')
marker = '### Java parts'
if marker in src and 'echo "==> Skipping Gradle APK build' not in src:
    src = src.replace(
        marker,
        'echo "==> Skipping Gradle APK build (only .so libraries are needed)"\nexit 0\n\n### Java parts',
        1,
    )
    p.write_text(src, encoding='utf-8')
    print("==> Patched mpv-android.sh to skip Gradle APK build after ndk-build")
PY
fi

# 构建依赖与 libmpv + libplayer JNI
cd "${WORK_DIR}/buildscripts"
if [[ -n "${ANDROID_SDK_ROOT:-}" ]]; then
  export ANDROID_HOME="${ANDROID_HOME:-$ANDROID_SDK_ROOT}"
fi
if [[ -n "${ANDROID_NDK_HOME:-}" ]]; then
  echo "==> Using NDK: ${ANDROID_NDK_HOME}"
fi

./download.sh || true
./buildall.sh --arch "${MPV_ARCH}" mpv-android

# 全量拷贝生成的共享库 (*.so) 到 jniLibs/<ABI>/（解引用软链，确保所有传递依赖都在 APK 里）
FOUND=0
for libdir in \
  "${WORK_DIR}/app/src/main/libs/${ABI}" \
  "${WORK_DIR}/buildscripts/prefix/${MPV_ARCH}/lib" \
  "${WORK_DIR}/buildscripts/prefix/${MPV_ARCH}/usr/local/lib" \
  "${WORK_DIR}/buildscripts/prefix/${ABI}/lib" \
  "${WORK_DIR}/buildscripts/prefix/${ABI}/usr/local/lib" \
  "${WORK_DIR}/buildscripts/${PREFIX_SUB}/lib"; do
  if [[ -d "${libdir}" ]]; then
    for so in "${libdir}"/*.so; do
      [[ -e "${so}" ]] || continue
      base="$(basename "${so}")"
      cp -fL "${so}" "${OUT_DIR}/${base}"
      FOUND=1
    done
  fi
done

if [[ "${FOUND}" -eq 0 ]]; then
  echo "ERROR: No built .so files found for ${ABI}" >&2
  exit 1
fi

echo "==> Installed mpv-next shared libraries for ${ABI}:"
ls -lh "${OUT_DIR}"/*.so

# 打印 libmpv.so / libplayer.so 的 NEEDED 依赖列表，方便排查缺库导致的启动黑屏
READELF="$(command -v llvm-readelf || command -v readelf || true)"
if [[ -n "${READELF}" ]]; then
  for target in libmpv.so libplayer.so; do
    if [[ -f "${OUT_DIR}/${target}" ]]; then
      echo "==> NEEDED dependencies for ${target} (${ABI}):"
      "${READELF}" -d "${OUT_DIR}/${target}" | grep NEEDED || true
    fi
  done
fi

# 清理临时构建目录
rm -rf "${WORK_DIR}"
