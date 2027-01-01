#include "smb2_avio_engine.h"
#include "smb2_range_reader.h"

#include <android/log.h>
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <arpa/inet.h>
#include <cctype>
#include <cerrno>
#include <fcntl.h>
#include <fstream>
#include <netinet/in.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>

#if defined(HAVE_LIBSMB2_FFMPEG) && HAVE_LIBSMB2_FFMPEG
extern "C" {
#include <smb2/smb2.h>
#include <smb2/libsmb2.h>
#include <smb2/libsmb2-raw.h>
#include <smb2/libsmb2-share-enum.h>
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/avutil.h>
#include <libavutil/imgutils.h>
#include <libavutil/opt.h>
#include <libswscale/swscale.h>
}
#endif

#define LOG_TAG "PXR_SMB2_AVIO"
#define LOGD(...) __android_log_print(ANDROID_LOG_DEBUG, LOG_TAG, __VA_ARGS__)
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, LOG_TAG, __VA_ARGS__)
#define LOGW(...) __android_log_print(ANDROID_LOG_WARN, LOG_TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)

namespace pxr_smb2_avio {

namespace {

inline int64_t now_ms() {
    using namespace std::chrono;
    return duration_cast<milliseconds>(steady_clock::now().time_since_epoch()).count();
}

#if defined(HAVE_LIBSMB2_FFMPEG) && HAVE_LIBSMB2_FFMPEG
static constexpr const char* kLocalServerId = "__local__";
static constexpr const char* kHttpServerId = "__http__";

static bool parse_loopback_http_url(
    const std::string& url,
    std::string* out_host,
    int* out_port,
    std::string* out_target
) {
    const std::string prefix = "http://";
    if (url.rfind(prefix, 0) != 0) return false;
    const size_t host_start = prefix.size();
    const size_t path_pos = url.find('/', host_start);
    const std::string authority = path_pos == std::string::npos
        ? url.substr(host_start)
        : url.substr(host_start, path_pos - host_start);
    const std::string target = path_pos == std::string::npos ? "/" : url.substr(path_pos);
    const size_t colon = authority.rfind(':');
    if (colon == std::string::npos) {
        *out_host = authority;
        *out_port = 80;
    } else {
        *out_host = authority.substr(0, colon);
        *out_port = std::atoi(authority.substr(colon + 1).c_str());
    }
    *out_target = target;
    return !out_host->empty() && *out_port > 0 && *out_port <= 65535;
}

static std::string to_lower_ascii(std::string s) {
    std::transform(s.begin(), s.end(), s.begin(), [](unsigned char c) {
        return static_cast<char>(std::tolower(c));
    });
    return s;
}

std::string normalize_smb_path(const std::string& raw) {
    std::string p = raw;
    std::replace(p.begin(), p.end(), '\\', '/');
    while (!p.empty() && p.front() == '/') {
        p.erase(p.begin());
    }
    return p;
}
#endif

} // namespace

// =============================================================================
// BlockLruCache: 对齐分块 LRU + 文件首尾索引块固定常驻 (moov/stss/Cues)
// =============================================================================

BlockLruCache::BlockLruCache(size_t block_size, size_t max_blocks, size_t pin_edge_blocks, int64_t file_size)
    : block_size_(std::max<size_t>(64 * 1024, block_size)),
      max_blocks_(std::max<size_t>(4, max_blocks)),
      pin_edge_blocks_(pin_edge_blocks),
      file_size_(std::max<int64_t>(0, file_size)),
      total_blocks_(file_size_ > 0 ? (file_size_ + static_cast<int64_t>(block_size_) - 1) / static_cast<int64_t>(block_size_) : 0) {}

bool BlockLruCache::is_pinned(int64_t block_index) const {
    if (pin_edge_blocks_ == 0 || block_index < 0) return false;
    if (block_index < static_cast<int64_t>(pin_edge_blocks_)) return true;
    if (total_blocks_ > 0 && block_index >= total_blocks_ - static_cast<int64_t>(pin_edge_blocks_)) {
        return true;
    }
    return false;
}

std::shared_ptr<const std::vector<uint8_t>> BlockLruCache::get(int64_t block_index) {
    std::lock_guard<std::mutex> lock(mu_);
    auto pit = pinned_blocks_.find(block_index);
    if (pit != pinned_blocks_.end()) {
        hits_.fetch_add(1);
        return pit->second;
    }
    auto it = lru_map_.find(block_index);
    if (it == lru_map_.end()) {
        misses_.fetch_add(1);
        return nullptr;
    }
    lru_list_.splice(lru_list_.begin(), lru_list_, it->second);
    hits_.fetch_add(1);
    return it->second->second;
}

void BlockLruCache::put(int64_t block_index, std::shared_ptr<const std::vector<uint8_t>> data) {
    if (!data || data->empty()) return;
    std::lock_guard<std::mutex> lock(mu_);
    if (is_pinned(block_index)) {
        pinned_blocks_[block_index] = std::move(data);
        return;
    }
    auto it = lru_map_.find(block_index);
    if (it != lru_map_.end()) {
        it->second->second = std::move(data);
        lru_list_.splice(lru_list_.begin(), lru_list_, it->second);
        return;
    }
    while (lru_list_.size() >= max_blocks_ && !lru_list_.empty()) {
        auto last = lru_list_.back().first;
        lru_map_.erase(last);
        lru_list_.pop_back();
    }
    lru_list_.emplace_front(block_index, std::move(data));
    lru_map_[block_index] = lru_list_.begin();
}

void BlockLruCache::clear() {
    std::lock_guard<std::mutex> lock(mu_);
    pinned_blocks_.clear();
    lru_list_.clear();
    lru_map_.clear();
}

size_t BlockLruCache::cached_blocks() const {
    std::lock_guard<std::mutex> lock(mu_);
    return pinned_blocks_.size() + lru_list_.size();
}

// =============================================================================
// Smb2AvioEngine Session & Implementation
// =============================================================================

struct Smb2AvioEngine::Session {
    std::string session_key;
    std::string server_id;
    std::string smb_path;
    int64_t file_size = 0;
    int64_t duration_ms = 0;
    int video_stream_index = -1;
    std::atomic<bool> cancel_flag{false};
    std::atomic<bool> demuxer_poisoned{false};
    std::atomic<uint64_t> current_generation{0};
    std::atomic<int64_t> bytes_read_smb{0};
    std::mutex io_mu;

    std::unique_ptr<BlockLruCache> block_cache;

#if defined(HAVE_LIBSMB2_FFMPEG) && HAVE_LIBSMB2_FFMPEG
    enum class SourceKind { kSmb, kLocal, kHttp };
    SourceKind source_kind = SourceKind::kSmb;
    int local_fd = -1;
    std::string http_host;
    int http_port = 0;
    std::string http_target;
    struct smb2_context* smb2 = nullptr;
    struct smb2fh* smb2_handle = nullptr;
    AVIOContext* avio_ctx = nullptr;
    uint8_t* avio_buffer = nullptr;
    AVFormatContext* fmt_ctx = nullptr;
    AVCodecContext* codec_ctx = nullptr;
    SwsContext* sws_ctx = nullptr;
    AVPacket* reusable_pkt = nullptr;
    AVFrame* reusable_frame = nullptr;
    int last_sws_src_w = 0;
    int last_sws_src_h = 0;
    int last_sws_src_fmt = -1;
    int last_sws_dst_w = 0;
    int last_sws_dst_h = 0;
    int64_t cursor_pos = 0;
#endif

    ~Session() {
        close_resources();
    }

