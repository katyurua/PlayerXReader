package com.katyurua.playerxreader

import android.os.Handler
import android.os.Looper
import com.hierynomus.msdtyp.AccessMask
import com.hierynomus.mssmb2.SMB2CreateDisposition
import com.hierynomus.mssmb2.SMB2ShareAccess
import com.hierynomus.smbj.SMBClient
import com.hierynomus.smbj.SmbConfig
import com.hierynomus.smbj.auth.AuthenticationContext
import com.hierynomus.smbj.connection.Connection
import com.hierynomus.smbj.session.Session
import com.hierynomus.smbj.share.DiskShare
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.OutputStream
import java.util.EnumSet
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.ArrayDeque
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.min

/**
 * Android 原生 SMB 加速引擎（功能 5）：
 * 基于 smbj + Android Conscrypt/BoringSSL 硬件 AES-GCM 加速加密传输；
 * 同时可供 NativeHttpProxyHandler（功能 6 方案 B）直接调用，实现 SMB 零跨界直通吐流。
 */
class NativeSmbHandler(messenger: BinaryMessenger) : MethodChannel.MethodCallHandler {
    companion object {
        private const val CHANNEL = "com.katyurua.playerxreader/native_smb"
    }

    data class SmbServerCfg(
        val id: String,
        val host: String,
        val port: Int,
        val share: String,
        val username: String,
        val password: String,
        val domain: String,
        val seal: Boolean,
        val timeoutSec: Int,
    )

    private class PooledShare(
        val client: SMBClient,
        val connection: Connection,
        val session: Session,
        val share: DiskShare,
    ) {
        fun closeQuietly() {
            try { share.close() } catch (_: Throwable) {}
            try { session.close() } catch (_: Throwable) {}
            try { connection.close() } catch (_: Throwable) {}
            try { client.close() } catch (_: Throwable) {}
        }
    }

    private val channel = MethodChannel(messenger, CHANNEL)
    private val mainHandler = Handler(Looper.getMainLooper())
    private val executor = Executors.newCachedThreadPool()
    private val configs = ConcurrentHashMap<String, SmbServerCfg>()
    private val shares = ConcurrentHashMap<String, PooledShare>()

    private class CachedFileHandle(
        val file: com.hierynomus.smbj.share.File,
        var lastUsedMs: Long,
    )

    private class PipeChunk(
        val buf: ByteArray,
        val len: Int,
    )

    private val filePoolLock = Any()
    private val filePool = LinkedHashMap<String, ArrayDeque<CachedFileHandle>>(16, 0.75f, true)
    private val maxPooledFiles = 8
    private val fileHandleTtlMs = 15_000L

    private fun borrowFile(serverId: String, rawPath: String): Pair<String, com.hierynomus.smbj.share.File>? {
        val cfg = configs[serverId] ?: return null
        val relPath = normalizeShareRelativePath(cfg, rawPath)
        val poolKey = "$serverId|$relPath"
        val now = System.currentTimeMillis()
        synchronized(filePoolLock) {
            pruneExpiredFilesLocked(now)
            val deque = filePool[poolKey]
            while (deque != null && deque.isNotEmpty()) {
                val entry = deque.removeLast()
                if (now - entry.lastUsedMs <= fileHandleTtlMs) {
                    return poolKey to entry.file
                }
                try { entry.file.close() } catch (_: Throwable) {}
            }
        }
        val share = getOrConnectShare(serverId) ?: return null
        val opened = share.openFile(
            relPath,
            EnumSet.of(AccessMask.GENERIC_READ),
            null,
            SMB2ShareAccess.ALL,
            SMB2CreateDisposition.FILE_OPEN,
            null
        )
        return poolKey to opened
    }

    private fun releaseFile(poolKey: String, file: com.hierynomus.smbj.share.File, broken: Boolean) {
        if (broken) {
            try { file.close() } catch (_: Throwable) {}
            return
        }
        val now = System.currentTimeMillis()
        synchronized(filePoolLock) {
            pruneExpiredFilesLocked(now)
            var total = 0
            for (d in filePool.values) total += d.size
            while (total >= maxPooledFiles && filePool.isNotEmpty()) {
                val oldestKey = filePool.keys.firstOrNull() ?: break
                val dq = filePool[oldestKey]
                if (dq != null && dq.isNotEmpty()) {
                    val evicted = dq.removeFirst()
                    try { evicted.file.close() } catch (_: Throwable) {}
                    total--
                    if (dq.isEmpty()) filePool.remove(oldestKey)
                } else {
                    filePool.remove(oldestKey)
                }
            }
            val deque = filePool.getOrPut(poolKey) { ArrayDeque() }
            deque.addLast(CachedFileHandle(file, now))
        }
    }

