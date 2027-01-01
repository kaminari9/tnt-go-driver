// Feeds synthetic HID reports to the real driver code and records the events it would post.
#import <Cocoa/Cocoa.h>
#include <time.h>
#include <unistd.h>

static double t_now = 1000;
static int mock_clock(clockid_t c, struct timespec *ts) {
    (void)c; ts->tv_sec = (time_t)t_now; ts->tv_nsec = (long)((t_now - (double)(time_t)t_now) * 1e9); return 0;
}
static int mock_usleep(useconds_t us) { t_now += us / 1e6; return 0; }
static NSMutableArray<NSString *> *g_log;
static void mock_post(CGEventTapLocation tap, CGEventRef ev) {
    (void)tap;
    CGEventType t = CGEventGetType(ev);
    NSString *s = nil;
    if (t == kCGEventKeyDown || (t == kCGEventFlagsChanged && (CGEventGetFlags(ev) & kCGEventFlagMaskControl))) {
        CGEventFlags f = CGEventGetFlags(ev);
        s = [NSString stringWithFormat:@"key%s%s%s%lld", f & kCGEventFlagMaskControl ? "^" : "", f & kCGEventFlagMaskShift ? "+" : "",
             f & kCGEventFlagMaskCommand ? "@" : "", CGEventGetIntegerValueField(ev, kCGKeyboardEventKeycode)];
    } else if (t == kCGEventLeftMouseDown) s = @"Ldown";
    else if (t == kCGEventLeftMouseUp) s = @"Lup";
    else if (t == kCGEventRightMouseDown) s = @"Rdown";
    else if (t == kCGEventRightMouseUp) s = @"Rup";
    else if (t == kCGEventMouseMoved) s = @"move";
    else if (t == kCGEventLeftMouseDragged) s = @"drag";
    else if (t == kCGEventScrollWheel) s = @"scroll";
    if (s && ![g_log.lastObject isEqual:s]) [g_log addObject:s];  // runs collapse to one entry
    else if (s && [s hasPrefix:@"key"]) [g_log addObject:s];
}
#define clock_gettime mock_clock
#define usleep mock_usleep
#define CGEventPost mock_post
#define main driver_main
#include "../tnt_trackpad.m"
#undef main

static int checks = 0, failed = 0;
static void expect(const char *name, NSString *want) {
    NSString *got = [g_log componentsJoinedByString:@" "];
    checks++;
    if (![got isEqual:want]) { failed++; printf("FAIL %s\n  want: %s\n  got:  %s\n", name, want.UTF8String, got.UTF8String); }
    [g_log removeAllObjects];
}

static void pad(int n, const double *x, const double *y, bool button) { // one touchpad frame, hybrid mode
    t_now += 0.007;
    for (int i = 0; i < (n ? n : 1); i++) {
        int xi = n ? (int)x[i] : 0, yi = n ? (int)y[i] : 0;
        uint8_t r[8] = {2, (uint8_t)((i << 4) | 1 | (n ? 2 : 0)), (uint8_t)xi, (uint8_t)(((xi >> 8) & 15) | ((yi & 15) << 4)),
                        (uint8_t)(yi >> 4), 0, 0, (uint8_t)((i == 0 ? (n ? n : 1) : 0) | (button ? 0x80 : 0))};
        kb_tp_report_cb(NULL, 0, NULL, kIOHIDReportTypeInput, 2, r, 8);
    }
}
static void fingers(int n, double cx, double cy, double r) {
    double x[6], y[6];
    for (int i = 0; i < n; i++) { x[i] = cx + r * cos(i * 2 * M_PI / n); y[i] = cy + r * sin(i * 2 * M_PI / n); }
    pad(n, x, y, false);
}
static void glide(int n, double x0, double y0, double r0, double x1, double y1, double r1) {
    for (int i = 0; i <= 25; i++) { double k = i / 25.0; fingers(n, x0 + (x1 - x0) * k, y0 + (y1 - y0) * k, r0 + (r1 - r0) * k); }
}
static void lift(void) { pad(0, NULL, NULL, false); g_momentum_on = false; t_now += 1.0; }
static void key(uint8_t usage) {
    uint8_t r[9] = {1, 0, 0, usage}; t_now += 0.05;
    kb_tp_report_cb(NULL, 0, NULL, kIOHIDReportTypeInput, 1, r, 9);
    uint8_t up[9] = {1}; t_now += 0.05;
    kb_tp_report_cb(NULL, 0, NULL, kIOHIDReportTypeInput, 1, up, 9);
}

