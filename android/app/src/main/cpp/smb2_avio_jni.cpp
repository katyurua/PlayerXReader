#include <jni.h>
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

JNIEXPORT jstring JNICALL
Java_com_katyurua_playerxreader_NativeSmbAvioHandler_nativeGetStatsJson(JNIEnv* env, jobject) {
    std::string json = pxr_smb2_avio::Smb2AvioEngine::instance().get_stats_json();
    return env->NewStringUTF(json.c_str());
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
    env->SetObjectArrayElement(arr, 2, env->NewStringUTF(res.error.c_str()));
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
JNIEXPORT jobjectArray JNICALL
Java_com_katyurua_playerxreader_NativeSmbAvioHandler_nativeGetKeyframeIndex(
    JNIEnv* env,
    jobject,
    jstring sessionKey,
    jstring serverId,
    jstring smbPath,
    jint maxFrames
) {
    auto res = pxr_smb2_avio::Smb2AvioEngine::instance().get_keyframe_index(
        jstr_to_std(env, sessionKey),
        jstr_to_std(env, serverId),
        jstr_to_std(env, smbPath),
        static_cast<int>(maxFrames)
    );

    jclass objCls = env->FindClass("java/lang/Object");
    jobjectArray arr = env->NewObjectArray(6, objCls, nullptr);

    jclass boolCls = env->FindClass("java/lang/Boolean");
    jmethodID boolValOf = env->GetStaticMethodID(boolCls, "valueOf", "(Z)Ljava/lang/Boolean;");
    jclass intCls = env->FindClass("java/lang/Integer");
    jmethodID intValOf = env->GetStaticMethodID(intCls, "valueOf", "(I)Ljava/lang/Integer;");
    jclass longCls = env->FindClass("java/lang/Long");
    jmethodID longValOf = env->GetStaticMethodID(longCls, "valueOf", "(J)Ljava/lang/Long;");

    env->SetObjectArrayElement(arr, 0, env->CallStaticObjectMethod(boolCls, boolValOf, res.ok ? JNI_TRUE : JNI_FALSE));
    env->SetObjectArrayElement(arr, 1, env->NewStringUTF(res.error.c_str()));
    env->SetObjectArrayElement(arr, 2, env->CallStaticObjectMethod(longCls, longValOf, static_cast<jlong>(res.duration_ms)));
    env->SetObjectArrayElement(arr, 3, env->CallStaticObjectMethod(longCls, longValOf, static_cast<jlong>(res.elapsed_ms)));
    env->SetObjectArrayElement(arr, 4, env->CallStaticObjectMethod(intCls, intValOf, res.raw_count));

    if (!res.timestamps_ms.empty()) {
        jlongArray tsArr = env->NewLongArray(static_cast<jsize>(res.timestamps_ms.size()));
        env->SetLongArrayRegion(
            tsArr, 0,
            static_cast<jsize>(res.timestamps_ms.size()),
            reinterpret_cast<const jlong*>(res.timestamps_ms.data())
        );
        env->SetObjectArrayElement(arr, 5, tsArr);
    }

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
    env->SetObjectArrayElement(arr, 1, env->NewStringUTF(res.error.c_str()));
    env->SetObjectArrayElement(arr, 2, env->CallStaticObjectMethod(longCls, longValOf, static_cast<jlong>(res.elapsed_ms)));

    jclass strCls = env->FindClass("java/lang/String");
    jobjectArray sharesArr = env->NewObjectArray(static_cast<jsize>(res.shares.size()), strCls, nullptr);
    for (size_t i = 0; i < res.shares.size(); ++i) {
        env->SetObjectArrayElement(sharesArr, static_cast<jsize>(i), env->NewStringUTF(res.shares[i].c_str()));
    }
    env->SetObjectArrayElement(arr, 3, sharesArr);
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
    env->SetObjectArrayElement(arr, 1, env->NewStringUTF(res.error.c_str()));
    env->SetObjectArrayElement(arr, 2, env->CallStaticObjectMethod(longCls, longValOf, static_cast<jlong>(res.elapsed_ms)));

    jobjectArray rows = env->NewObjectArray(static_cast<jsize>(res.entries.size()), env->FindClass("[Ljava/lang/Object;"), nullptr);
    for (size_t i = 0; i < res.entries.size(); ++i) {
        const auto& e = res.entries[i];
        jobjectArray row = env->NewObjectArray(4, objCls, nullptr);
        env->SetObjectArrayElement(row, 0, env->NewStringUTF(e.name.c_str()));
        env->SetObjectArrayElement(row, 1, env->CallStaticObjectMethod(boolCls, boolValOf, e.is_directory ? JNI_TRUE : JNI_FALSE));
        env->SetObjectArrayElement(row, 2, env->CallStaticObjectMethod(longCls, longValOf, static_cast<jlong>(e.size)));
        env->SetObjectArrayElement(row, 3, env->CallStaticObjectMethod(longCls, longValOf, static_cast<jlong>(e.modified_ms)));
        env->SetObjectArrayElement(rows, static_cast<jsize>(i), row);
    }
    env->SetObjectArrayElement(arr, 3, rows);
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
    env->SetObjectArrayElement(arr, 2, env->NewStringUTF(res.error.c_str()));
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
    env->SetObjectArrayElement(arr, 2, env->NewStringUTF(res.error.c_str()));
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
    env->SetObjectArrayElement(arr, 2, env->NewStringUTF(res.error.c_str()));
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
    env->SetObjectArrayElement(arr, 1, env->NewStringUTF(res.error.c_str()));
    env->SetObjectArrayElement(arr, 2, env->CallStaticObjectMethod(longCls, longValOf, static_cast<jlong>(res.bytes_downloaded)));
    env->SetObjectArrayElement(arr, 3, env->CallStaticObjectMethod(longCls, longValOf, static_cast<jlong>(res.total_bytes)));
    env->SetObjectArrayElement(arr, 4, env->CallStaticObjectMethod(longCls, longValOf, static_cast<jlong>(res.elapsed_ms)));
    return arr;
}

} // extern "C\"
