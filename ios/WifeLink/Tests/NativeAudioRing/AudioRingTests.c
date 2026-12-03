#include "AudioRing.h"
#include <assert.h>
#include <math.h>
#include <stddef.h>

static void stereo_tones_survive_bursts(void) {
    float input[7 * 480 * 2], left[480], right[480];
    const double tau = 6.283185307179586;
    for (int i = 0; i < 7 * 480; ++i) {
        input[2 * i] = (float)sin(tau * 440 * i / 48000);
        input[2 * i + 1] = (float)sin(tau * 880 * i / 48000);
    }
    AudioRing *r = ring_create(48000, 2, 20);
    assert(r);
    ring_set_target(r, 60);
    assert(ring_write(r, input, 3 * 480));
    assert(ring_read(r, left, right, 480, true) == 0);
    assert(ring_write(r, input + 3 * 480 * 2, 3 * 480));
    assert(ring_read(r, left, right, 480, true) == 0);
    assert(ring_write(r, input + 6 * 480 * 2, 480));
    assert(ring_read(r, left, right, 480, true) == 480);
    for (int i = 0; i < 480; ++i) {
        assert(left[i] == input[2 * i] && right[i] == input[2 * i + 1]);
    }
    assert(ring_dropped(r) == 0 && ring_underruns(r) == 0);
    ring_clear(r);
    assert(ring_read(r, left, right, 480, true) == 0);
    ring_destroy(r);
}

static void short_underrun_resumes_stereo_without_prebuffer(void) {
    float input[7 * 480 * 2], left[480], right[480];
    for (int i = 0; i < 7 * 480; ++i) {
        input[2 * i] = 0.5f;
        input[2 * i + 1] = -0.25f;
    }
    AudioRing *r = ring_create(48000, 2, 60);
    assert(r && ring_write(r, input, 7 * 480));
    for (int i = 0; i < 8; ++i) ring_read(r, left, right, 480, true);
    assert(ring_underruns(r) == 1);
    assert(ring_write(r, input, 480));
    assert(ring_read(r, left, right, 480, true) == 480);
    assert(left[0] == 0 && right[0] == 0);
    assert(left[479] == 0.5f && right[479] == -0.25f);

    for (int i = 0; i < 13; ++i) ring_read(r, left, right, 480, true);
    assert(ring_write(r, input, 480));
    assert(ring_read(r, left, right, 480, true) == 0);
    assert(ring_write(r, input, 6 * 480));
    assert(ring_read(r, left, right, 480, true) == 480);
    ring_destroy(r);
}

int main(void) {
    stereo_tones_survive_bursts();
    short_underrun_resumes_stereo_without_prebuffer();
    float input[1920], left[480], right[480];
    for (int i = 0; i < 960; ++i) {
        input[2 * i] = 0.5f;
        input[2 * i + 1] = -0.25f;
    }
    AudioRing *r = ring_create(48000, 2, 10);
    assert(r);
    assert(ring_write(r, input, 480));
    assert(ring_read(r, left, right, 480, true) == 0);
    assert(ring_write(r, input, 480));
    assert(ring_read(r, left, right, 480, true) == 480);
    assert(left[0] == 0.5f && right[479] == -0.25f);
    uint64_t reset = ring_clear(r);
    assert(ring_read(r, left, right, 480, true) == 0);
    assert(ring_position(r) == reset && left[0] == 0 && right[479] == 0);
    assert(!ring_write(r, input, 24001));
    ring_destroy(r);

    r = ring_create(48000, 1, 30);
    assert(r);
    assert(ring_write(r, input, 480));
    ring_finish(r);
    assert(ring_read(r, left, NULL, 480, false) == 480);
    assert(ring_position(r) == 480);
    ring_destroy(r);

    float gain = 1;
    left[0] = 1.5f;
    right[0] = -2.0f;
    relay_limit(left, right, 1, &gain, 0.001f);
    assert(fabsf(right[0]) <= 0.89f && fabsf(left[0] / right[0] + 0.75f) < 0.001f);
}
