#pragma once

#include <atomic>
#include <cstdint>
#include <list>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

namespace pxr_smb2_avio {

struct SmbServerConfig {
    std::string id;
    std::string host;
    int port = 445;
    std::string share;
    std::string username;
    std::string password;
    std::string domain;
    int timeout_sec = 30;
};

struct EngineOptions {
    int block_size_kb = 512;        // 256..1024 KB 对齐分块预读缓存
    int max_cache_blocks = 64;      // LRU 块上限 (默认 64 * 512KB = 32MB)
    int avio_buffer_kb = 128;       // avio_alloc_context 缓冲区 (64..256 KB)
    int probesize_kb = 1024;        // probesize 限制 (512..4096 KB)
    int analyze_duration_ms = 1000; // max_analyze_duration (默认 1s)
    int bucket_ms = 1000;           // 时间戳量化步长 (ms)
    int pin_edge_blocks = 2;        // 固定常驻的文件头/尾索引块数量 (MP4 moov / MKV Cues)
    int decode_threads = 2;         // 缩略图解码线程数
};

struct SmbDirEntry {
    std::string name;
    bool is_directory = false;
    int64_t size = 0;
    int64_t modified_ms = 0;
};

struct SmbShareListResult {
    bool ok = false;
    std::string error;
    int64_t elapsed_ms = 0;
    std::vector<std::string> shares;
};

struct SmbDirListResult {
    bool ok = false;
    std::string error;
    int64_t elapsed_ms = 0;
    std::vector<SmbDirEntry> entries;
};

struct SmbDownloadResult {
    bool ok = false;
    std::string error;
    int64_t bytes_downloaded = 0;
    int64_t total_bytes = 0;
    int64_t elapsed_ms = 0;
};

struct SmbRangeOpenResult {
    bool ok = false;
    std::string error;
    int64_t file_size = 0;
};

struct SmbRangeReadResult {
    bool ok = false;
    std::string error;
    std::vector<uint8_t> bytes;
};



struct KeyframeResult {
    bool ok = false;
    bool cancelled = false;
    std::string error;
    int width = 0;
    int height = 0;
    int64_t keyframe_pts_ms = 0;
    int64_t duration_ms = 0;
    int64_t bytes_read_smb = 0;
    int64_t cache_hits = 0;
    int64_t cache_misses = 0;
    int64_t elapsed_ms = 0;
    std::vector<uint8_t> rgba_pixels;
};

/**
 * 独立于主播放器的 SMB2 随机读分块 LRU 缓存（含首尾索引块固定常驻）。
 * 消除 FFmpeg 解复用器在解析 moov/stss/Cues 时产生的大量小字节 SMB 往返延迟。
 */
class BlockLruCache {
public:
    BlockLruCache(size_t block_size, size_t max_blocks, size_t pin_edge_blocks, int64_t file_size);

    // 零拷贝返回不可变分块指针，消除每次命中时的 512KB memcpy
    std::shared_ptr<const std::vector<uint8_t>> get(int64_t block_index);
    void put(int64_t block_index, std::shared_ptr<const std::vector<uint8_t>> data);
    void clear();

    int64_t hits() const { return hits_.load(); }
    int64_t misses() const { return misses_.load(); }
    size_t block_size() const { return block_size_; }
    size_t cached_blocks() const;

private:
    bool is_pinned(int64_t block_index) const;

    size_t block_size_;
    size_t max_blocks_;
    size_t pin_edge_blocks_;
    int64_t file_size_;
    int64_t total_blocks_;

    mutable std::mutex mu_;
    std::unordered_map<int64_t, std::shared_ptr<const std::vector<uint8_t>>> pinned_blocks_;
    std::list<std::pair<int64_t, std::shared_ptr<const std::vector<uint8_t>>>> lru_list_;
    std::unordered_map<int64_t, std::list<std::pair<int64_t, std::shared_ptr<const std::vector<uint8_t>>>>::iterator> lru_map_;

