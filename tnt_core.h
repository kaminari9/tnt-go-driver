// Pure logic, no macOS dependency: unit-tested in tests/test_core.c
#ifndef TNT_CORE_H
#define TNT_CORE_H

#include <math.h>
#include <stdbool.h>

// -------------------- Backlight curve --------------------

// Panel MCU accepts 9..2000 (3000 -> +ERROR=100). Perceptual curve is Smartisan's own
// BrightnessPanel formula: UI 0/25/50/75/100 -> MCU 9/58/207/762/2000.
static inline double bkl_curve(double ui) {
    return ((0.0033 * ui - 0.1708) * ui + 4.3464) * ui + 5.0814;
}
static inline int bkl_ui_to_mcu(double ui) {
    ui = fmin(fmax(ui, 0.0), 100.0);
    return (int)fmin(fmax(trunc(bkl_curve(ui)), 9.0), 2000.0);
}
static inline double bkl_mcu_to_ui(int mcu) {
    double lo = 0.0, hi = 100.0;
    if (mcu <= bkl_ui_to_mcu(0)) return 0.0;
    if (mcu >= 2000) return 100.0;
    for (int i = 0; i < 24; i++) {
        double mid = (lo + hi) / 2.0;
        if (bkl_curve(mid) < mcu) lo = mid; else hi = mid;
    }
    return (lo + hi) / 2.0;
}

// -------------------- Four/five-finger gestures --------------------

typedef enum {
    MF_NONE = 0, MF_LEFT, MF_RIGHT, MF_UP, MF_DOWN, MF_PINCH, MF_SPREAD
} MultiGesture;

typedef struct {
    bool seen;       // four fingers were down at some point in this touch
    bool fired;      // one gesture per touch: nothing more until every finger lifts
    int fingers;     // finger count the baseline was taken with
    double x0, y0;   // baseline centroid
    double spread0;  // baseline mean distance from the centroid
} MultiTouch;

static inline void mf_reset(MultiTouch *m) { *m = (MultiTouch){0}; }

// Feed every frame with four or more fingers. Touchpad units: about 2750 x 1770.
static inline MultiGesture mf_feed(MultiTouch *m, int n, const double *x, const double *y) {
    double cx = 0, cy = 0, spread = 0;
    for (int i = 0; i < n; i++) { cx += x[i]; cy += y[i]; }
    cx /= n; cy /= n;
    for (int i = 0; i < n; i++) spread += hypot(x[i] - cx, y[i] - cy);
    spread /= n;

    // A finger landing or leaving moves the centroid by itself: start measuring again
    if (!m->seen || m->fingers != n) {
        m->seen = true;
        m->fingers = n;
        m->x0 = cx; m->y0 = cy; m->spread0 = spread;
        return MF_NONE;
    }
    if (m->fired) return MF_NONE;

    double dx = cx - m->x0, dy = cy - m->y0, ds = spread - m->spread0;
    double travel = hypot(dx, dy);
    MultiGesture g = MF_NONE;
    if (fabs(ds) > 110.0 && fabs(ds) > travel * 0.9 && m->spread0 > 1.0) {
        double ratio = spread / m->spread0;
        if (ratio < 0.74) g = MF_PINCH;
        else if (ratio > 1.32) g = MF_SPREAD;
    } else if (fabs(dx) > 220.0 && fabs(dx) > fabs(dy) * 1.4) {
        g = dx > 0 ? MF_RIGHT : MF_LEFT;
    } else if (fabs(dy) > 180.0 && fabs(dy) > fabs(dx) * 1.4) {
        g = dy > 0 ? MF_DOWN : MF_UP;
    }
    if (g != MF_NONE) m->fired = true;
    return g;
}

#endif
