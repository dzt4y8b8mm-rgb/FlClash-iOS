#ifndef UTUN_HELPER_H
#define UTUN_HELPER_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Scans open file descriptors for an AF_SYSTEM / com.apple.net.utun_control socket.
/// Returns the matching fd (>= 0) or -1 if not found. Caller must dup() before adopting.
int32_t concord_find_utun_fd(void);

/// Reads the current system DNS resolver addresses into `out_buf` as a comma-separated list
/// (e.g. "192.168.1.1:53,[2001:4860:4860::8888]:53"). Returns number of bytes written (excluding NUL).
int32_t concord_get_system_dns(char * _Nonnull out_buf, size_t out_len);

#ifdef __cplusplus
}
#endif

#endif /* UTUN_HELPER_H */
