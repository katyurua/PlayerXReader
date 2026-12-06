package com.katyurua.playerxreader

import android.os.Handler
import android.os.Looper
import com.hierynomus.msdtyp.AccessMask
import com.hierynomus.msfscc.FileAttributes
import com.hierynomus.mssmb2.SMB2CreateDisposition
import com.hierynomus.mssmb2.SMB2ImpersonationLevel
import com.hierynomus.mssmb2.SMB2ShareAccess
import com.hierynomus.smbj.SMBClient
import com.hierynomus.smbj.SmbConfig
import com.hierynomus.smbj.auth.AuthenticationContext
import com.hierynomus.smbj.connection.Connection
import com.hierynomus.smbj.session.Session
import com.hierynomus.smbj.share.DiskShare
import com.hierynomus.smbj.share.File
import com.hierynomus.smbj.share.PipeShare
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.OutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.charset.StandardCharsets
import java.util.EnumSet
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import kotlin.math.max
import kotlin.math.min

/**
 * 全功能 Android 原生 SMB 引擎（基于 smbj + Android Conscrypt 硬件 AES-GCM）：
 * 1) 多连接池（workers 路并发槽 + 独立元数据专用连接，避免后台看漫画/拉视频阻塞前台翻目录）；
 * 2) 支持 IPC$/srvsvc NetrShareEnumAll 枚举 NAS 共享目录；
 * 3) 支持目录列举、单文件读取、随机分块读取与原生代理直通吐流。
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
        val workers: Int,
    )

    private class ShareConn(
        val client: SMBClient,
        val connection: Connection,
        val session: Session,
        val share: DiskShare,
    ) {
        fun isAlive(): Boolean = connection.isConnected && share.isConnected
        fun closeQuietly() {
            try { share.close() } catch (_: Throwable) {}
            try { session.close() } catch (_: Throwable) {}
            try { connection.close() } catch (_: Throwable) {}
            try { client.close() } catch (_: Throwable) {}
        }
    }

    private class ServerPool(val cfg: SmbServerCfg) {
        private val rr = AtomicInteger(0)
        private val slots = arrayOfNulls<ShareConn>(cfg.workers.coerceIn(1, 8))
        private val slotLocks = Array(slots.size) { Any() }
        private var metaSlot: ShareConn? = null
        private val metaLock = Any()

        private fun connectNew(): ShareConn {
            val smbCfg = SmbConfig.builder()
                .withEncryptData(cfg.seal)
                .withDfsEnabled(true)
                .withTimeout(cfg.timeoutSec.toLong(), TimeUnit.SECONDS)
                .withSoTimeout(cfg.timeoutSec.toLong(), TimeUnit.SECONDS)
                .build()
            val client = SMBClient(smbCfg)
            try {
                val conn = client.connect(cfg.host, cfg.port)
                val auth = if (cfg.username.isEmpty() || cfg.username.equals("guest", ignoreCase = true)) {
                    AuthenticationContext.guest()
                } else {
                    AuthenticationContext(cfg.username, cfg.password.toCharArray(), cfg.domain)
                }
                val session = conn.authenticate(auth)
                val diskShare = session.connectShare(cfg.share) as? DiskShare
                    ?: throw IllegalStateException("Share is not DiskShare: ${cfg.share}")
                return ShareConn(client, conn, session, diskShare)
            } catch (t: Throwable) {
                try { client.close() } catch (_: Throwable) {}
                throw t
            }
        }

        fun getDataShare(): DiskShare {
            val idx = Math.floorMod(rr.getAndIncrement(), slots.size)
            synchronized(slotLocks[idx]) {
                val existing = slots[idx]
                if (existing != null && existing.isAlive()) {
                    return existing.share
                }
                existing?.closeQuietly()
                val fresh = connectNew()
                slots[idx] = fresh
                return fresh.share
            }
        }

        fun getMetaShare(): DiskShare {
            synchronized(metaLock) {
                val existing = metaSlot
                if (existing != null && existing.isAlive()) {
                    return existing.share
                }
                existing?.closeQuietly()
                val fresh = connectNew()
                metaSlot = fresh
                return fresh.share
            }
        }

        fun closeAll() {
            synchronized(metaLock) {
                metaSlot?.closeQuietly()
                metaSlot = null
            }
            for (i in slots.indices) {
                synchronized(slotLocks[i]) {
                    slots[i]?.closeQuietly()
                    slots[i] = null
                }
            }
        }
    }

    private val channel = MethodChannel(messenger, CHANNEL)
    private val mainHandler = Handler(Looper.getMainLooper())
    private val ioExecutor = Executors.newCachedThreadPool()
    private val configs = ConcurrentHashMap<String, SmbServerCfg>()
    private val pools = ConcurrentHashMap<String, ServerPool>()

    init {
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "syncSmbConfigs" -> {
                val list = call.argument<List<Map<String, Any?>>>("configs") ?: emptyList()
                for (m in list) {
                    val cfg = parseCfg(m) ?: continue
                    val prev = configs.put(cfg.id, cfg)
                    if (prev != cfg) {
                        pools.remove(cfg.id)?.closeAll()
                    }
                }
                result.success(null)
            }
            "connect" -> {
                val m = call.argument<Map<String, Any?>>("config")
                val cfg = m?.let { parseCfg(it) }
                if (cfg == null || cfg.host.isEmpty() || cfg.share.isEmpty()) {
                    result.error("INVALID_CFG", "Missing SMB host or share", null)
                    return
                }
                val prev = configs.put(cfg.id, cfg)
                if (prev != cfg) {
                    pools.remove(cfg.id)?.closeAll()
                }
                ioExecutor.execute {
                    try {
                        getOrCreatePool(cfg.id).getMetaShare()
                        mainHandler.post { result.success(true) }
                    } catch (e: Throwable) {
                        mainHandler.post { result.error("SMB_CONNECT_ERR", e.message ?: "connect failed", null) }
                    }
                }
            }
            "disconnect" -> {
                val serverId = call.argument<String>("serverId") ?: ""
                ioExecutor.execute {
                    if (serverId.isEmpty()) {
                        clearAllPools()
                    } else {
                        pools.remove(serverId)?.closeAll()
                    }
                    mainHandler.post { result.success(null) }
                }
            }
            "clearConnections" -> {
                ioExecutor.execute {
                    clearAllPools()
                    mainHandler.post { result.success(null) }
                }
            }
            "listShares" -> {
                val m = call.argument<Map<String, Any?>>("config")
                val cfg = m?.let { parseCfg(it) }
                if (cfg == null || cfg.host.isEmpty()) {
                    result.error("INVALID_CFG", "Missing SMB host", null)
                    return
                }
                ioExecutor.execute {
                    try {
                        val names = enumerateSharesViaSrvsvc(cfg)
                        mainHandler.post { result.success(names) }
                    } catch (e: Throwable) {
                        val msg = "${e.javaClass.simpleName}: ${e.message ?: e.cause?.message ?: "unknown"}"; mainHandler.post { result.error("SMB_SHARES_ERR", msg, null) }
                    }
                }
            }
            "listDirectory" -> {
                val serverId = call.argument<String>("serverId") ?: ""
                val relPath = call.argument<String>("path") ?: ""
                ioExecutor.execute {
                    try {
                        val entries = listDirectoryEntries(serverId, relPath)
                        mainHandler.post { result.success(entries) }
                    } catch (e: Throwable) {
                        mainHandler.post { result.error("SMB_LIST_ERR", e.message ?: "listDirectory failed", null) }
                    }
                }
            }
            "readFileRange" -> {
                val serverId = call.argument<String>("serverId") ?: ""
                val smbPath = call.argument<String>("path") ?: ""
                val offset = (call.argument<Number>("offset")?.toLong()) ?: 0L
                val length = (call.argument<Number>("length")?.toInt()) ?: 0
                if (serverId.isEmpty() || smbPath.isEmpty() || length <= 0) {
                    result.success(ByteArray(0))
                    return
                }
                ioExecutor.execute {
                    try {
                        val bytes = readRange(serverId, smbPath, offset, length) ?: ByteArray(0)
                        mainHandler.post { result.success(bytes) }
                    } catch (e: Throwable) {
                        mainHandler.post { result.error("SMB_READ_ERR", e.message ?: "readFileRange failed", null) }
                    }
                }
            }
            "readFileBytes" -> {
                val serverId = call.argument<String>("serverId") ?: ""
                val smbPath = call.argument<String>("path") ?: ""
                val maxBytes = (call.argument<Number>("maxBytes")?.toInt()) ?: (20 * 1024 * 1024)
                ioExecutor.execute {
                    try {
                        val bytes = readAllBytes(serverId, smbPath, maxBytes)
                        mainHandler.post { result.success(bytes) }
                    } catch (e: Throwable) {
                        mainHandler.post { result.error("SMB_READ_ALL_ERR", e.message ?: "readFileBytes failed", null) }
                    }
                }
            }
            else -> result.notImplemented()
        }
    }

    private fun parseCfg(m: Map<String, Any?>): SmbServerCfg? {
        val id = m["id"] as? String ?: return null
        return SmbServerCfg(
            id = id,
            host = m["host"] as? String ?: "",
            port = (m["port"] as? Number)?.toInt() ?: 445,
            share = (m["share"] as? String ?: "").trim('/'),
            username = m["username"] as? String ?: "",
            password = m["password"] as? String ?: "",
            domain = m["domain"] as? String ?: "",
            seal = m["seal"] as? Boolean ?: false,
            timeoutSec = (m["timeoutSec"] as? Number)?.toInt() ?: 30,
            workers = (m["workers"] as? Number)?.toInt() ?: 4,
        )
    }

    fun isReadyFor(serverId: String): Boolean = configs.containsKey(serverId)

    private fun getOrCreatePool(serverId: String): ServerPool {
        val cfg = configs[serverId] ?: throw IllegalStateException("Unknown SMB server: $serverId")
        return pools.computeIfAbsent(serverId) { ServerPool(cfg) }
    }

    fun invalidateShare(serverId: String) {
        pools.remove(serverId)?.closeAll()
    }

    private fun normalizeShareRelativePath(cfg: SmbServerCfg, rawPath: String): String {
        var p = rawPath.replace('\\', '/').trimStart('/').trimEnd('/')
        if (cfg.share.isNotEmpty() && p.startsWith("${cfg.share}/")) {
            p = p.substring(cfg.share.length + 1)
        }
        return p.replace('/', '\\')
    }

    private fun listDirectoryEntries(serverId: String, rawPath: String): List<Map<String, Any?>> {
        val cfg = configs[serverId] ?: throw IllegalStateException("Unknown SMB server: $serverId")
        val relPath = normalizeShareRelativePath(cfg, rawPath)
        val share = getOrCreatePool(serverId).getMetaShare()
        val list = try {
            share.list(relPath)
        } catch (t: Throwable) {
            invalidateShare(serverId)
            getOrCreatePool(serverId).getMetaShare().list(relPath)
        }
        val out = ArrayList<Map<String, Any?>>(list.size)
        for (fi in list) {
            val name = fi.fileName ?: continue
            if (name == "." || name == "..") continue
            val isDir = (fi.fileAttributes and FileAttributes.FILE_ATTRIBUTE_DIRECTORY.value) != 0L
            val modMs = try { fi.lastWriteTime.toEpochMillis() } catch (_: Throwable) { 0L }
            out.add(
                mapOf(
                    "name" to name,
                    "isDirectory" to isDir,
                    "size" to fi.endOfFile,
                    "modifiedMs" to modMs,
                )
            )
        }
        return out
    }

    fun openFileForDataSource(serverId: String, rawPath: String): File? {
        val cfg = configs[serverId] ?: return null
        val relPath = normalizeShareRelativePath(cfg, rawPath)
        val share = getOrCreatePool(serverId).getDataShare()
        return share.openFile(
            relPath,
            EnumSet.of(AccessMask.GENERIC_READ),
            null,
            SMB2ShareAccess.ALL,
            SMB2CreateDisposition.FILE_OPEN,
            null
        )
    }

    fun readRange(serverId: String, rawPath: String, offset: Long, length: Int): ByteArray? {
        val cfg = configs[serverId] ?: return null
        val relPath = normalizeShareRelativePath(cfg, rawPath)
        val file = try {
            getOrCreatePool(serverId).getDataShare().openFile(
                relPath,
                EnumSet.of(AccessMask.GENERIC_READ),
                null,
                SMB2ShareAccess.ALL,
                SMB2CreateDisposition.FILE_OPEN,
                null
            )
        } catch (_: Throwable) {
            invalidateShare(serverId)
            getOrCreatePool(serverId).getDataShare().openFile(
                relPath,
                EnumSet.of(AccessMask.GENERIC_READ),
                null,
                SMB2ShareAccess.ALL,
                SMB2CreateDisposition.FILE_OPEN,
                null
            )
        }
        return try {
            val buf = ByteArray(length)
            var totalRead = 0
            while (totalRead < length) {
                val n = file.read(buf, offset + totalRead, totalRead, length - totalRead)
                if (n <= 0) break
                totalRead += n
            }
            if (totalRead == length) buf else buf.copyOf(totalRead)
        } finally {
            try { file.close() } catch (_: Throwable) {}
        }
    }

    private fun readAllBytes(serverId: String, rawPath: String, maxBytes: Int): ByteArray {
        val cfg = configs[serverId] ?: throw IllegalStateException("Unknown SMB server: $serverId")
        val relPath = normalizeShareRelativePath(cfg, rawPath)
        val file = getOrCreatePool(serverId).getDataShare().openFile(
            relPath,
            EnumSet.of(AccessMask.GENERIC_READ),
            null,
            SMB2ShareAccess.ALL,
            SMB2CreateDisposition.FILE_OPEN,
            null
        )
        return try {
            val fileLen = file.fileInformation.standardInformation.endOfFile
            if (fileLen > maxBytes) {
                throw IllegalStateException("File exceeds maxBytes ($fileLen > $maxBytes)")
            }
            val total = fileLen.toInt()
            val out = ByteArray(total)
            var offset = 0
            while (offset < total) {
                val chunk = min(256 * 1024, total - offset)
                val n = file.read(out, offset.toLong(), offset, chunk)
                if (n <= 0) break
                offset += n
            }
            if (offset == total) out else out.copyOf(offset)
        } finally {
            try { file.close() } catch (_: Throwable) {}
        }
    }

    fun streamRangeTo(
        serverId: String,
        rawPath: String,
        start: Long,
        end: Long,
        out: OutputStream,
    ): Boolean {
        val cfg = configs[serverId] ?: return false
        val relPath = normalizeShareRelativePath(cfg, rawPath)
        val file = try {
            getOrCreatePool(serverId).getDataShare().openFile(
                relPath,
                EnumSet.of(AccessMask.GENERIC_READ),
                null,
                SMB2ShareAccess.ALL,
                SMB2CreateDisposition.FILE_OPEN,
                null
            )
        } catch (_: Throwable) {
            return false
        }
        try {
            var offset = start
            val buf = ByteArray(256 * 1024)
            while (offset <= end) {
                val toRead = min(buf.size.toLong(), end - offset + 1).toInt()
                val n = try {
                    file.read(buf, offset, 0, toRead)
                } catch (_: Throwable) {
                    return true
                }
                if (n <= 0) break
                try {
                    out.write(buf, 0, n)
                } catch (_: Throwable) {
                    // 客户端（如 FFmpeg/mpv seek 时）主动断开 Socket，属正常行为
                    return true
                }
                offset += n
            }
            try {
                out.flush()
            } catch (_: Throwable) {}
            return true
        } finally {
            try { file.close() } catch (_: Throwable) {}
        }
    }

    /**
     * 通过 SMB IPC$ 命名管道 + DCE/RPC srvsvc (NetrShareEnumAll, Level 1) 枚举 NAS 共享列表。
     */
    private fun enumerateSharesViaSrvsvc(cfg: SmbServerCfg): List<String> {
        val smbCfg = SmbConfig.builder()
            .withEncryptData(cfg.seal)
            .withTimeout(cfg.timeoutSec.toLong(), TimeUnit.SECONDS)
            .withSoTimeout(cfg.timeoutSec.toLong(), TimeUnit.SECONDS)
            .build()
        val client = SMBClient(smbCfg)
        try {
            val conn = client.connect(cfg.host, cfg.port)
            val auth = if (cfg.username.isEmpty() || cfg.username.equals("guest", ignoreCase = true)) {
                AuthenticationContext.guest()
            } else {
                AuthenticationContext(cfg.username, cfg.password.toCharArray(), cfg.domain)
            }
            val session = conn.authenticate(auth)
            val pipeShare = session.connectShare("IPC$") as PipeShare
            val pipe = pipeShare.open(
                "srvsvc",
                SMB2ImpersonationLevel.Impersonation,
                EnumSet.of(AccessMask.GENERIC_READ, AccessMask.GENERIC_WRITE),
                null,
                SMB2ShareAccess.ALL,
                SMB2CreateDisposition.FILE_OPEN,
                null
            )
            try {
                // 1. DCE/RPC Bind (srvsvc v3.0 + NDR32 v2.0)
                val bindPdu = ByteBuffer.allocate(72).order(ByteOrder.LITTLE_ENDIAN)
                bindPdu.put(5).put(0).put(11).put(0x03) // ver 5.0, Bind(11), First+Last
                bindPdu.putInt(0x00000010) // DataRep: LE
                bindPdu.putShort(72).putShort(0).putInt(1) // FragLen, AuthLen, CallId=1
                bindPdu.putShort(4280).putShort(4280).putInt(0) // MaxXmit, MaxRecv, AssocGroup
                bindPdu.put(1).put(0).putShort(0) // NumCtxItems=1 + pad
                bindPdu.putShort(0).put(1).put(0) // CtxId=0, NumTrans=1, pad
                // srvsvc UUID: 4b324fc8-1670-01d3-1278-5a47bf6ee188
                bindPdu.put(
                    byteArrayOf(
                        0xc8.toByte(), 0x4f, 0x32, 0x4b,
                        0x70, 0x16, 0xd3.toByte(), 0x01,
                        0x12, 0x78, 0x5a, 0x47,
                        0xbf.toByte(), 0x6e, 0xe1.toByte(), 0x88.toByte()
                    )
                )
                bindPdu.putInt(3) // srvsvc v3.0
                // NDR32 UUID: 8a885d04-1ceb-11c9-9fe8-08002b104860
                bindPdu.put(
                    byteArrayOf(
                        0x04, 0x5d, 0x88.toByte(), 0x8a.toByte(),
                        0xeb.toByte(), 0x1c, 0xc9.toByte(), 0x11,
                        0x9f.toByte(), 0xe8.toByte(), 0x08, 0x00,
                        0x2b, 0x10, 0x48, 0x60
                    )
                )
                bindPdu.putInt(2) // NDR32 v2.0

                pipe.write(bindPdu.array())
                val bindAck = ByteArray(1024)
                val ackLen = pipe.read(bindAck)
                if (ackLen < 16 || bindAck[2].toInt() != 12) {
                    throw IllegalStateException("DCE/RPC BindAck failed")
                }

                // 2. DCE/RPC Request: Opnum 15 (NetrShareEnum), Level 1
                val hostUnc = "\\\\${cfg.host}\u0000"
                val utf16 = hostUnc.toByteArray(StandardCharsets.UTF_16LE)
                val charCount = hostUnc.length
                val paddedStrLen = ((utf16.size + 3) / 4) * 4
                val stubSize = 16 + paddedStrLen + 28
                val fragLen = 24 + stubSize

                val reqPdu = ByteBuffer.allocate(fragLen).order(ByteOrder.LITTLE_ENDIAN)
                reqPdu.put(5).put(0).put(0).put(0x03) // ver 5.0, Request(0), First+Last
                reqPdu.putInt(0x00000010)
                reqPdu.putShort(fragLen.toShort()).putShort(0).putInt(2) // CallId=2
                reqPdu.putInt(stubSize).putShort(0).putShort(15) // AllocHint, CtxId=0, Opnum=15
                // Stub: ServerName unique ptr
                reqPdu.putInt(0x00020000)
                reqPdu.putInt(charCount).putInt(0).putInt(charCount)
                reqPdu.put(utf16)
                for (p in 0 until (paddedStrLen - utf16.size)) reqPdu.put(0)
                // InfoStruct: Level=1, Switch=1, Level1Ptr=0x00020004, EntriesRead=0, BufferPtr=0
                reqPdu.putInt(1).putInt(1).putInt(0x00020004).putInt(0).putInt(0)
                reqPdu.putInt(-1) // PreferedMaximumLength = 0xFFFFFFFF
                reqPdu.putInt(0) // ResumeHandle = NULL

                pipe.write(reqPdu.array())

                val stubOut = ByteArrayOutputStream()
                val fragBuf = ByteArray(8192)
                while (true) {
                    val n = pipe.read(fragBuf)
                    if (n <= 24) break
                    val flags = fragBuf[3].toInt() and 0xFF
                    stubOut.write(fragBuf, 24, n - 24)
                    if ((flags and 0x02) != 0) break // PFC_LAST_FRAG
                }
                return parseNetrShareEnumLevel1(stubOut.toByteArray())
            } finally {
                try { pipe.close() } catch (_: Throwable) {}
                try { pipeShare.close() } catch (_: Throwable) {}
                try { session.close() } catch (_: Throwable) {}
                try { conn.close() } catch (_: Throwable) {}
            }
        } finally {
            try { client.close() } catch (_: Throwable) {}
        }
    }

    private fun parseNetrShareEnumLevel1(stub: ByteArray): List<String> {
        val bb = ByteBuffer.wrap(stub).order(ByteOrder.LITTLE_ENDIAN)
        if (bb.remaining() < 24) return emptyList()
        bb.int // Level
        bb.int // Switch
        val containerPtr = bb.int
        if (containerPtr == 0) return emptyList()
        val entriesRead = bb.int
        val bufPtr = bb.int
        if (entriesRead <= 0 || bufPtr == 0 || bb.remaining() < 4) return emptyList()
        val maxCount = bb.int
        val count = min(entriesRead, maxCount)

        val netnamePtrs = IntArray(count)
        val shareTypes = IntArray(count)
        val remarkPtrs = IntArray(count)
        for (i in 0 until count) {
            if (bb.remaining() < 12) break
            netnamePtrs[i] = bb.int
            shareTypes[i] = bb.int
            remarkPtrs[i] = bb.int
        }

        fun readNdrUnicodeString(): String {
            if (bb.remaining() < 12) return ""
            bb.int // MaxCount
            bb.int // Offset
            val actualCount = bb.int
            val byteLen = max(0, actualCount * 2)
            if (bb.remaining() < byteLen) return ""
            val strBytes = ByteArray(byteLen)
            bb.get(strBytes)
            val pad = (4 - (byteLen % 4)) % 4
            if (pad > 0 && bb.remaining() >= pad) {
                bb.position(bb.position() + pad)
            }
            return String(strBytes, StandardCharsets.UTF_16LE).trimEnd('\u0000')
        }

        val result = ArrayList<String>()
        for (i in 0 until count) {
            val name = if (netnamePtrs[i] != 0) readNdrUnicodeString() else ""
            if (remarkPtrs[i] != 0) readNdrUnicodeString()
            if (name.isNotEmpty() && !name.endsWith("$") && (shareTypes[i] and 0x0FFFFFFF) == 0) {
                result.add(name)
            }
        }
        return result
    }

    private fun clearAllPools() {
        val all = pools.values.toList()
        pools.clear()
        for (p in all) {
            p.closeAll()
        }
    }
}