int main(void) { @autoreleasepool {
    freopen("/dev/null", "w", stderr);
    g_log = [NSMutableArray array];
    // Never talk to a real TNT go from a test
    g_serial_q = dispatch_queue_create("test", DISPATCH_QUEUE_SERIAL);
    dispatch_suspend(g_serial_q);
    g_ev_src = CGEventSourceCreate(kCGEventSourceStatePrivate);

    fingers(1, 1000, 800, 0); fingers(1, 1000, 800, 0); lift();               expect("tap = click", @"Ldown Lup");
    fingers(2, 1000, 800, 200); fingers(2, 1000, 800, 200); lift();           expect("two-finger tap = right click", @"Rdown Rup");
    glide(1, 600, 800, 0, 1200, 800, 0); lift();                              expect("one finger moves", @"move");
    glide(2, 1000, 500, 200, 1000, 1000, 200); lift();                        expect("two fingers scroll", @"scroll");
    glide(3, 1000, 1200, 300, 1000, 600, 300); lift();                        expect("three up = Mission Control", @"key^126");
    glide(3, 1000, 600, 300, 1000, 1200, 300); lift();                        expect("three down = App Expose", @"key^125");
    glide(3, 1600, 800, 300, 900, 800, 300); lift();                          expect("three left = next space", @"key^124");

    glide(4, 1300, 1300, 400, 1300, 700, 400); lift();                        expect("four up", @"key^126");
    glide(4, 1300, 600, 400, 1300, 1200, 400); lift();                        expect("four down", @"key^125");
    glide(4, 900, 800, 400, 1600, 800, 400); lift();                          expect("four right", @"key^123");
    glide(4, 1300, 900, 300, 1300, 900, 620); lift();                         expect("four spread = desktop", @"key103");

    // Fingers never land or leave together
    fingers(1, 1300, 1300, 0); fingers(2, 1300, 1300, 300); fingers(3, 1300, 1290, 350);
    glide(4, 1300, 1280, 400, 1300, 700, 400);
    glide(3, 1250, 690, 380, 1250, 400, 380); glide(2, 1200, 400, 300, 1200, 700, 300); glide(1, 1100, 700, 0, 1400, 700, 0);
    lift();                                                                   expect("ragged four-finger swipe fires once", @"key^126");
    glide(3, 1300, 1300, 350, 1300, 900, 350); glide(4, 1300, 900, 400, 1300, 300, 400); lift();
                                                                              expect("late fourth finger does not fire twice", @"key^126");

    g_cfg.three_finger_drag = true;
    glide(3, 900, 800, 300, 1500, 800, 300); lift(); g_3f_drag_release_at = 1; driver_watchdog_tick();
                                                                              expect("three-finger drag", @"Ldown drag Lup");
    for (int i = 0; i < 5; i++) fingers(3, 1300, 1300 - i * 2, 350);
    glide(4, 1300, 1290, 400, 1300, 700, 400); lift();                        expect("four-finger swipe with drag on: no stray click", @"key^126");
    g_cfg.three_finger_drag = false;
    g_cfg.four_finger_gestures = false;
    glide(4, 1300, 1300, 400, 1300, 700, 400); lift();                        expect("four-finger gestures off", @"");
    g_cfg.four_finger_gestures = true;

    atomic_store(&g_special_action[SPECIAL_VOICE], SPECIAL_ACTION_DICTATION);
    key(0xAC);                                                                expect("voice key = Control twice", @"key^59 key^59");
    atomic_store(&g_special_action[SPECIAL_VOICE], 9);
    key(0xAC);                                                                expect("voice key = F15", @"key113");
    key(0xA5);                                                                expect("unassigned key does nothing", @"");
    atomic_store(&g_special_action[6], 3);
    key(0xAB);                                                                expect("extra key = screenshot", @"key+@21");
    key(0xAD);                                                                expect("unknown usage ignored", @"");
    key(0x46);                                                                expect("print screen", @"key+@21");
    g_cfg.enable_hw_keys = false; key(0xAC);                                  expect("keys switched off", @"");
    g_cfg.enable_hw_keys = true;

    key(0x04); glide(1, 600, 800, 0, 620, 800, 0); lift();                    expect("palm while typing ignored", @"");

    printf("driver: %d checks, %d failed\n", checks, failed);
    fflush(stdout);
    _exit(failed ? 1 : 0);
} }
