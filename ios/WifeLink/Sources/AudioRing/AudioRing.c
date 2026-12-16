// Adapted from USBPhoneSpeaker, copyright 2026 USBPhoneSpeaker contributors (MIT).
// See ../../USBPhoneSpeaker-MIT.txt.
#include "AudioRing.h"
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

struct AudioRing {
    float *samples;
    uint32_t rate, capacity, channels;
    _Atomic uint32_t target;
    _Atomic uint64_t read, write, floor;
    _Atomic uint32_t underruns, dropped;
    atomic_bool finished;
    uint64_t seen_floor;
    uint32_t starved;
    int primed;
};

AudioRing *ring_create(uint32_t rate, uint32_t channels, uint32_t target_ms) {
    AudioRing *r = calloc(1, sizeof(*r));
    if (!r) return NULL;
    r->rate = rate;
    r->capacity = rate / 2;
    r->channels = channels;
    atomic_init(&r->target, rate * target_ms / 1000);
    atomic_init(&r->read, 0);
    atomic_init(&r->write, 0);
    atomic_init(&r->floor, 0);
    atomic_init(&r->finished, false);
    atomic_init(&r->underruns, 0);
    atomic_init(&r->dropped, 0);
    r->samples = calloc((size_t)r->capacity * channels, sizeof(float));
    if (!r->samples) { free(r); return NULL; }
    return r;
}

void ring_destroy(AudioRing *r) { free(r->samples); free(r); }

void ring_set_target(AudioRing *r, uint32_t target_ms) {
    atomic_store_explicit(&r->target, r->rate * target_ms / 1000, memory_order_relaxed);
}

bool ring_write(AudioRing *r, const float *samples, uint32_t frames) {
    uint64_t write = atomic_load_explicit(&r->write, memory_order_relaxed);
    uint64_t read = atomic_load_explicit(&r->read, memory_order_acquire);
    if (frames > r->capacity - (write - read)) {
        atomic_fetch_add_explicit(&r->dropped, frames, memory_order_relaxed);
        return false;
    }
    for (uint32_t i = 0; i < frames; i++) {
        memcpy(r->samples + ((write + i) % r->capacity) * r->channels,
               samples + i * r->channels, r->channels * sizeof(float));
    }
    atomic_store_explicit(&r->write, write + frames, memory_order_release);
    return true;
}

uint32_t ring_read(AudioRing *r, float *left, float *right, uint32_t frames, bool live) {
    uint64_t read = atomic_load_explicit(&r->read, memory_order_relaxed);
    const uint64_t floor = atomic_load_explicit(&r->floor, memory_order_acquire);
    if (floor != r->seen_floor) {
        if (read < floor) read = floor;
        r->seen_floor = floor;
        r->primed = 0;
        r->starved = 0;
    }
    uint64_t write = atomic_load_explicit(&r->write, memory_order_acquire);
    uint64_t available = write - read;
    const uint32_t target = atomic_load_explicit(&r->target, memory_order_relaxed);
    const uint32_t slack = r->rate * 25 / 1000;
    const uint32_t maximum = target + (target > slack ? target : slack);
    if (live && available > maximum && available > frames + target) {
        uint64_t discard = available - frames - target;
        read += discard;
        available -= discard;
        atomic_fetch_add_explicit(&r->dropped, (uint32_t)discard, memory_order_relaxed);
    }
    if (available >= target + frames || (!live && atomic_load_explicit(&r->finished, memory_order_acquire)))
        r->primed = 1;
    uint32_t take = r->primed ? (available < frames ? (uint32_t)available : frames) : 0;
    uint32_t consume = take;
    if (live && take == frames && frames > 1) {
        // Different hardware clocks slowly fill or drain the ring. Spread a one-sample correction across this slice.
        if (available > target + frames + target / 3) ++consume;
        else if (available + target / 3 < target + frames) --consume;
    }
    float *outputs[] = {left, right};
    const uint32_t fade = r->rate * 5 / 1000;
    for (uint32_t c = 0; c < r->channels; c++) {
        for (uint32_t i = 0; i < take; i++) {
            float at = (float)i * consume / take;
            uint32_t a = (uint32_t)at;
            uint32_t b = a + 1 < consume ? a + 1 : a;
            float x = r->samples[((read + a) % r->capacity) * r->channels + c];
            float y = r->samples[((read + b) % r->capacity) * r->channels + c];
            float gain = 1;
            if (live && r->starved && i < fade) gain = (float)i / fade;
            if (live && take < frames && take - i <= fade) gain *= (float)(take - i - 1) / fade;
            outputs[c][i] = (x + (at - a) * (y - x)) * gain;
        }
        memset(outputs[c] + take, 0, (frames - take) * sizeof(float));
    }
    atomic_store_explicit(&r->read, read + consume, memory_order_release);
    if (r->primed) {
        if (take == frames) {
            r->starved = 0;
        } else {
            if (!r->starved) atomic_fetch_add_explicit(&r->underruns, 1, memory_order_relaxed);
            r->starved = (take ? 0 : r->starved) + frames - take;
            // A small hole should not add another full prebuffer delay.
            if (!live || r->starved >= r->rate * 120 / 1000) r->primed = 0;
        }
    }
    return take;
}