    void close_resources() {
#if defined(HAVE_LIBSMB2_FFMPEG) && HAVE_LIBSMB2_FFMPEG
        if (reusable_frame) {
            av_frame_free(&reusable_frame);
            reusable_frame = nullptr;
        }
        if (reusable_pkt) {
            av_packet_free(&reusable_pkt);
            reusable_pkt = nullptr;
        }
        if (sws_ctx) {
            sws_freeContext(sws_ctx);
            sws_ctx = nullptr;
        }
        if (codec_ctx) {
            avcodec_free_context(&codec_ctx);
            codec_ctx = nullptr;
        }
        if (fmt_ctx) {
            avformat_close_input(&fmt_ctx);
            fmt_ctx = nullptr;
        }
        if (avio_ctx) {
            av_freep(&avio_ctx->buffer);
            avio_context_free(&avio_ctx);
            avio_ctx = nullptr;
            avio_buffer = nullptr;
        } else if (avio_buffer) {
            av_free(avio_buffer);
            avio_buffer = nullptr;
        }
        if (smb2 && smb2_handle) {
            smb2_close(smb2, smb2_handle);
            smb2_handle = nullptr;
        }
        if (smb2) {
            smb2_disconnect_share(smb2);
            smb2_destroy_context(smb2);
            smb2 = nullptr;
        }
        if (local_fd >= 0) {
            close(local_fd);
            local_fd = -1;
        }
#endif
        block_cache.reset();
    }
};

#if defined(HAVE_LIBSMB2_FFMPEG) && HAVE_LIBSMB2_FFMPEG

// FFmpeg interrupt_callback: 新 Seek 到达或取消请求时立即中断阻塞读取
static int on_avio_interrupt(void* opaque) {
    auto* session = static_cast<Smb2AvioEngine::Session*>(opaque);
    if (!session) return 0;
    return session->cancel_flag.load(std::memory_order_relaxed) ? 1 : 0;
}

// 本地文件 AVIO read_packet：直接 pread64 走内核页缓存，零额外内存拷贝
static int local_avio_read(void* opaque, uint8_t* buf, int buf_size) {
    auto* session = static_cast<Smb2AvioEngine::Session*>(opaque);
    if (!session || session->local_fd < 0 || buf_size <= 0) {
        return AVERROR_EOF;
    }
    if (session->cancel_flag.load(std::memory_order_relaxed)) {
        return AVERROR_EXIT;
    }
    if (session->file_size > 0 && session->cursor_pos >= session->file_size) {
        return AVERROR_EOF;
    }
    int total = 0;
    while (total < buf_size) {
        if (session->cancel_flag.load(std::memory_order_relaxed)) {
            return total > 0 ? total : AVERROR_EXIT;
        }
        const ssize_t n = pread64(
            session->local_fd,
            buf + total,
            static_cast<size_t>(buf_size - total),
            session->cursor_pos
        );
        if (n < 0) {
            if (errno == EINTR) continue;
            LOGE("local pread64 failed fd=%d offset=%lld errno=%d",
                 session->local_fd, static_cast<long long>(session->cursor_pos), errno);
            return total > 0 ? total : AVERROR(EIO);
        }
        if (n == 0) break;
        total += static_cast<int>(n);
        session->cursor_pos += static_cast<int64_t>(n);
        session->bytes_read_smb.fetch_add(n);
    }
    return total > 0 ? total : AVERROR_EOF;
}

// 本地回环 HTTP/1.1 Range 读取（用于 WebDAV 复用代理的 TLS/鉴权/连接池，无需编入 OpenSSL）
static int http_loopback_read_range(
    Smb2AvioEngine::Session* session,
    uint64_t offset,
    uint32_t length,
    uint8_t* dst,
    int64_t* out_total_size,
    bool* out_cancelled
) {
    if (out_cancelled) *out_cancelled = false;
    const int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;

    struct sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(static_cast<uint16_t>(session->http_port));
    if (inet_pton(AF_INET, session->http_host.c_str(), &addr.sin_addr) != 1) {
        close(fd);
        return -1;
    }

    const int flags = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    int cret = connect(fd, reinterpret_cast<struct sockaddr*>(&addr), sizeof(addr));
    if (cret < 0 && errno != EINPROGRESS) {
        close(fd);
        return -1;
    }
    if (cret < 0) {
        int waited = 0;
        while (waited < 5000) {
            if (session->cancel_flag.load(std::memory_order_relaxed)) {
                if (out_cancelled) *out_cancelled = true;
                close(fd);
                return -1;
            }
            struct pollfd pfd{fd, POLLOUT, 0};
            const int pr = poll(&pfd, 1, 100);
            if (pr > 0) {
                int so_err = 0;
                socklen_t slen = sizeof(so_err);
                getsockopt(fd, SOL_SOCKET, SO_ERROR, &so_err, &slen);
                if (so_err != 0) {
                    close(fd);
                    return -1;
                }
                break;
            }
            if (pr < 0 && errno != EINTR) {
                close(fd);
                return -1;
            }
            waited += 100;
        }
        if (waited >= 5000) {
            close(fd);
            return -1;
        }
    }

    const uint64_t end = length > 0 ? (offset + length - 1) : offset;
    std::string req = "GET " + session->http_target + " HTTP/1.1\r\n"
                      "Host: " + session->http_host + ":" + std::to_string(session->http_port) + "\r\n"
                      "Range: bytes=" + std::to_string(offset) + "-" + std::to_string(end) + "\r\n"
                      "Connection: close\r\n\r\n";

    size_t sent = 0;
    while (sent < req.size()) {
        if (session->cancel_flag.load(std::memory_order_relaxed)) {
            if (out_cancelled) *out_cancelled = true;
            close(fd);
            return -1;
        }
        struct pollfd pfd{fd, POLLOUT, 0};
        const int pr = poll(&pfd, 1, 100);
        if (pr < 0 && errno != EINTR) {
            close(fd);
            return -1;
        }
        if (pr == 0) continue;
        const ssize_t n = send(fd, req.data() + sent, req.size() - sent, MSG_NOSIGNAL);
        if (n < 0) {
            if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) continue;
            close(fd);
            return -1;
        }
        sent += static_cast<size_t>(n);
    }

    std::string header_buf;
    header_buf.reserve(1024);
    size_t header_end = std::string::npos;
    uint8_t tmp[4096];
    size_t leftover_len = 0;
    size_t leftover_off = 0;

    int idle_ms = 0;
    while (header_end == std::string::npos && header_buf.size() < 32768) {
        if (session->cancel_flag.load(std::memory_order_relaxed)) {
            if (out_cancelled) *out_cancelled = true;
            close(fd);
            return -1;
        }
        struct pollfd pfd{fd, POLLIN, 0};
        const int pr = poll(&pfd, 1, 100);
        if (pr < 0) {
            if (errno == EINTR) continue;
            close(fd);
            return -1;
        }
        if (pr == 0) {
            idle_ms += 100;
            if (idle_ms >= 15000) {
                close(fd);
                return -1;
            }
            continue;
        }
        idle_ms = 0;
        const ssize_t n = recv(fd, tmp, sizeof(tmp), 0);
        if (n <= 0) {
            if (n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK)) continue;
            close(fd);
            return -1;
        }
        header_buf.append(reinterpret_cast<const char*>(tmp), static_cast<size_t>(n));
        header_end = header_buf.find("\r\n\r\n");
        if (header_end != std::string::npos) {
            leftover_off = header_end + 4;
            leftover_len = header_buf.size() - leftover_off;
        }
    }
    if (header_end == std::string::npos) {
        close(fd);
        return -1;
    }

    const std::string headers = header_buf.substr(0, header_end);
    const size_t first_nl = headers.find("\r\n");
    const std::string status_line = first_nl == std::string::npos ? headers : headers.substr(0, first_nl);
    int status_code = 0;
    const size_t sp = status_line.find(' ');
    if (sp != std::string::npos) {
        status_code = std::atoi(status_line.c_str() + sp + 1);
    }
    if (status_code != 200 && status_code != 206) {
        LOGW("http_loopback_read_range status=%d offset=%llu len=%u",
             status_code, static_cast<unsigned long long>(offset), length);
        close(fd);
        return -1;
    }

    if (out_total_size) {
        const std::string low = to_lower_ascii(headers);
        const size_t cr_pos = low.find("content-range:");
        if (cr_pos != std::string::npos) {
            const size_t cr_end = headers.find("\r\n", cr_pos);
            const std::string line = headers.substr(cr_pos, cr_end - cr_pos);
            const size_t slash = line.rfind('/');
            if (slash != std::string::npos) {
                const std::string total_str = line.substr(slash + 1);
                if (total_str.find('*') == std::string::npos) {
                    const int64_t total_val = std::strtoll(total_str.c_str(), nullptr, 10);
                    if (total_val > 0) *out_total_size = total_val;
                }
            }
        } else if (status_code == 200) {
            const size_t cl_pos = low.find("content-length:");
            if (cl_pos != std::string::npos) {
                const size_t cl_end = headers.find("\r\n", cl_pos);
                const int64_t cl_val = std::strtoll(headers.c_str() + cl_pos + 15, nullptr, 10);
                if (cl_val > 0 && cl_end > cl_pos) *out_total_size = cl_val;
            }
        }
    }

    uint32_t copied = 0;
    if (dst && length > 0 && leftover_len > 0) {
        const size_t to_copy = std::min<size_t>(leftover_len, length);
        std::memcpy(dst, header_buf.data() + leftover_off, to_copy);
        copied += static_cast<uint32_t>(to_copy);
    }

    idle_ms = 0;
    while (dst && copied < length) {
        if (session->cancel_flag.load(std::memory_order_relaxed)) {
            if (out_cancelled) *out_cancelled = true;
            close(fd);
            return copied > 0 ? static_cast<int>(copied) : -1;
        }
        struct pollfd pfd{fd, POLLIN, 0};
        const int pr = poll(&pfd, 1, 100);
        if (pr < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (pr == 0) {
            idle_ms += 100;
            if (idle_ms >= 15000) break;
            continue;
        }
        idle_ms = 0;
        const ssize_t n = recv(fd, dst + copied, length - copied, 0);
        if (n < 0) {
            if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) continue;
            break;
        }
        if (n == 0) break;
        copied += static_cast<uint32_t>(n);
    }
    close(fd);
    return static_cast<int>(copied);
}

// 自定义 AVIO read_packet：按对齐分块走 BlockLruCache -> libsmb2 pread 或回环 HTTP Range
static int smb2_avio_read(void* opaque, uint8_t* buf, int buf_size) {
    auto* session = static_cast<Smb2AvioEngine::Session*>(opaque);
    if (!session || buf_size <= 0) {
        return AVERROR_EOF;
    }
    if (session->source_kind == Smb2AvioEngine::Session::SourceKind::kSmb &&
        (!session->smb2 || !session->smb2_handle)) {
        return AVERROR_EOF;
    }
    if (session->source_kind == Smb2AvioEngine::Session::SourceKind::kHttp &&
        session->http_port <= 0) {
        return AVERROR_EOF;
    }
    if (session->cancel_flag.load(std::memory_order_relaxed)) {
        return AVERROR_EXIT;
    }
    if (session->file_size > 0 && session->cursor_pos >= session->file_size) {
        return AVERROR_EOF;
    }

    const size_t blk_sz = session->block_cache->block_size();
    int total_copied = 0;

    while (total_copied < buf_size) {
        if (session->cancel_flag.load(std::memory_order_relaxed)) {
            return total_copied > 0 ? total_copied : AVERROR_EXIT;
        }
        if (session->file_size > 0 && session->cursor_pos >= session->file_size) {
            break;
        }

        const int64_t blk_idx = session->cursor_pos / static_cast<int64_t>(blk_sz);
        const size_t blk_off = static_cast<size_t>(session->cursor_pos % static_cast<int64_t>(blk_sz));
        auto blk_data = session->block_cache->get(blk_idx);

        if (!blk_data) {
            const uint64_t req_offset = static_cast<uint64_t>(blk_idx) * static_cast<uint64_t>(blk_sz);
            uint32_t req_len = static_cast<uint32_t>(blk_sz);
            if (session->file_size > 0 &&
                req_offset + req_len > static_cast<uint64_t>(session->file_size)) {
                req_len = static_cast<uint32_t>(session->file_size - static_cast<int64_t>(req_offset));
            }
            if (req_len == 0) break;

            auto buf_vec = std::make_shared<std::vector<uint8_t>>(req_len);
            uint32_t filled = 0;
            if (session->source_kind == Smb2AvioEngine::Session::SourceKind::kHttp) {
                bool cancelled = false;
                int64_t discovered_total = 0;
                const int n = http_loopback_read_range(
                    session, req_offset, req_len, buf_vec->data(), &discovered_total, &cancelled
                );
                if (discovered_total > 0 && session->file_size <= 0) {
                    session->file_size = discovered_total;
                }
                if (cancelled) {
                    return total_copied > 0 ? total_copied : AVERROR_EXIT;
                }
                if (n < 0) {
                    LOGE("http_loopback_read_range failed offset=%llu len=%u",
                         static_cast<unsigned long long>(req_offset), req_len);
                    return total_copied > 0 ? total_copied : AVERROR(EIO);
                }
                filled = static_cast<uint32_t>(n);
                session->bytes_read_smb.fetch_add(n);
            } else {
                while (filled < req_len) {
                    if (session->cancel_flag.load(std::memory_order_relaxed)) {
                        return total_copied > 0 ? total_copied : AVERROR_EXIT;
                    }
                    const int n = smb2_pread(
                        session->smb2,
                        session->smb2_handle,
                        buf_vec->data() + filled,
                        req_len - filled,
                        req_offset + filled
                    );
                    if (n < 0) {
                        LOGE("smb2_pread failed offset=%llu err=%s",
                             static_cast<unsigned long long>(req_offset + filled),
                             smb2_get_error(session->smb2));
                        return total_copied > 0 ? total_copied : AVERROR(EIO);
                    }
                    if (n == 0) break;
                    filled += static_cast<uint32_t>(n);
                    session->bytes_read_smb.fetch_add(n);
                }
            }
            buf_vec->resize(filled);
            if (buf_vec->empty()) break;
            blk_data = buf_vec;
            session->block_cache->put(blk_idx, blk_data);
        }

        if (blk_off >= blk_data->size()) break;
        const size_t avail = blk_data->size() - blk_off;
        const size_t to_copy = std::min(avail, static_cast<size_t>(buf_size - total_copied));
        std::memcpy(buf + total_copied, blk_data->data() + blk_off, to_copy);
        total_copied += static_cast<int>(to_copy);
        session->cursor_pos += static_cast<int64_t>(to_copy);
    }

    return total_copied > 0 ? total_copied : AVERROR_EOF;
}

