// Pure logic: backlight curve and four-finger recogniser.
#include <stdio.h>
#include <stdlib.h>
#include "../tnt_core.h"

static int checks = 0, failed = 0;
#define CHECK(c) do { checks++; if (!(c)) { failed++; printf("FAIL %s:%d  %s\n", __FILE__, __LINE__, #c); } } while (0)

// n fingers on a circle of radius r, moved in steps from (x0,y0,r0) to (x1,y1,r1)
static MultiGesture play(MultiTouch *m, int n, double x0, double y0, double r0, double x1, double y1, double r1) {
    MultiGesture got = MF_NONE;
    for (int s = 0; s <= 20; s++) {
        double k = s / 20.0, cx = x0 + (x1 - x0) * k, cy = y0 + (y1 - y0) * k, r = r0 + (r1 - r0) * k, x[6], y[6];
        for (int i = 0; i < n; i++) { x[i] = cx + r * cos(i * 2 * M_PI / n); y[i] = cy + r * sin(i * 2 * M_PI / n); }
        MultiGesture g = mf_feed(m, n, x, y);
        if (g != MF_NONE) { CHECK(got == MF_NONE); got = g; }
    }
    return got;
}

int main(void) {
    int ui[] = {0, 25, 50, 75, 100}, mcu[] = {9, 58, 207, 762, 2000};
    for (int i = 0; i < 5; i++) CHECK(bkl_ui_to_mcu(ui[i]) == mcu[i]);
    CHECK(bkl_ui_to_mcu(-5) == 9 && bkl_ui_to_mcu(500) == 2000);
    for (int i = 0, last = 0; i <= 100; i++) {
        int v = bkl_ui_to_mcu(i);
        CHECK(v >= 9 && v <= 2000 && v >= last);
        if (i > 5) CHECK(fabs(bkl_mcu_to_ui(v) - i) < 1.0); // round trip keeps the slider still
        last = v;
    }

    MultiTouch m;
    struct { double x, y, r; MultiGesture want; } t[] = {
        {1900, 900, 400, MF_RIGHT}, {700, 900, 400, MF_LEFT}, {1300, 400, 400, MF_UP}, {1300, 1400, 400, MF_DOWN},
        {1300, 900, 180, MF_PINCH}, {1300, 900, 700, MF_SPREAD}, {1330, 915, 410, MF_NONE}, {1300, 900, 400, MF_NONE},
        {1450, 1040, 400, MF_NONE}, // too short and diagonal
    };
    for (int n = 4; n <= 5; n++)
        for (unsigned i = 0; i < sizeof t / sizeof *t; i++) {
            mf_reset(&m);
            MultiGesture g = play(&m, n, 1300, 900, 400, t[i].x, t[i].y, t[i].r);
            CHECK(g == t[i].want);
        }
    // A swipe with a hand that relaxes a little is still a swipe
    mf_reset(&m); CHECK(play(&m, 4, 1300, 1300, 420, 1300, 700, 360) == MF_UP);
    // One gesture per touch, even if the hand keeps going
    mf_reset(&m); CHECK(play(&m, 4, 700, 900, 400, 1300, 900, 400) == MF_RIGHT);
    CHECK(play(&m, 4, 1300, 900, 400, 1900, 900, 400) == MF_NONE);
    // A fifth finger landing far away must not look like a swipe or a spread
    mf_reset(&m); CHECK(play(&m, 4, 1300, 900, 200, 1300, 900, 200) == MF_NONE);
    CHECK(play(&m, 5, 1700, 700, 600, 1700, 700, 600) == MF_NONE);

    printf("core: %d checks, %d failed\n", checks, failed);
    return failed ? 1 : 0;
}
