#pragma once

#include "smb2_avio_engine.h"

#include <cstdint>
#include <memory>
#include <string>
#include <vector>

namespace pxr_smb2_avio {

/**
 * Persistent SMB range reader used by the Android HTTP proxy and the ZIP comic
 * page fast path. Each file owns a bounded pool of independent libsmb2 contexts;
 * a fixed-size block ring deduplicates concurrent pread and schedules forward
 * read-ahead on a background worker.
 */
class Smb2RangeReaderManager {
public:
    static Smb2RangeReaderManager& instance();

    SmbRangeOpenResult open_file(const SmbServerConfig& cfg, const std::string& smb_path);
    SmbRangeReadResult read_file(
        const SmbServerConfig& cfg,
        const std::string& smb_path,
        int64_t offset,
        int length
    );
    // Zero-copy read directly from ring blocks into caller-supplied buffer (e.g. DirectByteBuffer).
    bool read_file_into(
        const SmbServerConfig& cfg,
        const std::string& smb_path,
        int64_t offset,
        int length,
        uint8_t* dst,
        size_t dst_cap,
        size_t* out_written,
        std::string* out_err
    );
    // Zero-copy stream directly from ring blocks to a socket/file descriptor.
    bool stream_file_to_fd(
        const SmbServerConfig& cfg,
        const std::string& smb_path,
        int64_t offset,
        int64_t length,
        int fd,
        int64_t* out_sent,
        std::string* out_err
    );
    SmbRangeReadResult read_zip_entry(
        const SmbServerConfig& cfg,
        const std::string& smb_path,
        int64_t local_header_offset,
        int64_t compressed_size,
        int64_t uncompressed_size,
        int compression_method
    );
    void release_file(const std::string& server_id, const std::string& share, const std::string& smb_path);
    void invalidate_server(const std::string& server_id);
    void clear();
    size_t active_readers() const;

    // Give preview extraction priority over speculative playback prefetch.
    // On-demand Range reads remain enabled while this counter is non-zero.
    void begin_keyframe_priority();
    void end_keyframe_priority();
    bool keyframe_priority_active() const;

private:
    Smb2RangeReaderManager();
    ~Smb2RangeReaderManager();
    Smb2RangeReaderManager(const Smb2RangeReaderManager&) = delete;
    Smb2RangeReaderManager& operator=(const Smb2RangeReaderManager&) = delete;

    struct Impl;
    std::unique_ptr<Impl> impl_;
};

} // namespace pxr_smb2_avio
