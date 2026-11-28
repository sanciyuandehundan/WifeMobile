#include "AudioRing.h"
#include <assert.h>
#include <math.h>
#include <stddef.h>

int main(void) {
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
