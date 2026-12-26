#include "smb2_range_reader.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstring>
#include <deque>
#include <fcntl.h>
#include <limits>
#include <mutex>
#include <thread>
#include <unordered_map>
#include <unordered_set>
#include <utility>

#if defined(HAVE_LIBSMB2_FFMPEG) && HAVE_LIBSMB2_FFMPEG
extern "C" {
#include <smb2/smb2.h>
#include <smb2/libsmb2.h>
#include <zlib.h>
}
#endif

namespace pxr_smb2_avio {
namespace {

std::atomic<int> g_keyframe_priority_count{0};

#if defined(HAVE_LIBSMB2_FFMPEG) && HAVE_LIBSMB2_FFMPEG

std::string normalize_range_path(const std::string& raw) {
    std::string p = raw;
    std::replace(p.begin(), p.end(), '\\', '/');
    while (!p.empty() && p.front() == '/') p.erase(p.begin());
    return p;
}

std::string make_reader_key(const std::string& server_id, const std::string& share,
                            const std::string& path) {
    return server_id + "\n" + share + "\n" + normalize_range_path(path);
}

constexpr size_t kRangeBlockSize = 512U * 1024U;
constexpr size_t kRingBlockCount = 16U;
constexpr int kPrefetchBlocks = 4;
constexpr int kMaxConnections = 3;
// Keep the native ZIP inflate result bounded on both 32-bit and 64-bit ABIs.
// Oversized entries transparently fall back to the existing Dart reader.
constexpr int64_t kMaxCompressedZipEntry = 64LL * 1024LL * 1024LL;
constexpr int64_t kMaxUncompressedZipEntry = 64LL * 1024LL * 1024LL;

struct RangeConnection {
    struct smb2_context* ctx = nullptr;
    struct smb2fh* fh = nullptr;

    ~RangeConnection() {
        if (ctx && fh) {
            smb2_close(ctx, fh);
            fh = nullptr;
        }
        if (ctx) {
            smb2_disconnect_share(ctx);
            smb2_destroy_context(ctx);
            ctx = nullptr;
        }
    }
};

class RangeFileReader {
public:
    RangeFileReader(SmbServerConfig cfg, std::string path)
        : cfg_(std::move(cfg)), path_(normalize_range_path(path)), ring_(kRingBlockCount) {}

    ~RangeFileReader() {
        {
            std::lock_guard<std::mutex> lock(prefetch_mu_);
            stop_prefetch_ = true;
            prefetch_queue_.clear();
            queued_prefetch_.clear();
        }
        prefetch_cv_.notify_all();
        if (prefetch_thread_.joinable()) prefetch_thread_.join();
        // The manager only drops its last reference after all active calls have
        // returned, so no leased context remains here.
        std::lock_guard<std::mutex> lock(pool_mu_);
        connections_.clear();
        busy_.clear();
    }

    bool open(std::string* error) {
        std::string err;
        auto conn = create_connection(&err);
        if (!conn) {
            if (error) *error = err;
            return false;
        }
        {
            std::lock_guard<std::mutex> lock(pool_mu_);
            connections_.push_back(conn);
            busy_.push_back(false);
        }
        struct smb2_stat_64 st{};
        if (smb2_fstat(conn->ctx, conn->fh, &st) < 0) {
            const char* e = smb2_get_error(conn->ctx);
            if (error) *error = std::string("smb2_fstat failed: ") + (e ? e : "unknown");
            return false;
        }
        file_size_ = static_cast<int64_t>(st.smb2_size);
        prefetch_thread_ = std::thread([this] { prefetch_loop(); });
        return true;
    }

    int64_t file_size() const { return file_size_; }