// 自定义 AVIO seek：O(1) 更新逻辑游标并支持 AVSEEK_SIZE
static int64_t smb2_avio_seek(void* opaque, int64_t offset, int whence) {
    auto* session = static_cast<Smb2AvioEngine::Session*>(opaque);
    if (!session) return AVERROR(EINVAL);

    if (whence == AVSEEK_SIZE) {
        return session->file_size > 0 ? session->file_size : AVERROR(ENOSYS);
    }
    const int base_whence = whence & ~AVSEEK_FORCE;
    int64_t new_pos = session->cursor_pos;
    switch (base_whence) {
        case SEEK_SET:
            new_pos = offset;
            break;
        case SEEK_CUR:
            new_pos = session->cursor_pos + offset;
            break;
        case SEEK_END:
            if (session->file_size <= 0) return AVERROR(EINVAL);
            new_pos = session->file_size + offset;
            break;
        default:
            return AVERROR(EINVAL);
    }
    if (new_pos < 0) return AVERROR(EINVAL);
    if (session->file_size > 0 && new_pos > session->file_size) {
        new_pos = session->file_size;
    }
    session->cursor_pos = new_pos;
    return new_pos;
}

#endif // HAVE_LIBSMB2_FFMPEG

Smb2AvioEngine& Smb2AvioEngine::instance() {
    static Smb2AvioEngine inst;
    return inst;
}

Smb2AvioEngine::~Smb2AvioEngine() {
    release_all_sessions();
}

bool Smb2AvioEngine::is_available() const {
#if defined(HAVE_LIBSMB2_FFMPEG) && HAVE_LIBSMB2_FFMPEG
    return true;
#else
    return false;
#endif
}

void Smb2AvioEngine::set_options(const EngineOptions& opts) {
    std::lock_guard<std::mutex> lock(config_mu_);
    options_ = opts;
    options_.block_size_kb = std::clamp(options_.block_size_kb, 256, 1024);
    options_.max_cache_blocks = std::clamp(options_.max_cache_blocks, 8, 256);
    options_.avio_buffer_kb = std::clamp(options_.avio_buffer_kb, 64, 256);
    options_.probesize_kb = std::clamp(options_.probesize_kb, 512, 4096);
    options_.analyze_duration_ms = std::clamp(options_.analyze_duration_ms, 200, 5000);
    options_.bucket_ms = std::clamp(options_.bucket_ms, 250, 5000);
    options_.pin_edge_blocks = std::clamp(options_.pin_edge_blocks, 1, 8);
    options_.decode_threads = std::clamp(options_.decode_threads, 1, 4);
    LOGI("Updated options: block=%dKB maxBlocks=%d avioBuf=%dKB probesize=%dKB analyze=%dms bucket=%dms pinEdge=%d threads=%d",
         options_.block_size_kb, options_.max_cache_blocks, options_.avio_buffer_kb,
         options_.probesize_kb, options_.analyze_duration_ms, options_.bucket_ms,
         options_.pin_edge_blocks, options_.decode_threads);
}

EngineOptions Smb2AvioEngine::get_options() const {
    std::lock_guard<std::mutex> lock(config_mu_);
    return options_;
}

void Smb2AvioEngine::upsert_server_config(const SmbServerConfig& cfg) {
    if (cfg.id.empty()) return;
    bool changed = false;
    {
        std::lock_guard<std::mutex> lock(config_mu_);
        auto it = server_configs_.find(cfg.id);
        if (it != server_configs_.end()) {
            const auto& old = it->second;
            changed = old.host != cfg.host || old.port != cfg.port || old.share != cfg.share ||
                      old.username != cfg.username || old.password != cfg.password ||
                      old.domain != cfg.domain || old.timeout_sec != cfg.timeout_sec;
        } else {
            changed = true;
        }
        server_configs_[cfg.id] = cfg;
    }
    if (changed) Smb2RangeReaderManager::instance().invalidate_server(cfg.id);
    LOGD("Synced SMB2 server config id=%s host=%s:%d share=%s user=%s timeout=%ds",
         cfg.id.c_str(), cfg.host.c_str(), cfg.port, cfg.share.c_str(),
         cfg.username.c_str(), cfg.timeout_sec);
}

void Smb2AvioEngine::remove_server_config(const std::string& server_id) {
    {
        std::lock_guard<std::mutex> lock(config_mu_);
        server_configs_.erase(server_id);
    }
    Smb2RangeReaderManager::instance().invalidate_server(server_id);
}

void Smb2AvioEngine::clear_server_configs() {
    {
        std::lock_guard<std::mutex> lock(config_mu_);
        server_configs_.clear();
    }
    Smb2RangeReaderManager::instance().clear();
}

void Smb2AvioEngine::cancel_session(const std::string& session_key) {
    std::shared_ptr<Session> s;
    {
        std::lock_guard<std::mutex> lock(session_mu_);
        // Advance the native generation as well as setting the interrupt flag.
        // This also invalidates an extraction that has entered JNI but is still
        // waiting for the session I/O mutex.
        auto [gen_it, inserted] = session_generations_.try_emplace(session_key, 0);
        (void)inserted;
        gen_it->second.fetch_add(1, std::memory_order_relaxed);
        auto it = sessions_.find(session_key);
        if (it != sessions_.end()) s = it->second;
    }
    if (s) {
        s->cancel_flag.store(true, std::memory_order_relaxed);
        LOGD("Cancelled active SMB2 AVIO session=%s", session_key.c_str());
    }
}

void Smb2AvioEngine::release_session(const std::string& session_key) {
    std::shared_ptr<Session> s;
    {
        std::lock_guard<std::mutex> lock(session_mu_);
        auto it = sessions_.find(session_key);
        if (it != sessions_.end()) {
            s = std::move(it->second);
            sessions_.erase(it);
        }
        session_generations_.erase(session_key);
    }
    if (s) {
        s->cancel_flag.store(true, std::memory_order_relaxed);
        std::lock_guard<std::mutex> io_lock(s->io_mu);
        s->close_resources();
        LOGI("Released SMB2 AVIO session=%s", session_key.c_str());
    }
}

void Smb2AvioEngine::release_all_sessions() {
    std::vector<std::shared_ptr<Session>> to_close;
    {
        std::lock_guard<std::mutex> lock(session_mu_);
        for (auto& kv : sessions_) {
            kv.second->cancel_flag.store(true, std::memory_order_relaxed);
            to_close.push_back(std::move(kv.second));
        }
        sessions_.clear();
        session_generations_.clear();
    }
    for (auto& s : to_close) {
        std::lock_guard<std::mutex> io_lock(s->io_mu);
        s->close_resources();
    }
    LOGI("Released all SMB2 AVIO sessions count=%zu", to_close.size());
}

