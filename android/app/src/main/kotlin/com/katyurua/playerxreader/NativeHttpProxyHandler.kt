package com.katyurua.playerxreader

import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import java.nio.ByteBuffer
import android.util.Base64
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.BufferedReader
import java.io.InputStreamReader
import java.net.HttpURLConnection
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.URI
import java.net.URL
import java.net.URLDecoder
import java.security.SecureRandom
import java.security.cert.X509Certificate
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.SynchronousQueue
import java.util.concurrent.ThreadFactory
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.TimeUnit
import javax.net.ssl.HttpsURLConnection
import javax.net.ssl.SSLContext
import javax.net.ssl.TrustManager
import javax.net.ssl.X509TrustManager
import kotlin.math.max
import kotlin.math.min

/**
 * Android 原生后台 HTTP Range 代理（方案 B）：
 * - WebDAV 流直接由 Kotlin 线程池通过 HttpURLConnection 透传，完全绕过 Dart VM；
 * - SMB Range 可直接通过 JNI 调用 libsmb2；ZIP 漫画页可由 native 层读取并解压；
 * - 未启用或 native 读取失败时保留原有 Dart 回退链路。
 */
class NativeHttpProxyHandler(
    messenger: BinaryMessenger,
    private val nativeSmbAvioHandler: NativeSmbAvioHandler,
) : MethodChannel.MethodCallHandler {
    companion object {
        private const val CHANNEL = "com.katyurua.playerxreader/native_proxy"
    }

    private data class WebDavInfo(
        val baseUrl: String,
        val username: String,
        val password: String,
        val allowInsecure: Boolean,
    )

    private val channel = MethodChannel(messenger, CHANNEL)
    private val mainHandler = Handler(Looper.getMainLooper())
    // High-throughput bounded pool: keeps warm core workers alive for zero-latency
    // Range/thumbnail bursts, scales immediately via SynchronousQueue up to maxThreads
    // without queuing stalls, and bounds OS thread count to prevent OOM under load.
    private val workerThreadId = AtomicInteger(1)
    private val workerPool = ThreadPoolExecutor(
        maxOf(12, Runtime.getRuntime().availableProcessors() * 2),
        minOf(64, maxOf(48, Runtime.getRuntime().availableProcessors() * 8)),
        30L,
        TimeUnit.SECONDS,
        SynchronousQueue(),
        ThreadFactory { r ->
            Thread(r, "pxr-proxy-worker-${workerThreadId.getAndIncrement()}").apply {
                isDaemon = true
            }
        },
        ThreadPoolExecutor.AbortPolicy(),
    )
    private val webDavConfigs = ConcurrentHashMap<String, WebDavInfo>()
    private val threadDirectSliceBuf = ThreadLocal.withInitial {
        ByteBuffer.allocateDirect(512 * 1024)
    }

    @Volatile
    private var serverSocket: ServerSocket? = null
    @Volatile
    private var listenPort: Int = 0

    init {
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "startProxy" -> {
                try {
                    val port = ensureStarted()
                    result.success(port)
                } catch (e: Throwable) {
                    result.error("PROXY_START_ERR", e.message ?: "unknown", null)
                }
            }
            "stopProxy" -> {
                stop()
                result.success(null)
            }
            "syncWebDavConfigs" -> {
                val list = call.argument<List<Map<String, Any?>>>("configs") ?: emptyList()
                webDavConfigs.clear()
                for (m in list) {
                    val id = m["id"] as? String ?: continue
                    webDavConfigs[id] = WebDavInfo(
                        baseUrl = m["baseUrl"] as? String ?: "",
                        username = m["username"] as? String ?: "",
                        password = m["password"] as? String ?: "",
                        allowInsecure = m["allowInsecure"] as? Boolean ?: false,
                    )
                }
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    @Synchronized
    private fun ensureStarted(): Int {
        if (serverSocket != null && !(serverSocket!!.isClosed) && listenPort > 0) {
            return listenPort
        }
        val ss = ServerSocket(0, 64, InetAddress.getByName("127.0.0.1"))
        serverSocket = ss
        listenPort = ss.localPort
        val acceptThread = Thread {
            while (!ss.isClosed) {
                try {
                    val client = ss.accept()
                    try {
                        workerPool.execute { handleClient(client) }
                    } catch (e: RejectedExecutionException) {
                        Log.w("NativeHttpProxy", "Proxy workerPool saturated (max=${workerPool.maximumPoolSize}), rejecting client with 503: ${e.message}")
                        try {
                            client.getOutputStream().write(
                                "HTTP/1.1 503 Service Unavailable\r\nConnection: close\r\nContent-Length: 0\r\n\r\n".toByteArray()
                            )
                            client.getOutputStream().flush()
                        } catch (ioErr: Throwable) {
                            Log.d("NativeHttpProxy", "Failed to write 503 response: ${ioErr.message}")
                        } finally {
                            try {
                                client.close()
                            } catch (closeErr: Throwable) {
                                Log.d("NativeHttpProxy", "Failed to close rejected client socket: ${closeErr.message}")
                            }
                        }
                    }
                } catch (_: Throwable) {
                    break
                }
            }
        }
        acceptThread.isDaemon = true
        acceptThread.start()
        return listenPort
    }

    @Synchronized
    private fun stop() {
        try {
            serverSocket?.close()
        } catch (e: Throwable) {
            Log.w("NativeHttpProxy", "Failed to close serverSocket: ${e.message}")
        }
        serverSocket = null
        listenPort = 0
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        stop()
        workerPool.shutdownNow()
    }

    private fun handleClient(socket: Socket) {
        try {
            socket.tcpNoDelay = true
            socket.soTimeout = 30_000
            val reader = BufferedReader(InputStreamReader(socket.getInputStream()))
            val out = BufferedOutputStream(socket.getOutputStream(), 65536)

            while (!socket.isClosed && serverSocket != null) {
                var requestLine: String? = reader.readLine()
                while (requestLine != null && requestLine.isEmpty()) {
                    requestLine = reader.readLine()
                }
                if (requestLine == null) break
                val parts = requestLine.split(" ")
                if (parts.size < 2) break
                val method = parts[0].uppercase()
                val rawTarget = parts[1]
                val httpVersion = if (parts.size >= 3) parts[2].uppercase() else "HTTP/1.1"

                var rangeHeader: String? = null
                var connectionHeader: String? = null
                while (true) {
                    val line = reader.readLine() ?: break
                    if (line.isEmpty()) break
                    val colon = line.indexOf(':')
                    if (colon > 0) {
                        val name = line.substring(0, colon).trim().lowercase()
                        val value = line.substring(colon + 1).trim()
                        if (name == "range") {
                            rangeHeader = value
                        } else if (name == "connection") {
                            connectionHeader = value.lowercase()
                        }
                    }
                }

                val keepAlive = if (httpVersion == "HTTP/1.0") {
                    connectionHeader == "keep-alive"
                } else {
                    connectionHeader != "close"
                }
                val connHdrVal = if (keepAlive) "keep-alive" else "close"

                val qIdx = rawTarget.indexOf('?')
                val path = if (qIdx >= 0) rawTarget.substring(0, qIdx) else rawTarget
                val query = if (qIdx >= 0) parseQuery(rawTarget.substring(qIdx + 1)) else emptyMap()

                if (path == "/comic_view" || path == "/comic_page") {
                    if (path == "/comic_page") {
                        val token = query["token"] ?: ""
                        val pageIndex = query["idx"]?.toIntOrNull() ?: -1
                        if (token.isNotEmpty() && pageIndex >= 0) {
                            val directPage = nativeSmbAvioHandler.readNativeZipPageDirect(token, pageIndex)
                            val directBuf = directPage?.buffer
                            if (directPage?.ok == true && directBuf != null && directPage.length > 0) {
                                val headLen = minOf(16, directPage.length)
                                val head = ByteArray(headLen)
                                directBuf.mark()
                                directBuf.get(head, 0, headLen)
                                directBuf.reset()
                                val connVal = if (keepAlive) "keep-alive" else "close"
                                val hdr = "HTTP/1.1 200 OK\r\n" +
                                    "Content-Type: ${detectImageMime(head)}\r\n" +
                                    "Content-Length: ${directPage.length}\r\n" +
                                    "Connection: $connVal\r\n\r\n"
                                out.write(hdr.toByteArray())
                                val chunk = ByteArray(64 * 1024)
                                var remaining = directPage.length
                                while (remaining > 0) {
                                    val toRead = minOf(remaining, chunk.size)
                                    directBuf.get(chunk, 0, toRead)
                                    out.write(chunk, 0, toRead)
                                    remaining -= toRead
                                }
                                out.flush()
                                if (!keepAlive) break
                                continue
                            }
                            val nativePage = nativeSmbAvioHandler.readNativeZipPage(token, pageIndex)
                            if (nativePage?.ok == true && nativePage.bytes.isNotEmpty()) {
                                writeSimpleResponse(out, 200, detectImageMime(nativePage.bytes), nativePage.bytes, keepAlive)
                                if (!keepAlive) break
                                continue
                            } else if (nativePage != null) {
                                Log.w("PXR_NATIVE_PROXY", "Native ZIP page fallback token=$token page=$pageIndex err=${nativePage.error}")
                            }
                        }
                    }
                    // Non-SMB sources, transformed pages, or native read failures retain
                    // the original Dart page renderer as a compatibility fallback.
                    val res = invokeDartFetch(mapOf("type" to path, "query" to query))
                    if (res == null) {
                        writeSimpleResponse(out, 502, "text/plain", "Native proxy fetch failed".toByteArray(), false)
                        break
                    }
                    val status = (res["status"] as? Number)?.toInt() ?: 200
                    val contentType = res["contentType"] as? String ?: "application/octet-stream"
                    val body = res["bytes"] as? ByteArray ?: ByteArray(0)
                    writeSimpleResponse(out, status, contentType, body, keepAlive)
                    if (!keepAlive) break
                    continue
                }

                if (path != "/stream") {
                    writeSimpleResponse(out, 404, "text/plain", "Not Found".toByteArray(), keepAlive)
                    if (!keepAlive) break
                    continue
                }

                val proto = query["proto"] ?: "smb"
                val serverId = query["serverId"] ?: ""
                val smbPath = query["path"] ?: ""
                var totalSize = query["size"]?.toLongOrNull() ?: 0L
                val isThumb = query["thumb"] == "1"
                var nativeSmbActive = false
                if (proto == "smb") {
                    if (query["nativeSmb"] != "1" || serverId.isEmpty() || smbPath.isEmpty()) {
                        writeSimpleResponse(out, 502, "text/plain", "Native libsmb2 Range reader is not configured".toByteArray(), false)
                        break
                    }
                    val opened = nativeSmbAvioHandler.openSmbRangeFile(serverId, smbPath)
                    if (opened.ok && opened.fileSize > 0L) {
                        nativeSmbActive = true
                        totalSize = opened.fileSize
                        Log.i("PXR_NATIVE_PROXY", "SMB Range JNI enabled server=$serverId size=$totalSize path=$smbPath")
                    } else {
                        Log.e("PXR_NATIVE_PROXY", "SMB Range JNI open failed server=$serverId path=$smbPath err=${opened.error}")
                        writeSimpleResponse(out, 502, "text/plain", "Native libsmb2 Range open failed".toByteArray(), false)
                        break
                    }
                }

                // WebDAV 原生直通转发（完全绕过 Dart VM）
                val davCfg = if (proto == "webdav") webDavConfigs[serverId] else null
                if (davCfg != null && smbPath.isNotEmpty()) {
                    val davResult = proxyWebDavNative(davCfg, smbPath, method, rangeHeader, totalSize, out, keepAlive)
                    if (davResult == 1) {
                        if (!keepAlive) break
                        continue
                    } else if (davResult == -1) {
                        break
                    }
                }

                if (totalSize <= 0L) {
                    writeSimpleResponse(out, 200, "application/octet-stream", ByteArray(0), keepAlive)
                    if (!keepAlive) break
                    continue
                }

                var start = 0L
                var end = totalSize - 1
                var isRange = false
                if (rangeHeader != null && rangeHeader.startsWith("bytes=")) {
                    isRange = true
                    val spec = rangeHeader.substring(6).split(",").first().trim()
                    val dash = spec.indexOf('-')
                    if (dash < 0) {
                        start = totalSize // malformed Range -> 416 below
                    } else {
                        val left = spec.substring(0, dash).trim()
                        val right = spec.substring(dash + 1).trim()
                        if (left.isEmpty()) {
                            val suffix = right.toLongOrNull() ?: 0L
                            if (suffix <= 0L) {
                                start = totalSize // invalid zero/negative suffix -> 416
                            } else {
                                start = max(0L, totalSize - suffix)
                            }
                            end = totalSize - 1
                        } else {
                            start = left.toLongOrNull() ?: totalSize
                            end = if (right.isEmpty()) totalSize - 1 else (right.toLongOrNull() ?: -1L)
                        }
                    }
                    if (end >= totalSize) end = totalSize - 1
                }

                if (start > end || start >= totalSize) {
                    val hdr = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */$totalSize\r\nContent-Length: 0\r\nConnection: $connHdrVal\r\n\r\n"
                    out.write(hdr.toByteArray())
                    out.flush()
                    if (!keepAlive) break
                    continue
                }

                if (isThumb && (end - start + 1) > 2L * 1024 * 1024) {
                    end = start + 2L * 1024 * 1024 - 1
                    isRange = true
                }

                val contentLength = end - start + 1
                val statusLine = if (isRange) "HTTP/1.1 206 Partial Content" else "HTTP/1.1 200 OK"
                val hdr = StringBuilder()
                    .append(statusLine).append("\r\n")
                    .append("Content-Type: application/octet-stream\r\n")
                    .append("Accept-Ranges: bytes\r\n")
                    .append("Content-Length: ").append(contentLength).append("\r\n")
                if (isRange) {
                    hdr.append("Content-Range: bytes ").append(start).append("-").append(end).append("/").append(totalSize).append("\r\n")
                }
                hdr.append("Connection: ").append(connHdrVal).append("\r\n\r\n")
                out.write(hdr.toString().toByteArray())
                out.flush()

                if (method == "HEAD") {
                    if (!keepAlive) break
                    continue
                }

                var offset = start
                val chunkSize = 512 * 1024L
                var completed = true
                if (proto == "smb" && nativeSmbActive) {
                    val pfd = try {
                        ParcelFileDescriptor.fromSocket(socket)
                    } catch (_: Throwable) {
                        null
                    }
                    if (pfd != null) {
                        // Keep pfd alive (do NOT close it, as closing would close the underlying socket)
                        // while C++ streams ring blocks directly to the kernel socket fd.
                        val (ok, sent, err) = nativeSmbAvioHandler.streamSmbRangeToFd(
                            serverId, smbPath, start, contentLength, pfd.fd
                        )
                        if (ok && sent == contentLength) {
                            if (!keepAlive) break
                            continue
                        }
                        if (sent > 0L) {
                            Log.e("PXR_NATIVE_PROXY", "SMB zero-copy fd stream partial fail offset=$start sent=$sent/$contentLength err=$err")
                            break
                        }
                        Log.w("PXR_NATIVE_PROXY", "SMB zero-copy fd stream fallback to DirectByteBuffer offset=$start err=$err")
                    }
                }
                while (offset <= end) {
                    val len = min(chunkSize, end - offset + 1).toInt()
                    var bytes: ByteArray? = null
                    if (proto == "smb") {
                        // Stage 3: SMB data never falls back through Dart. A failed
                        // native read terminates this response instead of silently
                        // re-entering a second transport/cache stack.
                        if (!nativeSmbActive) {
                            Log.e("PXR_NATIVE_PROXY", "SMB JNI reader became inactive at offset=$offset")
                            completed = false
                            break
                        }
                        val directBuf = threadDirectSliceBuf.get()!!
                        directBuf.clear()
                        val (ok, written, err) = nativeSmbAvioHandler.readSmbRangeIntoDirect(
                            serverId, smbPath, offset, len, directBuf
                        )
                        if (ok && written == len) {
                            val slice = ByteArray(written)
                            directBuf.position(0)
                            directBuf.limit(written)
                            directBuf.get(slice)
                            bytes = slice
                        } else {
                            Log.e("PXR_NATIVE_PROXY", "SMB JNI Range read failed offset=$offset length=$len err=$err")
                            completed = false
                            break
                        }
                    } else {
                        // WebDAV may still use the Dart bridge when native HTTP
                        // forwarding is unavailable; SMB is exclusively JNI/libsmb2.
                        val res = invokeDartFetch(
                            mapOf(
                                "type" to "/stream_slice",
                                "serverId" to serverId,
                                "path" to smbPath,
                                "proto" to proto,
                                "size" to totalSize,
                                "offset" to offset,
                                "length" to len,
                            )
                        )
                        bytes = res?.get("bytes") as? ByteArray
                    }
                    if (bytes == null || bytes.isEmpty() || bytes.size > len) {
                        completed = false
                        break
                    }
                    out.write(bytes)
                    offset += bytes.size
                }
                if (!completed) break
                out.flush()
                if (!keepAlive) break
            }
        } catch (e: Throwable) {
            Log.d("NativeHttpProxy", "Client connection closed/error: ${e.message}")
        } finally {
            try {
                socket.close()
            } catch (e: Throwable) {
                Log.d("NativeHttpProxy", "Failed to close client socket: ${e.message}")
            }
        }
    }

    // 返回 1 表示成功且可继续 Keep-Alive，-1 表示需断开连接，0 表示未处理可回退
    private fun proxyWebDavNative(
        cfg: WebDavInfo,
        remotePath: String,
        method: String,
        rangeHeader: String?,
        totalSize: Long,
        out: BufferedOutputStream,
        keepAlive: Boolean,
    ): Int {
        var conn: HttpURLConnection? = null
        var headersSent = false
        return try {
            val fullUrl = buildWebDavUrl(cfg.baseUrl, remotePath)
            conn = URL(fullUrl).openConnection() as HttpURLConnection
            if (conn is HttpsURLConnection && cfg.allowInsecure) {
                val trustAll = arrayOf<TrustManager>(object : X509TrustManager {
                    override fun getAcceptedIssuers(): Array<X509Certificate> = arrayOf()
                    override fun checkClientTrusted(chain: Array<X509Certificate>, authType: String) {}
                    override fun checkServerTrusted(chain: Array<X509Certificate>, authType: String) {}
                })
                val sc = SSLContext.getInstance("TLS")
                sc.init(null, trustAll, SecureRandom())
                conn.sslSocketFactory = sc.socketFactory
                conn.setHostnameVerifier { _, _ -> true }
            }
            conn.requestMethod = if (method == "HEAD") "HEAD" else "GET"
            conn.connectTimeout = 15000
            conn.readTimeout = 30000
            if (cfg.username.isNotEmpty() || cfg.password.isNotEmpty()) {
                val token = Base64.encodeToString("${cfg.username}:${cfg.password}".toByteArray(), Base64.NO_WRAP)
                conn.setRequestProperty("Authorization", "Basic $token")
            }
            if (rangeHeader != null) {
                conn.setRequestProperty("Range", rangeHeader)
            }
            val code = conn.responseCode
            val contentLen = conn.contentLengthLong
            val contentRange = conn.getHeaderField("Content-Range")
            val contentType = conn.contentType ?: "application/octet-stream"

            val hdr = StringBuilder()
                .append("HTTP/1.1 ").append(code).append(" ").append(conn.responseMessage ?: "OK").append("\r\n")
                .append("Content-Type: ").append(contentType).append("\r\n")
                .append("Accept-Ranges: bytes\r\n")
            val knownLen = if (contentLen >= 0) {
                contentLen
            } else if (totalSize > 0 && rangeHeader == null) {
                totalSize
            } else {
                -1L
            }
            val canKeepAlive = keepAlive && (method == "HEAD" || knownLen >= 0)
            if (knownLen >= 0) {
                hdr.append("Content-Length: ").append(knownLen).append("\r\n")
            }
            if (contentRange != null) {
                hdr.append("Content-Range: ").append(contentRange).append("\r\n")
            }
            hdr.append("Connection: ").append(if (canKeepAlive) "keep-alive" else "close").append("\r\n\r\n")
            out.write(hdr.toString().toByteArray())
            out.flush()
            headersSent = true

            if (method != "HEAD") {
                val stream = BufferedInputStream(conn.inputStream, 65536)
                val buf = ByteArray(65536)
                while (true) {
                    val n = stream.read(buf)
                    if (n <= 0) break
                    out.write(buf, 0, n)
                }
                out.flush()
            }
            if (canKeepAlive) 1 else -1
        } catch (_: Throwable) {
            if (headersSent) -1 else 0
        } finally {
            conn?.disconnect()
        }
    }

    private fun detectImageMime(bytes: ByteArray): String {
        if (bytes.size >= 8 && bytes[0] == 0x89.toByte() && bytes[1] == 0x50.toByte() &&
            bytes[2] == 0x4E.toByte() && bytes[3] == 0x47.toByte()) return "image/png"
        if (bytes.size >= 3 && bytes[0] == 0xFF.toByte() && bytes[1] == 0xD8.toByte() &&
            bytes[2] == 0xFF.toByte()) return "image/jpeg"
        if (bytes.size >= 6) {
            val sig = String(bytes, 0, 6, Charsets.US_ASCII)
            if (sig == "GIF87a" || sig == "GIF89a") return "image/gif"
        }
        if (bytes.size >= 12 && String(bytes, 0, 4, Charsets.US_ASCII) == "RIFF" &&
            String(bytes, 8, 4, Charsets.US_ASCII) == "WEBP") return "image/webp"
        if (bytes.size >= 12 && String(bytes, 4, 4, Charsets.US_ASCII) == "ftyp" &&
            String(bytes, 8, 4, Charsets.US_ASCII).startsWith("avi")) return "image/avif"
        if (bytes.size >= 2 && bytes[0] == 0x42.toByte() && bytes[1] == 0x4D.toByte()) return "image/bmp"
        return "application/octet-stream"
    }

    private fun buildWebDavUrl(base: String, path: String): String {
        if (path.startsWith("http://") || path.startsWith("https://")) {
            val baseUri = URI(base)
            val targetUri = URI(path)
            val basePort = if (baseUri.port != -1) baseUri.port else if (baseUri.scheme.equals("https", true)) 443 else 80
            val targetPort = if (targetUri.port != -1) targetUri.port else if (targetUri.scheme.equals("https", true)) 443 else 80
            if (!baseUri.scheme.equals(targetUri.scheme, ignoreCase = true) ||
                !baseUri.host.equals(targetUri.host, ignoreCase = true) ||
                basePort != targetPort
            ) {
                throw SecurityException("Rejected cross-origin WebDAV proxy URL: host=${targetUri.host}")
            }
            return path
        }
        val b = base.trimEnd('/')
        val p = if (path.startsWith("/")) path else "/$path"
        return b + p
    }

    private fun invokeDartFetch(args: Map<String, Any?>): Map<*, *>? {
        val latch = CountDownLatch(1)
        var outMap: Map<*, *>? = null
        mainHandler.post {
            channel.invokeMethod("fetchProxyPayload", args, object : MethodChannel.Result {
                override fun success(result: Any?) {
                    outMap = result as? Map<*, *>
                    latch.countDown()
                }
                override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                    latch.countDown()
                }
                override fun notImplemented() {
                    latch.countDown()
                }
            })
        }
        latch.await(25, TimeUnit.SECONDS)
        return outMap
    }

    private fun writeSimpleResponse(
        out: BufferedOutputStream,
        status: Int,
        mime: String,
        body: ByteArray,
        keepAlive: Boolean = false,
    ) {
        val connVal = if (keepAlive) "keep-alive" else "close"
        val hdr = "HTTP/1.1 $status OK\r\nContent-Type: $mime\r\nContent-Length: ${body.size}\r\nConnection: $connVal\r\n\r\n"
        out.write(hdr.toByteArray())
        if (body.isNotEmpty()) out.write(body)
        out.flush()
    }

    private fun parseQuery(q: String): Map<String, String> {
        if (q.isEmpty()) return emptyMap()
        val map = HashMap<String, String>()
        for (pair in q.split('&')) {
            val idx = pair.indexOf('=')
            if (idx > 0) {
                val k = URLDecoder.decode(pair.substring(0, idx), "UTF-8")
                val v = URLDecoder.decode(pair.substring(idx + 1), "UTF-8")
                map[k] = v
            }
        }
        return map
    }
}
