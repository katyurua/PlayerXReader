#include <jni.h>
#include <cstring>
#include <string>
#include "smb2_avio_engine.h"

namespace {

std::string jstr_to_std(JNIEnv* env, jstring s) {
    if (!s) return {};
    const char* chars = env->GetStringUTFChars(s, nullptr);
    if (!chars) return {};
    std::string out(chars);
    env->ReleaseStringUTFChars(s, chars);
    return out;
}

// Converts standard UTF-8 bytes (including 4-byte Emoji/SMP code points) to a
// Java String safely, avoiding ART Modified UTF-8 CheckJNI aborts from NewStringUTF.
jstring std_to_jstring_utf8(JNIEnv* env, const std::string& s) {
    if (s.empty()) return env->NewStringUTF("");
    jbyteArray bytes = env->NewByteArray(static_cast<jsize>(s.size()));
    if (!bytes) return env->NewStringUTF("");
    env->SetByteArrayRegion(
        bytes, 0, static_cast<jsize>(s.size()),
        reinterpret_cast<const jbyte*>(s.data())
    );
    jclass strCls = env->FindClass("java/lang/String");
    jmethodID ctor = env->GetMethodID(strCls, "<init>", "([BLjava/lang/String;)V");
    jstring charset = env->NewStringUTF("UTF-8");
    jstring out = static_cast<jstring>(env->NewObject(strCls, ctor, bytes, charset));
    env->DeleteLocalRef(charset);
    env->DeleteLocalRef(strCls);
    env->DeleteLocalRef(bytes);
    if (env->ExceptionCheck()) {
        env->ExceptionClear();
        return env->NewStringUTF("");
    }
    return out ? out : env->NewStringUTF("");
}

} // namespace