void ring_finish(AudioRing *r) { atomic_store_explicit(&r->finished, true, memory_order_release); }

uint64_t ring_clear(AudioRing *r) {
    uint64_t write = atomic_load_explicit(&r->write, memory_order_acquire);
    atomic_store_explicit(&r->finished, false, memory_order_release);
    atomic_store_explicit(&r->floor, write, memory_order_release);
    return write;
}

uint64_t ring_position(AudioRing *r) { return atomic_load_explicit(&r->read, memory_order_acquire); }

uint32_t ring_buffered(AudioRing *r) {
    // UI reads concurrently with both ends; it must not report an unsigned underflow.
    uint64_t read = atomic_load_explicit(&r->read, memory_order_acquire);
    uint64_t write = atomic_load_explicit(&r->write, memory_order_acquire);
    return write >= read ? (uint32_t)(write - read) : 0;
}
uint32_t ring_underruns(AudioRing *r) { return atomic_load_explicit(&r->underruns, memory_order_relaxed); }
uint32_t ring_dropped(AudioRing *r) { return atomic_load_explicit(&r->dropped, memory_order_relaxed); }

void relay_limit(float *left, float *right, uint32_t frames, float *gain, float release) {
    float g = *gain;
    for (uint32_t i = 0; i < frames; i++) {
        float peak = fmaxf(fabsf(left[i]), fabsf(right[i]));
        float required = peak > 0.89f ? 0.89f / peak : 1.0f;
        g = fminf(required, g + (1.0f - g) * release);
        left[i] *= g;
        right[i] *= g;
    }
    *gain = g;
}

// 48 kHz，沿用宿主的 460 Hz / 1280 Hz 峰值和 3100 Hz 高架衰减，无延迟反射。
// 每个流独立保留滤波器状态，14 ms 内平滑切换。总混音仍经 relay_limit。
void relay_cup_ear(PalmFilter *filter, float *mono, uint32_t frames, float strength) {
    static const float eq[3][5] = {
        {1.006918048f, -1.974164391f, 0.970830630f, -1.974164391f, 0.977748679f},
        {1.008954358f, -1.913747163f, 0.931973487f, -1.913747163f, 0.940927845f},
        {0.580586295f, -0.781801314f, 0.297640251f, -1.515242368f, 0.611667600f},
    };
    if (strength == 0 && filter->mix == 0) return;
    for (uint32_t i = 0; i < frames; ++i) {
        float y = mono[i];
        for (int k = 0; k < 3; ++k) {
            const float *b = eq[k];
            float *z = filter->z[k];
            float out = b[0] * y + z[0];
            z[0] = b[1] * y - b[3] * out + z[1];
            z[1] = b[2] * y - b[4] * out;
            y = out;
        }
        filter->mix += fmaxf(-1.f/672, fminf(1.f/672, strength - filter->mix));
        float peak = fabsf(y);
        if (peak > 0.8f) y = copysignf(1.f - 0.04f / (peak - 0.6f), y);
        mono[i] += filter->mix * (y - mono[i]);
    }
}
