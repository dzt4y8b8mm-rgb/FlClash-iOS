#include "UtunHelper.h"

#include <arpa/inet.h>
#include <netinet/in.h>
#include <resolv.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <unistd.h>

#define CONCORD_AF_SYSTEM 32
#define CONCORD_AF_SYS_CONTROL 2
#define CONCORD_MAX_KCTL_NAME 96
#define CONCORD_CTLIOCGINFO 0xC0644E03UL

struct concord_ctl_info {
    uint32_t ctl_id;
    char ctl_name[CONCORD_MAX_KCTL_NAME];
};

struct concord_sockaddr_ctl {
    uint8_t sc_len;
    uint8_t sc_family;
    uint16_t ss_sysaddr;
    uint32_t sc_id;
    uint32_t sc_unit;
    uint32_t sc_reserved[5];
};

int32_t concord_find_utun_fd(void) {
    struct concord_ctl_info info;
    memset(&info, 0, sizeof(info));
    strncpy(info.ctl_name, "com.apple.net.utun_control", sizeof(info.ctl_name) - 1);

    int32_t matched = -1;
    for (int32_t fd = 0; fd < 1024; fd++) {
        struct concord_sockaddr_ctl sc;
        socklen_t len = (socklen_t)sizeof(sc);
        memset(&sc, 0, sizeof(sc));
        if (getpeername(fd, (struct sockaddr *)&sc, &len) != 0) {
            continue;
        }
        if (sc.sc_family != CONCORD_AF_SYSTEM || sc.ss_sysaddr != CONCORD_AF_SYS_CONTROL) {
            continue;
        }
        struct concord_ctl_info query = info;
        if (ioctl(fd, CONCORD_CTLIOCGINFO, &query) == 0 && query.ctl_id == sc.sc_id) {
            matched = fd;
        }
    }
    return matched;
}

int32_t concord_get_system_dns(char *out_buf, size_t out_len) {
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