std::shared_ptr<Smb2AvioEngine::Session> Smb2AvioEngine::get_or_create_session(
    const std::string& session_key,
    const SmbServerConfig& cfg,
    const std::string& smb_path,
    const EngineOptions& opts,
    std::string* out_err
) {
    {
        std::lock_guard<std::mutex> lock(session_mu_);
        auto it = sessions_.find(session_key);
        if (it != sessions_.end()) {
            if (!it->second->demuxer_poisoned.load(std::memory_order_relaxed)) {
                return it->second;
            }
            LOGW("Recreating poisoned SMB2 AVIO session=%s", session_key.c_str());
            it->second->cancel_flag.store(true, std::memory_order_relaxed);
            sessions_.erase(it);
        }
    }

#if !(defined(HAVE_LIBSMB2_FFMPEG) && HAVE_LIBSMB2_FFMPEG)
    (void)cfg;
    (void)smb_path;
    (void)opts;
    (void)out_err;
    return nullptr;
#else
    auto s = std::make_shared<Session>();
    s->session_key = session_key;
    s->server_id = cfg.id;
    s->smb_path = smb_path;

    const int64_t t0 = now_ms();
    auto set_err = [&](const std::string& msg) {
        if (out_err) *out_err = msg;
    };

    std::string norm_path = smb_path;
    if (cfg.id == kLocalServerId) {
        s->source_kind = Session::SourceKind::kLocal;
        s->local_fd = open(smb_path.c_str(), O_RDONLY);
        if (s->local_fd < 0) {
            LOGE("local open failed (%s): errno=%d", smb_path.c_str(), errno);
            set_err("local open failed (" + smb_path + "): errno=" + std::to_string(errno));
            return nullptr;
        }
        struct stat st{};
        if (fstat(s->local_fd, &st) == 0) {
            s->file_size = static_cast<int64_t>(st.st_size);
        }
    } else if (cfg.id == kHttpServerId) {
        s->source_kind = Session::SourceKind::kHttp;
        if (!parse_loopback_http_url(smb_path, &s->http_host, &s->http_port, &s->http_target)) {
            LOGE("invalid loopback HTTP URL: %s", smb_path.c_str());
            set_err("invalid loopback HTTP URL");
            return nullptr;
        }
        // Probe total file size with a 1-byte Range request for accurate SEEK_END and pinned tail Cues.
        uint8_t probe_byte = 0;
        int64_t total_size = 0;
        bool cancelled = false;
        const int pr = http_loopback_read_range(s.get(), 0, 1, &probe_byte, &total_size, &cancelled);
        if (pr < 0) {
            LOGE("HTTP loopback probe failed (%s)", s->http_target.c_str());
            set_err("HTTP loopback probe failed");
            return nullptr;
        }
        if (total_size > 0) s->file_size = total_size;
        s->block_cache = std::make_unique<BlockLruCache>(
            static_cast<size_t>(opts.block_size_kb) * 1024,
            static_cast<size_t>(opts.max_cache_blocks),
            static_cast<size_t>(opts.pin_edge_blocks),
            s->file_size
        );
    } else {
        s->source_kind = Session::SourceKind::kSmb;
        s->smb2 = smb2_init_context();
        if (!s->smb2) {
            LOGE("smb2_init_context failed for session=%s", session_key.c_str());
            set_err("smb2_init_context failed");
            return nullptr;
        }

        smb2_set_security_mode(s->smb2, SMB2_NEGOTIATE_SIGNING_ENABLED);
        if (!cfg.username.empty()) {
            smb2_set_user(s->smb2, cfg.username.c_str());
        }
        if (!cfg.password.empty()) {
            smb2_set_password(s->smb2, cfg.password.c_str());
        }
        if (!cfg.domain.empty()) {
            smb2_set_domain(s->smb2, cfg.domain.c_str());
        }
        smb2_set_timeout(s->smb2, cfg.timeout_sec > 0 ? cfg.timeout_sec : 30);

        std::string server_addr = cfg.host;
        if (cfg.port > 0 && cfg.port != 445) {
            server_addr += ":" + std::to_string(cfg.port);
        }
        const char* share_user = cfg.username.empty() ? nullptr : cfg.username.c_str();
        if (smb2_connect_share(s->smb2, server_addr.c_str(), cfg.share.c_str(), share_user) < 0) {
            const char* e = smb2_get_error(s->smb2);
            LOGE("smb2_connect_share failed (%s/%s): %s",
                 server_addr.c_str(), cfg.share.c_str(), e ? e : "unknown");
            set_err(std::string("smb2_connect_share failed (") + server_addr + "/" + cfg.share + "): " + (e ? e : "unknown"));
            return nullptr;
        }

        norm_path = normalize_smb_path(smb_path);
        s->smb2_handle = smb2_open(s->smb2, norm_path.c_str(), O_RDONLY);
        if (!s->smb2_handle) {
            const char* e = smb2_get_error(s->smb2);
            LOGE("smb2_open failed (%s): %s", norm_path.c_str(), e ? e : "unknown");
            set_err(std::string("smb2_open failed (") + norm_path + "): " + (e ? e : "unknown"));
            return nullptr;
        }

        struct smb2_stat_64 st{};
        if (smb2_fstat(s->smb2, s->smb2_handle, &st) == 0) {
            s->file_size = static_cast<int64_t>(st.smb2_size);
        }

        // 核心技术点②：独立句柄 + 对齐分块 LRU（固定常驻首尾索引块）
        s->block_cache = std::make_unique<BlockLruCache>(
            static_cast<size_t>(opts.block_size_kb) * 1024,
            static_cast<size_t>(opts.max_cache_blocks),
            static_cast<size_t>(opts.pin_edge_blocks),
            s->file_size
        );
    }

    // 进阶技巧：avio_alloc_context 缓冲区控制在 64KB~256KB
    const int avio_buf_size = opts.avio_buffer_kb * 1024;
    s->avio_buffer = static_cast<uint8_t*>(av_malloc(avio_buf_size));
    if (!s->avio_buffer) {
        LOGE("av_malloc(%d) failed", avio_buf_size);
        return nullptr;
    }

    s->avio_ctx = avio_alloc_context(
        s->avio_buffer,
        avio_buf_size,
        0, // read-only
        s.get(),
        s->source_kind == Session::SourceKind::kLocal ? local_avio_read : smb2_avio_read,
        nullptr,
        smb2_avio_seek
    );
    if (!s->avio_ctx) {
        LOGE("avio_alloc_context failed");
        return nullptr;
    }
    s->avio_ctx->seekable = AVIO_SEEKABLE_NORMAL;

    s->fmt_ctx = avformat_alloc_context();
    if (!s->fmt_ctx) {
        LOGE("avformat_alloc_context failed");
        return nullptr;
    }
    s->fmt_ctx->pb = s->avio_ctx;
    s->fmt_ctx->flags |= AVFMT_FLAG_CUSTOM_IO | AVFMT_FLAG_FAST_SEEK;
    // 核心技术点④：绑定 interrupt_callback 支持拖动时瞬时打断 SMB 读取
    s->fmt_ctx->interrupt_callback.callback = on_avio_interrupt;
    s->fmt_ctx->interrupt_callback.opaque = s.get();
    // 核心技术点②：限制 probesize / max_analyze_duration 加速打开
    s->fmt_ctx->probesize = static_cast<int64_t>(opts.probesize_kb) * 1024;
    s->fmt_ctx->max_analyze_duration = static_cast<int64_t>(opts.analyze_duration_ms) * 1000;

    int ret = avformat_open_input(&s->fmt_ctx, nullptr, nullptr, nullptr);
    if (ret < 0) {
        char errbuf[128]{0};
        av_strerror(ret, errbuf, sizeof(errbuf));
        LOGE("avformat_open_input failed (%s): %s", norm_path.c_str(), errbuf);
        set_err(std::string("avformat_open_input failed: ") + errbuf);
        s->fmt_ctx = nullptr; // already freed on failure
        return nullptr;
    }

    ret = avformat_find_stream_info(s->fmt_ctx, nullptr);
    if (ret < 0) {
        char errbuf[128]{0};
        av_strerror(ret, errbuf, sizeof(errbuf));
        LOGW("avformat_find_stream_info warning (%s): %s", norm_path.c_str(), errbuf);
    }

    s->video_stream_index = av_find_best_stream(s->fmt_ctx, AVMEDIA_TYPE_VIDEO, -1, -1, nullptr, 0);
    if (s->video_stream_index < 0) {
        LOGE("No video stream found in %s", norm_path.c_str());
        set_err("No video stream found");
        return nullptr;
    }

    // 性能优化：丢弃所有非视频流（音轨/字幕/附件），大幅减少 4K MKV 的 SMB 读取与解复用开销
    for (unsigned int i = 0; i < s->fmt_ctx->nb_streams; ++i) {
        if (static_cast<int>(i) != s->video_stream_index) {
            s->fmt_ctx->streams[i]->discard = AVDISCARD_ALL;
        }
    }

    AVStream* vst = s->fmt_ctx->streams[s->video_stream_index];
    if (s->fmt_ctx->duration != AV_NOPTS_VALUE && s->fmt_ctx->duration > 0) {
        s->duration_ms = s->fmt_ctx->duration / 1000;
    } else if (vst->duration != AV_NOPTS_VALUE && vst->duration > 0) {
        s->duration_ms = av_rescale_q(vst->duration, vst->time_base, {1, 1000});
    }

    const AVCodec* decoder = avcodec_find_decoder(vst->codecpar->codec_id);
    if (!decoder) {
        LOGE("Decoder not found for codec_id=%d", vst->codecpar->codec_id);
        set_err("Decoder not found for codec_id=" + std::to_string(vst->codecpar->codec_id));
        return nullptr;
    }

    s->codec_ctx = avcodec_alloc_context3(decoder);
    if (!s->codec_ctx) return nullptr;
    if (avcodec_parameters_to_context(s->codec_ctx, vst->codecpar) < 0) return nullptr;

    // 核心技术点①：强制仅解码关键帧（丢弃所有非 I 帧）+ 轻量线程数
    // 保留 skip_idct=AVDISCARD_DEFAULT 避免部分解码器异常丢弃 I 帧块
    s->codec_ctx->skip_frame = AVDISCARD_NONKEY;
    s->codec_ctx->skip_loop_filter = AVDISCARD_ALL;
    s->codec_ctx->skip_idct = AVDISCARD_DEFAULT;
    // 性能优化：单帧 I 帧预览使用切片级多线程 (FF_THREAD_SLICE)，避免帧级流水线延迟
    s->codec_ctx->thread_type = FF_THREAD_SLICE;
    s->codec_ctx->thread_count = opts.decode_threads;

    const int open_codec_ret = avcodec_open2(s->codec_ctx, decoder, nullptr);
    if (open_codec_ret < 0) {
        char errbuf[128]{0};
        av_strerror(open_codec_ret, errbuf, sizeof(errbuf));
        LOGE("avcodec_open2 failed for %s: %s", decoder->name, errbuf);
        set_err(std::string("avcodec_open2 failed (") + decoder->name + "): " + errbuf);
        return nullptr;
    }
    s->reusable_pkt = av_packet_alloc();
    s->reusable_frame = av_frame_alloc();

    const int64_t open_ms = now_ms() - t0;
    LOGI("Opened SMB2 AVIO session=%s file=%s size=%lld dur=%lldms codec=%s avioBuf=%dKB blk=%dKB openMs=%lldms",
         session_key.c_str(), norm_path.c_str(),
         static_cast<long long>(s->file_size),
         static_cast<long long>(s->duration_ms),
         decoder->name, opts.avio_buffer_kb, opts.block_size_kb,
         static_cast<long long>(open_ms));

    {
        std::lock_guard<std::mutex> lock(session_mu_);
        // 简单会话上限控制（支持最多 6 路并发预览 worker + 按需拖动 + 缩略图会话）
        if (sessions_.size() >= 8) {
            auto victim_it = sessions_.begin();
            if (victim_it != sessions_.end() && victim_it->first != session_key) {
                victim_it->second->cancel_flag.store(true, std::memory_order_relaxed);
                sessions_.erase(victim_it);
            }
        }
        sessions_[session_key] = s;
    }
    return s;
#endif
}

