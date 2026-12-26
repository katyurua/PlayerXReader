#pragma once

#include <cstddef>
#include <cstdint>
#include <string>

namespace pxr_zero_copy {

/**
 * Low-coupling POSIX zero-copy I/O helpers shared across native modules.
 * Keeps socket fd writes independent of libsmb2, FFmpeg, and JNI details.
 */

// Write the entire [data, data + len) range to a socket/file descriptor.
// Uses send(..., MSG_NOSIGNAL) for sockets and transparently falls back to
// write() on ENOTSOCK. Returns true when all bytes are sent.
bool send_all_fd(int fd, const uint8_t* data, size_t len, std::string* out_err = nullptr);

} // namespace pxr_zero_copy
