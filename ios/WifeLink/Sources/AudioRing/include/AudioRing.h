#pragma once
#include <stdint.h>
#include <stdbool.h>

typedef struct AudioRing AudioRing;
AudioRing *ring_create(uint32_t rate, uint32_t channels, uint32_t target_ms);
void ring_destroy(AudioRing *ring);
void ring_set_target(AudioRing *ring, uint32_t target_ms);
bool ring_write(AudioRing *ring, const float *samples, uint32_t frames);
uint32_t ring_read(AudioRing *ring, float *left, float *right, uint32_t frames, bool live);
void ring_finish(AudioRing *ring);
uint64_t ring_clear(AudioRing *ring);
uint64_t ring_position(AudioRing *ring);
uint32_t ring_buffered(AudioRing *ring);
uint32_t ring_underruns(AudioRing *ring);
uint32_t ring_dropped(AudioRing *ring);
void relay_limit(float *left, float *right, uint32_t frames, float *gain, float release);

typedef struct { float z[3][2], mix; } PalmFilter;
void relay_cup_ear(PalmFilter *filter, float *mono, uint32_t frames, float strength);