extern "C" {

JNIEXPORT jboolean JNICALL
Java_com_katyurua_playerxreader_NativeSmbAvioHandler_nativeIsAvailable(JNIEnv*, jobject) {
    return pxr_smb2_avio::Smb2AvioEngine::instance().is_available() ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT void JNICALL
Java_com_katyurua_playerxreader_NativeSmbAvioHandler_nativeConfigure(
    JNIEnv*,
    jobject,
    jint blockSizeKb,
    jint maxCacheBlocks,
    jint avioBufferKb,
    jint probesizeKb,
    jint analyzeDurationMs,
    jint bucketMs,
    jint pinEdgeBlocks,
    jint decodeThreads
) {
    pxr_smb2_avio::EngineOptions opts;
    opts.block_size_kb = blockSizeKb;
    opts.max_cache_blocks = maxCacheBlocks;
    opts.avio_buffer_kb = avioBufferKb;
    opts.probesize_kb = probesizeKb;
    opts.analyze_duration_ms = analyzeDurationMs;
    opts.bucket_ms = bucketMs;
    opts.pin_edge_blocks = pinEdgeBlocks;
    opts.decode_threads = decodeThreads;
    pxr_smb2_avio::Smb2AvioEngine::instance().set_options(opts);
}

JNIEXPORT void JNICALL
Java_com_katyurua_playerxreader_NativeSmbAvioHandler_nativeUpsertServerConfig(
    JNIEnv* env,
    jobject,
    jstring id,
    jstring host,
    jint port,
    jstring share,
    jstring username,
    jstring password,
    jstring domain,
    jint timeoutSec
) {
    pxr_smb2_avio::SmbServerConfig cfg;
    cfg.id = jstr_to_std(env, id);
    cfg.host = jstr_to_std(env, host);
    cfg.port = port;
    cfg.share = jstr_to_std(env, share);
    cfg.username = jstr_to_std(env, username);
    cfg.password = jstr_to_std(env, password);
    cfg.domain = jstr_to_std(env, domain);
    cfg.timeout_sec = timeoutSec;
    pxr_smb2_avio::Smb2AvioEngine::instance().upsert_server_config(cfg);
}

JNIEXPORT void JNICALL
Java_com_katyurua_playerxreader_NativeSmbAvioHandler_nativeClearServerConfigs(JNIEnv*, jobject) {
    pxr_smb2_avio::Smb2AvioEngine::instance().clear_server_configs();
}

JNIEXPORT void JNICALL
Java_com_katyurua_playerxreader_NativeSmbAvioHandler_nativeRemoveServerConfig(
    JNIEnv* env,
    jobject,
    jstring serverId
) {
    pxr_smb2_avio::Smb2AvioEngine::instance().remove_server_config(jstr_to_std(env, serverId));
}

JNIEXPORT void JNICALL
Java_com_katyurua_playerxreader_NativeSmbAvioHandler_nativeCancelSession(
    JNIEnv* env,
    jobject,
    jstring sessionKey
) {
    pxr_smb2_avio::Smb2AvioEngine::instance().cancel_session(jstr_to_std(env, sessionKey));
}

JNIEXPORT void JNICALL
Java_com_katyurua_playerxreader_NativeSmbAvioHandler_nativeReleaseSession(
    JNIEnv* env,
    jobject,
    jstring sessionKey
) {
    pxr_smb2_avio::Smb2AvioEngine::instance().release_session(jstr_to_std(env, sessionKey));
}

JNIEXPORT void JNICALL
Java_com_katyurua_playerxreader_NativeSmbAvioHandler_nativeReleaseAllSessions(JNIEnv*, jobject) {
    pxr_smb2_avio::Smb2AvioEngine::instance().release_all_sessions();
}

JNIEXPORT jlong JNICALL
Java_com_katyurua_playerxreader_NativeSmbAvioHandler_nativeProbeDurationMs(
    JNIEnv* env,
    jobject,
    jstring sessionKey,
    jstring serverId,
    jstring smbPath
) {
    const int64_t duration = pxr_smb2_avio::Smb2AvioEngine::instance().probe_duration_ms(
        jstr_to_std(env, sessionKey),
        jstr_to_std(env, serverId),
        jstr_to_std(env, smbPath)
    );
    return static_cast<jlong>(duration);
}

/**
 * 返回 jobjectArray 约定：
 * [0] Boolean ok
 * [1] Boolean cancelled
 * [2] String error
 * [3] Integer width
 * [4] Integer height
 * [5] Long keyframePtsMs
 * [6] Long durationMs
 * [7] Long smbBytesRead
 * [8] Long cacheHits
 * [9] Long cacheMisses
 * [10] Long elapsedMs
 * [11] byte[] rgbaPixels (可能为 null)
 */
JNIEXPORT jobjectArray JNICALL
Java_com_katyurua_playerxreader_NativeSmbAvioHandler_nativeExtractKeyframe(
    JNIEnv* env,
    jobject,
    jstring sessionKey,
    jstring serverId,
    jstring smbPath,
    jlong targetMs,
    jint maxEdge,
    jlong generation
) {
    auto res = pxr_smb2_avio::Smb2AvioEngine::instance().extract_keyframe(
        jstr_to_std(env, sessionKey),
        jstr_to_std(env, serverId),
        jstr_to_std(env, smbPath),
        static_cast<int64_t>(targetMs),
        static_cast<int>(maxEdge),
        static_cast<uint64_t>(generation)
    );

    jclass objCls = env->FindClass("java/lang/Object");
    jobjectArray arr = env->NewObjectArray(12, objCls, nullptr);

    jclass boolCls = env->FindClass("java/lang/Boolean");
    jmethodID boolValOf = env->GetStaticMethodID(boolCls, "valueOf", "(Z)Ljava/lang/Boolean;");
    jclass intCls = env->FindClass("java/lang/Integer");
    jmethodID intValOf = env->GetStaticMethodID(intCls, "valueOf", "(I)Ljava/lang/Integer;");
    jclass longCls = env->FindClass("java/lang/Long");
    jmethodID longValOf = env->GetStaticMethodID(longCls, "valueOf", "(J)Ljava/lang/Long;");

    env->SetObjectArrayElement(arr, 0, env->CallStaticObjectMethod(boolCls, boolValOf, res.ok ? JNI_TRUE : JNI_FALSE));
    env->SetObjectArrayElement(arr, 1, env->CallStaticObjectMethod(boolCls, boolValOf, res.cancelled ? JNI_TRUE : JNI_FALSE));
    env->SetObjectArrayElement(arr, 2, std_to_jstring_utf8(env, res.error));
    env->SetObjectArrayElement(arr, 3, env->CallStaticObjectMethod(intCls, intValOf, res.width));
    env->SetObjectArrayElement(arr, 4, env->CallStaticObjectMethod(intCls, intValOf, res.height));
    env->SetObjectArrayElement(arr, 5, env->CallStaticObjectMethod(longCls, longValOf, static_cast<jlong>(res.keyframe_pts_ms)));
    env->SetObjectArrayElement(arr, 6, env->CallStaticObjectMethod(longCls, longValOf, static_cast<jlong>(res.duration_ms)));
    env->SetObjectArrayElement(arr, 7, env->CallStaticObjectMethod(longCls, longValOf, static_cast<jlong>(res.bytes_read_smb)));
    env->SetObjectArrayElement(arr, 8, env->CallStaticObjectMethod(longCls, longValOf, static_cast<jlong>(res.cache_hits)));
    env->SetObjectArrayElement(arr, 9, env->CallStaticObjectMethod(longCls, longValOf, static_cast<jlong>(res.cache_misses)));
    env->SetObjectArrayElement(arr, 10, env->CallStaticObjectMethod(longCls, longValOf, static_cast<jlong>(res.elapsed_ms)));

    if (!res.rgba_pixels.empty()) {
        jbyteArray px = env->NewByteArray(static_cast<jsize>(res.rgba_pixels.size()));
        env->SetByteArrayRegion(
            px, 0,
            static_cast<jsize>(res.rgba_pixels.size()),
            reinterpret_cast<const jbyte*>(res.rgba_pixels.data())
        );
        env->SetObjectArrayElement(arr, 11, px);
    }

    return arr;
}

/**
 * 返回 jobjectArray 约定：
 * [0] Boolean ok
 * [1] String error
 * [2] Long durationMs
 * [3] Long elapsedMs
 * [4] Integer rawCount
 * [5] long[] timestampsMs (可能为 null)
 */
/**
 * Zero-copy keyframe extraction writing RGBA pixels directly into a DirectByteBuffer.
 * Metadata array layout matches [0..10] of nativeExtractKeyframe (no byte[] element).
 */
JNIEXPORT jobjectArray JNICALL
Java_com_katyurua_playerxreader_NativeSmbAvioHandler_nativeExtractKeyframeDirect(
    JNIEnv* env,
    jobject,
    jstring sessionKey,
    jstring serverId,
    jstring smbPath,
    jlong targetMs,
    jint maxEdge,
    jlong generation,
    jobject directRgbaBuffer
) {
    uint8_t* dst_ptr = nullptr;
    size_t dst_cap = 0;
    if (directRgbaBuffer != nullptr) {
        void* raw = env->GetDirectBufferAddress(directRgbaBuffer);
        jlong cap = env->GetDirectBufferCapacity(directRgbaBuffer);
        if (raw != nullptr && cap > 0) {
            dst_ptr = static_cast<uint8_t*>(raw);
            dst_cap = static_cast<size_t>(cap);
        }
    }

    auto res = pxr_smb2_avio::Smb2AvioEngine::instance().extract_keyframe_into(
        jstr_to_std(env, sessionKey),
        jstr_to_std(env, serverId),
        jstr_to_std(env, smbPath),
        static_cast<int64_t>(targetMs),
        static_cast<int>(maxEdge),
        static_cast<uint64_t>(generation),
        dst_ptr,
        dst_cap
    );

    jclass objCls = env->FindClass("java/lang/Object");
    jobjectArray arr = env->NewObjectArray(12, objCls, nullptr);

    jclass boolCls = env->FindClass("java/lang/Boolean");
    jmethodID boolValOf = env->GetStaticMethodID(boolCls, "valueOf", "(Z)Ljava/lang/Boolean;");
    jclass intCls = env->FindClass("java/lang/Integer");
    jmethodID intValOf = env->GetStaticMethodID(intCls, "valueOf", "(I)Ljava/lang/Integer;");
    jclass longCls = env->FindClass("java/lang/Long");
    jmethodID longValOf = env->GetStaticMethodID(longCls, "valueOf", "(J)Ljava/lang/Long;");

    env->SetObjectArrayElement(arr, 0, env->CallStaticObjectMethod(boolCls, boolValOf, res.ok ? JNI_TRUE : JNI_FALSE));
    env->SetObjectArrayElement(arr, 1, env->CallStaticObjectMethod(boolCls, boolValOf, res.cancelled ? JNI_TRUE : JNI_FALSE));
    env->SetObjectArrayElement(arr, 2, std_to_jstring_utf8(env, res.error));
    env->SetObjectArrayElement(arr, 3, env->CallStaticObjectMethod(intCls, intValOf, res.width));
    env->SetObjectArrayElement(arr, 4, env->CallStaticObjectMethod(intCls, intValOf, res.height));
    env->SetObjectArrayElement(arr, 5, env->CallStaticObjectMethod(longCls, longValOf, static_cast<jlong>(res.keyframe_pts_ms)));
    env->SetObjectArrayElement(arr, 6, env->CallStaticObjectMethod(longCls, longValOf, static_cast<jlong>(res.duration_ms)));
    env->SetObjectArrayElement(arr, 7, env->CallStaticObjectMethod(longCls, longValOf, static_cast<jlong>(res.bytes_read_smb)));
    env->SetObjectArrayElement(arr, 8, env->CallStaticObjectMethod(longCls, longValOf, static_cast<jlong>(res.cache_hits)));
    env->SetObjectArrayElement(arr, 9, env->CallStaticObjectMethod(longCls, longValOf, static_cast<jlong>(res.cache_misses)));
    env->SetObjectArrayElement(arr, 10, env->CallStaticObjectMethod(longCls, longValOf, static_cast<jlong>(res.elapsed_ms)));

    // Fallback: only allocate byte[] if caller did not supply a sufficient DirectByteBuffer.
    if (!res.rgba_pixels.empty()) {
        jbyteArray px = env->NewByteArray(static_cast<jsize>(res.rgba_pixels.size()));
        if (px) {
            env->SetByteArrayRegion(
                px, 0,
                static_cast<jsize>(res.rgba_pixels.size()),
                reinterpret_cast<const jbyte*>(res.rgba_pixels.data())
            );
            env->SetObjectArrayElement(arr, 11, px);
        }
    }
    return arr;
}

JNIEXPORT jobjectArray JNICALL
Java_com_katyurua_playerxreader_NativeSmbAvioHandler_nativeReadRangeIntoDirect(
    JNIEnv* env, jobject, jstring serverId, jstring smbPath,
    jlong offset, jint length, jobject directBuffer
) {
    jclass objCls = env->FindClass("java/lang/Object");
    jobjectArray arr = env->NewObjectArray(3, objCls, nullptr);
    jclass boolCls = env->FindClass("java/lang/Boolean");
    jmethodID boolValOf = env->GetStaticMethodID(boolCls, "valueOf", "(Z)Ljava/lang/Boolean;");
    jclass intCls = env->FindClass("java/lang/Integer");
    jmethodID intValOf = env->GetStaticMethodID(intCls, "valueOf", "(I)Ljava/lang/Integer;");

    void* raw = directBuffer ? env->GetDirectBufferAddress(directBuffer) : nullptr;
    jlong cap = directBuffer ? env->GetDirectBufferCapacity(directBuffer) : 0;
    if (!raw || cap <= 0) {
        env->SetObjectArrayElement(arr, 0, env->CallStaticObjectMethod(boolCls, boolValOf, JNI_FALSE));
        env->SetObjectArrayElement(arr, 1, env->CallStaticObjectMethod(intCls, intValOf, 0));
        env->SetObjectArrayElement(arr, 2, env->NewStringUTF("invalid directBuffer"));
        return arr;
    }
    size_t written = 0;
    std::string err;
    const bool ok = pxr_smb2_avio::Smb2AvioEngine::instance().read_range_into(
        jstr_to_std(env, serverId),
        jstr_to_std(env, smbPath),
        static_cast<int64_t>(offset),
        static_cast<int>(length),
        static_cast<uint8_t*>(raw),
        static_cast<size_t>(cap),
        &written,
        &err
    );
    env->SetObjectArrayElement(arr, 0, env->CallStaticObjectMethod(boolCls, boolValOf, ok ? JNI_TRUE : JNI_FALSE));
    env->SetObjectArrayElement(arr, 1, env->CallStaticObjectMethod(intCls, intValOf, static_cast<jint>(written)));
    env->SetObjectArrayElement(arr, 2, std_to_jstring_utf8(env, err));
    return arr;
}

JNIEXPORT jobjectArray JNICALL
Java_com_katyurua_playerxreader_NativeSmbAvioHandler_nativeStreamRangeToFd(
    JNIEnv* env, jobject, jstring serverId, jstring smbPath,
    jlong offset, jlong length, jint fd
) {
    int64_t sent = 0;
    std::string err;
    const bool ok = pxr_smb2_avio::Smb2AvioEngine::instance().stream_range_to_fd(
        jstr_to_std(env, serverId),
        jstr_to_std(env, smbPath),
        static_cast<int64_t>(offset),
        static_cast<int64_t>(length),
        static_cast<int>(fd),
        &sent,
        &err
    );
    jclass objCls = env->FindClass("java/lang/Object");
    jobjectArray arr = env->NewObjectArray(3, objCls, nullptr);
    jclass boolCls = env->FindClass("java/lang/Boolean");
    jmethodID boolValOf = env->GetStaticMethodID(boolCls, "valueOf", "(Z)Ljava/lang/Boolean;");
    jclass longCls = env->FindClass("java/lang/Long");
    jmethodID longValOf = env->GetStaticMethodID(longCls, "valueOf", "(J)Ljava/lang/Long;");
    env->SetObjectArrayElement(arr, 0, env->CallStaticObjectMethod(boolCls, boolValOf, ok ? JNI_TRUE : JNI_FALSE));
    env->SetObjectArrayElement(arr, 1, env->CallStaticObjectMethod(longCls, longValOf, static_cast<jlong>(sent)));
    env->SetObjectArrayElement(arr, 2, std_to_jstring_utf8(env, err));
    return arr;
}

JNIEXPORT jobjectArray JNICALL
Java_com_katyurua_playerxreader_NativeSmbAvioHandler_nativeListShares(
    JNIEnv* env,
    jobject,
    jstring serverId
) {
    auto res = pxr_smb2_avio::Smb2AvioEngine::instance().list_shares(jstr_to_std(env, serverId));
    jclass objCls = env->FindClass("java/lang/Object");
    jobjectArray arr = env->NewObjectArray(4, objCls, nullptr);
    jclass boolCls = env->FindClass("java/lang/Boolean");
    jmethodID boolValOf = env->GetStaticMethodID(boolCls, "valueOf", "(Z)Ljava/lang/Boolean;");
    jclass longCls = env->FindClass("java/lang/Long");
    jmethodID longValOf = env->GetStaticMethodID(longCls, "valueOf", "(J)Ljava/lang/Long;");

    env->SetObjectArrayElement(arr, 0, env->CallStaticObjectMethod(boolCls, boolValOf, res.ok ? JNI_TRUE : JNI_FALSE));
    env->SetObjectArrayElement(arr, 1, std_to_jstring_utf8(env, res.error));
    env->SetObjectArrayElement(arr, 2, env->CallStaticObjectMethod(longCls, longValOf, static_cast<jlong>(res.elapsed_ms)));

    jclass strCls = env->FindClass("java/lang/String");
    jobjectArray sharesArr = env->NewObjectArray(static_cast<jsize>(res.shares.size()), strCls, nullptr);
    for (size_t i = 0; i < res.shares.size(); ++i) {
        jstring s = std_to_jstring_utf8(env, res.shares[i]);
        env->SetObjectArrayElement(sharesArr, static_cast<jsize>(i), s);
        if (s) env->DeleteLocalRef(s);
    }
    env->DeleteLocalRef(strCls);
    env->SetObjectArrayElement(arr, 3, sharesArr);
    env->DeleteLocalRef(sharesArr);
    return arr;
}

JNIEXPORT jobjectArray JNICALL
Java_com_katyurua_playerxreader_NativeSmbAvioHandler_nativeListDirectory(
    JNIEnv* env,
    jobject,
    jstring serverId,
    jstring relativePath
) {
    auto res = pxr_smb2_avio::Smb2AvioEngine::instance().list_directory(
        jstr_to_std(env, serverId),
        jstr_to_std(env, relativePath)
    );
    jclass objCls = env->FindClass("java/lang/Object");
    jobjectArray arr = env->NewObjectArray(4, objCls, nullptr);
    jclass boolCls = env->FindClass("java/lang/Boolean");
    jmethodID boolValOf = env->GetStaticMethodID(boolCls, "valueOf", "(Z)Ljava/lang/Boolean;");
    jclass longCls = env->FindClass("java/lang/Long");
    jmethodID longValOf = env->GetStaticMethodID(longCls, "valueOf", "(J)Ljava/lang/Long;");

    env->SetObjectArrayElement(arr, 0, env->CallStaticObjectMethod(boolCls, boolValOf, res.ok ? JNI_TRUE : JNI_FALSE));
    env->SetObjectArrayElement(arr, 1, std_to_jstring_utf8(env, res.error));
    env->SetObjectArrayElement(arr, 2, env->CallStaticObjectMethod(longCls, longValOf, static_cast<jlong>(res.elapsed_ms)));

    jclass rowCls = env->FindClass("[Ljava/lang/Object;");
    jobjectArray rows = env->NewObjectArray(static_cast<jsize>(res.entries.size()), rowCls, nullptr);
    env->DeleteLocalRef(rowCls);
    for (size_t i = 0; i < res.entries.size(); ++i) {
        const auto& e = res.entries[i];
        jobjectArray row = env->NewObjectArray(4, objCls, nullptr);
        jstring nameStr = std_to_jstring_utf8(env, e.name);
        jobject isDirObj = env->CallStaticObjectMethod(boolCls, boolValOf, e.is_directory ? JNI_TRUE : JNI_FALSE);
        jobject sizeObj = env->CallStaticObjectMethod(longCls, longValOf, static_cast<jlong>(e.size));
        jobject modObj = env->CallStaticObjectMethod(longCls, longValOf, static_cast<jlong>(e.modified_ms));
        env->SetObjectArrayElement(row, 0, nameStr);
        env->SetObjectArrayElement(row, 1, isDirObj);
        env->SetObjectArrayElement(row, 2, sizeObj);
        env->SetObjectArrayElement(row, 3, modObj);
        env->SetObjectArrayElement(rows, static_cast<jsize>(i), row);
        if (nameStr) env->DeleteLocalRef(nameStr);
        if (isDirObj) env->DeleteLocalRef(isDirObj);
        if (sizeObj) env->DeleteLocalRef(sizeObj);
        if (modObj) env->DeleteLocalRef(modObj);
        env->DeleteLocalRef(row);
    }
    env->SetObjectArrayElement(arr, 3, rows);
    env->DeleteLocalRef(rows);
    return arr;
}

JNIEXPORT jobjectArray JNICALL
Java_com_katyurua_playerxreader_NativeSmbAvioHandler_nativeOpenRangeFile(
    JNIEnv* env, jobject, jstring serverId, jstring smbPath
) {
    auto res = pxr_smb2_avio::Smb2AvioEngine::instance().open_range_file(
        jstr_to_std(env, serverId), jstr_to_std(env, smbPath));
    jclass objCls = env->FindClass("java/lang/Object");
    jobjectArray arr = env->NewObjectArray(3, objCls, nullptr);
    jclass boolCls = env->FindClass("java/lang/Boolean");
    jmethodID boolValOf = env->GetStaticMethodID(boolCls, "valueOf", "(Z)Ljava/lang/Boolean;");
    jclass longCls = env->FindClass("java/lang/Long");
    jmethodID longValOf = env->GetStaticMethodID(longCls, "valueOf", "(J)Ljava/lang/Long;");
    env->SetObjectArrayElement(arr, 0, env->CallStaticObjectMethod(boolCls, boolValOf, res.ok ? JNI_TRUE : JNI_FALSE));
    env->SetObjectArrayElement(arr, 1, env->CallStaticObjectMethod(longCls, longValOf, static_cast<jlong>(res.file_size)));
    env->SetObjectArrayElement(arr, 2, std_to_jstring_utf8(env, res.error));
    return arr;
}

JNIEXPORT jobjectArray JNICALL
Java_com_katyurua_playerxreader_NativeSmbAvioHandler_nativeReadRange(
    JNIEnv* env, jobject, jstring serverId, jstring smbPath, jlong offset, jint length
) {
    auto res = pxr_smb2_avio::Smb2AvioEngine::instance().read_range(
        jstr_to_std(env, serverId), jstr_to_std(env, smbPath),
        static_cast<int64_t>(offset), static_cast<int>(length));
    jclass objCls = env->FindClass("java/lang/Object");
    jobjectArray arr = env->NewObjectArray(3, objCls, nullptr);
    jclass boolCls = env->FindClass("java/lang/Boolean");
    jmethodID boolValOf = env->GetStaticMethodID(boolCls, "valueOf", "(Z)Ljava/lang/Boolean;");
    env->SetObjectArrayElement(arr, 0, env->CallStaticObjectMethod(boolCls, boolValOf, res.ok ? JNI_TRUE : JNI_FALSE));
    if (!res.bytes.empty()) {
        jbyteArray bytes = env->NewByteArray(static_cast<jsize>(res.bytes.size()));
        if (bytes) {
            env->SetByteArrayRegion(bytes, 0, static_cast<jsize>(res.bytes.size()),
                                    reinterpret_cast<const jbyte*>(res.bytes.data()));
            env->SetObjectArrayElement(arr, 1, bytes);
        }
    }
    env->SetObjectArrayElement(arr, 2, std_to_jstring_utf8(env, res.error));
    return arr;
}

JNIEXPORT jobjectArray JNICALL
Java_com_katyurua_playerxreader_NativeSmbAvioHandler_nativeReadZipEntry(
    JNIEnv* env, jobject, jstring serverId, jstring smbPath,
    jlong localHeaderOffset, jlong compressedSize, jlong uncompressedSize, jint compressionMethod
) {
    auto res = pxr_smb2_avio::Smb2AvioEngine::instance().read_zip_entry(
        jstr_to_std(env, serverId), jstr_to_std(env, smbPath),
        static_cast<int64_t>(localHeaderOffset), static_cast<int64_t>(compressedSize),
        static_cast<int64_t>(uncompressedSize), static_cast<int>(compressionMethod));
    jclass objCls = env->FindClass("java/lang/Object");
    jobjectArray arr = env->NewObjectArray(3, objCls, nullptr);
    jclass boolCls = env->FindClass("java/lang/Boolean");
    jmethodID boolValOf = env->GetStaticMethodID(boolCls, "valueOf", "(Z)Ljava/lang/Boolean;");
    env->SetObjectArrayElement(arr, 0, env->CallStaticObjectMethod(boolCls, boolValOf, res.ok ? JNI_TRUE : JNI_FALSE));
    if (!res.bytes.empty()) {
        jbyteArray bytes = env->NewByteArray(static_cast<jsize>(res.bytes.size()));
        if (bytes) {
            env->SetByteArrayRegion(bytes, 0, static_cast<jsize>(res.bytes.size()),
                                    reinterpret_cast<const jbyte*>(res.bytes.data()));
            env->SetObjectArrayElement(arr, 1, bytes);
        }
    }
    env->SetObjectArrayElement(arr, 2, std_to_jstring_utf8(env, res.error));
    return arr;
}

JNIEXPORT jobjectArray JNICALL
Java_com_katyurua_playerxreader_NativeSmbAvioHandler_nativeReadZipEntryDirect(
    JNIEnv* env, jobject, jstring serverId, jstring smbPath,
    jlong localHeaderOffset, jlong compressedSize, jlong uncompressedSize, jint compressionMethod,
    jobject directBuffer
) {
    auto res = pxr_smb2_avio::Smb2AvioEngine::instance().read_zip_entry(
        jstr_to_std(env, serverId), jstr_to_std(env, smbPath),
        static_cast<int64_t>(localHeaderOffset), static_cast<int64_t>(compressedSize),
        static_cast<int64_t>(uncompressedSize), static_cast<int>(compressionMethod));

    jclass objCls = env->FindClass("java/lang/Object");
    jobjectArray arr = env->NewObjectArray(3, objCls, nullptr);
    jclass boolCls = env->FindClass("java/lang/Boolean");
    jmethodID boolValOf = env->GetStaticMethodID(boolCls, "valueOf", "(Z)Ljava/lang/Boolean;");
    jclass intCls = env->FindClass("java/lang/Integer");
    jmethodID intValOf = env->GetStaticMethodID(intCls, "valueOf", "(I)Ljava/lang/Integer;");

    const jlong outSize = static_cast<jlong>(res.bytes.size());
    bool copied = false;
    if (res.ok && outSize > 0 && directBuffer != nullptr) {
        void* raw = env->GetDirectBufferAddress(directBuffer);
        jlong cap = env->GetDirectBufferCapacity(directBuffer);
        if (raw != nullptr && cap >= outSize) {
            std::memcpy(raw, res.bytes.data(), static_cast<size_t>(outSize));
            copied = true;
        }
    }

    jobject okObj = env->CallStaticObjectMethod(boolCls, boolValOf, (res.ok && copied) ? JNI_TRUE : JNI_FALSE);
    // Negative size signals caller's DirectByteBuffer was too small for the decoded page.
    jint reportedLen = !res.ok ? 0 : (copied ? static_cast<jint>(outSize) : -static_cast<jint>(outSize));
    jobject lenObj = env->CallStaticObjectMethod(intCls, intValOf, reportedLen);
    jstring errStr = std_to_jstring_utf8(env, res.ok && !copied ? "direct_buffer_too_small" : res.error);
    env->SetObjectArrayElement(arr, 0, okObj);
    env->SetObjectArrayElement(arr, 1, lenObj);
    env->SetObjectArrayElement(arr, 2, errStr);
    if (okObj) env->DeleteLocalRef(okObj);
    if (lenObj) env->DeleteLocalRef(lenObj);
    if (errStr) env->DeleteLocalRef(errStr);
    env->DeleteLocalRef(intCls);
    env->DeleteLocalRef(boolCls);
    env->DeleteLocalRef(objCls);
    return arr;
}

JNIEXPORT void JNICALL
Java_com_katyurua_playerxreader_NativeSmbAvioHandler_nativeReleaseRangeFile(
    JNIEnv* env, jobject, jstring serverId, jstring smbPath
) {
    pxr_smb2_avio::Smb2AvioEngine::instance().release_range_file(
        jstr_to_std(env, serverId), jstr_to_std(env, smbPath));
}

JNIEXPORT jobjectArray JNICALL
Java_com_katyurua_playerxreader_NativeSmbAvioHandler_nativeDownloadToFile(
    JNIEnv* env,
    jobject,
    jstring serverId,
    jstring smbPath,
    jstring destPath
) {
    auto res = pxr_smb2_avio::Smb2AvioEngine::instance().download_to_file(
        jstr_to_std(env, serverId),
        jstr_to_std(env, smbPath),
        jstr_to_std(env, destPath)
    );
    jclass objCls = env->FindClass("java/lang/Object");
    jobjectArray arr = env->NewObjectArray(5, objCls, nullptr);
    jclass boolCls = env->FindClass("java/lang/Boolean");
    jmethodID boolValOf = env->GetStaticMethodID(boolCls, "valueOf", "(Z)Ljava/lang/Boolean;");
    jclass longCls = env->FindClass("java/lang/Long");
    jmethodID longValOf = env->GetStaticMethodID(longCls, "valueOf", "(J)Ljava/lang/Long;");

    env->SetObjectArrayElement(arr, 0, env->CallStaticObjectMethod(boolCls, boolValOf, res.ok ? JNI_TRUE : JNI_FALSE));
    env->SetObjectArrayElement(arr, 1, std_to_jstring_utf8(env, res.error));
    env->SetObjectArrayElement(arr, 2, env->CallStaticObjectMethod(longCls, longValOf, static_cast<jlong>(res.bytes_downloaded)));
    env->SetObjectArrayElement(arr, 3, env->CallStaticObjectMethod(longCls, longValOf, static_cast<jlong>(res.total_bytes)));
    env->SetObjectArrayElement(arr, 4, env->CallStaticObjectMethod(longCls, longValOf, static_cast<jlong>(res.elapsed_ms)));
    return arr;
}

} // extern "C\"
