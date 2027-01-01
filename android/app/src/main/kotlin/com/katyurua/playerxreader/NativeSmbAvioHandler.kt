package com.katyurua.playerxreader

import android.content.Context
import android.graphics.Bitmap
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.max
import kotlin.math.min

/**
 * 基于 libsmb2 (NDK) + FFmpeg 自定义 AVIO 的高速关键帧预览通道：
 * 1. 核心技术点①：AVDISCARD_NONKEY 仅解码关键帧 + SWS_FAST_BILINEAR 快速缩放；
 * 2. 核心技术点②：独立 SMB2 文件句柄 + 对齐分块 LRU 预读缓存 + probesize/analyze_duration 限制；
 * 3. 核心技术点③：复用 AVFormatContext/AVCodecContext + 固定常驻文件首尾索引块（O(1) Seek）；
 * 4. 核心技术点④：Latest-Wins 合并取消 + interrupt_callback 瞬时中断旧读取 + 时间戳量化 (Bucket)；
 * 5. AVIO 缓冲调优与 fileHash+keyframePts 磁盘二级 WebP 缓存。
 */
internal data class NativeSmbRangeOpenResult(
    val ok: Boolean,
    val fileSize: Long = 0L,
    val error: String = "",
)

internal data class NativeSmbRangeReadResult(
    val ok: Boolean,
    val bytes: ByteArray = ByteArray(0),
    val error: String = "",
)

private data class NativeZipPageEntry(
    val name: String,
    val localHeaderOffset: Long,
    val compressedSize: Long,
    val uncompressedSize: Long,
    val compressionMethod: Int,
)

private data class NativeZipPageSource(
    val serverId: String,
    val smbPath: String,
    val entries: List<NativeZipPageEntry>,
)

