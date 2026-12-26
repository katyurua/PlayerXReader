#include "zero_copy_io.h"

#include <cerrno>
#include <cstring>
#include <sys/socket.h>
#include <unistd.h>

namespace pxr_zero_copy {

bool send_all_fd(int fd, const uint8_t* data, size_t len, std::string* out_err) {
    if (fd < 0) {
        if (out_err) *out_err = "invalid fd for zero-copy send";
        return false;
    }
    if (!data || len == 0) return true;

    size_t sent = 0;
    bool use_write = false;
    while (sent < len) {
        const size_t remain = len - sent;
        const ssize_t n = use_write
            ? ::write(fd, data + sent, remain)
            : ::send(fd, data + sent, remain, MSG_NOSIGNAL);
        if (n < 0) {
            if (errno == EINTR) continue;
            if (!use_write && errno == ENOTSOCK) {
                use_write = true;
                continue;
            }
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                // Socket temporarily full; short backoff is avoided by letting
                // blocking socket semantics handle it, or bail out cleanly if
                // explicitly non-blocking.
                if (out_err) *out_err = std::string("send_all_fd would block: ") + std::strerror(errno);
                return false;
            }
            if (out_err) *out_err = std::string("send_all_fd failed: ") + std::strerror(errno);
            return false;
        }
        if (n == 0) {
            if (out_err) *out_err = "send_all_fd peer closed (0 bytes written)";
            return false;
        }
        sent += static_cast<size_t>(n);
    }
    return true;
}

} // namespace pxr_zero_copy