int64_t Smb2AvioEngine::probe_duration_ms(
    const std::string& session_key,
    const std::string& server_id,
    const std::string& smb_path
) {
#if !(defined(HAVE_LIBSMB2_FFMPEG) && HAVE_LIBSMB2_FFMPEG)
    (void)session_key;
    (void)server_id;
    (void)smb_path;
    return 0;
#else
    SmbServerConfig cfg;
    EngineOptions opts;
    {
        std::lock_guard<std::mutex> lock(config_mu_);
        opts = options_;
        if (server_id == kLocalServerId || server_id == kHttpServerId) {
            cfg.id = server_id;
        } else {
            const auto it = server_configs_.find(server_id);
            if (it == server_configs_.end()) return 0;
            cfg = it->second;
        }
    }

    // Duration probing and frame extraction share one reusable AVIO session.
    // This avoids a separate FFprobe/HTTP request reopening and probing the
    // same remote container before every first thumbnail.
    auto& range_manager = Smb2RangeReaderManager::instance();
    range_manager.begin_keyframe_priority();
    struct DurationProbePriorityGuard {
        Smb2RangeReaderManager& manager;
        ~DurationProbePriorityGuard() { manager.end_keyframe_priority(); }
    } priority_guard{range_manager};

    std::string open_err;
    auto session = get_or_create_session(session_key, cfg, smb_path, opts, &open_err);
    if (!session) {
        LOGW("probe_duration_ms failed session=%s: %s", session_key.c_str(),
             open_err.empty() ? "unable to open AVIO session" : open_err.c_str());
        return 0;
    }
    std::lock_guard<std::mutex> io_lock(session->io_mu);
    return std::max<int64_t>(0, session->duration_ms);
#endif
}

KeyframeResult Smb2AvioEngine::extract_keyframe(
    const std::string& session_key,
    const std::string& server_id,
    const std::string& smb_path,
    int64_t target_ms,
    int max_edge,
    uint64_t generation
) {
    return extract_keyframe_into(
        session_key, server_id, smb_path, target_ms, max_edge, generation, nullptr, 0
    );
}

