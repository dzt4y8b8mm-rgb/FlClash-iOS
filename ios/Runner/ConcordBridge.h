#ifndef CONCORD_BRIDGE_H
#define CONCORD_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ConcordIosOptions {
    uint32_t worker_threads;
    uint64_t memory_limit;
    uint64_t memory_safety_margin;
} ConcordIosOptions;

typedef bool (*ConcordDeliverFn)(
    void * _Nullable context,
    const uint8_t * _Nonnull data,
    size_t len
);

typedef void (*ConcordReleaseFn)(void * _Nullable context);

int32_t concord_start(const ConcordIosOptions * _Nullable options);
void concord_memory_pressure(int32_t level);
int32_t concord_init_dart_api(const void * _Nonnull data);
uint64_t concord_open(int64_t port);
uint64_t concord_open_callback(
    ConcordDeliverFn _Nonnull deliver,
    void * _Nullable context,
    ConcordReleaseFn _Nullable release
);
int32_t concord_send(
    uint64_t session,
    const uint8_t * _Nullable data,
    size_t len
);
void concord_close(uint64_t session);
uint64_t concord_adopt_fd(int32_t fd);
int32_t concord_listen(const char * _Nonnull path, const char * _Nonnull token);
void concord_listen_stop(void);
int32_t concord_runner_get_system_dns(char * _Nonnull out_buf, size_t out_len);

#ifdef __cplusplus
}
#endif

#endif /* CONCORD_BRIDGE_H */