    SmbRangeReadResult read(int64_t offset, int length) {
        SmbRangeReadResult res;
        if (offset < 0 || length < 0 || length > 4 * 1024 * 1024) {
            res.error = "invalid range (offset/length out of bounds)";
            return res;
        }
        if (offset >= file_size_ || length == 0) {
            res.ok = true;
            return res;
        }
        const int64_t available = file_size_ - offset;
        const size_t wanted = static_cast<size_t>(std::min<int64_t>(available, length));
        res.bytes.resize(wanted);
        size_t written = 0;
        while (written < wanted) {
            const int64_t absolute = offset + static_cast<int64_t>(written);
            const int64_t block_index = absolute / static_cast<int64_t>(kRangeBlockSize);
            const size_t block_offset = static_cast<size_t>(absolute % static_cast<int64_t>(kRangeBlockSize));
            std::string block_error;
            auto block = load_block(block_index, &block_error);
            if (!block || block->empty()) {
                res.bytes.clear();
                res.error = block_error.empty() ? "SMB range read returned EOF before expected length" : block_error;
                return res;
            }
            if (block_offset >= block->size()) {
                res.bytes.clear();
                res.error = "SMB range block shorter than requested offset";
                return res;
            }
            const size_t take = std::min(wanted - written, block->size() - block_offset);
            std::memcpy(res.bytes.data() + written, block->data() + block_offset, take);
            written += take;
            schedule_prefetch(block_index);
        }
        res.ok = true;
        return res;
    }

private:
    struct RingSlot {
        int64_t block_index = -1;
        std::shared_ptr<const std::vector<uint8_t>> data;
    };

    struct LoadState {
        bool done = false;
        std::shared_ptr<const std::vector<uint8_t>> data;
        std::string error;
        std::condition_variable cv;
    };

    std::shared_ptr<RangeConnection> create_connection(std::string* error) {
        auto conn = std::make_shared<RangeConnection>();
        conn->ctx = smb2_init_context();
        if (!conn->ctx) {
            if (error) *error = "smb2_init_context failed";
            return nullptr;
        }
        smb2_set_security_mode(conn->ctx, SMB2_NEGOTIATE_SIGNING_ENABLED);
        if (!cfg_.username.empty()) smb2_set_user(conn->ctx, cfg_.username.c_str());
        if (!cfg_.password.empty()) smb2_set_password(conn->ctx, cfg_.password.c_str());
        if (!cfg_.domain.empty()) smb2_set_domain(conn->ctx, cfg_.domain.c_str());
        smb2_set_timeout(conn->ctx, cfg_.timeout_sec > 0 ? cfg_.timeout_sec : 30);

        std::string address = cfg_.host;
        if (cfg_.port > 0 && cfg_.port != 445) address += ":" + std::to_string(cfg_.port);
        const char* user = cfg_.username.empty() ? nullptr : cfg_.username.c_str();
        if (smb2_connect_share(conn->ctx, address.c_str(), cfg_.share.c_str(), user) < 0) {
            const char* e = smb2_get_error(conn->ctx);
            if (error) *error = std::string("smb2_connect_share failed (") + address + "/" + cfg_.share + "): " + (e ? e : "unknown");
            return nullptr;
        }
        conn->fh = smb2_open(conn->ctx, path_.c_str(), O_RDONLY);
        if (!conn->fh) {
            const char* e = smb2_get_error(conn->ctx);
            if (error) *error = std::string("smb2_open failed (") + path_ + "): " + (e ? e : "unknown");
            return nullptr;
        }
        return conn;
    }

    std::shared_ptr<RangeConnection> acquire_connection(std::string* error) {
        for (;;) {
            std::unique_lock<std::mutex> lock(pool_mu_);
            for (size_t i = 0; i < connections_.size(); ++i) {
                if (!busy_[i]) {
                    busy_[i] = true;
                    auto conn = connections_[i];
                    lock.unlock();
                    return conn;
                }
            }

            if (static_cast<int>(connections_.size()) + opening_connections_ < max_connections_) {
                ++opening_connections_;
                lock.unlock();

                std::string create_error;
                auto conn = create_connection(&create_error);

                lock.lock();
                --opening_connections_;
                if (conn) {
                    connections_.push_back(conn);
                    busy_.push_back(true);
                    lock.unlock();
                    pool_cv_.notify_all();
                    return conn;
                }

                // Some NAS devices permit only one SMB session per account or
                // share. If a secondary connection cannot be opened, keep the
                // working connection and serialize reads through it instead of
                // failing an otherwise valid HTTP Range request.
                if (!connections_.empty()) {
                    const int observed_limit = static_cast<int>(connections_.size()) + opening_connections_;
                    max_connections_ = std::min(max_connections_, std::max(1, observed_limit));
                }
                const bool no_connection_can_succeed = connections_.empty() && opening_connections_ == 0;
                pool_cv_.notify_all();
                if (no_connection_can_succeed) {
                    lock.unlock();
                    if (error) *error = create_error;
                    return nullptr;
                }

                pool_cv_.wait(lock, [this] {
                    for (bool busy : busy_) {
                        if (!busy) return true;
                    }
                    return connections_.empty() && opening_connections_ == 0;
                });
                if (connections_.empty() && opening_connections_ == 0) {
                    lock.unlock();
                    if (error) *error = create_error.empty() ? "unable to establish SMB range connection" : create_error;
                    return nullptr;
                }
                continue;
            }

            pool_cv_.wait(lock, [this] {
                if (static_cast<int>(connections_.size()) + opening_connections_ < max_connections_) return true;
                for (bool busy : busy_) {
                    if (!busy) return true;
                }
                return false;
            });
        }
    }

