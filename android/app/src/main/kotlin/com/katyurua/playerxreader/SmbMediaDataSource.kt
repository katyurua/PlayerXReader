package com.katyurua.playerxreader

import android.media.MediaDataSource
import com.hierynomus.smbj.share.File
import kotlin.math.min

/**
 * 基于 smbj 的 Android 原生 MediaDataSource：
 * 跳过本地 HTTP Loopback 代理，由 MediaMetadataRetriever / MediaExtractor 直接按需读取 SMB 文件字节，
 * 内置 256KB 对齐块缓存（上限 16 块 = 4MB），减少容器头/尾/50%Seek 的重复网络往返。
 */
class SmbMediaDataSource(
    private val smbHandler: NativeSmbHandler,
    private val serverId: String,
    private val smbPath: String,
    private val fileSize: Long,
) : MediaDataSource() {

    companion object {
        private const val BLOCK_SIZE = 256 * 1024
        private const val MAX_BLOCKS = 16
    }

    private var fileHandle: File? = null
    private val blockCache = LinkedHashMap<Long, ByteArray>(MAX_BLOCKS, 0.75f, true)

    @Synchronized
    private fun ensureOpen(): File {
        fileHandle?.let { return it }
        val opened = smbHandler.openFileForDataSource(serverId, smbPath)
            ?: throw IllegalStateException("Cannot open SMB file via smbj: $smbPath")
        fileHandle = opened
        return opened
    }

    @Synchronized
    private fun readBlock(blockIndex: Long): ByteArray {
        blockCache[blockIndex]?.let { return it }
        val offset = blockIndex * BLOCK_SIZE
        if (offset >= fileSize) return ByteArray(0)
        val toRead = min(BLOCK_SIZE.toLong(), fileSize - offset).toInt()
        val buf = ByteArray(toRead)

        var total = 0
        try {
            val f = ensureOpen()
            while (total < toRead) {
                val n = f.read(buf, offset + total, total, toRead - total)
                if (n <= 0) break
                total += n
            }
        } catch (e: Throwable) {
            // 尝试重连一次
            try { fileHandle?.close() } catch (_: Throwable) {}
            fileHandle = null
            smbHandler.invalidateShare(serverId)
            val f = ensureOpen()
            total = 0
            while (total < toRead) {
                val n = f.read(buf, offset + total, total, toRead - total)
                if (n <= 0) break
                total += n
            }
        }

        val result = if (total == toRead) buf else buf.copyOf(total)
        if (blockCache.size >= MAX_BLOCKS) {
            val firstKey = blockCache.keys.firstOrNull()
            if (firstKey != null) blockCache.remove(firstKey)
        }
        blockCache[blockIndex] = result
        return result
    }

    override fun readAt(position: Long, buffer: ByteArray, offset: Int, size: Int): Int {
        if (position < 0 || position >= fileSize) return -1
        if (size <= 0) return 0
        val maxAvail = min(size.toLong(), fileSize - position).toInt()
        var remaining = maxAvail
        var curPos = position
        var dstOff = offset

        while (remaining > 0) {
            val bIdx = curPos / BLOCK_SIZE
            val bOff = (curPos % BLOCK_SIZE).toInt()
            val block = readBlock(bIdx)
            if (bOff >= block.size) break
            val take = min(remaining, block.size - bOff)
            System.arraycopy(block, bOff, buffer, dstOff, take)
            curPos += take
            dstOff += take
            remaining -= take
        }
        val readCount = maxAvail - remaining
        return if (readCount == 0 && position >= fileSize) -1 else readCount
    }

    override fun getSize(): Long = fileSize

    @Synchronized
    override fun close() {
        blockCache.clear()
        try {
            fileHandle?.close()
        } catch (_: Throwable) {}
        fileHandle = null
    }
}
