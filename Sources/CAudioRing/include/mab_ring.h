// Lock-free single-producer / single-consumer ring buffer for interleaved stereo Float32 audio.
// The producer is the Core Audio IOProc (real-time thread): its functions never allocate,
// lock, log or block. The consumer is one worker thread.
#ifndef MAB_RING_H
#define MAB_RING_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct mab_ring mab_ring;

typedef struct mab_ring_stats {
    uint64_t written_frames;   // accepted by the producer
    uint64_t read_frames;      // consumed (read or discarded)
    uint64_t overflow_frames;  // refused by the producer because the ring was full
    uint64_t discarded_frames; // dropped by the consumer to keep latency bounded
    uint64_t callbacks;        // producer write calls
    uint32_t available;        // frames waiting
    uint32_t capacity;
} mab_ring_stats;

// capacity_frames is rounded up to a power of two. Returns NULL on allocation failure.
mab_ring *mab_ring_create(uint32_t capacity_frames);
void mab_ring_destroy(mab_ring *ring);

// Producer (real-time safe). Writes `frames` stereo frames taken from two channel pointers with
// independent strides (in floats). Interleaved stereo: left=data, right=data+1, stride=2.
// Mono: right == left. Planar: separate pointers, stride 1. Returns frames accepted; the rest
// is counted as overflow.
uint32_t mab_ring_write_stereo(mab_ring *ring,
                               const float *left, uint32_t left_stride,
                               const float *right, uint32_t right_stride,
                               uint32_t frames);

// Consumer.
uint32_t mab_ring_available(const mab_ring *ring);
// Reads up to max_frames interleaved stereo frames into dst (2 * max_frames floats).
uint32_t mab_ring_read(mab_ring *ring, float *dst, uint32_t max_frames);
// Drops the oldest frames so that at most keep_frames remain. Returns frames dropped.
uint32_t mab_ring_discard_oldest(mab_ring *ring, uint32_t keep_frames);

void mab_ring_get_stats(const mab_ring *ring, mab_ring_stats *out);

#ifdef __cplusplus
}
#endif
#endif