    void release_connection(const std::shared_ptr<RangeConnection>& conn) {
        if (!conn) return;
        {
            std::lock_guard<std::mutex> lock(pool_mu_);
            for (size_t i = 0; i < connections_.size(); ++i) {
                if (connections_[i] == conn) {
                    busy_[i] = false;
                    break;
                }
            }
        }
        pool_cv_.notify_one();
    }

    std::shared_ptr<const std::vector<uint8_t>> read_block_from_smb(
        int64_t block_index, std::string* error
    ) {
        const int64_t offset = block_index * static_cast<int64_t>(kRangeBlockSize);
        if (offset < 0 || offset >= file_size_) return std::make_shared<const std::vector<uint8_t>>();
        const size_t wanted = static_cast<size_t>(std::min<int64_t>(
            static_cast<int64_t>(kRangeBlockSize), file_size_ - offset));
        auto conn = acquire_connection(error);
        if (!conn) return nullptr;
        auto mutable_data = std::make_shared<std::vector<uint8_t>>(wanted);
        const uint32_t server_max_read = smb2_get_max_read_size(conn->ctx);
        size_t filled = 0;
        while (filled < wanted) {
            const int64_t at = offset + static_cast<int64_t>(filled);
            const uint32_t remain = static_cast<uint32_t>(wanted - filled);
            const uint32_t request_size = server_max_read > 0
                ? std::min(remain, server_max_read)
                : remain;
            const int n = smb2_pread(conn->ctx, conn->fh, mutable_data->data() + filled, request_size,
                                     static_cast<uint64_t>(at));
            if (n < 0) {
                const char* e = smb2_get_error(conn->ctx);
                if (error) *error = std::string("smb2_pread failed at offset ") + std::to_string(at) + ": " + (e ? e : "unknown");
                release_connection(conn);
                return nullptr;
            }
            if (n == 0) break;
            filled += static_cast<size_t>(n);
        }
        release_connection(conn);
        mutable_data->resize(filled);
        return mutable_data;
    }

    std::shared_ptr<const std::vector<uint8_t>> load_block(int64_t block_index, std::string* error) {
        std::shared_ptr<LoadState> state;
        bool is_loader = false;
        {
            std::unique_lock<std::mutex> lock(cache_mu_);
            RingSlot& slot = ring_[static_cast<size_t>(block_index % static_cast<int64_t>(ring_.size()))];
            if (slot.block_index == block_index && slot.data) return slot.data;

            auto it = in_flight_.find(block_index);
            if (it != in_flight_.end()) {
                state = it->second;
                state->cv.wait(lock, [&state] { return state->done; });
                if (error) *error = state->error;
                return state->data;
            }
            state = std::make_shared<LoadState>();
            in_flight_.emplace(block_index, state);
            is_loader = true;
        }

        std::string load_error;
        auto data = is_loader ? read_block_from_smb(block_index, &load_error) : nullptr;
        {
            std::lock_guard<std::mutex> lock(cache_mu_);
            if (data && !data->empty()) {
                RingSlot& slot = ring_[static_cast<size_t>(block_index % static_cast<int64_t>(ring_.size()))];
                slot.block_index = block_index;
                slot.data = data;
            }
            state->data = data;
            state->error = load_error;
            state->done = true;
            in_flight_.erase(block_index);
        }
        state->cv.notify_all();
        if (error) *error = load_error;
        return data;
    }