KeyframeResult Smb2AvioEngine::extract_keyframe_into(
    const std::string& session_key,
    const std::string& server_id,
    const std::string& smb_path,
    int64_t target_ms,
    int max_edge,
    uint64_t generation,
    uint8_t* external_rgba_dst,
    size_t external_rgba_cap
) {
    KeyframeResult res;
    const int64_t t0 = now_ms();

#if !(defined(HAVE_LIBSMB2_FFMPEG) && HAVE_LIBSMB2_FFMPEG)
    (void)session_key;
    (void)server_id;
    (void)smb_path;
    (void)target_ms;
    (void)max_edge;
    (void)generation;
    res.error = "libsmb2/FFmpeg prebuilt libraries not bundled in android/app/src/main/cpp/prebuilt/<ABI>";
    res.elapsed_ms = now_ms() - t0;
    LOGW("%s", res.error.c_str());
    return res;
#else
    SmbServerConfig cfg;
    EngineOptions opts;
    {
        std::lock_guard<std::mutex> lock(config_mu_);
        opts = options_;
        if (server_id == kLocalServerId || server_id == kHttpServerId) {
            cfg.id = server_id;
        } else {
            auto it = server_configs_.find(server_id);
            if (it == server_configs_.end()) {
                res.error = "SMB server config not synced: " + server_id;
                res.elapsed_ms = now_ms() - t0;
                return res;
            }
            cfg = it->second;
        }
    }

    // Prioritize seek-preview I/O over speculative playback read-ahead.
    // RangeReader continues to serve demanded HTTP ranges, but pauses its
    // background prefetch until this extraction completes.
    auto& range_manager = Smb2RangeReaderManager::instance();
    range_manager.begin_keyframe_priority();
    struct KeyframePriorityGuard {
        Smb2RangeReaderManager& manager;
        ~KeyframePriorityGuard() { manager.end_keyframe_priority(); }
    } priority_guard{range_manager};

    // 核心技术点④：Latest-Wins 仅当新请求严格推进代际时才中断上一条阻塞中的读取
    uint64_t effective_gen = generation;
    bool did_advance_gen = false;
    {
        std::lock_guard<std::mutex> lock(session_mu_);
        auto [gen_it, inserted] = session_generations_.try_emplace(session_key, 0);
        (void)inserted;
        auto& gen_ref = gen_it->second;
        if (effective_gen == 0) {
            effective_gen = gen_ref.fetch_add(1) + 1;
            did_advance_gen = true;
        } else {
            uint64_t prev = gen_ref.load();
            while (effective_gen > prev) {
                if (gen_ref.compare_exchange_weak(prev, effective_gen)) {
                    did_advance_gen = true;
                    break;
                }
            }
        }
        if (did_advance_gen) {
            auto sit = sessions_.find(session_key);
            if (sit != sessions_.end()) {
                sit->second->cancel_flag.store(true, std::memory_order_relaxed);
            }
        }
    }

    std::string open_err;
    auto s = get_or_create_session(session_key, cfg, smb_path, opts, &open_err);
    if (!s) {
        res.error = open_err.empty() ? "Failed to open dedicated SMB2 AVIO session" : open_err;
        res.elapsed_ms = now_ms() - t0;
        return res;
    }

    std::lock_guard<std::mutex> io_lock(s->io_mu);
    {
        std::lock_guard<std::mutex> lock(session_mu_);
        auto git = session_generations_.find(session_key);
        if (git == session_generations_.end()
            || effective_gen < git->second.load()
            || s->cancel_flag.load(std::memory_order_relaxed)) {
            res.cancelled = true;
            res.error = "Superseded or released seek session";
            res.elapsed_ms = now_ms() - t0;
            return res;
        }
    }

    s->cancel_flag.store(false, std::memory_order_relaxed);
    s->current_generation.store(effective_gen, std::memory_order_relaxed);
    const int64_t start_bytes = s->bytes_read_smb.load();
    const int64_t start_hits = s->block_cache ? s->block_cache->hits() : 0;
    const int64_t start_misses = s->block_cache ? s->block_cache->misses() : 0;

    // 性能优化：丢弃所有非视频流（音轨/字幕/附件），大幅减少 4K MKV 的 SMB 读取与解复用开销
    for (unsigned int i = 0; i < s->fmt_ctx->nb_streams; ++i) {
        if (static_cast<int>(i) != s->video_stream_index) {
            s->fmt_ctx->streams[i]->discard = AVDISCARD_ALL;
        }
    }

    AVStream* vst = s->fmt_ctx->streams[s->video_stream_index];
    const int64_t clamped_ms = std::max<int64_t>(0, target_ms);
    // AVStream timestamps are not guaranteed to start at zero (MPEG-TS and
    // some remuxed MP4/MKV files commonly carry a non-zero start_time). Seek
    // using the stream's actual timestamp origin, while keeping the public
    // target expressed as milliseconds from the beginning of the media.
    int64_t stream_start_pts = vst->start_time;
    if (stream_start_pts == AV_NOPTS_VALUE) {
        stream_start_pts = (s->fmt_ctx->start_time != AV_NOPTS_VALUE)
            ? av_rescale_q(s->fmt_ctx->start_time, AV_TIME_BASE_Q, vst->time_base)
            : 0;
    }
    const int64_t target_pts = stream_start_pts +
        av_rescale_q(clamped_ms, {1, 1000}, vst->time_base);

    // Clear stale EOF / error flags left by a previous EOF or interrupted read
    // so the reused AVIOContext does not immediately fail subsequent seeks.
    if (s->avio_ctx) {
        s->avio_ctx->eof_reached = 0;
        s->avio_ctx->error = 0;
    }

    // Keep the measured fast path: one indexed backward seek per preview.
    // On failure, fail this request rather than decoding from the old cursor
    // (which can silently return a frame from the file head).
    const int seek_ret = av_seek_frame(
        s->fmt_ctx,
        s->video_stream_index,
        target_pts,
        AVSEEK_FLAG_BACKWARD
    );
    if (seek_ret < 0) {
        char errbuf[128]{0};
        av_strerror(seek_ret, errbuf, sizeof(errbuf));
        res.error = std::string("seek to requested thumbnail timestamp failed: ") + errbuf;
        s->demuxer_poisoned.store(true, std::memory_order_relaxed);
        LOGW("%s targetMs=%lld", res.error.c_str(), static_cast<long long>(clamped_ms));
    }
    avcodec_flush_buffers(s->codec_ctx);

    AVPacket* pkt = s->reusable_pkt ? s->reusable_pkt : av_packet_alloc();
    AVFrame* frame = s->reusable_frame ? s->reusable_frame : av_frame_alloc();
    av_packet_unref(pkt);
    av_frame_unref(frame);
    bool got_frame = false;

    int key_pkts_seen = 0;
    int last_read_ret = 0;
    int blank_skipped = 0;
    const int max_blank_skips = 4;
    auto is_blank_or_transparent_frame = [&](AVFrame* f) -> const char* {
        if (!f || !f->data[0] || f->linesize[0] == 0) return "empty_plane";
        const int w = f->width;
        const int h = f->height;
        if (w <= 0 || h <= 0) return "empty_size";
        // For planar YUV (8/10-bit), sample 64 points directly on the Y plane (<0.01ms, zero sws_scale cost).
        const AVPixelFormat fmt = static_cast<AVPixelFormat>(f->format);
        const bool is_yuv8 =
            fmt == AV_PIX_FMT_YUV420P || fmt == AV_PIX_FMT_YUVJ420P ||
            fmt == AV_PIX_FMT_YUV422P || fmt == AV_PIX_FMT_YUVJ422P ||
            fmt == AV_PIX_FMT_YUV444P || fmt == AV_PIX_FMT_YUVJ444P ||
            fmt == AV_PIX_FMT_NV12 || fmt == AV_PIX_FMT_NV21;
        if (is_yuv8) {
            const int step_y = std::max(1, h / 8);
            const int step_x = std::max(1, w / 8);
            int min_y = 255;
            int max_y = 0;
            for (int y = step_y / 2; y < h; y += step_y) {
                const uint8_t* row = f->data[0] + static_cast<size_t>(y) * f->linesize[0];
                for (int x = step_x / 2; x < w; x += step_x) {
                    const int v = row[x];
                    if (v < min_y) min_y = v;
                    if (v > max_y) max_y = v;
                }
            }
            const int high_thresh = (fmt == AV_PIX_FMT_YUVJ420P || fmt == AV_PIX_FMT_YUVJ422P || fmt == AV_PIX_FMT_YUVJ444P) ? 248 : 230;
            if (min_y >= high_thresh && (max_y - min_y) <= 4) {
                return "blank_white";
            }
        } else if (fmt == AV_PIX_FMT_YUV420P10LE || fmt == AV_PIX_FMT_YUV422P10LE || fmt == AV_PIX_FMT_YUV444P10LE) {
            const int step_y = std::max(1, h / 8);
            const int step_x = std::max(1, w / 8);
            int min_y = 1023;
            int max_y = 0;
            for (int y = step_y / 2; y < h; y += step_y) {
                const uint16_t* row = reinterpret_cast<const uint16_t*>(
                    f->data[0] + static_cast<size_t>(y) * f->linesize[0]
                );
                for (int x = step_x / 2; x < w; x += step_x) {
                    const int v = row[x];
                    if (v < min_y) min_y = v;
                    if (v > max_y) max_y = v;
                }
            }
            if (min_y >= 920 && (max_y - min_y) <= 16) {
                return "blank_white";
            }
        }
        return nullptr;
    };

    while (seek_ret >= 0 && !s->cancel_flag.load(std::memory_order_relaxed)) {
        const int r = av_read_frame(s->fmt_ctx, pkt);
        if (r < 0) {
            last_read_ret = r;
            if (r == AVERROR_EXIT || s->cancel_flag.load(std::memory_order_relaxed)) {
                res.cancelled = true;
                res.error = "Interrupted by newer seek request";
            } else if (r != AVERROR_EOF) {
                char errbuf[128]{0};
                av_strerror(r, errbuf, sizeof(errbuf));
                res.error = std::string("av_read_frame failed: ") + errbuf;
            }
            break;
        }
        if (pkt->stream_index == s->video_stream_index && (pkt->flags & AV_PKT_FLAG_KEY)) {
            key_pkts_seen++;
            const int sr = avcodec_send_packet(s->codec_ctx, pkt);
            if (sr == 0 || sr == AVERROR(EAGAIN)) {
                int fr = avcodec_receive_frame(s->codec_ctx, frame);
                if (fr == 0) {
                    got_frame = true;
                } else if (fr == AVERROR(EAGAIN)) {
                    // H.264/HEVC/AV1 等含重排缓冲的解码器首帧常返回 EAGAIN，立即 flush 拉出已解码 I 帧
                    avcodec_send_packet(s->codec_ctx, nullptr);
                    while (true) {
                        fr = avcodec_receive_frame(s->codec_ctx, frame);
                        if (fr == 0) {
                            got_frame = true;
                            break;
                        }
                        if (fr != AVERROR(EAGAIN)) break;
                    }
                    avcodec_flush_buffers(s->codec_ctx);
                }
                if (got_frame) {
                    const char* blank_reason = is_blank_or_transparent_frame(frame);
                    if (blank_reason != nullptr && blank_skipped < max_blank_skips) {
                        blank_skipped++;
                        LOGW("Skipping %s keyframe (%d/%d) session=%s reqMs=%lld fmt=%d %dx%d",
                             blank_reason, blank_skipped, max_blank_skips,
                             session_key.c_str(), static_cast<long long>(clamped_ms),
                             frame->format, frame->width, frame->height);
                        got_frame = false;
                        av_frame_unref(frame);
                        av_packet_unref(pkt);
                        continue;
                    }
                    av_packet_unref(pkt);
                    break;
                }
            }
        }
        av_packet_unref(pkt);
    }
    if (!got_frame && !res.cancelled && res.error.empty()) {
        const int avio_eof = s->avio_ctx ? s->avio_ctx->eof_reached : -1;
        const int avio_err = s->avio_ctx ? s->avio_ctx->error : 0;
        const int64_t pos = s->cursor_pos;
        res.error = "No keyframe decoded at target timestamp (keyPktsSeen=" +
            std::to_string(key_pkts_seen) +
            ", readRet=" + std::to_string(last_read_ret) +
            ", avioEof=" + std::to_string(avio_eof) +
            ", avioErr=" + std::to_string(avio_err) +
            ", pos=" + std::to_string(pos) +
            "/" + std::to_string(s->file_size) + ")";
        if (last_read_ret == AVERROR_EOF && key_pkts_seen == 0 &&
            s->duration_ms > 0 && clamped_ms + 10000 < s->duration_ms) {
            LOGW("Unexpected early EOF during seek preview session=%s targetMs=%lld durMs=%lld %s; marking session poisoned for reopen",
                 session_key.c_str(),
                 static_cast<long long>(clamped_ms),
                 static_cast<long long>(s->duration_ms),
                 res.error.c_str());
            s->demuxer_poisoned.store(true, std::memory_order_relaxed);
        }
    }

    int64_t selected_frame_ms = clamped_ms;
    if (got_frame) {
        int64_t frame_pts = frame->best_effort_timestamp;
        if (frame_pts == AV_NOPTS_VALUE) frame_pts = frame->pts;
        if (frame_pts != AV_NOPTS_VALUE) {
            selected_frame_ms = av_rescale_q(
                frame_pts - stream_start_pts,
                vst->time_base,
                {1, 1000}
            );

            // Guard only the unmistakable file-head regression. Do not reject
            // ordinary long-GOP files merely because their preceding keyframe
            // is several seconds before the requested timestamp.
            if (clamped_ms >= 10000 && selected_frame_ms < 1000) {
                res.error = "seek returned file-head frame (frameMs=" +
                    std::to_string(selected_frame_ms) + ", targetMs=" +
                    std::to_string(clamped_ms) + ")";
                LOGW("%s", res.error.c_str());
                got_frame = false;
            }
        }
    }

    if (got_frame && frame->width > 0 && frame->height > 0) {
        const int max_dim = std::max(64, max_edge);
        const int src_max = std::max(frame->width, frame->height);
        const double scale = src_max > max_dim ? static_cast<double>(max_dim) / src_max : 1.0;
        const int dst_w = std::max(2, (static_cast<int>(std::lround(frame->width * scale)) / 2) * 2);
        const int dst_h = std::max(2, (static_cast<int>(std::lround(frame->height * scale)) / 2) * 2);

        if (!s->sws_ctx ||
            s->last_sws_src_w != frame->width ||
            s->last_sws_src_h != frame->height ||
            s->last_sws_src_fmt != frame->format ||
            s->last_sws_dst_w != dst_w ||
            s->last_sws_dst_h != dst_h) {
            if (s->sws_ctx) sws_freeContext(s->sws_ctx);
            s->sws_ctx = sws_getContext(
                frame->width, frame->height, static_cast<AVPixelFormat>(frame->format),
                dst_w, dst_h, AV_PIX_FMT_RGBA,
                SWS_FAST_BILINEAR, nullptr, nullptr, nullptr
            );
            s->last_sws_src_w = frame->width;
            s->last_sws_src_h = frame->height;
            s->last_sws_src_fmt = frame->format;
            s->last_sws_dst_w = dst_w;
            s->last_sws_dst_h = dst_h;
        }

        if (!frame->data[0] || frame->linesize[0] == 0) {
            res.error = "Decoded frame has empty plane data";
        } else if (s->sws_ctx) {
            const size_t total_px = static_cast<size_t>(dst_w) * static_cast<size_t>(dst_h);
            const size_t need_bytes = total_px * 4;
            const bool use_external = (external_rgba_dst != nullptr && external_rgba_cap >= need_bytes);
            uint8_t* rgba_ptr = nullptr;
            if (use_external) {
                rgba_ptr = external_rgba_dst;
            } else {
                res.rgba_pixels.resize(need_bytes);
                rgba_ptr = res.rgba_pixels.data();
            }
            uint8_t* dst_data[4] = {rgba_ptr, nullptr, nullptr, nullptr};
            int dst_linesize[4] = {dst_w * 4, 0, 0, 0};
            const int scaled_h = sws_scale(
                s->sws_ctx, frame->data, frame->linesize, 0, frame->height, dst_data, dst_linesize
            );
            if (scaled_h <= 0) {
                if (!use_external) res.rgba_pixels.clear();
                res.error = "sws_scale failed (ret=" + std::to_string(scaled_h) + ")";
            } else {
                // O(1) 64-sample sanity check (<0.01ms): reject fully transparent
                // buffers or pure-white blank frames that compress to <1KB (0KB in logs).
                const size_t samples = std::min<size_t>(64, total_px);
                const size_t step = std::max<size_t>(1, total_px / samples);
                uint8_t max_a = 0;
                int min_luma = 255;
                int max_luma = 0;
                for (size_t i = 0; i < total_px; i += step) {
                    const uint8_t* px = rgba_ptr + i * 4;
                    const int luma = (px[0] * 77 + px[1] * 150 + px[2] * 29) >> 8;
                    if (px[3] > max_a) max_a = px[3];
                    if (luma < min_luma) min_luma = luma;
                    if (luma > max_luma) max_luma = luma;
                }
                if (max_a == 0) {
                    LOGW("Rejected fully transparent frame session=%s reqMs=%lld keyMs=%lld fmt=%d %dx%d",
                         session_key.c_str(),
                         static_cast<long long>(clamped_ms),
                         static_cast<long long>(selected_frame_ms),
                         frame->format, frame->width, frame->height);
                    if (!use_external) res.rgba_pixels.clear();
                    res.error = "Decoded frame buffer is fully transparent";
                } else if (min_luma >= 248 && (max_luma - min_luma) <= 4 && blank_skipped < max_blank_skips) {
                    LOGW("Rejected blank white frame session=%s reqMs=%lld keyMs=%lld luma=[%d,%d] %dx%d",
                         session_key.c_str(),
                         static_cast<long long>(clamped_ms),
                         static_cast<long long>(selected_frame_ms),
                         min_luma, max_luma, frame->width, frame->height);
                    if (!use_external) res.rgba_pixels.clear();
                    res.error = "Decoded frame is blank white";
                } else {
                    res.keyframe_pts_ms = selected_frame_ms;
                    res.duration_ms = s->duration_ms;
                    res.width = dst_w;
                    res.height = dst_h;
                    res.ok = true;
                }
            }
        } else {
            res.error = "sws_getContext failed";
        }
    } else if (!res.cancelled && res.error.empty()) {
        res.error = "No keyframe decoded at target timestamp";
    }

    if (frame != s->reusable_frame) {
        av_frame_free(&frame);
    } else {
        av_frame_unref(frame);
    }
    if (pkt != s->reusable_pkt) {
        av_packet_free(&pkt);
    } else {
        av_packet_unref(pkt);
    }

    res.bytes_read_smb = s->bytes_read_smb.load() - start_bytes;
    res.cache_hits = (s->block_cache ? s->block_cache->hits() : 0) - start_hits;
    res.cache_misses = (s->block_cache ? s->block_cache->misses() : 0) - start_misses;
    res.elapsed_ms = now_ms() - t0;

    LOGD("extract_keyframe session=%s reqMs=%lld keyMs=%lld ok=%d cancel=%d size=%dx%d smbRead=%lldB hits=%lld misses=%lld elapsed=%lldms",
         session_key.c_str(),
         static_cast<long long>(clamped_ms),
         static_cast<long long>(res.keyframe_pts_ms),
         res.ok ? 1 : 0,
         res.cancelled ? 1 : 0,
         res.width, res.height,
         static_cast<long long>(res.bytes_read_smb),
         static_cast<long long>(res.cache_hits),
         static_cast<long long>(res.cache_misses),
         static_cast<long long>(res.elapsed_ms));

    return res;
#endif
}