    std::atomic<int64_t> hits_{0};
    std::atomic<int64_t> misses_{0};
};

class Smb2AvioEngine {
public:
    static Smb2AvioEngine& instance();

    bool is_available() const;
    void set_options(const EngineOptions& opts);
    EngineOptions get_options() const;

    void upsert_server_config(const SmbServerConfig& cfg);
    void remove_server_config(const std::string& server_id);
    void clear_server_configs();

    // 取消某会话当前正在进行的 SMB 读取/解码（Latest-Wins 中断）
    void cancel_session(const std::string& session_key);
    // 释放某会话持有的独立 libsmb2 handle 与 AVFormatContext/AVCodecContext
    void release_session(const std::string& session_key);
    void release_all_sessions();

    // 仅解码目标时间点附近关键帧并快速缩放为 RGBA，供 Android Bitmap 编码为 WebP/JPEG
    // Open/reuse the same AVIO session and return the discovered media duration.
    int64_t probe_duration_ms(
        const std::string& session_key,
        const std::string& server_id,
        const std::string& smb_path
    );

    KeyframeResult extract_keyframe(
        const std::string& session_key,
        const std::string& server_id,
        const std::string& smb_path,
        int64_t target_ms,
        int max_edge,
        uint64_t generation
    );
    // Zero-copy variant: when external_rgba_dst is non-null and large enough,
    // sws_scale writes RGBA pixels directly into caller's DirectByteBuffer.
    KeyframeResult extract_keyframe_into(
        const std::string& session_key,
        const std::string& server_id,
        const std::string& smb_path,
        int64_t target_ms,
        int max_edge,
        uint64_t generation,
        uint8_t* external_rgba_dst,
        size_t external_rgba_cap
    );



    // 阶段 2：供 Android 原生 HTTP Range 代理与 ZIP 漫画页读取使用。
    SmbRangeOpenResult open_range_file(const std::string& server_id, const std::string& smb_path);
    SmbRangeReadResult read_range(
        const std::string& server_id, const std::string& smb_path, int64_t offset, int length
    );
    bool read_range_into(
        const std::string& server_id,
        const std::string& smb_path,
        int64_t offset,
        int length,
        uint8_t* dst,
        size_t dst_cap,
        size_t* out_written,
        std::string* out_err
    );
    bool stream_range_to_fd(
        const std::string& server_id,
        const std::string& smb_path,
        int64_t offset,
        int64_t length,
        int fd,
        int64_t* out_sent,
        std::string* out_err
    );
    SmbRangeReadResult read_zip_entry(
        const std::string& server_id, const std::string& smb_path,
        int64_t local_header_offset, int64_t compressed_size,
        int64_t uncompressed_size, int compression_method
    );
    void release_range_file(const std::string& server_id, const std::string& smb_path);

    // 阶段 1：通过 libsmb2 直接执行共享列表、目录浏览与文件下载
    SmbShareListResult list_shares(const std::string& server_id);
    SmbDirListResult list_directory(const std::string& server_id, const std::string& relative_path);
    SmbDownloadResult download_to_file(
        const std::string& server_id,
        const std::string& smb_path,
        const std::string& dest_path
    );


    struct Session;

private:
    Smb2AvioEngine() = default;
    ~Smb2AvioEngine();

    std::shared_ptr<Session> get_or_create_session(
        const std::string& session_key,
        const SmbServerConfig& cfg,
        const std::string& smb_path,
        const EngineOptions& opts,
        std::string* out_err = nullptr
    );

    mutable std::mutex config_mu_;
    EngineOptions options_;
    std::unordered_map<std::string, SmbServerConfig> server_configs_;

    mutable std::mutex session_mu_;
    std::unordered_map<std::string, std::shared_ptr<Session>> sessions_;
    std::unordered_map<std::string, std::atomic<uint64_t>> session_generations_;
};

} // namespace pxr_smb2_avio