    bool is_cached(int64_t block_index) {
        std::lock_guard<std::mutex> lock(cache_mu_);
        const RingSlot& slot = ring_[static_cast<size_t>(block_index % static_cast<int64_t>(ring_.size()))];
        return slot.block_index == block_index && static_cast<bool>(slot.data);
    }

    void schedule_prefetch(int64_t current_block) {
        std::lock_guard<std::mutex> lock(prefetch_mu_);
        if (stop_prefetch_) return;
        // Preview extraction and playback share the NAS uplink. While AVIO is
        // seeking/decoding, skip speculative reads; foreground HTTP Range
        // reads still run normally and continue filling the same ring cache.
        if (Smb2RangeReaderManager::instance().keyframe_priority_active()) {
            prefetch_queue_.clear();
            queued_prefetch_.clear();
            return;
        }
        // Drop stale queued reads after a large seek. This keeps the queue
        // bounded and prevents old speculative offsets delaying the new playhead.
        const int64_t first_wanted = current_block + 1;
        const int64_t last_wanted = current_block + kPrefetchBlocks;
        for (auto it = prefetch_queue_.begin(); it != prefetch_queue_.end();) {
            if (*it < first_wanted || *it > last_wanted) {
                queued_prefetch_.erase(*it);
                it = prefetch_queue_.erase(it);
            } else {
                ++it;
            }
        }
        const int64_t last_file_block = file_size_ > 0
            ? (file_size_ - 1) / static_cast<int64_t>(kRangeBlockSize)
            : -1;
        for (int i = 1; i <= kPrefetchBlocks; ++i) {
            const int64_t next = current_block + i;
            if (next < 0 || next > last_file_block) break;
            if (is_cached(next)) continue;
            if (queued_prefetch_.insert(next).second) prefetch_queue_.push_back(next);
        }
        prefetch_cv_.notify_one();
    }

    void prefetch_loop() {
        for (;;) {
            int64_t block_index = -1;
            {
                std::unique_lock<std::mutex> lock(prefetch_mu_);
                prefetch_cv_.wait_for(lock, std::chrono::milliseconds(100), [this] {
                    return stop_prefetch_ ||
                        (!prefetch_queue_.empty() &&
                         !Smb2RangeReaderManager::instance().keyframe_priority_active());
                });
                if (stop_prefetch_ && prefetch_queue_.empty()) return;
                if (prefetch_queue_.empty() ||
                    Smb2RangeReaderManager::instance().keyframe_priority_active()) {
                    continue;
                }
                block_index = prefetch_queue_.front();
                prefetch_queue_.pop_front();
            }
            std::string ignored;
            (void)load_block(block_index, &ignored);
            {
                std::lock_guard<std::mutex> lock(prefetch_mu_);
                queued_prefetch_.erase(block_index);
            }
        }
    }

    SmbServerConfig cfg_;
    std::string path_;
    int64_t file_size_ = 0;

    std::mutex pool_mu_;
    std::condition_variable pool_cv_;
    std::vector<std::shared_ptr<RangeConnection>> connections_;
    std::vector<bool> busy_;
    int opening_connections_ = 0;
    int max_connections_ = kMaxConnections;

    std::mutex cache_mu_;
    std::vector<RingSlot> ring_;
    std::unordered_map<int64_t, std::shared_ptr<LoadState>> in_flight_;

