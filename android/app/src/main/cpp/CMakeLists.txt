cmake_minimum_required(VERSION 3.22.1)
project(smb2_ffmpeg_avio LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

set(PREBUILT_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/prebuilt/${ANDROID_ABI}")
set(SMB2_INCLUDE_DIR "${PREBUILT_ROOT}/include")
set(SMB2_LIB_DIR "${PREBUILT_ROOT}/lib")

find_library(LOG_LIB log)
find_library(ANDROID_LIB android)

# 自动探测预编译的 libsmb2 与 FFmpeg (优先静态 .a，兼容共享 .so)
set(HAVE_PREBUILT_DEPS FALSE)
if(EXISTS "${SMB2_INCLUDE_DIR}/smb2/libsmb2.h"
   AND EXISTS "${SMB2_INCLUDE_DIR}/libavformat/avformat.h"
   AND EXISTS "${SMB2_INCLUDE_DIR}/libavcodec/avcodec.h"
   AND EXISTS "${SMB2_INCLUDE_DIR}/libavutil/avutil.h"
   AND EXISTS "${SMB2_INCLUDE_DIR}/libswscale/swscale.h")
    find_library(SMB2_LIB NAMES libsmb2.a smb2 PATHS "${SMB2_LIB_DIR}" NO_DEFAULT_PATH)
    find_library(AVFORMAT_LIB NAMES libavformat.a avformat PATHS "${SMB2_LIB_DIR}" NO_DEFAULT_PATH)
    find_library(AVCODEC_LIB NAMES libavcodec.a avcodec PATHS "${SMB2_LIB_DIR}" NO_DEFAULT_PATH)
    find_library(AVUTIL_LIB NAMES libavutil.a avutil PATHS "${SMB2_LIB_DIR}" NO_DEFAULT_PATH)
    find_library(SWSCALE_LIB NAMES libswscale.a swscale PATHS "${SMB2_LIB_DIR}" NO_DEFAULT_PATH)
    if(SMB2_LIB AND AVFORMAT_LIB AND AVCODEC_LIB AND AVUTIL_LIB AND SWSCALE_LIB)
        set(HAVE_PREBUILT_DEPS TRUE)
    endif()
endif()

add_library(smb2_ffmpeg_avio SHARED
    smb2_avio_engine.cpp
    smb2_avio_jni.cpp
)

target_include_directories(smb2_ffmpeg_avio PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}"
)

target_compile_options(smb2_ffmpeg_avio PRIVATE
    $<$<CONFIG:Release>:-O3 -DNDEBUG -fomit-frame-pointer>
)

if(HAVE_PREBUILT_DEPS)
    message(STATUS "[smb2_ffmpeg_avio] Found prebuilt libsmb2 + FFmpeg for ${ANDROID_ABI} at ${PREBUILT_ROOT}")
    target_compile_definitions(smb2_ffmpeg_avio PRIVATE HAVE_LIBSMB2_FFMPEG=1)
    target_include_directories(smb2_ffmpeg_avio PRIVATE "${SMB2_INCLUDE_DIR}")
    target_link_options(smb2_ffmpeg_avio PRIVATE
        "-Wl,--gc-sections"
        "-Wl,--exclude-libs,ALL"
    )
    # 静态库依赖顺序：avformat -> avcodec -> swscale -> avutil -> smb2 -> z/m/log/android
    target_link_libraries(smb2_ffmpeg_avio
        ${AVFORMAT_LIB}
        ${AVCODEC_LIB}
        ${SWSCALE_LIB}
        ${AVUTIL_LIB}
        ${SMB2_LIB}
        ${LOG_LIB}
        ${ANDROID_LIB}
        z
        m
    )
else()
    message(WARNING "[smb2_ffmpeg_avio] Prebuilt libsmb2/FFmpeg not found at ${PREBUILT_ROOT}; compiling stub fallback (runtime returns available=false).")
    target_compile_definitions(smb2_ffmpeg_avio PRIVATE HAVE_LIBSMB2_FFMPEG=0)
    target_link_libraries(smb2_ffmpeg_avio
        ${LOG_LIB}
        ${ANDROID_LIB}
    )
endif()