class NativeSmbAvioHandler(
    private val context: Context,
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler {
    companion object {
        const val CHANNEL = "com.katyurua.playerxreader/smb2_avio"
        private const val TAG = "PXR_SMB2_AVIO"
        private const val DISK_CACHE_DIR_NAME = "smb2_avio_keyframes"

        @Volatile
        private var nativeLibLoaded = false
        @Volatile
        private var nativeLoadError: String? = null

        init {
            try {
                System.loadLibrary("smb2_ffmpeg_avio")
                nativeLibLoaded = true
                nativeLoadError = null
                Log.i(TAG, "Loaded native library libsmb2_ffmpeg_avio.so")
            } catch (t: Throwable) {
                nativeLibLoaded = false
                nativeLoadError = "${t.javaClass.simpleName}: ${t.message}"
                Log.w(TAG, "Failed to load libsmb2_ffmpeg_avio.so: $nativeLoadError")
            }
        }
    }

    private external fun nativeIsAvailable(): Boolean
    private external fun nativeConfigure(
        blockSizeKb: Int,
        maxCacheBlocks: Int,
        avioBufferKb: Int,
        probesizeKb: Int,
        analyzeDurationMs: Int,
        bucketMs: Int,
        pinEdgeBlocks: Int,
        decodeThreads: Int,
    )
    private external fun nativeUpsertServerConfig(
        id: String,
        host: String,
        port: Int,
        share: String,
        username: String,
        password: String,
        domain: String,
        timeoutSec: Int,
    )
    private external fun nativeClearServerConfigs()
    private external fun nativeRemoveServerConfig(serverId: String)
    private external fun nativeCancelSession(sessionKey: String)
    private external fun nativeReleaseSession(sessionKey: String)
    private external fun nativeReleaseAllSessions()
    private external fun nativeListShares(serverId: String): Array<Any?>
    private external fun nativeListDirectory(serverId: String, relativePath: String): Array<Any?>
    private external fun nativeDownloadToFile(serverId: String, smbPath: String, destPath: String): Array<Any?>
    private external fun nativeOpenRangeFile(serverId: String, smbPath: String): Array<Any?>
    private external fun nativeReadRange(serverId: String, smbPath: String, offset: Long, length: Int): Array<Any?>
    private external fun nativeReadZipEntry(
        serverId: String,
        smbPath: String,
        localHeaderOffset: Long,
        compressedSize: Long,
        uncompressedSize: Long,
        compressionMethod: Int,
    ): Array<Any?>
    private external fun nativeReadZipEntryDirect(
        serverId: String,
        smbPath: String,
        localHeaderOffset: Long,
        compressedSize: Long,
        uncompressedSize: Long,
        compressionMethod: Int,
        directBuffer: ByteBuffer,
    ): Array<Any?>
    private external fun nativeReleaseRangeFile(serverId: String, smbPath: String)
    private external fun nativeProbeDurationMs(
        sessionKey: String,
        serverId: String,
        smbPath: String,
    ): Long
    private external fun nativeExtractKeyframe(
        sessionKey: String,
        serverId: String,
        smbPath: String,
        targetMs: Long,
        maxEdge: Int,
        generation: Long,
    ): Array<Any?>
    private external fun nativeExtractKeyframeDirect(
        sessionKey: String,
        serverId: String,
        smbPath: String,
        targetMs: Long,
        maxEdge: Int,
        generation: Long,
        directRgbaBuffer: ByteBuffer,
    ): Array<Any?>
    private external fun nativeReadRangeIntoDirect(
        serverId: String,
        smbPath: String,
        offset: Long,
        length: Int,
        directBuffer: ByteBuffer,
    ): Array<Any?>
    private external fun nativeStreamRangeToFd(
        serverId: String,
        smbPath: String,
        offset: Long,
        length: Long,
        fd: Int,
    ): Array<Any?>

    private val channel = MethodChannel(messenger, CHANNEL)
    private val mainHandler = Handler(Looper.getMainLooper())
    private val decodePool = Executors.newFixedThreadPool(max(4, min(8, Runtime.getRuntime().availableProcessors())))
    private val diskPool = Executors.newFixedThreadPool(2)
    private val diskQuotaLock = Any()
    private val sessionGenerations = ConcurrentHashMap<String, AtomicLong>()
    private val nativeZipSources = ConcurrentHashMap<String, NativeZipPageSource>()
    // Per-worker-thread reusable DirectByteBuffer and Bitmap for zero-JNI-byte[] keyframe decode.
    private val threadRgbaBuffer = ThreadLocal<ByteBuffer>()
    private val threadZipBuffer = ThreadLocal<ByteBuffer>()
    private val threadKeyframeBitmap = ThreadLocal<Bitmap>()

    @Volatile
    private var bucketMs = 1000
    @Volatile
    private var maxDiskCacheBytes = 128L * 1024 * 1024

    private val diskCacheDir: File by lazy {
        File(context.cacheDir, DISK_CACHE_DIR_NAME).apply {
            if (!exists()) mkdirs()
        }
    }

    init {
        channel.setMethodCallHandler(this)
    }

    private fun checkBackendAvailable(): Boolean {
        if (!nativeLibLoaded) return false
        return try {
            nativeIsAvailable()
        } catch (t: Throwable) {
            Log.w(TAG, "nativeIsAvailable check failed: ${t.message}")
            false
        }
    }

    /** Direct JNI entry points used by NativeHttpProxyHandler worker threads. */
    internal fun openSmbRangeFile(serverId: String, smbPath: String): NativeSmbRangeOpenResult {
        if (!checkBackendAvailable()) {
            return NativeSmbRangeOpenResult(false, error = nativeLoadError ?: "native_backend_unavailable")
        }
        return try {
            val arr = nativeOpenRangeFile(serverId, smbPath)
            NativeSmbRangeOpenResult(
                ok = arr.getOrNull(0) as? Boolean ?: false,
                fileSize = (arr.getOrNull(1) as? Number)?.toLong() ?: 0L,
                error = arr.getOrNull(2) as? String ?: "",
            )
        } catch (t: Throwable) {
            NativeSmbRangeOpenResult(false, error = t.message ?: t.javaClass.simpleName)
        }
    }

    internal fun readSmbRange(
        serverId: String,
        smbPath: String,
        offset: Long,
        length: Int,
    ): NativeSmbRangeReadResult {
        if (!checkBackendAvailable()) {
            return NativeSmbRangeReadResult(false, error = nativeLoadError ?: "native_backend_unavailable")
        }
        return try {
            val arr = nativeReadRange(serverId, smbPath, offset, length)
            NativeSmbRangeReadResult(
                ok = arr.getOrNull(0) as? Boolean ?: false,
                bytes = arr.getOrNull(1) as? ByteArray ?: ByteArray(0),
                error = arr.getOrNull(2) as? String ?: "",
            )
        } catch (t: Throwable) {
            NativeSmbRangeReadResult(false, error = t.message ?: t.javaClass.simpleName)
        }
    }

    internal fun readSmbRangeIntoDirect(
        serverId: String,
        smbPath: String,
        offset: Long,
        length: Int,
        directBuffer: ByteBuffer,
    ): Triple<Boolean, Int, String> {
        if (!checkBackendAvailable()) {
            return Triple(false, 0, nativeLoadError ?: "native_backend_unavailable")
        }
        return try {
            val arr = nativeReadRangeIntoDirect(serverId, smbPath, offset, length, directBuffer)
            val ok = arr.getOrNull(0) as? Boolean ?: false
            val written = (arr.getOrNull(1) as? Number)?.toInt() ?: 0
            val err = arr.getOrNull(2) as? String ?: ""
            Triple(ok, written, err)
        } catch (t: Throwable) {
            Triple(false, 0, t.message ?: t.javaClass.simpleName)
        }
    }

    internal fun streamSmbRangeToFd(
        serverId: String,
        smbPath: String,
        offset: Long,
        length: Long,
        fd: Int,
    ): Triple<Boolean, Long, String> {
        if (!checkBackendAvailable()) {
            return Triple(false, 0L, nativeLoadError ?: "native_backend_unavailable")
        }
        return try {
            val arr = nativeStreamRangeToFd(serverId, smbPath, offset, length, fd)
            val ok = arr.getOrNull(0) as? Boolean ?: false
            val sent = (arr.getOrNull(1) as? Number)?.toLong() ?: 0L
            val err = arr.getOrNull(2) as? String ?: ""
            Triple(ok, sent, err)
        } catch (t: Throwable) {
            Triple(false, 0L, t.message ?: t.javaClass.simpleName)
        }
    }

    private fun acquireThreadRgbaBuffer(maxEdge: Int): ByteBuffer {
        val needed = maxEdge.coerceAtLeast(64) * maxEdge.coerceAtLeast(64) * 4
        var buf = threadRgbaBuffer.get()
        if (buf == null || buf.capacity() < needed) {
            buf = ByteBuffer.allocateDirect(needed)
            threadRgbaBuffer.set(buf)
        }
        buf.clear()
        return buf
    }

    internal data class NativeZipDirectPageResult(
        val ok: Boolean,
        val buffer: ByteBuffer?,
        val length: Int = 0,
        val error: String = "",
    )

    private fun acquireThreadZipBuffer(neededBytes: Int): ByteBuffer {
        val target = neededBytes.coerceIn(256 * 1024, 32 * 1024 * 1024)
        var buf = threadZipBuffer.get()
        if (buf == null || buf.capacity() < target) {
            // Round up to next 512 KB chunk to minimize reallocations across pages.
            val rounded = ((target + 512 * 1024 - 1) / (512 * 1024)) * (512 * 1024)
            buf = ByteBuffer.allocateDirect(rounded.coerceAtMost(32 * 1024 * 1024))
            threadZipBuffer.set(buf)
        }
        buf.clear()
        return buf
    }

    internal fun readNativeZipPageDirect(token: String, index: Int): NativeZipDirectPageResult? {
        val source = nativeZipSources[token] ?: return null
        val entry = source.entries.getOrNull(index) ?: return null
        if (!checkBackendAvailable()) return NativeZipDirectPageResult(false, null, error = "native_backend_unavailable")
        val estSize = maxOf(entry.uncompressedSize, entry.compressedSize)
            .coerceIn(256L * 1024L, 32L * 1024L * 1024L)
            .toInt()
        if (entry.uncompressedSize > 32L * 1024L * 1024L) {
            return NativeZipDirectPageResult(false, null, error = "page_exceeds_direct_cap")
        }
        return try {
            var directBuf = acquireThreadZipBuffer(estSize)
            var arr = nativeReadZipEntryDirect(
                source.serverId,
                source.smbPath,
                entry.localHeaderOffset,
                entry.compressedSize,
                entry.uncompressedSize,
                entry.compressionMethod,
                directBuf,
            )
            var ok = arr.getOrNull(0) as? Boolean ?: false
            var reportedLen = (arr.getOrNull(1) as? Number)?.toInt() ?: 0
            if (!ok && reportedLen < 0 && -reportedLen <= 32 * 1024 * 1024) {
                directBuf = acquireThreadZipBuffer(-reportedLen)
                arr = nativeReadZipEntryDirect(
                    source.serverId,
                    source.smbPath,
                    entry.localHeaderOffset,
                    entry.compressedSize,
                    entry.uncompressedSize,
                    entry.compressionMethod,
                    directBuf,
                )
                ok = arr.getOrNull(0) as? Boolean ?: false
                reportedLen = (arr.getOrNull(1) as? Number)?.toInt() ?: 0
            }
            val err = arr.getOrNull(2) as? String ?: ""
            if (ok && reportedLen > 0) {
                directBuf.position(0)
                directBuf.limit(reportedLen)
                NativeZipDirectPageResult(true, directBuf, reportedLen, "")
            } else {
                NativeZipDirectPageResult(false, null, 0, err)
            }
        } catch (t: Throwable) {
            NativeZipDirectPageResult(false, null, 0, t.message ?: t.javaClass.simpleName)
        }
    }

    internal fun readNativeZipPage(token: String, index: Int): NativeSmbRangeReadResult? {
        val source = nativeZipSources[token] ?: return null
        val entry = source.entries.getOrNull(index) ?: return null
        if (!checkBackendAvailable()) return NativeSmbRangeReadResult(false, error = "native_backend_unavailable")
        return try {
            val arr = nativeReadZipEntry(
                source.serverId,
                source.smbPath,
                entry.localHeaderOffset,
                entry.compressedSize,
                entry.uncompressedSize,
                entry.compressionMethod,
            )
            NativeSmbRangeReadResult(
                ok = arr.getOrNull(0) as? Boolean ?: false,
                bytes = arr.getOrNull(1) as? ByteArray ?: ByteArray(0),
                error = arr.getOrNull(2) as? String ?: "",
            )
        } catch (t: Throwable) {
            NativeSmbRangeReadResult(false, error = t.message ?: t.javaClass.simpleName)
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "configure" -> {
                val blockSizeKb = (call.argument<Number>("blockSizeKb")?.toInt() ?: 512).coerceIn(256, 1024)
                val maxCacheBlocks = (call.argument<Number>("maxCacheBlocks")?.toInt() ?: 64).coerceIn(8, 256)
                val avioBufferKb = (call.argument<Number>("avioBufferKb")?.toInt() ?: 128).coerceIn(64, 256)
                val probesizeKb = (call.argument<Number>("probesizeKb")?.toInt() ?: 1024).coerceIn(512, 4096)
                val analyzeDurationMs = (call.argument<Number>("analyzeDurationMs")?.toInt() ?: 1000).coerceIn(200, 5000)
                bucketMs = (call.argument<Number>("bucketMs")?.toInt() ?: 1000).coerceIn(250, 5000)
                val pinEdgeBlocks = (call.argument<Number>("pinEdgeBlocks")?.toInt() ?: 2).coerceIn(1, 8)
                val decodeThreads = (call.argument<Number>("decodeThreads")?.toInt() ?: 2).coerceIn(1, 4)
                val diskMb = (call.argument<Number>("maxDiskCacheMb")?.toLong() ?: 128L).coerceIn(16L, 1024L)
                maxDiskCacheBytes = diskMb * 1024L * 1024L

                if (nativeLibLoaded) {
                    try {
                        nativeConfigure(
                            blockSizeKb, maxCacheBlocks, avioBufferKb,
                            probesizeKb, analyzeDurationMs, bucketMs,
                            pinEdgeBlocks, decodeThreads
                        )
                    } catch (t: Throwable) {
                        Log.w(TAG, "nativeConfigure failed: ${t.message}")
                    }
                }
                result.success(null)
            }
            "removeServerConfig" -> {
                val serverId = call.argument<String>("serverId") ?: ""
                if (serverId.isNotEmpty() && nativeLibLoaded) {
                    decodePool.execute {
                        try {
                            nativeRemoveServerConfig(serverId)
                        } catch (t: Throwable) {
                            Log.w(TAG, "nativeRemoveServerConfig failed id=$serverId: ${t.message}")
                        }
                    }
                }
                result.success(null)
            }
            "clearServerConfigs" -> {
                if (nativeLibLoaded) {
                    decodePool.execute {
                        try {
                            nativeReleaseAllSessions()
                            nativeClearServerConfigs()
                        } catch (t: Throwable) {
                            Log.w(TAG, "clear native SMB configs failed: ${t.message}")
                        }
                        nativeZipSources.clear()
                        sessionGenerations.clear()
                    }
                }
                result.success(null)
            }
            "syncSmbConfigs" -> {
                val list = call.argument<List<Map<String, Any?>>>("configs") ?: emptyList()
                if (nativeLibLoaded) {
                    for (m in list) {
                        val id = m["id"] as? String ?: continue
                        val host = m["host"] as? String ?: ""
                        val port = (m["port"] as? Number)?.toInt() ?: 445
                        val share = m["share"] as? String ?: ""
                        val username = m["username"] as? String ?: ""
                        val password = m["password"] as? String ?: ""
                        val domain = m["domain"] as? String ?: ""
                        val timeoutSec = (m["timeoutSec"] as? Number)?.toInt() ?: 30
                        try {
                            nativeUpsertServerConfig(id, host, port, share, username, password, domain, timeoutSec)
                        } catch (t: Throwable) {
                            Log.w(TAG, "nativeUpsertServerConfig failed id=$id: ${t.message}")
                        }
                    }
                }
                result.success(null)
            }
            "probeDuration" -> {
                val sessionKey = call.argument<String>("sessionKey") ?: ""
                val serverId = call.argument<String>("serverId") ?: ""
                val smbPath = call.argument<String>("smbPath") ?: ""
                if (sessionKey.isEmpty() || serverId.isEmpty() || smbPath.isEmpty()) {
                    result.success(0L)
                    return
                }
                if (!checkBackendAvailable()) {
                    result.success(0L)
                    return
                }
                decodePool.execute {
                    val durationMs = try {
                        nativeProbeDurationMs(sessionKey, serverId, smbPath)
                    } catch (t: Throwable) {
                        Log.w(TAG, "nativeProbeDurationMs failed: ${t.message}")
                        0L
                    }
                    mainHandler.post { result.success(durationMs) }
                }
            }
            "extractKeyframe" -> {
                val sessionKey = call.argument<String>("sessionKey") ?: ""
                val serverId = call.argument<String>("serverId") ?: ""
                val smbPath = call.argument<String>("smbPath") ?: ""
                val fileHash = call.argument<String>("fileHash") ?: sha256Short("$serverId|$smbPath")
                val targetMs = (call.argument<Number>("targetMs")?.toLong() ?: 0L).coerceAtLeast(0L)
                val maxEdge = (call.argument<Number>("maxEdge")?.toInt() ?: 320).coerceIn(64, 640)
                val quality = (call.argument<Number>("quality")?.toInt() ?: 78).coerceIn(30, 95)
                val useBucket = call.argument<Boolean>("useBucket") ?: true
                val latestWins = call.argument<Boolean>("latestWins") ?: true

                if (sessionKey.isEmpty() || serverId.isEmpty() || smbPath.isEmpty()) {
                    result.success(mapOf("ok" to false, "reason" to "invalid_args"))
                    return
                }

                // 核心技术点④：时间戳量化 (Bucket) 提升命中率
                val quantizedMs = if (useBucket && bucketMs > 0) {
                    ((targetMs + bucketMs / 2) / bucketMs) * bucketMs
                } else {
                    targetMs
                }

                // 进阶技巧：磁盘二级缓存 (完整 serverId|smbPath SHA-256 + quantizedMs) 优先秒出
                // v3 修复了 v2 对 Base64URL 前缀 take(48) 截断导致的同目录剧集/电影缓存碰撞。
                val cacheKeyHash = sha256Hex16("$serverId|$smbPath")
                val diskFile = File(diskCacheDir, "v3_${cacheKeyHash}_${quantizedMs}.webp")
                if (diskFile.exists() && diskFile.length() > 100L) {
                    try {
                        val cachedBytes = diskFile.readBytes()
                        diskFile.setLastModified(System.currentTimeMillis())
                        Log.d(TAG, "L2 disk cache HIT file=$fileHash bucket=${quantizedMs}ms size=${cachedBytes.size}B")
                        result.success(
                            mapOf(
                                "ok" to true,
                                "source" to "disk_l2",
                                "bytes" to cachedBytes,
                                "keyframePtsMs" to quantizedMs,
                                "elapsedMs" to 0L,
                            )
                        )
                        return
                    } catch (t: Throwable) {
                        Log.w(TAG, "L2 disk cache read failed: ${t.message}")
                    }
                }

                if (!checkBackendAvailable()) {
                    val detail = if (!nativeLibLoaded) {
                        nativeLoadError ?: "native_lib_not_loaded"
                    } else {
                        "compiled_stub_HAVE_LIBSMB2_FFMPEG_0"
                    }
                    result.success(mapOf("ok" to false, "reason" to "native_backend_unavailable", "error" to detail))
                    return
                }

                // 核心技术点④：按需拖动 (latestWins=true) 生成代际并立即取消上一条读取；
                // 后台批量抽帧 (latestWins=false) 不主动取消同会话上尚未完成的请求，避免并发自相取消。
                val genCounter = sessionGenerations.computeIfAbsent(sessionKey) { AtomicLong(1L) }
                val myGen = if (latestWins) {
                    val next = genCounter.incrementAndGet()
                    try {
                        nativeCancelSession(sessionKey)
                    } catch (e: Throwable) {
                        Log.w(TAG, "nativeCancelSession failed ($sessionKey): ${e.message}")
                    }
                    next
                } else {
                    val cur = genCounter.get()
                    if (cur <= 0L) {
                        genCounter.compareAndSet(cur, 1L)
                        genCounter.get()
                    } else {
                        cur
                    }
                }

                decodePool.execute {
                    if (myGen < genCounter.get()) {
                        mainHandler.post {
                            result.success(mapOf("ok" to false, "cancelled" to true, "reason" to "superseded_before_start"))
                        }
                        return@execute
                    }
                    try {
                        val directRgba = acquireThreadRgbaBuffer(maxEdge)
                        val arr = nativeExtractKeyframeDirect(
                            sessionKey, serverId, smbPath, quantizedMs, maxEdge, myGen, directRgba
                        )
                        val ok = (arr.getOrNull(0) as? Boolean) ?: false
                        val cancelled = (arr.getOrNull(1) as? Boolean) ?: false
                        val error = (arr.getOrNull(2) as? String) ?: ""
                        val width = (arr.getOrNull(3) as? Int) ?: 0
                        val height = (arr.getOrNull(4) as? Int) ?: 0
                        val keyPtsMs = (arr.getOrNull(5) as? Long) ?: quantizedMs
                        val durationMs = (arr.getOrNull(6) as? Long) ?: 0L
                        val smbBytesRead = (arr.getOrNull(7) as? Long) ?: 0L
                        val cacheHits = (arr.getOrNull(8) as? Long) ?: 0L
                        val cacheMisses = (arr.getOrNull(9) as? Long) ?: 0L
                        val elapsedMs = (arr.getOrNull(10) as? Long) ?: 0L
                        val fallbackRgba = arr.getOrNull(11) as? ByteArray

                        if (!ok || width <= 0 || height <= 0) {
                            Log.d(TAG, "extractKeyframe miss session=$sessionKey target=${quantizedMs}ms ok=$ok cancel=$cancelled err=$error elapsed=${elapsedMs}ms")
                            mainHandler.post {
                                result.success(
                                    mapOf(
                                        "ok" to false,
                                        "cancelled" to cancelled,
                                        "error" to error,
                                        "elapsedMs" to elapsedMs,
                                    )
                                )
                            }
                            return@execute
                        }

                        val encodedBytes = if (fallbackRgba == null) {
                            encodeDirectRgbaToWebp(directRgba, width, height, quality)
                        } else {
                            encodeRgbaToWebp(fallbackRgba, width, height, quality)
                        }
                        if (encodedBytes != null && encodedBytes.isNotEmpty()) {
                            // 进阶技巧：异步写入磁盘二级缓存（同时按量化时间与真实关键帧时间索引）
                            if (!diskPool.isShutdown) {
                                try {
                                    diskPool.execute {
                                        writeDiskCache(diskFile, encodedBytes)
                                        enforceDiskQuota()
                                    }
                                } catch (t: RejectedExecutionException) {
                                    Log.w(TAG, "diskPool rejected cache write during shutdown: ${t.message}")
                                }
                            }
                            Log.d(TAG, "extractKeyframe OK session=$sessionKey req=${quantizedMs}ms key=${keyPtsMs}ms ${width}x${height} out=${encodedBytes.size}B smbRead=${smbBytesRead}B hits=$cacheHits misses=$cacheMisses elapsed=${elapsedMs}ms")
                            mainHandler.post {
                                result.success(
                                    mapOf(
                                        "ok" to true,
                                        "source" to "libsmb2_avio",
                                        "bytes" to encodedBytes,
                                        "width" to width,
                                        "height" to height,
                                        "keyframePtsMs" to keyPtsMs,
                                        "durationMs" to durationMs,
                                        "smbBytesRead" to smbBytesRead,
                                        "cacheHits" to cacheHits,
                                        "cacheMisses" to cacheMisses,
                                        "elapsedMs" to elapsedMs,
                                    )
                                )
                            }
                        } else {
                            mainHandler.post {
                                result.success(mapOf("ok" to false, "error" to "webp_encode_failed"))
                            }
                        }
                    } catch (t: Throwable) {
                        Log.e(TAG, "extractKeyframe exception: ${t.message}", t)
                        mainHandler.post {
                            result.success(mapOf("ok" to false, "error" to (t.message ?: "unknown")))
                        }
                    }
                }
            }
            "cancelSession" -> {
                val sessionKey = call.argument<String>("sessionKey") ?: ""
                if (sessionKey.isNotEmpty() && nativeLibLoaded) {
                    // Invalidate tasks that have been queued in decodePool but
                    // have not entered JNI yet, then interrupt the active C++ read.
                    sessionGenerations.computeIfAbsent(sessionKey) { AtomicLong(0L) }
                        .incrementAndGet()
                    try {
                        nativeCancelSession(sessionKey)
                    } catch (e: Throwable) {
                        Log.w(TAG, "nativeCancelSession failed ($sessionKey): ${e.message}")
                    }
                }
                result.success(null)
            }
            "releaseSession" -> {
                val sessionKey = call.argument<String>("sessionKey") ?: ""
                if (sessionKey.isNotEmpty() && nativeLibLoaded) {
                    sessionGenerations.remove(sessionKey)
                    decodePool.execute {
                        try {
                            nativeReleaseSession(sessionKey)
                        } catch (e: Throwable) {
                            Log.w(TAG, "nativeReleaseSession failed ($sessionKey): ${e.message}")
                        }
                    }
                }
                result.success(null)
            }
            "clearDiskCache" -> {
                diskPool.execute {
                    synchronized(diskQuotaLock) {
                        try {
                            diskCacheDir.listFiles()?.forEach { it.delete() }
                            Log.i(TAG, "Cleared SMB2 AVIO L2 disk cache")
                        } catch (t: Throwable) {
                            Log.w(TAG, "clearDiskCache error: ${t.message}")
                        }
                    }
                    mainHandler.post { result.success(null) }
                }
            }

            "listShares" -> {
                val serverId = call.argument<String>("serverId") ?: ""
                if (serverId.isEmpty() || !checkBackendAvailable()) {
                    val detail = if (!nativeLibLoaded) (nativeLoadError ?: "native_lib_not_loaded") else "native_backend_unavailable"
                    result.success(mapOf("ok" to false, "error" to detail))
                    return
                }
                decodePool.execute {
                    try {
                        val arr = nativeListShares(serverId)
                        val ok = (arr.getOrNull(0) as? Boolean) ?: false
                        val error = (arr.getOrNull(1) as? String) ?: ""
                        val elapsedMs = (arr.getOrNull(2) as? Long) ?: 0L
                        val shares = (arr.getOrNull(3) as? Array<*>)?.mapNotNull { it as? String } ?: emptyList()
                        Log.d(TAG, "listShares server=$serverId ok=$ok count=${shares.size} elapsed=${elapsedMs}ms err=$error")
                        mainHandler.post {
                            result.success(mapOf("ok" to ok, "error" to error, "elapsedMs" to elapsedMs, "shares" to shares))
                        }
                    } catch (t: Throwable) {
                        mainHandler.post { result.success(mapOf("ok" to false, "error" to (t.message ?: "unknown"))) }
                    }
                }
            }
            "listDirectory" -> {
                val serverId = call.argument<String>("serverId") ?: ""
                val relativePath = call.argument<String>("relativePath") ?: ""
                if (serverId.isEmpty() || !checkBackendAvailable()) {
                    val detail = if (!nativeLibLoaded) (nativeLoadError ?: "native_lib_not_loaded") else "native_backend_unavailable"
                    result.success(mapOf("ok" to false, "error" to detail))
                    return
                }
                decodePool.execute {
                    try {
                        val arr = nativeListDirectory(serverId, relativePath)
                        val ok = (arr.getOrNull(0) as? Boolean) ?: false
                        val error = (arr.getOrNull(1) as? String) ?: ""
                        val elapsedMs = (arr.getOrNull(2) as? Long) ?: 0L
                        val rawRows = arr.getOrNull(3) as? Array<*>
                        val entries = mutableListOf<Map<String, Any>>()
                        rawRows?.forEach { r ->
                            val row = r as? Array<*> ?: return@forEach
                            val name = row.getOrNull(0) as? String ?: return@forEach
                            val isDir = (row.getOrNull(1) as? Boolean) ?: false
                            val size = (row.getOrNull(2) as? Long) ?: 0L
                            val modMs = (row.getOrNull(3) as? Long) ?: 0L
                            entries.add(mapOf("name" to name, "isDirectory" to isDir, "size" to size, "modifiedMs" to modMs))
                        }
                        Log.d(TAG, "listDirectory server=$serverId path=$relativePath ok=$ok count=${entries.size} elapsed=${elapsedMs}ms err=$error")
                        mainHandler.post {
                            result.success(mapOf("ok" to ok, "error" to error, "elapsedMs" to elapsedMs, "entries" to entries))
                        }
                    } catch (t: Throwable) {
                        mainHandler.post { result.success(mapOf("ok" to false, "error" to (t.message ?: "unknown"))) }
                    }
                }
            }
            "downloadToFile" -> {
                val serverId = call.argument<String>("serverId") ?: ""
                val smbPath = call.argument<String>("smbPath") ?: ""
                val destPath = call.argument<String>("destPath") ?: ""
                if (serverId.isEmpty() || smbPath.isEmpty() || destPath.isEmpty() || !checkBackendAvailable()) {
                    val detail = if (!nativeLibLoaded) (nativeLoadError ?: "native_lib_not_loaded") else "native_backend_unavailable"
                    result.success(mapOf("ok" to false, "error" to detail))
                    return
                }
                decodePool.execute {
                    try {
                        val arr = nativeDownloadToFile(serverId, smbPath, destPath)
                        val ok = (arr.getOrNull(0) as? Boolean) ?: false
                        val error = (arr.getOrNull(1) as? String) ?: ""
                        val bytes = (arr.getOrNull(2) as? Long) ?: 0L
                        val total = (arr.getOrNull(3) as? Long) ?: 0L
                        val elapsedMs = (arr.getOrNull(4) as? Long) ?: 0L
                        Log.d(TAG, "downloadToFile server=$serverId path=$smbPath ok=$ok bytes=$bytes elapsed=${elapsedMs}ms err=$error")
                        mainHandler.post {
                            result.success(mapOf("ok" to ok, "error" to error, "bytes" to bytes, "total" to total, "elapsedMs" to elapsedMs))
                        }
                    } catch (t: Throwable) {
                        mainHandler.post { result.success(mapOf("ok" to false, "error" to (t.message ?: "unknown"))) }
                    }
                }
            }
            "openRangeFile" -> {
                val serverId = call.argument<String>("serverId") ?: ""
                val smbPath = call.argument<String>("smbPath") ?: ""
                if (serverId.isEmpty() || smbPath.isEmpty() || !checkBackendAvailable()) {
                    result.success(mapOf("ok" to false, "error" to "invalid_args_or_native_backend_unavailable"))
                    return
                }
                decodePool.execute {
                    val opened = openSmbRangeFile(serverId, smbPath)
                    mainHandler.post {
                        result.success(mapOf("ok" to opened.ok, "fileSize" to opened.fileSize, "error" to opened.error))
                    }
                }
            }
            "readRange" -> {
                val serverId = call.argument<String>("serverId") ?: ""
                val smbPath = call.argument<String>("smbPath") ?: ""
                val offset = (call.argument<Number>("offset")?.toLong() ?: -1L)
                val length = (call.argument<Number>("length")?.toInt() ?: 0)
                if (serverId.isEmpty() || smbPath.isEmpty() || offset < 0 || length <= 0 || length > 4 * 1024 * 1024 || !checkBackendAvailable()) {
                    result.success(mapOf("ok" to false, "error" to "invalid_args_or_native_backend_unavailable"))
                    return
                }
                decodePool.execute {
                    val read = readSmbRange(serverId, smbPath, offset, length)
                    mainHandler.post {
                        result.success(mapOf("ok" to read.ok, "bytes" to read.bytes, "error" to read.error))
                    }
                }
            }
            "releaseRangeFile" -> {
                val serverId = call.argument<String>("serverId") ?: ""
                val smbPath = call.argument<String>("smbPath") ?: ""
                if (serverId.isEmpty() || smbPath.isEmpty() || !checkBackendAvailable()) {
                    result.success(null)
                    return
                }
                decodePool.execute {
                    try {
                        nativeReleaseRangeFile(serverId, smbPath)
                    } catch (t: Throwable) {
                        Log.d(TAG, "release native range reader failed: ${t.message}")
                    }
                    mainHandler.post { result.success(null) }
                }
            }
            "readZipEntry" -> {
                val serverId = call.argument<String>("serverId") ?: ""
                val smbPath = call.argument<String>("smbPath") ?: ""
                val localHeaderOffset = call.argument<Number>("localHeaderOffset")?.toLong() ?: -1L
                val compressedSize = call.argument<Number>("compressedSize")?.toLong() ?: -1L
                val uncompressedSize = call.argument<Number>("uncompressedSize")?.toLong() ?: -1L
                val compressionMethod = call.argument<Number>("compressionMethod")?.toInt() ?: -1
                if (serverId.isEmpty() || smbPath.isEmpty() || localHeaderOffset < 0 ||
                    compressedSize < 0 || compressedSize > 64L * 1024 * 1024 ||
                    uncompressedSize < 0 || uncompressedSize > 64L * 1024 * 1024 ||
                    (compressionMethod != 0 && compressionMethod != 8) || !checkBackendAvailable()) {
                    result.success(mapOf("ok" to false, "error" to "invalid_zip_entry_or_native_backend_unavailable"))
                    return
                }
                decodePool.execute {
                    val arr = try {
                        nativeReadZipEntry(
                            serverId, smbPath, localHeaderOffset, compressedSize,
                            uncompressedSize, compressionMethod,
                        )
                    } catch (t: Throwable) {
                        arrayOf<Any?>(false, null, t.message ?: t.javaClass.simpleName)
                    }
                    val ok = arr.getOrNull(0) as? Boolean ?: false
                    val bytes = arr.getOrNull(1) as? ByteArray ?: ByteArray(0)
                    val error = arr.getOrNull(2) as? String ?: ""
                    mainHandler.post {
                        result.success(mapOf("ok" to ok, "bytes" to bytes, "error" to error))
                    }
                }
            }
            "readZipEntryThumb" -> {
                val serverId = call.argument<String>("serverId") ?: ""
                val smbPath = call.argument<String>("smbPath") ?: ""
                val localHeaderOffset = call.argument<Number>("localHeaderOffset")?.toLong() ?: -1L
                val compressedSize = call.argument<Number>("compressedSize")?.toLong() ?: -1L
                val uncompressedSize = call.argument<Number>("uncompressedSize")?.toLong() ?: -1L
                val compressionMethod = call.argument<Number>("compressionMethod")?.toInt() ?: -1
                val targetShortEdge = (call.argument<Number>("targetShortEdge")?.toInt() ?: 320).coerceIn(64, 1024)
                val quality = (call.argument<Number>("quality")?.toInt() ?: 75).coerceIn(30, 95)
                if (serverId.isEmpty() || smbPath.isEmpty() || localHeaderOffset < 0 ||
                    compressedSize < 0 || compressedSize > 64L * 1024 * 1024 ||
                    uncompressedSize < 0 || uncompressedSize > 64L * 1024 * 1024 ||
                    (compressionMethod != 0 && compressionMethod != 8) || !checkBackendAvailable()) {
                    result.success(mapOf("ok" to false, "error" to "invalid_zip_entry_or_native_backend_unavailable"))
                    return
                }
                decodePool.execute {
                    val arr = try {
                        nativeReadZipEntry(
                            serverId, smbPath, localHeaderOffset, compressedSize,
                            uncompressedSize, compressionMethod,
                        )
                    } catch (t: Throwable) {
                        arrayOf<Any?>(false, null, t.message ?: t.javaClass.simpleName)
                    }
                    val ok = arr.getOrNull(0) as? Boolean ?: false
                    val rawBytes = arr.getOrNull(1) as? ByteArray
                    val error = arr.getOrNull(2) as? String ?: ""
                    if (!ok || rawBytes == null || rawBytes.isEmpty()) {
                        mainHandler.post {
                            result.success(mapOf("ok" to false, "error" to error))
                        }
                        return@execute
                    }
                    // 原生解码时直接缩放并输出 320p JPEG，原图留在 JVM/Native 内部当场释放不回传 Dart
                    val thumbBytes = try {
                        ComicCoverEncoder.encodeToThumbnailJpeg(rawBytes, targetShortEdge, quality)
                    } catch (t: Throwable) {
                        Log.w(TAG, "readZipEntryThumb encode failed path=$smbPath: ${t.message}")
                        null
                    }
                    mainHandler.post {
                        if (thumbBytes != null && thumbBytes.isNotEmpty()) {
                            result.success(mapOf("ok" to true, "bytes" to thumbBytes, "error" to ""))
                        } else {
                            result.success(mapOf("ok" to false, "error" to "thumb_encode_failed"))
                        }
                    }
                }
            }
            "registerNativeZipSource" -> {
                val token = call.argument<String>("token") ?: ""
                val serverId = call.argument<String>("serverId") ?: ""
                val smbPath = call.argument<String>("smbPath") ?: ""
                val rawEntries = call.argument<List<Map<String, Any?>>>("entries") ?: emptyList()
                if (token.isEmpty() || serverId.isEmpty() || smbPath.isEmpty() || rawEntries.isEmpty() || rawEntries.size > 100000) {
                    result.success(mapOf("ok" to false, "error" to "invalid_zip_source"))
                    return
                }
                val entries = rawEntries.mapNotNull { row ->
                    val offset = (row["localHeaderOffset"] as? Number)?.toLong() ?: return@mapNotNull null
                    val compressed = (row["compressedSize"] as? Number)?.toLong() ?: return@mapNotNull null
                    val uncompressed = (row["uncompressedSize"] as? Number)?.toLong() ?: return@mapNotNull null
                    val method = (row["compressionMethod"] as? Number)?.toInt() ?: return@mapNotNull null
                    if (offset < 0 || compressed < 0 || compressed > 64L * 1024 * 1024 ||
                        uncompressed < 0 || uncompressed > 64L * 1024 * 1024 ||
                        (method != 0 && method != 8)) return@mapNotNull null
                    val name = row["name"] as? String ?: ""
                    NativeZipPageEntry(name, offset, compressed, uncompressed, method)
                }
                if (entries.size != rawEntries.size) {
                    result.success(mapOf("ok" to false, "error" to "invalid_zip_entry_metadata"))
                    return
                }
                nativeZipSources[token] = NativeZipPageSource(serverId, smbPath, entries)
                result.success(mapOf("ok" to true, "pageCount" to entries.size))
            }
            "unregisterNativeZipSource" -> {
                val token = call.argument<String>("token") ?: ""
                val source = nativeZipSources.remove(token)
                if (source != null && checkBackendAvailable()) {
                    decodePool.execute {
                        try {
                            nativeReleaseRangeFile(source.serverId, source.smbPath)
                        } catch (t: Throwable) {
                            Log.d(TAG, "release native ZIP reader failed: ${t.message}")
                        }
                    }
                }
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun acquireReusableBitmap(width: Int, height: Int): Bitmap {
        val cached = threadKeyframeBitmap.get()
        if (cached != null && !cached.isRecycled && cached.width == width && cached.height == height) {
            return cached
        }
        cached?.recycle()
        val created = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
        threadKeyframeBitmap.set(created)
        return created
    }

    private fun encodeDirectRgbaToWebp(rgba: ByteBuffer, width: Int, height: Int, quality: Int): ByteArray? {
        val expectedBytes = width * height * 4
        if (width <= 0 || height <= 0 || rgba.capacity() < expectedBytes) {
            Log.w(TAG, "encodeDirectRgbaToWebp invalid buffer: ${width}x${height} cap=${rgba.capacity()} expected=$expectedBytes")
            return null
        }
        return try {
            rgba.clear()
            rgba.limit(expectedBytes)
            val bmp = acquireReusableBitmap(width, height)
            bmp.copyPixelsFromBuffer(rgba)
            val baos = ByteArrayOutputStream(16 * 1024)
            val fmt = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                Bitmap.CompressFormat.WEBP_LOSSY
            } else {
                @Suppress("DEPRECATION")
                Bitmap.CompressFormat.WEBP
            }
            if (!bmp.compress(fmt, quality, baos) || baos.size() == 0) {
                Log.w(TAG, "encodeDirectRgbaToWebp compress failed or empty: ${width}x${height}")
                return null
            }
            baos.toByteArray()
        } catch (t: Throwable) {
            Log.w(TAG, "encodeDirectRgbaToWebp error: ${t.message}")
            null
        }
    }

    private fun encodeRgbaToWebp(rgba: ByteArray, width: Int, height: Int, quality: Int): ByteArray? {
        val expectedBytes = width * height * 4
        if (width <= 0 || height <= 0 || rgba.size < expectedBytes) {
            Log.w(TAG, "encodeRgbaToWebp invalid buffer: ${width}x${height} len=${rgba.size} expected=$expectedBytes")
            return null
        }
        var bmp: Bitmap? = null
        return try {
            bmp = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
            bmp.copyPixelsFromBuffer(ByteBuffer.wrap(rgba, 0, expectedBytes))
            val baos = ByteArrayOutputStream(16 * 1024)
            val fmt = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                Bitmap.CompressFormat.WEBP_LOSSY
            } else {
                @Suppress("DEPRECATION")
                Bitmap.CompressFormat.WEBP
            }
            if (!bmp.compress(fmt, quality, baos) || baos.size() == 0) {
                Log.w(TAG, "encodeRgbaToWebp compress failed or empty: ${width}x${height}")
                return null
            }
            baos.toByteArray()
        } catch (t: Throwable) {
            Log.w(TAG, "encodeRgbaToWebp error: ${t.message}")
            null
        } finally {
            bmp?.recycle()
        }
    }

    private fun writeDiskCache(file: File, bytes: ByteArray) {
        try {
            val tmp = File(file.parentFile, "${file.name}.${Thread.currentThread().id}.tmp")
            tmp.writeBytes(bytes)
            if (file.exists()) file.delete()
            if (!tmp.renameTo(file)) {
                tmp.delete()
            }
        } catch (t: Throwable) {
            Log.w(TAG, "writeDiskCache failed: ${t.message}")
        }
    }

    private fun enforceDiskQuota() {
        synchronized(diskQuotaLock) {
        try {
            val files = diskCacheDir.listFiles()?.filter { it.isFile && !it.name.endsWith(".tmp") } ?: return
            var total = files.sumOf { it.length() }
            if (total <= maxDiskCacheBytes) return
            val sorted = files.sortedBy { it.lastModified() }
            for (f in sorted) {
                if (total <= maxDiskCacheBytes) break
                val len = f.length()
                if (f.delete()) {
                    total -= len
                }
            }
        } catch (t: Throwable) {
            Log.w(TAG, "enforceDiskQuota failed: ${t.message}")
        }
        }
    }

    private fun sha256Short(input: String): String {
        val md = MessageDigest.getInstance("SHA-256")
        val digest = md.digest(input.toByteArray())
        return digest.take(10).joinToString("") { "%02x".format(it) }
    }

    private fun sha256Hex16(input: String): String {
        val md = MessageDigest.getInstance("SHA-256")
        val digest = md.digest(input.toByteArray())
        return digest.take(16).joinToString("") { "%02x".format(it) }
    }

    private fun safeStem(raw: String): String {
        return raw.replace(Regex("[^a-zA-Z0-9_-]"), "_").take(48)
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        if (nativeLibLoaded) {
            nativeZipSources.values.forEach { source ->
                try {
                    nativeReleaseRangeFile(source.serverId, source.smbPath)
                } catch (e: Throwable) {
                    Log.w(TAG, "nativeReleaseRangeFile failed (${source.smbPath}): ${e.message}")
                }
            }
        }
        nativeZipSources.clear()
        if (nativeLibLoaded) {
            try {
                nativeReleaseAllSessions()
            } catch (e: Throwable) {
                Log.w(TAG, "nativeReleaseAllSessions failed: ${e.message}")
            }
        }
        decodePool.shutdown()
        diskPool.shutdown()
    }
}
