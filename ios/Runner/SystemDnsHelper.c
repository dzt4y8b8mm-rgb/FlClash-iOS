#include "ConcordBridge.h"

#include <arpa/inet.h>
#include <netinet/in.h>
#include <resolv.h>
#include <stdio.h>
#include <string.h>

int32_t concord_runner_get_system_dns(char *out_buf, size_t out_len) {
    if (out_buf == NULL || out_len == 0) {
        return 0;
    }
    out_buf[0] = '\0';

    struct __res_9_state state;
    memset(&state, 0, sizeof(state));
    if (res_9_ninit(&state) != 0) {
        return 0;
    }

    union res_9_sockaddr_union servers[16];
    int count = res_9_getservers(&state, servers, 16);
    size_t pos = 0;

    for (int i = 0; i < count && i < 16; i++) {
        char ip[INET6_ADDRSTRLEN];
        char entry[INET6_ADDRSTRLEN + 16];
        int written = 0;

        if (servers[i].sin.sin_family == AF_INET) {
            if (inet_ntop(AF_INET, &servers[i].sin.sin_addr, ip, sizeof(ip)) == NULL) {
                continue;
            }
            uint16_t port = ntohs(servers[i].sin.sin_port);
            if (port == 0) {
                port = 53;
            }
            written = snprintf(entry, sizeof(entry), "%s:%u", ip, (unsigned)port);
        } else if (servers[i].sin6.sin6_family == AF_INET6) {
            if (inet_ntop(AF_INET6, &servers[i].sin6.sin6_addr, ip, sizeof(ip)) == NULL) {
                continue;
            }
            uint16_t port = ntohs(servers[i].sin6.sin6_port);
            if (port == 0) {
                port = 53;
            }
            written = snprintf(entry, sizeof(entry), "[%s]:%u", ip, (unsigned)port);
        } else {
            continue;
        }

        if (written <= 0) {
            continue;
        }
        size_t need = (size_t)written + (pos > 0 ? 1 : 0);
        if (pos + need + 1 > out_len) {
            break;
        }
        if (pos > 0) {
            out_buf[pos++] = ',';
        }
        memcpy(out_buf + pos, entry, (size_t)written);
        pos += (size_t)written;
        out_buf[pos] = '\0';
    }

    res_9_ndestroy(&state);
    return (int32_t)pos;
}