    private fun pruneExpiredFilesLocked(now: Long) {
        val it = filePool.entries.iterator()
        while (it.hasNext()) {
            val dq = it.next().value
            while (dq.isNotEmpty() && now - dq.peekFirst().lastUsedMs > fileHandleTtlMs) {
                try { dq.removeFirst().file.close() } catch (_: Throwable) {}
            }
            if (dq.isEmpty()) it.remove()
        }
    }

    private fun closePooledFilesForServer(serverId: String) {
        val prefix = "$serverId|"
        synchronized(filePoolLock) {
            val it = filePool.entries.iterator()
            while (it.hasNext()) {
                val e = it.next()
                if (e.key.startsWith(prefix)) {
                    while (e.value.isNotEmpty()) {
                        try { e.value.removeFirst().file.close() } catch (_: Throwable) {}
                    }
                    it.remove()
                }
            }
        }
    }

    private fun clearAllPooledFiles() {
        synchronized(filePoolLock) {
            for (dq in filePool.values) {
                while (dq.isNotEmpty()) {
                    try { dq.removeFirst().file.close() } catch (_: Throwable) {}
                }
            }
            filePool.clear()
        }
    }

    @Volatile
    var enabled: Boolean = false
        private set

    init {
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "setEnabled" -> {
                val next = call.argument<Boolean>("enabled") ?: false
                enabled = next
                if (!next) {
                    executor.execute { clearAllShares() }
                }
                result.success(null)
            }
            "syncSmbConfigs" -> {
                val list = call.argument<List<Map<String, Any?>>>("configs") ?: emptyList()
                for (m in list) {
                    val id = m["id"] as? String ?: continue
                    val cfg = SmbServerCfg(
                        id = id,
                        host = m["host"] as? String ?: "",
                        port = (m["port"] as? Number)?.toInt() ?: 445,
                        share = (m["share"] as? String ?: "").trim('/'),
                        username = m["username"] as? String ?: "",
                        password = m["password"] as? String ?: "",
                        domain = m["domain"] as? String ?: "",
                        seal = m["seal"] as? Boolean ?: false,
                        timeoutSec = (m["timeoutSec"] as? Number)?.toInt() ?: 30,
                    )
                    val prev = configs.put(id, cfg)
                    if (prev != cfg) {
                        shares.remove(id)?.closeQuietly()
                    }
                }
                result.success(null)
            }
            "clearConnections" -> {
                executor.execute { clearAllShares() }
                result.success(null)
            }
            "readFileRange" -> {
                val serverId = call.argument<String>("serverId") ?: ""
                val smbPath = call.argument<String>("path") ?: ""
                val offset = (call.argument<Number>("offset")?.toLong()) ?: 0L
                val length = (call.argument<Number>("length")?.toInt()) ?: 0
                if (!enabled || serverId.isEmpty() || smbPath.isEmpty() || length <= 0) {
                    result.success(null)
                    return
                }
                executor.execute {
                    try {
                        val bytes = readRange(serverId, smbPath, offset, length)
                        mainHandler.post { result.success(bytes) }
                    } catch (_: Throwable) {
                        mainHandler.post { result.success(null) }
                    }
                }
            }
            else -> result.notImplemented()
        }
    }

    fun isReadyFor(serverId: String): Boolean = enabled && configs.containsKey(serverId)

    fun openFileForDataSource(serverId: String, rawPath: String): com.hierynomus.smbj.share.File? {
        val cfg = configs[serverId] ?: return null
        val relPath = normalizeShareRelativePath(cfg, rawPath)
        val share = getOrConnectShare(serverId) ?: return null
        return share.openFile(
            relPath,
            EnumSet.of(AccessMask.GENERIC_READ),
            null,
            SMB2ShareAccess.ALL,
            SMB2CreateDisposition.FILE_OPEN,
            null
        )
    }

    fun invalidateShare(serverId: String) {
        closePooledFilesForServer(serverId)
        shares.remove(serverId)?.closeQuietly()
    }

    @Synchronized
    private fun getOrConnectShare(serverId: String): DiskShare? {
        val cfg = configs[serverId] ?: return null
        if (cfg.host.isEmpty() || cfg.share.isEmpty()) return null
        val existing = shares[serverId]
        if (existing != null && existing.connection.isConnected && existing.share.isConnected) {
            return existing.share
        }
        existing?.closeQuietly()
        shares.remove(serverId)

        val smbCfg = SmbConfig.builder()
            .withEncryptData(cfg.seal)
            .withDfsEnabled(true)
            .withTimeout(cfg.timeoutSec.toLong(), TimeUnit.SECONDS)
            .withSoTimeout(cfg.timeoutSec.toLong(), TimeUnit.SECONDS)
            .build()
        val client = SMBClient(smbCfg)
        val conn = client.connect(cfg.host, cfg.port)
        val auth = if (cfg.username.isEmpty()) {
            AuthenticationContext.anonymous()
        } else {
            AuthenticationContext(cfg.username, cfg.password.toCharArray(), cfg.domain)
        }
        val session = conn.authenticate(auth)
        val diskShare = session.connectShare(cfg.share) as? DiskShare
            ?: throw IllegalStateException("Share is not DiskShare: ${cfg.share}")
        shares[serverId] = PooledShare(client, conn, session, diskShare)
        return diskShare
    }

    private fun normalizeShareRelativePath(cfg: SmbServerCfg, rawPath: String): String {
        var p = rawPath.replace('\\', '/').trimStart('/')
        if (cfg.share.isNotEmpty() && p.startsWith("${cfg.share}/")) {
            p = p.substring(cfg.share.length + 1)
        }
        return p.replace('/', '\\')
    }

    fun readRange(serverId: String, rawPath: String, offset: Long, length: Int): ByteArray? {
        val borrowed = borrowFile(serverId, rawPath) ?: return null
        val (poolKey, file) = borrowed
        var broken = false
        return try {
            val buf = ByteArray(length)
            var totalRead = 0
            while (totalRead < length) {
                val n = file.read(buf, offset + totalRead, totalRead, length - totalRead)
                if (n <= 0) break
                totalRead += n
            }
            if (totalRead == length) buf else buf.copyOf(totalRead)
        } catch (e: Throwable) {
            broken = true
            throw e
        } finally {
            releaseFile(poolKey, file, broken)
        }
    }

    fun streamRangeTo(
        serverId: String,
        rawPath: String,
        start: Long,
        end: Long,
        out: OutputStream,
    ): Boolean {
        return try {
            val borrowed = borrowFile(serverId, rawPath) ?: return false
            val (poolKey, file) = borrowed
            val totalBytes = end - start + 1
            var smbBroken = false
            try {
                if (totalBytes <= 512L * 1024) {
                    var offset = start
                    val buf = ByteArray(256 * 1024)
                    while (offset <= end) {
                        val toRead = min(buf.size.toLong(), end - offset + 1).toInt()
                        val n = try {
                            file.read(buf, offset, 0, toRead)
                        } catch (e: Throwable) {
                            smbBroken = true
                            throw e
                        }
                        if (n <= 0) break
                        out.write(buf, 0, n)
                        offset += n
                    }
                    out.flush()
                    true
                } else {
                    // 异步流水线双缓冲：后台线程预读 SMB 块入队，当前线程并发写入本地 Socket
                    val queue = ArrayBlockingQueue<PipeChunk>(2)
                    val cancelled = AtomicBoolean(false)
                    val producerDone = CountDownLatch(1)
                    var producerSmbError: Throwable? = null

                    executor.execute {
                        try {
                            var offset = start
                            val chunkSize = 256 * 1024L
                            while (offset <= end && !cancelled.get()) {
                                val toRead = min(chunkSize, end - offset + 1).toInt()
                                val buf = ByteArray(toRead)
                                var readTotal = 0
                                while (readTotal < toRead && !cancelled.get()) {
                                    val n = file.read(buf, offset + readTotal, readTotal, toRead - readTotal)
                                    if (n <= 0) break
                                    readTotal += n
                                }
                                if (readTotal <= 0) break
                                val chunk = PipeChunk(buf, readTotal)
                                while (!cancelled.get()) {
                                    if (queue.offer(chunk, 150, TimeUnit.MILLISECONDS)) break
                                }
                                offset += readTotal
                            }
                            while (!cancelled.get()) {
                                if (queue.offer(PipeChunk(ByteArray(0), -1), 150, TimeUnit.MILLISECONDS)) break
                            }
                        } catch (e: Throwable) {
                            producerSmbError = e
                            smbBroken = true
                            queue.offer(PipeChunk(ByteArray(0), -1))
                        } finally {
                            producerDone.countDown()
                        }
                    }

                    try {
                        while (true) {
                            val chunk = queue.take()
                            if (chunk.len < 0) break
                            out.write(chunk.buf, 0, chunk.len)
                        }
                        out.flush()
                        producerSmbError == null
                    } catch (_: Throwable) {
                        cancelled.set(true)
                        queue.clear()
                        false
                    } finally {
                        cancelled.set(true)
                        queue.clear()
                        try { producerDone.await(5, TimeUnit.SECONDS) } catch (_: Throwable) {}
                    }
                }
            } finally {
                releaseFile(poolKey, file, smbBroken)
            }
        } catch (_: Throwable) {
            closePooledFilesForServer(serverId)
            shares.remove(serverId)?.closeQuietly()
            false
        }
    }

    private fun clearAllShares() {
        clearAllPooledFiles()
        val all = shares.values.toList()
        shares.clear()
        for (ps in all) {
            ps.closeQuietly()
        }
    }
}