#if defined(HAVE_LIBSMB2_FFMPEG) && HAVE_LIBSMB2_FFMPEG
namespace {

struct ShareEnumState {
    bool done = false;
    int status = 0;
    std::vector<std::string> shares;
};

static void on_share_enum_cb(struct smb2_context* smb2, int status, void* command_data, void* private_data) {
    auto* st = static_cast<ShareEnumState*>(private_data);
    if (!st) return;
    st->done = true;
    st->status = status;
    if (status == 0 && command_data) {
#if defined(LIBSMB2_SRVSVC_V2)
        // Current libsmb2 exposes share enumeration through its own public
        // reply structure. Check this newer API before the older V2 macro:
        // recent headers define both macros.
        auto* rep = static_cast<struct smb2_share_enum_reply*>(command_data);
        if (rep->share_info.info_1) {
            for (uint32_t i = 0; i < rep->entries_read; ++i) {
                const char* name = rep->share_info.info_1[i].netname;
                if (name && name[0] != '\0') {
                    st->shares.emplace_back(name);
                }
            }
        }
#elif defined(LIBSMB2_SHARE_ENUM_V2)
        // Compatibility with the intermediate srvsvc-based share-enum API.
        auto* rep = static_cast<struct srvsvc_NetrShareEnum_rep*>(command_data);
        struct srvsvc_SHARE_INFO_1_CONTAINER* ctr = &rep->ses.ShareInfo.Level1;
        if (ctr->Buffer && ctr->Buffer->share_info_1) {
            for (uint32_t i = 0; i < ctr->EntriesRead; ++i) {
                const char* name = ctr->Buffer->share_info_1[i].netname.utf8;
                if (name && name[0] != '\0') {
                    st->shares.emplace_back(name);
                }
            }
        }
#else
        auto* rep = static_cast<struct srvsvc_netshareenumall_rep*>(command_data);
        if (rep->ctr) {
            for (uint32_t i = 0; i < rep->ctr->ctr1.count; ++i) {
                const char* name = rep->ctr->ctr1.array[i].name;
                if (name && name[0] != '\0') {
                    st->shares.emplace_back(name);
                }
            }
        }
#endif
        smb2_free_data(smb2, command_data);
    }
}

static struct smb2_context* open_fs_context(const SmbServerConfig& cfg, const char* share, std::string* out_err) {
    struct smb2_context* ctx = smb2_init_context();
    if (!ctx) {
        if (out_err) *out_err = "smb2_init_context failed";
        return nullptr;
    }
    smb2_set_security_mode(ctx, SMB2_NEGOTIATE_SIGNING_ENABLED);
    if (!cfg.username.empty()) smb2_set_user(ctx, cfg.username.c_str());
    if (!cfg.password.empty()) smb2_set_password(ctx, cfg.password.c_str());
    if (!cfg.domain.empty()) smb2_set_domain(ctx, cfg.domain.c_str());
    smb2_set_timeout(ctx, cfg.timeout_sec > 0 ? cfg.timeout_sec : 30);

    std::string server_addr = cfg.host;
    if (cfg.port > 0 && cfg.port != 445) {
        server_addr += ":" + std::to_string(cfg.port);
    }
    const char* share_user = cfg.username.empty() ? nullptr : cfg.username.c_str();
    if (smb2_connect_share(ctx, server_addr.c_str(), share, share_user) < 0) {
        const char* e = smb2_get_error(ctx);
        if (out_err) {
            *out_err = std::string("smb2_connect_share failed (") + server_addr + "/" + share + "): " + (e ? e : "unknown");
        }
        smb2_destroy_context(ctx);
        return nullptr;
    }
    return ctx;
}

static void close_fs_context(struct smb2_context* ctx) {
    if (!ctx) return;
    smb2_disconnect_share(ctx);
    smb2_destroy_context(ctx);
}

} // namespace
#endif

SmbRangeOpenResult Smb2AvioEngine::open_range_file(
    const std::string& server_id, const std::string& smb_path) {
    SmbRangeOpenResult res;
#if !(defined(HAVE_LIBSMB2_FFMPEG) && HAVE_LIBSMB2_FFMPEG)
    (void)server_id; (void)smb_path;
    res.error = "libsmb2 prebuilt library not bundled";
    return res;
#else
    SmbServerConfig cfg;
    {
        std::lock_guard<std::mutex> lock(config_mu_);
        auto it = server_configs_.find(server_id);
        if (it == server_configs_.end()) {
            res.error = "SMB server config not synced: " + server_id;
            return res;
        }
        cfg = it->second;
    }
    return Smb2RangeReaderManager::instance().open_file(cfg, smb_path);
#endif
}

SmbRangeReadResult Smb2AvioEngine::read_range(
    const std::string& server_id, const std::string& smb_path,
    int64_t offset, int length) {
    SmbRangeReadResult res;
#if !(defined(HAVE_LIBSMB2_FFMPEG) && HAVE_LIBSMB2_FFMPEG)
    (void)server_id; (void)smb_path; (void)offset; (void)length;
    res.error = "libsmb2 prebuilt library not bundled";
    return res;
#else
    SmbServerConfig cfg;
    {
        std::lock_guard<std::mutex> lock(config_mu_);
        auto it = server_configs_.find(server_id);
        if (it == server_configs_.end()) {
            res.error = "SMB server config not synced: " + server_id;
            return res;
        }
        cfg = it->second;
    }
    return Smb2RangeReaderManager::instance().read_file(cfg, smb_path, offset, length);
#endif
}

bool Smb2AvioEngine::read_range_into(
    const std::string& server_id, const std::string& smb_path,
    int64_t offset, int length, uint8_t* dst, size_t dst_cap,
    size_t* out_written, std::string* out_err) {
#if !(defined(HAVE_LIBSMB2_FFMPEG) && HAVE_LIBSMB2_FFMPEG)
    (void)server_id; (void)smb_path; (void)offset; (void)length;
    (void)dst; (void)dst_cap; (void)out_written;
    if (out_err) *out_err = "libsmb2 prebuilt library not bundled";
    return false;
#else
    SmbServerConfig cfg;
    {
        std::lock_guard<std::mutex> lock(config_mu_);
        auto it = server_configs_.find(server_id);
        if (it == server_configs_.end()) {
            if (out_err) *out_err = "SMB server config not synced: " + server_id;
            return false;
        }
        cfg = it->second;
    }
    return Smb2RangeReaderManager::instance().read_file_into(
        cfg, smb_path, offset, length, dst, dst_cap, out_written, out_err);
#endif
}

bool Smb2AvioEngine::stream_range_to_fd(
    const std::string& server_id, const std::string& smb_path,
    int64_t offset, int64_t length, int fd,
    int64_t* out_sent, std::string* out_err) {
#if !(defined(HAVE_LIBSMB2_FFMPEG) && HAVE_LIBSMB2_FFMPEG)
    (void)server_id; (void)smb_path; (void)offset; (void)length;
    (void)fd; (void)out_sent;
    if (out_err) *out_err = "libsmb2 prebuilt library not bundled";
    return false;
#else
    SmbServerConfig cfg;
    {
        std::lock_guard<std::mutex> lock(config_mu_);
        auto it = server_configs_.find(server_id);
        if (it == server_configs_.end()) {
            if (out_err) *out_err = "SMB server config not synced: " + server_id;
            return false;
        }
        cfg = it->second;
    }
    return Smb2RangeReaderManager::instance().stream_file_to_fd(
        cfg, smb_path, offset, length, fd, out_sent, out_err);
#endif
}