    std::mutex prefetch_mu_;
    std::condition_variable prefetch_cv_;
    std::deque<int64_t> prefetch_queue_;
    std::unordered_set<int64_t> queued_prefetch_;
    bool stop_prefetch_ = false;
    std::thread prefetch_thread_;
};

#endif // HAVE_LIBSMB2_FFMPEG

} // namespace

struct Smb2RangeReaderManager::Impl {
#if defined(HAVE_LIBSMB2_FFMPEG) && HAVE_LIBSMB2_FFMPEG
    struct Entry {
        std::shared_ptr<RangeFileReader> reader;
        std::chrono::steady_clock::time_point last_access;
    };
    mutable std::mutex mu;
    std::unordered_map<std::string, Entry> readers;
#endif
};

Smb2RangeReaderManager& Smb2RangeReaderManager::instance() {
    static Smb2RangeReaderManager manager;
    return manager;
}

Smb2RangeReaderManager::Smb2RangeReaderManager() : impl_(std::make_unique<Impl>()) {}
Smb2RangeReaderManager::~Smb2RangeReaderManager() = default;

SmbRangeOpenResult Smb2RangeReaderManager::open_file(const SmbServerConfig& cfg, const std::string& smb_path) {
    SmbRangeOpenResult res;
#if !(defined(HAVE_LIBSMB2_FFMPEG) && HAVE_LIBSMB2_FFMPEG)
    (void)cfg; (void)smb_path;
    res.error = "libsmb2 prebuilt library not bundled";
    return res;
#else
    if (cfg.id.empty() || cfg.share.empty() || cfg.host.empty() || smb_path.empty()) {
        res.error = "missing SMB server/share/path configuration";
        return res;
    }
    const std::string key = make_reader_key(cfg.id, cfg.share, smb_path);
    {
        std::lock_guard<std::mutex> lock(impl_->mu);
        auto it = impl_->readers.find(key);
        if (it != impl_->readers.end()) {
            it->second.last_access = std::chrono::steady_clock::now();
            res.ok = true;
            res.file_size = it->second.reader->file_size();
            return res;
        }
    }

    auto reader = std::make_shared<RangeFileReader>(cfg, smb_path);
    if (!reader->open(&res.error)) return res;

    {
        std::lock_guard<std::mutex> lock(impl_->mu);
        auto [it, inserted] = impl_->readers.emplace(
            key, Impl::Entry{reader, std::chrono::steady_clock::now()});
        if (!inserted) {
            it->second.last_access = std::chrono::steady_clock::now();
            reader = it->second.reader;
        }
        // Bound idle file handles and ring buffers. In-use readers remain alive
        // through the shared_ptr held by the current JNI call.
        while (impl_->readers.size() > 4) {
            auto oldest = impl_->readers.end();
            for (auto it2 = impl_->readers.begin(); it2 != impl_->readers.end(); ++it2) {
                if (it2->first == key) continue;
                if (oldest == impl_->readers.end() || it2->second.last_access < oldest->second.last_access) oldest = it2;
            }
            if (oldest == impl_->readers.end()) break;
            impl_->readers.erase(oldest);
        }
    }
    res.ok = true;
    res.file_size = reader->file_size();
    return res;
#endif
}

SmbRangeReadResult Smb2RangeReaderManager::read_file(
    const SmbServerConfig& cfg, const std::string& smb_path, int64_t offset, int length) {
    SmbRangeReadResult res;
#if !(defined(HAVE_LIBSMB2_FFMPEG) && HAVE_LIBSMB2_FFMPEG)
    (void)cfg; (void)smb_path; (void)offset; (void)length;
    res.error = "libsmb2 prebuilt library not bundled";
    return res;
#else
    if (cfg.id.empty() || cfg.share.empty() || cfg.host.empty() || smb_path.empty()) {
        res.error = "missing SMB server/share/path configuration";
        return res;
    }

    const std::string key = make_reader_key(cfg.id, cfg.share, smb_path);
    std::shared_ptr<RangeFileReader> reader;
    {
        std::lock_guard<std::mutex> lock(impl_->mu);
        auto it = impl_->readers.find(key);
        if (it != impl_->readers.end()) {
            it->second.last_access = std::chrono::steady_clock::now();
            reader = it->second.reader;
        }
    }

    if (!reader) {
        auto created = std::make_shared<RangeFileReader>(cfg, smb_path);
        if (!created->open(&res.error)) return res;
        std::lock_guard<std::mutex> lock(impl_->mu);
        auto [it, inserted] = impl_->readers.emplace(
            key, Impl::Entry{created, std::chrono::steady_clock::now()});
        if (inserted) {
            reader = std::move(created);
        } else {
            it->second.last_access = std::chrono::steady_clock::now();
            reader = it->second.reader;
        }
        while (impl_->readers.size() > 4) {
            auto oldest = impl_->readers.end();
            for (auto it2 = impl_->readers.begin(); it2 != impl_->readers.end(); ++it2) {
                if (it2->first == key) continue;
                if (oldest == impl_->readers.end() || it2->second.last_access < oldest->second.last_access) {
                    oldest = it2;
                }
            }
            if (oldest == impl_->readers.end()) break;
            impl_->readers.erase(oldest);
        }
    }

    // Hold a shared_ptr across the actual read so concurrent LRU eviction or
    // explicit release cannot destroy a reader while a JNI call is using it.
    auto result = reader->read(offset, length);
    if (!result.ok) {
        // Drop a reader after transport-level failures. The in-flight call still
        // owns its shared_ptr, while the next request can establish a fresh SMB
        // session instead of repeatedly hitting a stale socket/handle.
        std::lock_guard<std::mutex> lock(impl_->mu);
        auto it = impl_->readers.find(key);
        if (it != impl_->readers.end() && it->second.reader == reader) {
            impl_->readers.erase(it);
        }
    }
    return result;
#endif
}

SmbRangeReadResult Smb2RangeReaderManager::read_zip_entry(
    const SmbServerConfig& cfg, const std::string& smb_path,
    int64_t local_header_offset, int64_t compressed_size,
    int64_t uncompressed_size, int compression_method) {
    SmbRangeReadResult res;
#if !(defined(HAVE_LIBSMB2_FFMPEG) && HAVE_LIBSMB2_FFMPEG)
    (void)cfg; (void)smb_path; (void)local_header_offset; (void)compressed_size;
    (void)uncompressed_size; (void)compression_method;
    res.error = "libsmb2 prebuilt library not bundled";
    return res;
#else
    if (local_header_offset < 0 || compressed_size < 0 || uncompressed_size < 0 ||
        compressed_size > kMaxCompressedZipEntry || uncompressed_size > kMaxUncompressedZipEntry) {
        res.error = "ZIP entry size/offset is out of allowed range";
        return res;
    }
    if (compression_method != 0 && compression_method != 8) {
        res.error = "unsupported ZIP compression method: " + std::to_string(compression_method);
        return res;
    }
    auto head = read_file(cfg, smb_path, local_header_offset, 30);
    if (!head.ok || head.bytes.size() != 30) {
        res.error = head.error.empty() ? "ZIP local header is incomplete" : head.error;
        return res;
    }
    auto u16 = [](const uint8_t* p) -> uint16_t {
        return static_cast<uint16_t>(p[0] | (static_cast<uint16_t>(p[1]) << 8));
    };
    auto u32 = [](const uint8_t* p) -> uint32_t {
        return static_cast<uint32_t>(p[0]) |
            (static_cast<uint32_t>(p[1]) << 8) |
            (static_cast<uint32_t>(p[2]) << 16) |
            (static_cast<uint32_t>(p[3]) << 24);
    };
    if (u32(head.bytes.data()) != 0x04034b50U) {
        res.error = "invalid ZIP local file header signature";
        return res;
    }
    const uint16_t local_method = u16(head.bytes.data() + 8);
    const uint16_t name_len = u16(head.bytes.data() + 26);
    const uint16_t extra_len = u16(head.bytes.data() + 28);
    if (local_method != static_cast<uint16_t>(compression_method)) {
        res.error = "ZIP local header compression method does not match central directory";
        return res;
    }
    const uint16_t general_purpose_flags = u16(head.bytes.data() + 6);
    if ((general_purpose_flags & 0x0041U) != 0) {
        res.error = "encrypted ZIP entries are not supported by the native page reader";
        return res;
    }
    const int64_t header_bytes = 30LL + static_cast<int64_t>(name_len) + static_cast<int64_t>(extra_len);
    if (local_header_offset > std::numeric_limits<int64_t>::max() - header_bytes) {
        res.error = "ZIP local header offset overflow";
        return res;
    }
    const int64_t data_offset = local_header_offset + header_bytes;
    if (data_offset > std::numeric_limits<int64_t>::max() - compressed_size) {
        res.error = "ZIP compressed payload offset overflow";
        return res;
    }

    // ZIP pages often exceed the normal HTTP Range chunk size. Assemble the
    // compressed member in 1 MiB pieces so the shared 4 MiB read API stays
    // bounded and still benefits from the aligned ring cache/prefetch worker.
    std::vector<uint8_t> compressed_bytes;
    compressed_bytes.reserve(static_cast<size_t>(compressed_size));
    int64_t consumed = 0;
    constexpr int kZipReadChunkBytes = 1024 * 1024;
    while (consumed < compressed_size) {
        const int chunk = static_cast<int>(std::min<int64_t>(
            kZipReadChunkBytes, compressed_size - consumed));
        auto part = read_file(cfg, smb_path, data_offset + consumed, chunk);
        if (!part.ok || part.bytes.size() != static_cast<size_t>(chunk)) {
            res.error = part.error.empty() ? "ZIP compressed payload is incomplete" : part.error;
            return res;
        }
        compressed_bytes.insert(compressed_bytes.end(), part.bytes.begin(), part.bytes.end());
        consumed += static_cast<int64_t>(part.bytes.size());
    }

    if (compression_method == 0) {
        if (compressed_size != uncompressed_size) {
            res.error = "stored ZIP entry has mismatched compressed/uncompressed sizes";
            return res;
        }
        res.ok = true;
        res.bytes = std::move(compressed_bytes);
        return res;
    }

    if (uncompressed_size == 0) {
        res.ok = true;
        return res;
    }
    res.bytes.resize(static_cast<size_t>(uncompressed_size));
    z_stream zs{};
    zs.next_in = compressed_bytes.data();
    zs.avail_in = static_cast<uInt>(compressed_bytes.size());
    zs.next_out = res.bytes.data();
    zs.avail_out = static_cast<uInt>(res.bytes.size());
    const int init_ret = inflateInit2(&zs, -MAX_WBITS);
    if (init_ret != Z_OK) {
        res.bytes.clear();
        res.error = "inflateInit2 failed for ZIP deflate entry";
        return res;
    }
    const int inflate_ret = inflate(&zs, Z_FINISH);
    const uLong total_out = zs.total_out;
    inflateEnd(&zs);
    if (inflate_ret != Z_STREAM_END || total_out != static_cast<uLong>(uncompressed_size)) {
        res.bytes.clear();
        res.error = "ZIP deflate failed or uncompressed size mismatch";
        return res;
    }
    res.ok = true;
    return res;
#endif
}

void Smb2RangeReaderManager::release_file(const std::string& server_id, const std::string& share,
                                         const std::string& smb_path) {
#if defined(HAVE_LIBSMB2_FFMPEG) && HAVE_LIBSMB2_FFMPEG
    std::lock_guard<std::mutex> lock(impl_->mu);
    impl_->readers.erase(make_reader_key(server_id, share, smb_path));
#else
    (void)server_id; (void)share; (void)smb_path;
#endif
}

void Smb2RangeReaderManager::invalidate_server(const std::string& server_id) {
#if defined(HAVE_LIBSMB2_FFMPEG) && HAVE_LIBSMB2_FFMPEG
    std::lock_guard<std::mutex> lock(impl_->mu);
    for (auto it = impl_->readers.begin(); it != impl_->readers.end();) {
        if (it->first.rfind(server_id + "\n", 0) == 0) it = impl_->readers.erase(it);
        else ++it;
    }
#else
    (void)server_id;
#endif
}

void Smb2RangeReaderManager::clear() {
#if defined(HAVE_LIBSMB2_FFMPEG) && HAVE_LIBSMB2_FFMPEG
    std::lock_guard<std::mutex> lock(impl_->mu);
    impl_->readers.clear();
#endif
}

void Smb2RangeReaderManager::begin_keyframe_priority() {
    g_keyframe_priority_count.fetch_add(1, std::memory_order_relaxed);
}

void Smb2RangeReaderManager::end_keyframe_priority() {
    const int previous = g_keyframe_priority_count.fetch_sub(1, std::memory_order_relaxed);
    if (previous <= 0) g_keyframe_priority_count.store(0, std::memory_order_relaxed);
}

bool Smb2RangeReaderManager::keyframe_priority_active() const {
    return g_keyframe_priority_count.load(std::memory_order_relaxed) > 0;
}

size_t Smb2RangeReaderManager::active_readers() const {
#if defined(HAVE_LIBSMB2_FFMPEG) && HAVE_LIBSMB2_FFMPEG
    std::lock_guard<std::mutex> lock(impl_->mu);
    return impl_->readers.size();
#else
    return 0;
#endif
}

} // namespace pxr_smb2_avio
