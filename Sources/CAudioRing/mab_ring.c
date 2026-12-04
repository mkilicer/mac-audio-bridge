#include "mab_ring.h"
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

struct mab_ring {
    float *data;                 // capacity * 2 floats
    uint32_t capacity;           // frames, power of two
    uint32_t mask;
    _Atomic uint64_t write_pos;  // total frames written (producer owns)
    _Atomic uint64_t read_pos;   // total frames consumed (consumer owns)
    _Atomic uint64_t overflow;
    _Atomic uint64_t discarded;
    _Atomic uint64_t callbacks;
};

static uint32_t next_pow2(uint32_t v) {
    if (v < 2) return 2;
    v--;
    v |= v >> 1; v |= v >> 2; v |= v >> 4; v |= v >> 8; v |= v >> 16;
    return v + 1;
}

mab_ring *mab_ring_create(uint32_t capacity_frames) {
    if (capacity_frames == 0 || capacity_frames > (1u << 24)) return NULL;
    mab_ring *r = calloc(1, sizeof(*r));
    if (!r) return NULL;
    r->capacity = next_pow2(capacity_frames);
    r->mask = r->capacity - 1;
    r->data = calloc((size_t)r->capacity * 2, sizeof(float));
    if (!r->data) { free(r); return NULL; }
    atomic_init(&r->write_pos, 0);
    atomic_init(&r->read_pos, 0);
    atomic_init(&r->overflow, 0);
    atomic_init(&r->discarded, 0);
    atomic_init(&r->callbacks, 0);
    return r;
}

void mab_ring_destroy(mab_ring *r) {
    if (!r) return;
    free(r->data);
    free(r);
}

uint32_t mab_ring_write_stereo(mab_ring *r, const float *left, uint32_t ls,
                               const float *right, uint32_t rs, uint32_t frames) {
    atomic_fetch_add_explicit(&r->callbacks, 1, memory_order_relaxed);
    if (!left || frames == 0) return 0;
    if (!right) { right = left; rs = ls; }
    uint64_t w = atomic_load_explicit(&r->write_pos, memory_order_relaxed);
    uint64_t rd = atomic_load_explicit(&r->read_pos, memory_order_acquire);
    uint32_t space = r->capacity - (uint32_t)(w - rd);
    uint32_t n = frames < space ? frames : space;
    for (uint32_t i = 0; i < n; i++) {
        uint32_t idx = (uint32_t)((w + i) & r->mask) * 2;
        r->data[idx] = left[(size_t)i * ls];
        r->data[idx + 1] = right[(size_t)i * rs];
    }
    if (n < frames) atomic_fetch_add_explicit(&r->overflow, frames - n, memory_order_relaxed);
    atomic_store_explicit(&r->write_pos, w + n, memory_order_release);
    return n;
}

uint32_t mab_ring_available(const mab_ring *r) {
    uint64_t w = atomic_load_explicit(&((mab_ring *)r)->write_pos, memory_order_acquire);
    uint64_t rd = atomic_load_explicit(&((mab_ring *)r)->read_pos, memory_order_relaxed);
    return (uint32_t)(w - rd);
}

uint32_t mab_ring_read(mab_ring *r, float *dst, uint32_t max_frames) {
    uint64_t w = atomic_load_explicit(&r->write_pos, memory_order_acquire);
    uint64_t rd = atomic_load_explicit(&r->read_pos, memory_order_relaxed);
    uint32_t avail = (uint32_t)(w - rd);
    uint32_t n = max_frames < avail ? max_frames : avail;
    uint32_t start = (uint32_t)(rd & r->mask);
    uint32_t first = r->capacity - start;
    if (first > n) first = n;
    memcpy(dst, r->data + (size_t)start * 2, (size_t)first * 2 * sizeof(float));
    if (n > first) memcpy(dst + (size_t)first * 2, r->data, (size_t)(n - first) * 2 * sizeof(float));
    atomic_store_explicit(&r->read_pos, rd + n, memory_order_release);
    return n;
}

uint32_t mab_ring_discard_oldest(mab_ring *r, uint32_t keep) {
    uint64_t w = atomic_load_explicit(&r->write_pos, memory_order_acquire);
    uint64_t rd = atomic_load_explicit(&r->read_pos, memory_order_relaxed);
    uint32_t avail = (uint32_t)(w - rd);
    if (avail <= keep) return 0;
    uint32_t drop = avail - keep;
    atomic_store_explicit(&r->read_pos, rd + drop, memory_order_release);
    atomic_fetch_add_explicit(&r->discarded, drop, memory_order_relaxed);
    return drop;
}

void mab_ring_get_stats(const mab_ring *cr, mab_ring_stats *out) {
    mab_ring *r = (mab_ring *)cr;
    uint64_t w = atomic_load_explicit(&r->write_pos, memory_order_acquire);
    uint64_t rd = atomic_load_explicit(&r->read_pos, memory_order_acquire);
    out->written_frames = w;
    out->read_frames = rd;
    out->overflow_frames = atomic_load_explicit(&r->overflow, memory_order_relaxed);
    out->discarded_frames = atomic_load_explicit(&r->discarded, memory_order_relaxed);
    out->callbacks = atomic_load_explicit(&r->callbacks, memory_order_relaxed);
    out->available = (uint32_t)(w - rd);
    out->capacity = r->capacity;
}