SmbRangeReadResult Smb2AvioEngine::read_zip_entry(
    const std::string& server_id, const std::string& smb_path,
    int64_t local_header_offset, int64_t compressed_size,
    int64_t uncompressed_size, int compression_method) {
    SmbRangeReadResult res;
#if !(defined(HAVE_LIBSMB2_FFMPEG) && HAVE_LIBSMB2_FFMPEG)
    (void)server_id; (void)smb_path; (void)local_header_offset;
    (void)compressed_size; (void)uncompressed_size; (void)compression_method;
    res.error = "libsmb2 prebuilt library not bundled";
    return res;
#else
    SmbServerConfig cfg;
    {
        std::lock_guard<std::mutex> lock(config_mu_);
        auto it = server_configs_.find(server_id);
        if (it == server_configs_.end()) {
            res.error = "SMB server config not synced: " + server_id;
            return res;
        }
        cfg = it->second;
    }
    return Smb2RangeReaderManager::instance().read_zip_entry(
        cfg, smb_path, local_header_offset, compressed_size,
        uncompressed_size, compression_method);
#endif
}

void Smb2AvioEngine::release_range_file(
    const std::string& server_id, const std::string& smb_path) {
    SmbServerConfig cfg;
    {
        std::lock_guard<std::mutex> lock(config_mu_);
        auto it = server_configs_.find(server_id);
        if (it == server_configs_.end()) return;
        cfg = it->second;
    }
    Smb2RangeReaderManager::instance().release_file(server_id, cfg.share, smb_path);
}

SmbShareListResult Smb2AvioEngine::list_shares(const std::string& server_id) {
    SmbShareListResult res;
    const int64_t t0 = now_ms();
#if !(defined(HAVE_LIBSMB2_FFMPEG) && HAVE_LIBSMB2_FFMPEG)
    (void)server_id;
    res.error = "libsmb2 prebuilt library not bundled";
    res.elapsed_ms = now_ms() - t0;
    return res;
#else
    SmbServerConfig cfg;
    {
        std::lock_guard<std::mutex> lock(config_mu_);
        auto it = server_configs_.find(server_id);
        if (it == server_configs_.end()) {
            res.error = "SMB server config not synced: " + server_id;
            res.elapsed_ms = now_ms() - t0;
            return res;
        }
        cfg = it->second;
    }

    std::string err;
    struct smb2_context* ctx = open_fs_context(cfg, "IPC$", &err);
    if (!ctx) {
        res.error = err;
        res.elapsed_ms = now_ms() - t0;
        return res;
    }

    ShareEnumState st;
#if defined(LIBSMB2_SRVSVC_V2)
    if (smb2_share_enum_async(ctx, SMB2_SHARE_INFO_1, on_share_enum_cb, &st) != 0) {
#elif defined(LIBSMB2_SHARE_ENUM_V2)
    if (smb2_share_enum_async(ctx, SHARE_INFO_1, on_share_enum_cb, &st) != 0) {
#else
    if (smb2_share_enum_async(ctx, on_share_enum_cb, &st) != 0) {
#endif
        const char* e = smb2_get_error(ctx);
        res.error = std::string("smb2_share_enum_async failed: ") + (e ? e : "unknown");
        close_fs_context(ctx);
        res.elapsed_ms = now_ms() - t0;
        return res;
    }

    const int timeout_ms = std::max(5, cfg.timeout_sec) * 1000;
    const int64_t deadline = now_ms() + timeout_ms;
    while (!st.done && now_ms() < deadline) {
        struct pollfd pfd{};
        pfd.fd = smb2_get_fd(ctx);
        pfd.events = static_cast<short>(smb2_which_events(ctx));
        const int pr = poll(&pfd, 1, 500);
        if (pr < 0) {
            res.error = "poll failed during share enum";
            break;
        }
        if (pr > 0 && pfd.revents) {
            if (smb2_service(ctx, pfd.revents) < 0) {
                const char* e = smb2_get_error(ctx);
                res.error = std::string("smb2_service failed: ") + (e ? e : "unknown");
                break;
            }
        }
    }

    close_fs_context(ctx);
    res.elapsed_ms = now_ms() - t0;
    if (!st.done) {
        if (res.error.empty()) res.error = "share enum timeout";
        return res;
    }
    if (st.status != 0) {
        res.error = "share enum status=" + std::to_string(st.status);
        return res;
    }
    res.shares = std::move(st.shares);
    res.ok = true;
    LOGI("list_shares OK server=%s count=%zu elapsed=%lldms",
         server_id.c_str(), res.shares.size(), static_cast<long long>(res.elapsed_ms));
    return res;
#endif
}

SmbDirListResult Smb2AvioEngine::list_directory(const std::string& server_id, const std::string& relative_path) {
    SmbDirListResult res;
    const int64_t t0 = now_ms();
#if !(defined(HAVE_LIBSMB2_FFMPEG) && HAVE_LIBSMB2_FFMPEG)
    (void)server_id;
    (void)relative_path;
    res.error = "libsmb2 prebuilt library not bundled";
    res.elapsed_ms = now_ms() - t0;
    return res;
#else
    SmbServerConfig cfg;
    {
        std::lock_guard<std::mutex> lock(config_mu_);
        auto it = server_configs_.find(server_id);
        if (it == server_configs_.end()) {
            res.error = "SMB server config not synced: " + server_id;
            res.elapsed_ms = now_ms() - t0;
            return res;
        }
        cfg = it->second;
    }

    std::string err;
    struct smb2_context* ctx = open_fs_context(cfg, cfg.share.c_str(), &err);
    if (!ctx) {
        res.error = err;
        res.elapsed_ms = now_ms() - t0;
        return res;
    }

    const std::string norm_path = normalize_smb_path(relative_path);
    struct smb2dir* dir = smb2_opendir(ctx, norm_path.c_str());
    if (!dir) {
        const char* e = smb2_get_error(ctx);
        res.error = std::string("smb2_opendir failed (") + norm_path + "): " + (e ? e : "unknown");
        close_fs_context(ctx);
        res.elapsed_ms = now_ms() - t0;
        return res;
    }

    struct smb2dirent* ent = nullptr;
    while ((ent = smb2_readdir(ctx, dir)) != nullptr) {
        if (!ent->name || ent->name[0] == '\0') continue;
        if (std::strcmp(ent->name, ".") == 0 || std::strcmp(ent->name, "..") == 0) continue;
        SmbDirEntry out;
        out.name = ent->name;
        out.is_directory = (ent->st.smb2_type == SMB2_TYPE_DIRECTORY);
        out.size = static_cast<int64_t>(ent->st.smb2_size);
        out.modified_ms = static_cast<int64_t>(ent->st.smb2_mtime) * 1000LL;
        res.entries.push_back(std::move(out));
    }

    smb2_closedir(ctx, dir);
    close_fs_context(ctx);
    res.ok = true;
    res.elapsed_ms = now_ms() - t0;
    LOGI("list_directory OK server=%s path=%s count=%zu elapsed=%lldms",
         server_id.c_str(), norm_path.c_str(), res.entries.size(), static_cast<long long>(res.elapsed_ms));
    return res;
#endif
}

SmbDownloadResult Smb2AvioEngine::download_to_file(
    const std::string& server_id,
    const std::string& smb_path,
    const std::string& dest_path
) {
    SmbDownloadResult res;
    const int64_t t0 = now_ms();
#if !(defined(HAVE_LIBSMB2_FFMPEG) && HAVE_LIBSMB2_FFMPEG)
    (void)server_id;
    (void)smb_path;
    (void)dest_path;
    res.error = "libsmb2 prebuilt library not bundled";
    res.elapsed_ms = now_ms() - t0;
    return res;
#else
    SmbServerConfig cfg;
    {
        std::lock_guard<std::mutex> lock(config_mu_);
        auto it = server_configs_.find(server_id);
        if (it == server_configs_.end()) {
            res.error = "SMB server config not synced: " + server_id;
            res.elapsed_ms = now_ms() - t0;
            return res;
        }
        cfg = it->second;
    }

    std::string err;
    struct smb2_context* ctx = open_fs_context(cfg, cfg.share.c_str(), &err);
    if (!ctx) {
        res.error = err;
        res.elapsed_ms = now_ms() - t0;
        return res;
    }

    const std::string norm_path = normalize_smb_path(smb_path);
    struct smb2fh* fh = smb2_open(ctx, norm_path.c_str(), O_RDONLY);
    if (!fh) {
        const char* e = smb2_get_error(ctx);
        res.error = std::string("smb2_open failed (") + norm_path + "): " + (e ? e : "unknown");
        close_fs_context(ctx);
        res.elapsed_ms = now_ms() - t0;
        return res;
    }

    struct smb2_stat_64 st{};
    if (smb2_fstat(ctx, fh, &st) == 0) {
        res.total_bytes = static_cast<int64_t>(st.smb2_size);
    }

    std::ofstream ofs(dest_path, std::ios::binary | std::ios::trunc);
    if (!ofs.is_open()) {
        res.error = "Failed to open local destination file: " + dest_path;
        smb2_close(ctx, fh);
        close_fs_context(ctx);
        res.elapsed_ms = now_ms() - t0;
        return res;
    }

    constexpr uint32_t kChunkSize = 512 * 1024;
    std::vector<uint8_t> buf(kChunkSize);
    uint64_t offset = 0;
    while (true) {
        const int n = smb2_pread(ctx, fh, buf.data(), kChunkSize, offset);
        if (n < 0) {
            const char* e = smb2_get_error(ctx);
            res.error = std::string("smb2_pread failed: ") + (e ? e : "unknown");
            break;
        }
        if (n == 0) {
            res.ok = true;
            break;
        }
        ofs.write(reinterpret_cast<const char*>(buf.data()), n);
        if (!ofs.good()) {
            res.error = "Failed writing to local destination file";
            break;
        }
        offset += static_cast<uint64_t>(n);
        res.bytes_downloaded = static_cast<int64_t>(offset);
    }

    ofs.close();
    smb2_close(ctx, fh);
    close_fs_context(ctx);
    res.elapsed_ms = now_ms() - t0;
    LOGI("download_to_file %s server=%s path=%s bytes=%lld elapsed=%lldms err=%s",
         res.ok ? "OK" : "FAIL", server_id.c_str(), norm_path.c_str(),
         static_cast<long long>(res.bytes_downloaded), static_cast<long long>(res.elapsed_ms),
         res.error.c_str());
    return res;
#endif
}


} // namespace pxr_smb2_avio
