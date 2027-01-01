// Smartisan TNT go (0x31ce:0x5101) macOS Unified Driver & Menu Bar Utility
// Features:
//   - Menu Bar Status Item: live TNT Go battery %, wattage, temp, hardware LCD backlight
//     slider (AT+BKL), feature toggles, stylus pressure presets, hardware camera toggle.
//   - Precision Touchpad (UP=1, U=6, Report ID 2, 142Hz): smooth pointer, tap/click,
//     single & thumb+index drag, two-finger right-click/scroll/pinch-zoom, three-finger
//     Spaces/Mission Control OR Three-Finger Drag, typing palm-rejection (280ms).
//   - Active Stylus Pen (UP=13, U=4, Report ID 45, 266Hz, SEIZED): EDID auto display lock,
//     zero-lag tracking, stroke-safe clickState, 80ms lift watchdog, calibrated pressure.
//   - 10-Point Finger Touchscreen (UP=13, U=4, Report ID 43, SEIZED): 1:1 display mapping,
//     tap/double-tap/long-press right-click, 1-finger drag, 2-finger scroll & pinch-zoom,
//     automatic palm-rejection lock whenever stylus is active (<0.6s).
//   - Keyboard Top-Row Hardware Integration (Report ID 1/9): hardware brightness +/- via
//     serial AT+BKL, PrintScreen -> macOS Cmd+Shift+4 screenshot, Search -> Spotlight.
//
// Build: ./build.sh    Tests: ./tests/run.sh

#import <Cocoa/Cocoa.h>
#import <AVFoundation/AVFoundation.h>
#include <ApplicationServices/ApplicationServices.h>
#include <CoreAudio/CoreAudio.h>
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/hid/IOHIDManager.h>
#include <IOKit/hidsystem/IOHIDLib.h>
#include <dirent.h>
#include <fcntl.h>
#include <mach/mach_time.h>
#include <math.h>
#include <pthread/qos.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/select.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>
#include <dlfcn.h>
#include <sys/stat.h>
#include <sys/mount.h>
#include "tnt_core.h"

#define TNT_VERSION "6.3"
#ifndef TNT_LABEL
#define TNT_LABEL "com.ray.tnt-go-driver"   // bundle id and LaunchAgent label
#endif
#define TNT_RELEASES_URL "https://github.com/kaminari9/tnt-go-driver/releases"
#define BLACKHOLE_URL "https://github.com/ExistentialAudio/BlackHole"

#define TNT_VID 0x31ce
#define TNT_PID 0x5101
#define TNT_EDID_SERIAL 0x31ce5101U
#define TNT_EDID_VENDOR 0x4a8bU
#define TNT_EDID_MODEL  0x01bfU

#define PEN_MAX_X 2159.0
#define PEN_MAX_Y 1439.0
#define MAX_CONTACTS 6
#define MAX_TOUCH_SLOTS 10
#define TNT_EVENT_TAG 0x544E5401LL
#define PHANTOM_BTN_FIRST 23
#define PHANTOM_BTN_LAST  30

// -------------------- Config & Persistent Preferences --------------------

typedef struct {
    double pointer_speed;
    double scroll_speed;
    bool natural_scroll;
    bool tap_to_click;
    bool palm_reject_typing;
    bool pinch_zoom;
    bool three_finger_drag;
    bool three_finger_gestures;
    bool four_finger_gestures;
    bool enable_pen;
    bool enable_touchscreen;
    bool enable_hw_keys;
    bool momentum_scroll;
    bool pen_tablet;      // send real tablet events (tilt / eraser) to drawing apps
    double pen_max_pressure;
    double pen_offset_x;
    double pen_offset_y;
    bool debug;
} Config;

static Config g_cfg = {
    .pointer_speed = 1.0,
    .scroll_speed = 1.0,
    .natural_scroll = true,
    .tap_to_click = true,
    .palm_reject_typing = true,
    .pinch_zoom = true,
    .three_finger_drag = false,
    .three_finger_gestures = true,
    .four_finger_gestures = true,
    .enable_pen = true,
    .enable_touchscreen = true,
    .enable_hw_keys = true,
    .momentum_scroll = true,
    .pen_tablet = false,
    .pen_max_pressure = 1600.0,
    .pen_offset_x = 0.0,
    .pen_offset_y = 0.0,
    .debug = false,
};

// -------------------- Hardware / Runtime State --------------------

typedef struct {
    bool active;
    bool confidence;
    uint8_t id;
    int x;
    int y;
} Contact;

typedef struct {
    int count;
    int expected;
    uint16_t scan_time;
    bool button;
    Contact contacts[MAX_CONTACTS];
} FrameBuilder;

typedef struct {
    bool valid;
    int x;
    int y;
} PrevContact;

static uint8_t g_tp_buf[512];
static uint8_t g_pen_buf[512];
static IOHIDManagerRef g_hid_mgr = NULL;
static IOHIDDeviceRef g_tp_dev = NULL;
static IOHIDDeviceRef g_pen_dev = NULL;
static CFMachPortRef g_event_tap = NULL;
static CGEventSourceRef g_ev_src = NULL;
static bool g_hid_started = false;

static dispatch_queue_t g_serial_q = NULL;
static int g_hw_bkl = 1000;
static int g_hw_bat_pct = -1;
static int g_hw_bat_mv = 0;
static int g_hw_bat_ma = 0;
static double g_hw_bat_temp = 0.0;
static int g_hw_lux = -1;

// Touchpad state
static FrameBuilder g_fb;
static double g_last_tp_report_time = 0;
static double g_last_typing_time = 0;
static int g_prev_fingers = 0;
static int g_max_fingers_in_touch = 0;
static double g_touch_start_time = 0;
static double g_multi_release_until = 0;
static double g_gesture_cooldown_until = 0;
static bool g_touch_moved = false;
static bool g_had_phys_btn_in_touch = false;
static bool g_typing_suppressed_touch = false;
static double g_touch_start_x = 0, g_touch_start_y = 0;
static double g_last_cx = 0, g_last_cy = 0;
static bool g_has_last_pos = false;
static uint8_t g_tracked_id = 255;

static double g_rem_dx = 0, g_rem_dy = 0;
static double g_rem_sx = 0, g_rem_sy = 0;

static bool g_phys_btn_down = false;
static bool g_left_down = false;
static bool g_right_down = false;
static bool g_3f_dragging = false;
static double g_3f_drag_release_at = 0;
static PrevContact g_prev_by_id[16];

static double g_tp_last_click_time = 0;
static CGPoint g_tp_last_click_pos = {0, 0};
static int g_tp_click_count = 0;

static double g_3f_dx = 0, g_3f_dy = 0;
static bool g_3f_triggered = false;
static MultiTouch g_mf;

// Touchpad pinch-zoom state
static double g_prev_2f_sep = -1.0;
static double g_pinch_accum = 0.0;
static double g_pinch_cooldown_until = 0.0;

// Keyboard top-row state
static bool g_prev_prtsc = false;
static uint16_t g_prev_consumer = 0;

// Stylus Pen state
static bool g_pen_in_range = false;
static bool g_pen_tip_down = false;
static bool g_pen_right_down = false;
static int g_pen_click_state = 1;
static double g_pen_last_tap_time = 0;
static CGPoint g_pen_last_tap_pos = {0, 0};
static bool g_pen_last_was_tap = false;
static CGPoint g_pen_down_pos = {0, 0};
static double g_pen_stroke_max_dist = 0;
static CGPoint g_pen_last_pt = {0, 0};
static bool g_pen_has_last_pt = false;
static CGPoint g_pen_last_posted_pt = {0, 0};
static double g_pen_last_post_time = 0;
static double g_pen_last_pkt_time = 0;
static CGRect g_tnt_display_bounds = {{0, 0}, {0, 0}};
static double g_tnt_display_checked_at = 0;

// 10-Point Finger Touchscreen state (Report ID 43)
static int g_ts_prev_nf = 0;
static bool g_ts_left_down = false;
static bool g_ts_longpress_fired = false;
static double g_ts_down_time = 0;
static CGPoint g_ts_down_pt = {0, 0};
static CGPoint g_ts_last_pt = {0, 0};
static double g_ts_last_cx = 0, g_ts_last_cy = 0;
static double g_ts_prev_sep = -1.0;
static double g_ts_pinch_accum = 0.0;
static double g_ts_rem_sx = 0, g_ts_rem_sy = 0;
static double g_ts_last_tap_time = 0;
static CGPoint g_ts_last_tap_pos = {0, 0};
static int g_ts_click_state = 1;
static double g_ts_last_pkt_time = 0;
static bool g_ts_pending = false;    // finger is down but not yet decided: tap, drag, long-press or scroll
static bool g_ts_wait_lift = false;  // a palm was on the glass while the pen was in use: ignore until all lift

// Scroll momentum
static double g_scroll_vx = 0, g_scroll_vy = 0, g_scroll_last_t = 0;
static bool g_momentum_on = false;
static double g_momentum_t = 0;
static double g_2f_block_until = 0;

// HID thread plumbing
static CFRunLoopRef g_hid_rl = NULL;
static CFRunLoopTimerRef g_wd_timer = NULL;
static CFRunLoopTimerRef g_mom_timer = NULL;
#define FAR_FUTURE (CFAbsoluteTimeGetCurrent() + 1e9)

// Held brightness key auto-repeat
static int g_bkl_key_dir = 0;
static double g_bkl_key_next = 0;

// The seven dedicated keys (keyboard usages 0xA5..0xAB) and the voice key (0xAC) that macOS ignores
#define SPECIAL_FIRST 0xA5
#define SPECIAL_COUNT 8
#define SPECIAL_VOICE 7
static _Atomic int g_special_action[SPECIAL_COUNT];
static _Atomic int g_special_last = -1;
static uint8_t g_special_prev = 0;

static double g_pen_tilt_x = 0, g_pen_tilt_y = 0;
static bool g_pen_eraser = false;

// Built-in Lock-Free CoreAudio Bridge (BlackHole 2ch -> Smartisan TNT go USB Audio)
#define AUDIO_RING_FRAMES 8192
#define AUDIO_RING_MASK   (AUDIO_RING_FRAMES - 1)
static float g_audio_ring[AUDIO_RING_FRAMES * 2];
static _Atomic uint32_t g_rb_write = 0;
static _Atomic uint32_t g_rb_read = 0;
static bool g_audio_bridge_active = false;
static AudioDeviceID g_bh_dev_id = kAudioObjectUnknown;
static AudioDeviceID g_tnt_audio_id = kAudioObjectUnknown;
static AudioDeviceIOProcID g_bh_proc_id = NULL;
static AudioDeviceIOProcID g_tnt_proc_id = NULL;
static float g_audio_vol_ui = 0.5f;
static _Atomic uint32_t g_bridge_peak_ppm = 0; // debug meter: peak sent to TNT Go, in 1e-6 full scale

@class TNTAppDelegate;
static TNTAppDelegate *g_app_delegate = nil;

// -------------------- Utility Helpers --------------------

// Chinese for Chinese systems, English for everyone else
static NSString *L(NSString *zh, NSString *en) {
    static bool is_zh;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ is_zh = [NSLocale.preferredLanguages.firstObject hasPrefix:@"zh"]; });
    return is_zh ? zh : en;
}

static double now_sec(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec * 1e-9;
}

static int get_int_prop(IOHIDDeviceRef dev, CFStringRef key) {
    CFTypeRef ref = IOHIDDeviceGetProperty(dev, key);
    if (!ref || CFGetTypeID(ref) != CFNumberGetTypeID()) return -1;
    int v = -1;
    CFNumberGetValue((CFNumberRef)ref, kCFNumberIntType, &v);
    return v;
}

static CGPoint current_cursor_pos(void) {
    CGEventRef ev = CGEventCreate(NULL);
    CGPoint pt = CGEventGetLocation(ev);
    CFRelease(ev);
    return pt;
}

static bool refresh_tnt_display_bounds(bool force) {
    double t = now_sec();
    if (!force && g_tnt_display_bounds.size.width > 0 && (t - g_tnt_display_checked_at) < 1.0) {
        return true;
    }
    g_tnt_display_checked_at = t;

    CGDirectDisplayID displays[16];
    uint32_t count = 0;
    // Online (not just active) so a mirrored TNT Go is still found
    if (CGGetOnlineDisplayList(16, displays, &count) != kCGErrorSuccess || count == 0) {
        g_tnt_display_bounds = CGRectZero;
        return false;
    }
    for (uint32_t i = 0; i < count; i++) {
        CGDirectDisplayID d = displays[i];
        if (CGDisplaySerialNumber(d) == TNT_EDID_SERIAL ||
            (CGDisplayVendorNumber(d) == TNT_EDID_VENDOR && CGDisplayModelNumber(d) == TNT_EDID_MODEL)) {
            g_tnt_display_bounds = CGDisplayBounds(d);
            return true;
        }
    }
    for (uint32_t i = 0; i < count; i++) {
        CGDirectDisplayID d = displays[i];
        if (CGDisplayIsMain(d)) continue;
        CGRect r = CGDisplayBounds(d);
        if (r.size.height > 0 && fabs((r.size.width / r.size.height) - 1.5) < 0.05) {
            g_tnt_display_bounds = r;
            return true;
        }
    }
    // Screen not up yet: drop pen/touch input instead of clicking on the main display
    g_tnt_display_bounds = CGRectZero;
    return false;
}

static CGPoint clamp_to_displays(CGPoint pt) {
    CGDirectDisplayID displays[16];
    uint32_t count = 0;
    if (CGGetActiveDisplayList(16, displays, &count) != kCGErrorSuccess || count == 0) return pt;
    for (uint32_t i = 0; i < count; i++) {
        CGRect r = CGDisplayBounds(displays[i]);
        if (pt.x >= r.origin.x && pt.x < r.origin.x + r.size.width &&
            pt.y >= r.origin.y && pt.y < r.origin.y + r.size.height) {
            return pt;
        }
    }
    CGPoint best = pt;
    double best_dist = 1e18;
    for (uint32_t i = 0; i < count; i++) {
        CGRect r = CGDisplayBounds(displays[i]);
        double cx = fmin(fmax(pt.x, r.origin.x), r.origin.x + r.size.width - 1.0);
        double cy = fmin(fmax(pt.y, r.origin.y), r.origin.y + r.size.height - 1.0);
        double d = hypot(pt.x - cx, pt.y - cy);
        if (d < best_dist) { best_dist = d; best = CGPointMake(cx, cy); }
    }
    return best;
}

// -------------------- Serial AT Communication (Background Queue Only) --------------------

static int usb_parent_int(io_registry_entry_t svc, CFStringRef key) {
    int v = -1;
    CFTypeRef n = IORegistryEntrySearchCFProperty(svc, kIOServicePlane, key, kCFAllocatorDefault,
                                                  kIORegistryIterateRecursively | kIORegistryIterateParents);
    if (n) {
        if (CFGetTypeID(n) == CFNumberGetTypeID()) CFNumberGetValue(n, kCFNumberIntType, &v);
        CFRelease(n);
    }
    return v;
}

// The /dev name carries each unit's own serial number, so match the port by its USB vendor/product ID.
static bool find_usb_serial_path(int vid, int pid, char *out_path, size_t out_sz) {
    io_iterator_t it = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOSerialBSDClient"), &it) != KERN_SUCCESS) return false;
    bool found = false;
    io_service_t svc;
    while ((svc = IOIteratorNext(it))) {
        if (!found && usb_parent_int(svc, CFSTR("idVendor")) == vid && usb_parent_int(svc, CFSTR("idProduct")) == pid) {
            CFTypeRef path = IORegistryEntryCreateCFProperty(svc, CFSTR("IOCalloutDevice"), kCFAllocatorDefault, 0);
            if (path) {
                found = CFGetTypeID(path) == CFStringGetTypeID() &&
                        CFStringGetCString(path, out_path, (CFIndex)out_sz, kCFStringEncodingUTF8);
                CFRelease(path);
            }
        }
        IOObjectRelease(svc);
    }
    IOObjectRelease(it);
    return found;
}

static bool find_tnt_serial_path(char *out_path, size_t out_sz) {
    return find_usb_serial_path(TNT_VID, TNT_PID, out_path, out_sz);
}

// Returns true only once a complete line containing `expect` arrived (unsolicited lines are skipped).
static bool serial_at_cmd(const char *cmd, const char *expect, char *resp_buf, size_t resp_sz, int wait_ms) {
    char path[128];
    if (!find_tnt_serial_path(path, sizeof(path))) return false;

    int fd = open(path, O_RDWR | O_NOCTTY | O_NONBLOCK);
    if (fd < 0) return false;

    struct termios tty;
    if (tcgetattr(fd, &tty) == 0) {
        tty.c_iflag = 0;
        tty.c_oflag = 0;
        tty.c_lflag = 0;
        tty.c_cflag = CS8 | CREAD | CLOCAL;
        cfsetispeed(&tty, B115200);
        cfsetospeed(&tty, B115200);
        tcsetattr(fd, TCSANOW, &tty);
    }

    // Drain stale bytes
    char drain[256];
    while (read(fd, drain, sizeof(drain)) > 0) {}

    char line[128];
    int n = snprintf(line, sizeof(line), "%s\r\n", cmd);
    if (write(fd, line, (size_t)n) < 0) {
        close(fd);
        return false;
    }

    size_t total = 0;
    if (resp_buf && resp_sz > 0) resp_buf[0] = '\0';
    double deadline = now_sec() + wait_ms / 1000.0;
    while (now_sec() < deadline) {
        fd_set rfds;
        FD_ZERO(&rfds);
        FD_SET(fd, &rfds);
        struct timeval tv = { .tv_sec = 0, .tv_usec = 50000 };
        if (select(fd + 1, &rfds, NULL, NULL, &tv) > 0) {
            char tmp[256];
            ssize_t r = read(fd, tmp, sizeof(tmp) - 1);
            if (r > 0 && resp_buf && total + 1 < resp_sz) {
                size_t copy = (size_t)r;
                if (total + copy >= resp_sz) copy = resp_sz - 1 - total;
                memcpy(resp_buf + total, tmp, copy);
                total += copy;
                resp_buf[total] = '\0';
                char *hit = strstr(resp_buf, expect);
                if (hit && strchr(hit, '\n')) { close(fd); return true; }
            }
        }
    }
    close(fd);
    return false;
}

static void refresh_menu_ui(void);

// -------------------- Built-in CoreAudio Bridge (Replaces eqMac!) --------------------

static AudioDeviceID find_audio_device_by_name(const char *substr, bool need_output, bool need_input) {
    AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
    };
    UInt32 sz = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &addr, 0, NULL, &sz) != noErr || sz == 0) {
        return kAudioObjectUnknown;
    }
    UInt32 count = sz / sizeof(AudioDeviceID);
    AudioDeviceID *devs = calloc(count, sizeof(AudioDeviceID));
    if (!devs) return kAudioObjectUnknown;
    AudioDeviceID found = kAudioObjectUnknown;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &sz, devs) == noErr) {
        for (UInt32 i = 0; i < count; i++) {
            CFStringRef nameRef = NULL;
            UInt32 nsz = sizeof(nameRef);
            AudioObjectPropertyAddress naddr = {
                kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
            };
            if (AudioObjectGetPropertyData(devs[i], &naddr, 0, NULL, &nsz, &nameRef) != noErr || !nameRef) continue;
            char buf[256] = {0};
            CFStringGetCString(nameRef, buf, sizeof(buf), kCFStringEncodingUTF8);
            CFRelease(nameRef);
            if (!strstr(buf, substr)) continue;

            if (need_output) {
                UInt32 osz = 0;
                AudioObjectPropertyAddress oaddr = {
                    kAudioDevicePropertyStreams, kAudioDevicePropertyScopeOutput, kAudioObjectPropertyElementMain
                };
                if (AudioObjectGetPropertyDataSize(devs[i], &oaddr, 0, NULL, &osz) != noErr || osz == 0) continue;
            }
            if (need_input) {
                UInt32 isz = 0;
                AudioObjectPropertyAddress iaddr = {
                    kAudioDevicePropertyStreams, kAudioDevicePropertyScopeInput, kAudioObjectPropertyElementMain
                };
                if (AudioObjectGetPropertyDataSize(devs[i], &iaddr, 0, NULL, &isz) != noErr || isz == 0) continue;
            }
            found = devs[i];
            break;
        }
    }
    free(devs);
    return found;
}

// Built-in speaker of whatever Mac this is (Mac mini, MacBook, iMac...), independent of its localized name.
static AudioDeviceID find_builtin_speaker(void) {
    AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
    };
    AudioDeviceID devs[64];
    UInt32 sz = sizeof(devs);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &sz, devs) != noErr) return kAudioObjectUnknown;
    AudioDeviceID fallback = kAudioObjectUnknown;
    for (UInt32 i = 0; i < sz / sizeof(AudioDeviceID); i++) {
        AudioObjectPropertyAddress a = {
            kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
        };
        UInt32 transport = 0, n = sizeof(transport);
        if (AudioObjectGetPropertyData(devs[i], &a, 0, NULL, &n, &transport) != noErr ||
            transport != kAudioDeviceTransportTypeBuiltIn) continue;
        a.mSelector = kAudioDevicePropertyStreams;
        a.mScope = kAudioDevicePropertyScopeOutput;
        if (AudioObjectGetPropertyDataSize(devs[i], &a, 0, NULL, &n) != noErr || n == 0) continue;
        a.mSelector = kAudioDevicePropertyDeviceUID;
        a.mScope = kAudioObjectPropertyScopeGlobal;
        CFStringRef uid = NULL;
        n = sizeof(uid);
        bool speaker = false;
        if (AudioObjectGetPropertyData(devs[i], &a, 0, NULL, &n, &uid) == noErr && uid) {
            speaker = CFEqual(uid, CFSTR("BuiltInSpeakerDevice"));
            CFRelease(uid);
        }
        if (speaker) return devs[i];
        if (fallback == kAudioObjectUnknown) fallback = devs[i]; // e.g. headphone jack
    }
    return fallback;
}

static AudioDeviceID get_default_output_device(void) {
    AudioDeviceID d = kAudioObjectUnknown;
    UInt32 sz = sizeof(d);
    AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
    };
    AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &sz, &d);
    return d;
}

static AudioDeviceID get_system_output_device(void) {
    AudioDeviceID d = kAudioObjectUnknown;
    UInt32 sz = sizeof(d);
    AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyDefaultSystemOutputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
    };
    AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &sz, &d);
    return d;
}

static void set_system_output_device(AudioDeviceID dev) {
    if (dev == kAudioObjectUnknown) return;
    AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyDefaultSystemOutputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
    };
    AudioObjectSetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, sizeof(dev), &dev);
}

static void set_default_audio_output(AudioDeviceID dev) {
    if (dev == kAudioObjectUnknown) return;
    AudioObjectPropertyAddress a1 = {
        kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
    };
    AudioObjectPropertyAddress a2 = {
        kAudioHardwarePropertyDefaultSystemOutputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
    };
    AudioObjectSetPropertyData(kAudioObjectSystemObject, &a1, 0, NULL, sizeof(dev), &dev);
    AudioObjectSetPropertyData(kAudioObjectSystemObject, &a2, 0, NULL, sizeof(dev), &dev);
}

static float get_device_volume(AudioDeviceID dev, AudioObjectPropertyScope scope) {
    if (dev == kAudioObjectUnknown) return 0.5f;
    Float32 vol = 0.5f;
    UInt32 sz = sizeof(vol);
    AudioObjectPropertyAddress addr = { kAudioDevicePropertyVolumeScalar, scope, kAudioObjectPropertyElementMain };
    if (AudioObjectGetPropertyData(dev, &addr, 0, NULL, &sz, &vol) == noErr) return vol;
    addr.mElement = 1;
    if (AudioObjectGetPropertyData(dev, &addr, 0, NULL, &sz, &vol) == noErr) return vol;
    return 0.5f;
}

static void set_device_volume(AudioDeviceID dev, AudioObjectPropertyScope scope, float vol) {
    if (dev == kAudioObjectUnknown) return;
    if (vol < 0.0f) vol = 0.0f;
    if (vol > 1.0f) vol = 1.0f;
    Float32 v = vol;
    AudioObjectPropertyAddress addr = { kAudioDevicePropertyVolumeScalar, scope, kAudioObjectPropertyElementMain };
    if (AudioObjectHasProperty(dev, &addr)) {
        AudioObjectSetPropertyData(dev, &addr, 0, NULL, sizeof(v), &v);
    } else {
        for (UInt32 ch = 1; ch <= 2; ch++) {
            addr.mElement = ch;
            if (AudioObjectHasProperty(dev, &addr)) {
                AudioObjectSetPropertyData(dev, &addr, 0, NULL, sizeof(v), &v);
            }
        }
    }
}

static void set_device_mute(AudioDeviceID dev, AudioObjectPropertyScope scope, bool muted) {
    if (dev == kAudioObjectUnknown) return;
    UInt32 m = muted ? 1 : 0;
    AudioObjectPropertyAddress addr = { kAudioDevicePropertyMute, scope, kAudioObjectPropertyElementMain };
    if (AudioObjectHasProperty(dev, &addr)) {
        AudioObjectSetPropertyData(dev, &addr, 0, NULL, sizeof(m), &m);
    }
}

static OSStatus bh_input_io_proc(AudioDeviceID dev, const AudioTimeStamp *now,
                                 const AudioBufferList *inData, const AudioTimeStamp *inTime,
                                 AudioBufferList *outData, const AudioTimeStamp *outTime,
                                 void *clientData) {
    (void)dev; (void)now; (void)inTime; (void)outData; (void)outTime; (void)clientData;
    if (!inData || inData->mNumberBuffers == 0) return noErr;

    uint32_t w = atomic_load_explicit(&g_rb_write, memory_order_relaxed);
    uint32_t r = atomic_load_explicit(&g_rb_read, memory_order_acquire);

    if (inData->mNumberBuffers == 1 && inData->mBuffers[0].mNumberChannels >= 2) {
        const float *src = (const float *)inData->mBuffers[0].mData;
        UInt32 ch = inData->mBuffers[0].mNumberChannels;
        UInt32 frames = inData->mBuffers[0].mDataByteSize / (sizeof(float) * ch);
        for (UInt32 i = 0; i < frames; i++) {
            if ((uint32_t)(w - r) >= AUDIO_RING_FRAMES - 1) break;
            uint32_t idx = (w & AUDIO_RING_MASK) * 2;
            g_audio_ring[idx]     = src[i * ch];
            g_audio_ring[idx + 1] = src[i * ch + 1];
            w++;
        }
    } else if (inData->mNumberBuffers >= 2) {
        const float *srcL = (const float *)inData->mBuffers[0].mData;
        const float *srcR = (const float *)inData->mBuffers[1].mData;
        UInt32 frames = inData->mBuffers[0].mDataByteSize / sizeof(float);
        for (UInt32 i = 0; i < frames; i++) {
            if ((uint32_t)(w - r) >= AUDIO_RING_FRAMES - 1) break;
            uint32_t idx = (w & AUDIO_RING_MASK) * 2;
            g_audio_ring[idx]     = srcL[i];
            g_audio_ring[idx + 1] = srcR[i];
            w++;
        }
    }
    atomic_store_explicit(&g_rb_write, w, memory_order_release);
    return noErr;
}

static OSStatus tnt_output_io_proc(AudioDeviceID dev, const AudioTimeStamp *now,
                                   const AudioBufferList *inData, const AudioTimeStamp *inTime,
                                   AudioBufferList *outData, const AudioTimeStamp *outTime,
                                   void *clientData) {
    (void)dev; (void)now; (void)inData; (void)inTime; (void)outTime; (void)clientData;
    if (!outData || outData->mNumberBuffers == 0) return noErr;

    uint32_t w = atomic_load_explicit(&g_rb_write, memory_order_acquire);
    uint32_t r = atomic_load_explicit(&g_rb_read, memory_order_relaxed);
    uint32_t avail = (uint32_t)(w - r);

    // Gentle drift guard: if ring builds up > 3072 frames (~64ms), snap back to ~1024 frames (~21ms)
    if (avail > 3072) {
        r = w - 1024;
        avail = 1024;
    }

    if (outData->mNumberBuffers == 1 && outData->mBuffers[0].mNumberChannels >= 2) {
        float *dst = (float *)outData->mBuffers[0].mData;
        UInt32 ch = outData->mBuffers[0].mNumberChannels;
        UInt32 frames = outData->mBuffers[0].mDataByteSize / (sizeof(float) * ch);
        for (UInt32 i = 0; i < frames; i++) {
            if (avail > 0) {
                uint32_t idx = (r & AUDIO_RING_MASK) * 2;
                dst[i * ch]     = g_audio_ring[idx];
                dst[i * ch + 1] = g_audio_ring[idx + 1];
                r++;
                avail--;
            } else {
                dst[i * ch] = 0.0f;
                dst[i * ch + 1] = 0.0f;
            }
            for (UInt32 c = 2; c < ch; c++) dst[i * ch + c] = 0.0f;
        }
    } else if (outData->mNumberBuffers >= 2) {
        float *dstL = (float *)outData->mBuffers[0].mData;
        float *dstR = (float *)outData->mBuffers[1].mData;
        UInt32 frames = outData->mBuffers[0].mDataByteSize / sizeof(float);
        for (UInt32 i = 0; i < frames; i++) {
            if (avail > 0) {
                uint32_t idx = (r & AUDIO_RING_MASK) * 2;
                dstL[i] = g_audio_ring[idx];
                dstR[i] = g_audio_ring[idx + 1];
                r++;
                avail--;
            } else {
                dstL[i] = 0.0f;
                dstR[i] = 0.0f;
            }
        }
    }
    atomic_store_explicit(&g_rb_read, r, memory_order_release);
    if (g_cfg.debug) {
        const float *d = (const float *)outData->mBuffers[0].mData;
        UInt32 cnt = outData->mBuffers[0].mDataByteSize / sizeof(float);
        float pk = 0;
        for (UInt32 i = 0; i < cnt; i++) pk = fmaxf(pk, fabsf(d[i]));
        uint32_t v = (uint32_t)(fminf(pk, 4.0f) * 1e6f);
        if (v > atomic_load_explicit(&g_bridge_peak_ppm, memory_order_relaxed))
            atomic_store_explicit(&g_bridge_peak_ppm, v, memory_order_relaxed);
    }
    return noErr;
}

static void stop_tnt_audio_bridge(bool switch_back_to_mac) {
    if (g_audio_bridge_active) {
        if (g_bh_dev_id != kAudioObjectUnknown && g_bh_proc_id) {
            AudioDeviceStop(g_bh_dev_id, g_bh_proc_id);
            AudioDeviceDestroyIOProcID(g_bh_dev_id, g_bh_proc_id);
            g_bh_proc_id = NULL;
        }
        if (g_tnt_audio_id != kAudioObjectUnknown && g_tnt_proc_id) {
            AudioDeviceStop(g_tnt_audio_id, g_tnt_proc_id);
            AudioDeviceDestroyIOProcID(g_tnt_audio_id, g_tnt_proc_id);
            g_tnt_proc_id = NULL;
        }
        g_audio_bridge_active = false;
        [[NSUserDefaults standardUserDefaults] setBool:NO forKey:@"bridge_was_active"];
        fprintf(stderr, "[tnt] Audio bridge stopped\n");
        fflush(stderr);
    }
    // Alert sounds must not stay routed into BlackHole once nothing is reading it
    AudioDeviceID bhDev = find_audio_device_by_name("BlackHole 2ch", true, true);
    AudioDeviceID defOut = get_default_output_device();
    if (bhDev != kAudioObjectUnknown && defOut != bhDev && get_system_output_device() == bhDev) {
        set_system_output_device(defOut);
    }
    if (switch_back_to_mac) {
        AudioDeviceID macSpk = find_builtin_speaker();
        if (macSpk != kAudioObjectUnknown) {
            set_default_audio_output(macSpk);
            set_device_mute(macSpk, kAudioDevicePropertyScopeOutput, false);
            g_audio_vol_ui = get_device_volume(macSpk, kAudioDevicePropertyScopeOutput);
        }
    }
    dispatch_async(dispatch_get_main_queue(), ^{ refresh_menu_ui(); });
}

static bool start_tnt_audio_bridge(void) {
    stop_tnt_audio_bridge(false);

    AudioDeviceID bh = find_audio_device_by_name("BlackHole 2ch", true, true);
    AudioDeviceID tnt = find_audio_device_by_name("Smartisan TNT go", true, false);
    if (bh == kAudioObjectUnknown || tnt == kAudioObjectUnknown) {
        fprintf(stderr, "[tnt] Audio bridge unavailable (bh=%u, tnt=%u)\n", bh, tnt);
        fflush(stderr);
        return false;
    }

    // Match 48kHz sample rate on BlackHole 2ch to TNT Go USB Audio
    Float64 sr = 48000.0;
    AudioObjectPropertyAddress srAddr = {
        kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
    };
    AudioObjectSetPropertyData(bh, &srAddr, 0, NULL, sizeof(sr), &sr);

    // BlackHole shares ONE volume between its input and output side: never raise "input" to 1.0 here,
    // that would jump the speaker to 100%.
    set_device_mute(bh, kAudioDevicePropertyScopeOutput, false);
    set_device_mute(tnt, kAudioDevicePropertyScopeOutput, false);

    // Sync BlackHole starting volume with the current output volume (safe, avoids sudden blast)
    AudioDeviceID curOut = get_default_output_device();
    if (curOut != kAudioObjectUnknown && curOut != bh) {
        float curVol = get_device_volume(curOut, kAudioDevicePropertyScopeOutput);
        if (curVol > 0.01f && curVol <= 1.0f) {
            set_device_volume(bh, kAudioDevicePropertyScopeOutput, curVol);
        }
    }
    g_audio_vol_ui = get_device_volume(bh, kAudioDevicePropertyScopeOutput);

    atomic_store(&g_rb_write, 0);
    atomic_store(&g_rb_read, 0);
    memset(g_audio_ring, 0, sizeof(g_audio_ring));

    OSStatus s1 = AudioDeviceCreateIOProcID(bh, bh_input_io_proc, NULL, &g_bh_proc_id);
    OSStatus s2 = AudioDeviceCreateIOProcID(tnt, tnt_output_io_proc, NULL, &g_tnt_proc_id);
    if (s1 != noErr || s2 != noErr) {
        fprintf(stderr, "[tnt] AudioDeviceCreateIOProcID failed: s1=%d s2=%d\n", (int)s1, (int)s2);
        fflush(stderr);
        if (g_bh_proc_id) { AudioDeviceDestroyIOProcID(bh, g_bh_proc_id); g_bh_proc_id = NULL; }
        if (g_tnt_proc_id) { AudioDeviceDestroyIOProcID(tnt, g_tnt_proc_id); g_tnt_proc_id = NULL; }
        return false;
    }

    s1 = AudioDeviceStart(bh, g_bh_proc_id);
    s2 = AudioDeviceStart(tnt, g_tnt_proc_id);
    if (s1 != noErr || s2 != noErr) {
        fprintf(stderr, "[tnt] AudioDeviceStart failed: s1=%d s2=%d\n", (int)s1, (int)s2);
        fflush(stderr);
        AudioDeviceStop(bh, g_bh_proc_id); AudioDeviceDestroyIOProcID(bh, g_bh_proc_id); g_bh_proc_id = NULL;
        AudioDeviceStop(tnt, g_tnt_proc_id); AudioDeviceDestroyIOProcID(tnt, g_tnt_proc_id); g_tnt_proc_id = NULL;
        return false;
    }

    g_bh_dev_id = bh;
    g_tnt_audio_id = tnt;
    g_audio_bridge_active = true;
    [[NSUserDefaults standardUserDefaults] setBool:YES forKey:@"bridge_was_active"];
    set_default_audio_output(bh);
    fprintf(stderr, "[tnt] Audio bridge active: BlackHole 2ch (%u) -> Smartisan TNT go (%u) @ 48kHz\n", bh, tnt);
    fflush(stderr);
    dispatch_async(dispatch_get_main_queue(), ^{ refresh_menu_ui(); });
    return true;
}

// Reading BlackHole counts as audio input: without the Microphone grant coreaudiod feeds the bridge silence.
static void request_tnt_audio_bridge(bool user_initiated) {
    AVAuthorizationStatus st = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
    if (st == AVAuthorizationStatusAuthorized) {
        start_tnt_audio_bridge();
        return;
    }
    static bool asking = false;
    if (st == AVAuthorizationStatusNotDetermined) {
        if (asking) return;
        asking = true;
        [NSApp activateIgnoringOtherApps:YES];
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL granted) {
            dispatch_async(dispatch_get_main_queue(), ^{
                asking = false;
                fprintf(stderr, "[tnt] Microphone (audio bridge) permission granted=%d\n", granted ? 1 : 0);
                fflush(stderr);
                if (granted) start_tnt_audio_bridge();
            });
        }];
        return;
    }
    if (user_initiated) {
        fprintf(stderr, "[tnt] Audio bridge blocked: Microphone permission denied\n");
        fflush(stderr);
        [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:
            @"x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"]];
    }
}

static void sync_audio_bridge_state(void) {
    AudioDeviceID defOut = get_default_output_device();
    if (g_audio_bridge_active && defOut != g_bh_dev_id) {
        // User manually switched output elsewhere (e.g. AirPods): release bridge cleanly
        stop_tnt_audio_bridge(false);
    }
    // Driver restarted while bridging: output still points at BlackHole but nobody forwards it
    static int resume_tries = 0;
    if (!g_audio_bridge_active && [[NSUserDefaults standardUserDefaults] boolForKey:@"bridge_was_active"]) {
        bool on_bh = (defOut == find_audio_device_by_name("BlackHole 2ch", true, true));
        if (on_bh && find_audio_device_by_name("Smartisan TNT go", true, false) != kAudioObjectUnknown) {
            request_tnt_audio_bridge(false);
            return;
        }
        if (!on_bh || ++resume_tries >= 5) {
            [[NSUserDefaults standardUserDefaults] setBool:NO forKey:@"bridge_was_active"];
            if (on_bh) stop_tnt_audio_bridge(true);
        }
    }
    if (g_cfg.debug && g_audio_bridge_active) {
        fprintf(stderr, "[dbg] bridge peak=%.4f vol=%.2f\n", atomic_exchange(&g_bridge_peak_ppm, 0) / 1e6,
                get_device_volume(g_bh_dev_id, kAudioDevicePropertyScopeOutput));
        fflush(stderr);
    }
    // TNT Go picked directly in the system Sound list has no volume control: put the bridge in front of it
    if (!g_audio_bridge_active && defOut != kAudioObjectUnknown &&
        defOut == find_audio_device_by_name("Smartisan TNT go", true, false)) {
        request_tnt_audio_bridge(false);
        return;
    }
    if (defOut != kAudioObjectUnknown) {
        g_audio_vol_ui = get_device_volume(defOut, kAudioDevicePropertyScopeOutput);
    }
}

static _Atomic int g_bkl_target = 1000;
static _Atomic bool g_bkl_pending = false;

// Coalesced: while a slider is dragged only the newest value is sent, so the serial port never backs up.
static void set_hw_backlight_ui(double ui) {
    int mcu = bkl_ui_to_mcu(ui);
    g_hw_bkl = mcu;
    atomic_store(&g_bkl_target, mcu);
    if (atomic_exchange(&g_bkl_pending, true)) return;
    dispatch_async(g_serial_q, ^{
        atomic_store(&g_bkl_pending, false);
        int val = atomic_load(&g_bkl_target);
        char cmd[32], resp[256];
        snprintf(cmd, sizeof(cmd), "AT+BKL=%d", val);
        bool ok = serial_at_cmd(cmd, "+BKL=", resp, sizeof(resp), 250) ||
                  serial_at_cmd(cmd, "+BKL=", resp, sizeof(resp), 400);
        if (!ok) {
            fprintf(stderr, "[tnt] Backlight %s: no confirmation from panel\n", cmd);
            fflush(stderr);
        }
        else [[NSUserDefaults standardUserDefaults] setInteger:val forKey:@"last_backlight"];
        dispatch_async(dispatch_get_main_queue(), ^{ refresh_menu_ui(); });
    });
}

// The panel forgets its backlight level when unplugged
static void restore_backlight_after_connect(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        NSInteger v = [[NSUserDefaults standardUserDefaults] integerForKey:@"last_backlight"];
        if (v >= 9 && v <= 2000 && (g_tp_dev || g_pen_dev)) set_hw_backlight_ui(bkl_mcu_to_ui((int)v));
    });
}

static bool camera_present(void) {
    CFMutableDictionaryRef m = IOServiceMatching("IOUSBHostDevice");
    if (!m) return false;
    int vid = 0x0bda, pid = 0x0567;
    CFNumberRef v = CFNumberCreate(NULL, kCFNumberIntType, &vid), q = CFNumberCreate(NULL, kCFNumberIntType, &pid);
    CFDictionarySetValue(m, CFSTR("idVendor"), v);
    CFDictionarySetValue(m, CFSTR("idProduct"), q);
    CFRelease(v); CFRelease(q);
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, m);
    if (!svc) return false;
    IOObjectRelease(svc);
    return true;
}

static void set_hw_camera_async(bool enable) {
    dispatch_async(g_serial_q, ^{
        char resp[128];
        serial_at_cmd(enable ? "AT+CAMON" : "AT+CAMOFF", enable ? "+CAMON" : "+CAMOFF", resp, sizeof(resp), 600);
    });
}

static void poll_hw_status_async(void) {
    dispatch_async(g_serial_q, ^{
        char resp[256];
        bool ok_bat = false;
        if (serial_at_cmd("AT+BAT", "+BAT=", resp, sizeof(resp), 300)) {
            char *p = strstr(resp, "+BAT=");
            int mv = 0, pct = -1, st = 0, ma = 0, temp10 = 0, chg = 0;
            if (p && sscanf(p + 5, "%d,%d,%d,%d,%d,%d", &mv, &pct, &st, &ma, &temp10, &chg) >= 5) {
                g_hw_bat_mv = mv;
                g_hw_bat_pct = pct;
                g_hw_bat_ma = ma;
                g_hw_bat_temp = temp10 / 10.0;
                ok_bat = true;
            }
        }
        if (!ok_bat && !g_tp_dev && !g_pen_dev) {
            g_hw_bat_pct = -1;
        }
        if (serial_at_cmd("AT+BKL?", "+BKL=", resp, sizeof(resp), 250)) {
            char *p = strstr(resp, "+BKL=");
            int b = -1;
            if (p && sscanf(p + 5, "%d", &b) == 1 && b >= 0) g_hw_bkl = b;
        }
        if (serial_at_cmd("AT+LIGHT", "+LIGHT=", resp, sizeof(resp), 200)) {
            char *p = strstr(resp, "+LIGHT=");
            int lx = -1;
            if (p && sscanf(p + 7, "%d", &lx) == 1) g_hw_lux = lx;
        }
        dispatch_async(dispatch_get_main_queue(), ^{ refresh_menu_ui(); });
    });
}

// -------------------- Event Synthesis Helpers --------------------

static int compute_tp_click_count(CGPoint cur, double t) {
    double dt = t - g_tp_last_click_time;
    double dist = hypot(cur.x - g_tp_last_click_pos.x, cur.y - g_tp_last_click_pos.y);
    if (dt < 0.48 && dist < 16.0) {
        g_tp_click_count = (g_tp_click_count >= 3) ? 1 : (g_tp_click_count + 1);
    } else {
        g_tp_click_count = 1;
    }
    g_tp_last_click_time = t;
    g_tp_last_click_pos = cur;
    return g_tp_click_count;
}

static void post_mouse_move(double dx, double dy) {
    g_rem_dx += dx;
    g_rem_dy += dy;
    int ix = (int)trunc(g_rem_dx);
    int iy = (int)trunc(g_rem_dy);
    if (ix == 0 && iy == 0) return;
    g_rem_dx -= ix;
    g_rem_dy -= iy;

    CGPoint cur = current_cursor_pos();
    CGPoint next = clamp_to_displays(CGPointMake(cur.x + ix, cur.y + iy));

    CGEventType type = kCGEventMouseMoved;
    CGMouseButton btn = kCGMouseButtonLeft;
    if (g_left_down || g_3f_dragging) {
        type = kCGEventLeftMouseDragged;
        btn = kCGMouseButtonLeft;
    } else if (g_right_down) {
        type = kCGEventRightMouseDragged;
        btn = kCGMouseButtonRight;
    }

    CGEventRef ev = CGEventCreateMouseEvent(g_ev_src, type, next, btn);
    if (ev) {
        CGEventSetTimestamp(ev, mach_absolute_time());
        CGEventSetIntegerValueField(ev, kCGEventSourceUserData, TNT_EVENT_TAG);
        if (type == kCGEventLeftMouseDragged) {
            CGEventSetIntegerValueField(ev, kCGMouseEventClickState, g_tp_click_count > 0 ? g_tp_click_count : 1);
        } else if (type == kCGEventRightMouseDragged) {
            CGEventSetIntegerValueField(ev, kCGMouseEventClickState, 1);
        }
        CGEventSetIntegerValueField(ev, kCGMouseEventDeltaX, ix);
        CGEventSetIntegerValueField(ev, kCGMouseEventDeltaY, iy);
        CGEventPost(kCGHIDEventTap, ev);
        CFRelease(ev);
    }
}

static void post_mouse_button(CGMouseButton btn, bool down, int click_state) {
    CGPoint cur = current_cursor_pos();
    CGEventType type = (btn == kCGMouseButtonLeft)
        ? (down ? kCGEventLeftMouseDown : kCGEventLeftMouseUp)
        : (down ? kCGEventRightMouseDown : kCGEventRightMouseUp);
    CGEventRef ev = CGEventCreateMouseEvent(g_ev_src, type, cur, btn);
    if (ev) {
        CGEventSetTimestamp(ev, mach_absolute_time());
        CGEventSetIntegerValueField(ev, kCGEventSourceUserData, TNT_EVENT_TAG);
        CGEventSetIntegerValueField(ev, kCGMouseEventClickState, click_state);
        CGEventPost(kCGHIDEventTap, ev);
        CFRelease(ev);
    }
}

static void post_scroll(double dx, double dy) {
    g_rem_sx += dx;
    g_rem_sy += dy;
    int isx = (int)trunc(g_rem_sx);
    int isy = (int)trunc(g_rem_sy);
    if (isx == 0 && isy == 0) return;
    g_rem_sx -= isx;
    g_rem_sy -= isy;

    CGEventRef ev = CGEventCreateScrollWheelEvent(g_ev_src, kCGScrollEventUnitPixel, 2, isy, isx);
    if (ev) {
        CGEventSetTimestamp(ev, mach_absolute_time());
        CGEventSetIntegerValueField(ev, kCGEventSourceUserData, TNT_EVENT_TAG);
        CGEventPost(kCGHIDEventTap, ev);
        CFRelease(ev);
    }
}

static void post_key_combo(CGKeyCode keycode, CGEventFlags flags) {
    // System shortcuts on arrows / F-keys are registered with the fn bit set
    if (keycode >= 123 && keycode <= 126) flags |= kCGEventFlagMaskSecondaryFn | kCGEventFlagMaskNumericPad;
    if (keycode == 103) flags |= kCGEventFlagMaskSecondaryFn;
    CGEventRef down = CGEventCreateKeyboardEvent(g_ev_src, keycode, true);
    CGEventRef up = CGEventCreateKeyboardEvent(g_ev_src, keycode, false);
    if (down && up) {
        CGEventSetFlags(down, flags);
        CGEventSetFlags(up, flags);
        CGEventPost(kCGHIDEventTap, down);
        CGEventPost(kCGHIDEventTap, up);
    }
    if (down) CFRelease(down);
    if (up) CFRelease(up);
}

static void post_abs_pointer(CGEventType type, CGMouseButton btn, CGPoint pt,
                             int click_state, double pressure, double t, bool track_pen) {
    CGEventRef ev = CGEventCreateMouseEvent(g_ev_src, type, pt, btn);
    if (!ev) return;
    CGEventSetTimestamp(ev, mach_absolute_time());
    CGEventSetIntegerValueField(ev, kCGEventSourceUserData, TNT_EVENT_TAG);
    if (track_pen && (type == kCGEventLeftMouseDragged || type == kCGEventRightMouseDragged || type == kCGEventMouseMoved)) {
        CGEventSetIntegerValueField(ev, kCGMouseEventDeltaX, (int64_t)llround(pt.x - g_pen_last_posted_pt.x));
        CGEventSetIntegerValueField(ev, kCGMouseEventDeltaY, (int64_t)llround(pt.y - g_pen_last_posted_pt.y));
    }
    if (click_state > 0) {
        CGEventSetIntegerValueField(ev, kCGMouseEventClickState, click_state);
    }
    if (pressure > 0.0) {
        CGEventSetDoubleValueField(ev, kCGMouseEventPressure, pressure);
    }
    if (track_pen && g_cfg.pen_tablet) {
        CGEventSetIntegerValueField(ev, kCGMouseEventSubtype, kCGEventMouseSubtypeTabletPoint);
        CGEventSetIntegerValueField(ev, kCGTabletEventDeviceID, 1);
        CGEventSetDoubleValueField(ev, kCGTabletEventPointPressure, pressure);
        CGEventSetDoubleValueField(ev, kCGTabletEventTiltX, g_pen_tilt_x);
        CGEventSetDoubleValueField(ev, kCGTabletEventTiltY, g_pen_tilt_y);
    }
    CGEventPost(kCGHIDEventTap, ev);
    CFRelease(ev);
    if (track_pen) {
        g_pen_last_posted_pt = pt;
        g_pen_last_post_time = t;
    }
}

static void post_pen_proximity(bool enter) {
    if (!g_cfg.pen_tablet) return;
    CGEventRef ev = CGEventCreate(g_ev_src);
    if (!ev) return;
    CGEventSetType(ev, kCGEventTabletProximity);
    CGEventSetIntegerValueField(ev, kCGEventSourceUserData, TNT_EVENT_TAG);
    CGEventSetIntegerValueField(ev, kCGTabletProximityEventDeviceID, 1);
    CGEventSetIntegerValueField(ev, kCGTabletProximityEventPointerID, 1);
    CGEventSetIntegerValueField(ev, kCGTabletProximityEventPointerType, g_pen_eraser ? 3 : 1);
    CGEventSetIntegerValueField(ev, kCGTabletProximityEventCapabilityMask, 0x0400 | 0x0080 | 0x0100); // pressure, tilt x/y
    CGEventSetIntegerValueField(ev, kCGTabletProximityEventEnterProximity, enter ? 1 : 0);
    CGEventPost(kCGHIDEventTap, ev);
    CFRelease(ev);
}

static void open_app_launcher(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        for (NSString *p in @[@"/System/Applications/Apps.app", @"/System/Applications/Launchpad.app"]) {
            if (![NSFileManager.defaultManager fileExistsAtPath:p]) continue;
            [NSWorkspace.sharedWorkspace openApplicationAtURL:[NSURL fileURLWithPath:p]
                configuration:[NSWorkspaceOpenConfiguration configuration] completionHandler:nil];
            return;
        }
    });
}

static void run_multi_gesture(MultiGesture g) {
    switch (g) {
        case MF_LEFT:   post_key_combo(124, kCGEventFlagMaskControl); break; // next space
        case MF_RIGHT:  post_key_combo(123, kCGEventFlagMaskControl); break; // previous space
        case MF_UP:     post_key_combo(126, kCGEventFlagMaskControl); break; // Mission Control
        case MF_DOWN:   post_key_combo(125, kCGEventFlagMaskControl); break; // App Expose
        case MF_PINCH:  open_app_launcher(); break;
        case MF_SPREAD: post_key_combo(103, 0); break;                       // show desktop
        default: break;
    }
}

static void stop_momentum(void) {
    if (!g_momentum_on) return;
    g_momentum_on = false;
    if (g_mom_timer) CFRunLoopTimerSetNextFireDate(g_mom_timer, FAR_FUTURE);
}

static void note_scroll_velocity(double dx, double dy, double t) {
    double dt = t - g_scroll_last_t;
    g_scroll_last_t = t;
    if (dt <= 0.0005 || dt > 0.06) { g_scroll_vx = g_scroll_vy = 0; return; }
    g_scroll_vx = g_scroll_vx * 0.7 + (dx / dt) * 0.3;
    g_scroll_vy = g_scroll_vy * 0.7 + (dy / dt) * 0.3;
}

static void maybe_start_momentum(double t) {
    if (!g_cfg.momentum_scroll || t - g_scroll_last_t > 0.09) return;
    if (hypot(g_scroll_vx, g_scroll_vy) < 260.0) return;
    // Lock to the dominant axis so a flick down the page does not drift sideways
    if (fabs(g_scroll_vy) > fabs(g_scroll_vx) * 2.0) g_scroll_vx = 0;
    else if (fabs(g_scroll_vx) > fabs(g_scroll_vy) * 2.0) g_scroll_vy = 0;
    g_momentum_on = true;
    g_momentum_t = t;
    if (g_mom_timer) CFRunLoopTimerSetNextFireDate(g_mom_timer, CFAbsoluteTimeGetCurrent());
}

static void momentum_tick(void) {
    if (!g_momentum_on) return;
    double t = now_sec(), dt = fmin(t - g_momentum_t, 0.05);
    g_momentum_t = t;
    double k = exp(-dt / 0.325);
    g_scroll_vx *= k;
    g_scroll_vy *= k;
    if (hypot(g_scroll_vx, g_scroll_vy) < 25.0) { stop_momentum(); return; }
    post_scroll(g_scroll_vx * dt, g_scroll_vy * dt);
}

static void reset_touch_tracking(void) {
    g_has_last_pos = false;
    g_tracked_id = 255;
    g_rem_dx = g_rem_dy = 0;
    g_rem_sx = g_rem_sy = 0;
    g_3f_dx = g_3f_dy = 0;
    g_3f_triggered = false;
    g_prev_2f_sep = -1.0;
    g_pinch_accum = 0.0;
    memset(g_prev_by_id, 0, sizeof(g_prev_by_id));
}

// 1 = event came from the TNT Go, 0 = from another physical device, -1 = unknown
static int event_from_tnt(CGEventRef ev) {
    typedef CFTypeRef (*copy_fn)(CGEventRef);
    typedef uint64_t (*sender_fn)(CFTypeRef);
    static copy_fn copy_hid = NULL;
    static sender_fn sender_id = NULL;
    static bool looked = false;
    if (!looked) {
        looked = true;
        copy_hid = (copy_fn)dlsym(RTLD_DEFAULT, "CGEventCopyIOHIDEvent");
        sender_id = (sender_fn)dlsym(RTLD_DEFAULT, "IOHIDEventGetSenderID");
    }
    if (!copy_hid || !sender_id) return -1;
    CFTypeRef h = copy_hid(ev);
    if (!h) return -1;
    uint64_t sid = sender_id(h);
    CFRelease(h);
    if (!sid) return -1;

    static uint64_t cached_id = 0;
    static int cached = -1;
    if (sid == cached_id) return cached;
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(sid));
    if (!svc) return -1;
    int res = -1, vid = 0, pid = 0;
    CFTypeRef v = IORegistryEntrySearchCFProperty(svc, kIOServicePlane, CFSTR(kIOHIDVendorIDKey), NULL,
                                                 kIORegistryIterateRecursively | kIORegistryIterateParents);
    CFTypeRef q = IORegistryEntrySearchCFProperty(svc, kIOServicePlane, CFSTR(kIOHIDProductIDKey), NULL,
                                                 kIORegistryIterateRecursively | kIORegistryIterateParents);
    if (v && q && CFGetTypeID(v) == CFNumberGetTypeID() && CFGetTypeID(q) == CFNumberGetTypeID()) {
        CFNumberGetValue(v, kCFNumberIntType, &vid);
        CFNumberGetValue(q, kCFNumberIntType, &pid);
        res = (vid == TNT_VID && pid == TNT_PID) ? 1 : 0;
        cached_id = sid;
        cached = res;
    }
    if (v) CFRelease(v);
    if (q) CFRelease(q);
    IOObjectRelease(svc);
    return res;
}

static CGEventRef suppress_native_cb(CGEventTapProxy proxy, CGEventType type,
                                     CGEventRef ev, void *refcon) {
    (void)proxy; (void)refcon;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        if (g_event_tap) CGEventTapEnable(g_event_tap, true);
        return ev;
    }
    int64_t tag = CGEventGetIntegerValueField(ev, kCGEventSourceUserData);
    if (tag == TNT_EVENT_TAG) return ev;

    if (type == kCGEventOtherMouseDown || type == kCGEventOtherMouseUp || type == kCGEventOtherMouseDragged) {
        int64_t b = CGEventGetIntegerValueField(ev, kCGMouseEventButtonNumber);
        return (b >= PHANTOM_BTN_FIRST) ? NULL : ev;
    }

    if (type == kCGEventLeftMouseDown || type == kCGEventLeftMouseUp ||
        type == kCGEventRightMouseDown || type == kCGEventRightMouseUp) {
        stop_momentum();
        if (!g_tp_dev || CGEventGetIntegerValueField(ev, kCGEventSourceUnixProcessID) != 0) return ev;
        // Drop only macOS's own copy of the TNT touchpad click. A mouse must keep working while a hand
        // rests on the touchpad; the time window is just a fallback when the sender is unknown.
        int from = event_from_tnt(ev);
        double since_tp = now_sec() - g_last_tp_report_time;
        bool drop = (from == 1) || (from < 0 && since_tp >= 0.0 && since_tp < 0.20);
        if (g_cfg.debug) {
            fprintf(stderr, "[dbg] native click type=%d fromTNT=%d sinceTP=%.3f -> %s\n", type, from, since_tp, drop ? "drop" : "pass");
            fflush(stderr);
        }
        if (drop) return NULL;
    }
    return ev;
}

// Debug only: what the session actually receives after the suppressor
static CGEventRef debug_listen_cb(CGEventTapProxy proxy, CGEventType type, CGEventRef ev, void *refcon) {
    (void)proxy; (void)refcon;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) return ev;
    CGPoint pt = CGEventGetLocation(ev);
    fprintf(stderr, "[dbg] %.3f seen type=%d at %.0f,%.0f ours=%d pid=%lld click=%lld sinceTP=%.3f\n", now_sec(), type, pt.x, pt.y,
            CGEventGetIntegerValueField(ev, kCGEventSourceUserData) == TNT_EVENT_TAG,
            CGEventGetIntegerValueField(ev, kCGEventSourceUnixProcessID),
            CGEventGetIntegerValueField(ev, kCGMouseEventClickState), now_sec() - g_last_tp_report_time);
    fflush(stderr);
    return ev;
}

// -------------------- Watchdog Timer (Pen Lift + 3F Drag Release + Touchscreen Long-Press) --------------------

static void release_ts_if_down(double t) {
    if (g_ts_left_down) {
        g_ts_left_down = false;
        post_abs_pointer(kCGEventLeftMouseUp, kCGMouseButtonLeft, g_ts_last_pt, g_ts_click_state, 0.0, t, false);
    }
    g_ts_pending = false;
    g_ts_prev_nf = 0;
    g_ts_prev_sep = -1.0;
    g_ts_pinch_accum = 0.0;
    g_ts_longpress_fired = false;
}

// The keyboard interface's Report 4 declares status bits as Button usages 504..511. macOS folds them
// into its 32-bit button mask (bits 23..30), so a set status bit looks like a mouse button held down
// forever, and while any button is held no window gets a fresh mouse-down: every slider is dead.
static void release_phantom_buttons(double t) {
    static double next_check = 0;
    if (!g_tp_dev || t < next_check) return;
    next_check = t + 0.1;
    for (int b = PHANTOM_BTN_FIRST; b <= PHANTOM_BTN_LAST; b++) {
        if (!CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, (CGMouseButton)b)) continue;
        CGEventRef ev = CGEventCreateMouseEvent(g_ev_src, kCGEventOtherMouseUp, current_cursor_pos(), (CGMouseButton)b);
        if (!ev) continue;
        CGEventSetIntegerValueField(ev, kCGEventSourceUserData, TNT_EVENT_TAG);
        CGEventSetIntegerValueField(ev, kCGMouseEventButtonNumber, b);
        CGEventPost(kCGHIDEventTap, ev);
        CFRelease(ev);
        next_check = t + 0.5;
        static int logged = 0;
        if (logged < 20) {
            logged++;
            fprintf(stderr, "[tnt] Released phantom mouse button %d\n", b);
            fflush(stderr);
        }
    }
}

static void driver_watchdog_tick(void) {
    double t = now_sec();
    release_phantom_buttons(t);

    // 1. Pen abrupt-leave watchdog (80ms)
    if ((g_pen_tip_down || g_pen_right_down) && (t - g_pen_last_pkt_time) > 0.08) {
        if (g_pen_tip_down) {
            g_pen_tip_down = false;
            post_abs_pointer(kCGEventLeftMouseUp, kCGMouseButtonLeft, g_pen_last_pt, g_pen_click_state, 0.0, t, true);
            g_pen_last_was_tap = (g_pen_stroke_max_dist < 4.0);
            g_pen_last_tap_time = t;
            g_pen_last_tap_pos = g_pen_down_pos;
        }
        if (g_pen_right_down) {
            g_pen_right_down = false;
            post_abs_pointer(kCGEventRightMouseUp, kCGMouseButtonRight, g_pen_last_pt, 1, 0.0, t, true);
        }
        g_pen_in_range = false;
        g_pen_has_last_pt = false;
    }

    // 2. Three-finger drag delayed release (120ms for seamless finger repositioning)
    if (g_3f_dragging && g_3f_drag_release_at > 0 && t >= g_3f_drag_release_at) {
        g_3f_dragging = false;
        g_3f_drag_release_at = 0;
        post_mouse_button(kCGMouseButtonLeft, false, 1);
    }

    // 3. Finger touchscreen: lost-lift watchdog, and long-press = right click (no left click is sent first)
    if (g_ts_left_down && (t - g_ts_last_pkt_time) > 0.12) release_ts_if_down(t);
    if (g_ts_pending && (t - g_ts_down_time) >= 0.50) {
        g_ts_pending = false;
        if ((t - g_ts_last_pkt_time) > 0.12) {
            release_ts_if_down(t);
        } else {
            g_ts_longpress_fired = true;
            post_abs_pointer(kCGEventRightMouseDown, kCGMouseButtonRight, g_ts_down_pt, 1, 0.0, t, false);
            usleep(8000);
            post_abs_pointer(kCGEventRightMouseUp, kCGMouseButtonRight, g_ts_down_pt, 1, 0.0, t, false);
        }
    }

    // 4. Brightness key held down: keep stepping
    if (g_bkl_key_dir != 0 && t >= g_bkl_key_next) {
        g_bkl_key_next = t + 0.08;
        set_hw_backlight_ui(bkl_mcu_to_ui(g_hw_bkl) + 3.0 * g_bkl_key_dir);
    }
}

// -------------------- Touchpad & Keyboard Processing (UP=1, U=6) --------------------

static void process_tp_frame(const FrameBuilder *fb) {
    double t = now_sec();

    Contact active[MAX_CONTACTS];
    int nf = 0;
    for (int i = 0; i < fb->count && nf < MAX_CONTACTS; i++) {
        if (fb->contacts[i].active && fb->contacts[i].confidence) {
            active[nf++] = fb->contacts[i];
        }
    }

    if (nf > 0) stop_momentum();

    // Physical button press/release (never blocked by typing palm rejection)
    if (fb->button && !g_phys_btn_down) {
        g_phys_btn_down = true;
        g_had_phys_btn_in_touch = true;
        g_touch_moved = true;
        g_typing_suppressed_touch = false;
        if (g_3f_dragging) {
            g_3f_dragging = false;
            g_3f_drag_release_at = 0;
            post_mouse_button(kCGMouseButtonLeft, false, 1);
        }
        bool is_right_click = false;
        if (nf == 2) {
            double sep = hypot(active[0].x - active[1].x, active[0].y - active[1].y);
            double dy_sep = fabs((double)(active[0].y - active[1].y));
            if (sep < 950.0 && dy_sep < 520.0) is_right_click = true;
        }
        if (is_right_click) {
            g_right_down = true;
            post_mouse_button(kCGMouseButtonRight, true, 1);
        } else {
            int cc = compute_tp_click_count(current_cursor_pos(), t);
            g_left_down = true;
            post_mouse_button(kCGMouseButtonLeft, true, cc);
        }
    } else if (!fb->button && g_phys_btn_down) {
        g_phys_btn_down = false;
        if (g_left_down) {
            g_left_down = false;
            post_mouse_button(kCGMouseButtonLeft, false, g_tp_click_count > 0 ? g_tp_click_count : 1);
        }
        if (g_right_down) {
            g_right_down = false;
            post_mouse_button(kCGMouseButtonRight, false, 1);
        }
    }

    if (nf == 0) {
        if (g_3f_dragging && g_3f_drag_release_at == 0) {
            g_3f_drag_release_at = t + 0.12;
        }
        if (g_prev_fingers > 0 && g_cfg.tap_to_click && !g_touch_moved &&
            !g_phys_btn_down && !g_had_phys_btn_in_touch && !g_typing_suppressed_touch && !g_3f_dragging) {
            double dur = t - g_touch_start_time;
            if (g_max_fingers_in_touch == 1 && dur < 0.22) {
                int cc = compute_tp_click_count(current_cursor_pos(), t);
                post_mouse_button(kCGMouseButtonLeft, true, cc);
                usleep(10000);
                post_mouse_button(kCGMouseButtonLeft, false, cc);
            } else if (g_max_fingers_in_touch == 2 && dur < 0.26) {
                post_mouse_button(kCGMouseButtonRight, true, 1);
                usleep(10000);
                post_mouse_button(kCGMouseButtonRight, false, 1);
            }
        }
        if (g_max_fingers_in_touch == 2 && !g_phys_btn_down && !g_had_phys_btn_in_touch) maybe_start_momentum(t);
        g_prev_fingers = 0;
        g_max_fingers_in_touch = 0;
        g_touch_moved = false;
        g_had_phys_btn_in_touch = false;
        g_typing_suppressed_touch = false;
        mf_reset(&g_mf);
        reset_touch_tracking();
        return;
    }

    // Typing palm rejection: ignore brand-new touches within 280ms of non-modifier typing
    if (g_prev_fingers == 0) {
        g_touch_start_time = t;
        g_max_fingers_in_touch = nf;
        g_touch_moved = false;
        g_had_phys_btn_in_touch = fb->button;
        g_typing_suppressed_touch = (g_cfg.palm_reject_typing && !fb->button && (t - g_last_typing_time) < 0.28);
        double sx = 0, sy = 0;
        for (int i = 0; i < nf; i++) { sx += active[i].x; sy += active[i].y; }
        g_touch_start_x = sx / nf;
        g_touch_start_y = sy / nf;
    } else {
        if (nf > g_max_fingers_in_touch) g_max_fingers_in_touch = nf;
    }

    // A deliberate stroke after typing stopped wakes the pad without having to lift the finger first
    if (g_typing_suppressed_touch && (t - g_last_typing_time) > 0.28) {
        double ax = 0, ay = 0;
        for (int i = 0; i < nf; i++) { ax += active[i].x; ay += active[i].y; }
        if (hypot(ax / nf - g_touch_start_x, ay / nf - g_touch_start_y) > 130.0) {
            g_typing_suppressed_touch = false;
            g_touch_moved = true;
            g_has_last_pos = false;
        }
    }
    if (g_typing_suppressed_touch && !g_phys_btn_down) {
        g_prev_fingers = nf;
        return;
    }

    // While physical button held down: drag with fastest moving finger (1-finger & thumb+index drag!)
    if (g_left_down || g_right_down) {
        double best_dist = 0.0, best_dx = 0.0, best_dy = 0.0;
        for (int i = 0; i < nf; i++) {
            uint8_t id = active[i].id & 0x0F;
            if (g_prev_by_id[id].valid) {
                double dx = active[i].x - g_prev_by_id[id].x;
                double dy = active[i].y - g_prev_by_id[id].y;
                double d = hypot(dx, dy);
                if (d < 600.0 && d > best_dist) { best_dist = d; best_dx = dx; best_dy = dy; }
            }
        }
        PrevContact next_by_id[16];
        memset(next_by_id, 0, sizeof(next_by_id));
        for (int i = 0; i < nf; i++) {
            uint8_t id = active[i].id & 0x0F;
            next_by_id[id].valid = true;
            next_by_id[id].x = active[i].x;
            next_by_id[id].y = active[i].y;
        }
        memcpy(g_prev_by_id, next_by_id, sizeof(g_prev_by_id));

        if (best_dist >= 1.0) {
            double gain = 0.58 + fmin(1.65, pow(best_dist / 14.0, 1.25) * 0.52);
            double scale = gain * g_cfg.pointer_speed;
            post_mouse_move(best_dx * scale, best_dy * scale);
        }
        g_prev_fingers = nf;
        g_has_last_pos = false;
        return;
    }

    // Keep per-ID table fresh
    {
        PrevContact next_by_id[16];
        memset(next_by_id, 0, sizeof(next_by_id));
        for (int i = 0; i < nf; i++) {
            uint8_t id = active[i].id & 0x0F;
            next_by_id[id].valid = true;
            next_by_id[id].x = active[i].x;
            next_by_id[id].y = active[i].y;
        }
        memcpy(g_prev_by_id, next_by_id, sizeof(g_prev_by_id));
    }

    // Once a fourth finger lands the whole touch belongs to four-finger gestures: fingers leaving one
    // by one must not turn into a three-finger swipe, a scroll or a pointer jump.
    if (g_cfg.four_finger_gestures && (nf >= 4 || g_mf.seen)) {
        if (g_3f_dragging) {
            g_3f_dragging = false;
            g_3f_drag_release_at = 0;
            post_mouse_button(kCGMouseButtonLeft, false, 1);
        }
        g_touch_moved = true;
        g_has_last_pos = false;
        g_prev_fingers = nf;
        if (nf >= 4) {
            double xs[MAX_CONTACTS], ys[MAX_CONTACTS];
            for (int i = 0; i < nf; i++) { xs[i] = active[i].x; ys[i] = active[i].y; }
            // g_3f_triggered: the first three fingers already fired this swipe
            if (g_3f_triggered) { g_mf.seen = true; g_mf.fired = true; }
            run_multi_gesture(mf_feed(&g_mf, nf, xs, ys));
        }
        return;
    }

    if (g_prev_fingers >= 2 && nf == 1 && !g_left_down) {
        g_multi_release_until = t + 0.14;
        g_has_last_pos = false;
    }

    if (g_prev_fingers == 3 && nf == 2) g_2f_block_until = t + 0.14; // fingers leaving after a 3-finger swipe

    if (nf != g_prev_fingers) {
        g_has_last_pos = false;
        g_3f_dx = g_3f_dy = 0;
        g_3f_triggered = false;
        g_prev_2f_sep = -1.0;
        g_pinch_accum = 0.0;
    }

    double cx = 0, cy = 0;
    if (nf == 1) {
        cx = active[0].x;
        cy = active[0].y;
        if (g_tracked_id != active[0].id) {
            g_tracked_id = active[0].id;
            g_has_last_pos = false;
        }
    } else {
        for (int i = 0; i < nf; i++) { cx += active[i].x; cy += active[i].y; }
        cx /= nf;
        cy /= nf;
        g_tracked_id = 255;
    }

    if (!g_has_last_pos) {
        g_last_cx = cx;
        g_last_cy = cy;
        g_has_last_pos = true;
        if (nf == 2) g_prev_2f_sep = hypot(active[0].x - active[1].x, active[0].y - active[1].y);
        g_prev_fingers = nf;
        return;
    }

    double raw_dx = cx - g_last_cx;
    double raw_dy = cy - g_last_cy;
    g_last_cx = cx;
    g_last_cy = cy;

    if (fabs(raw_dx) > 600 || fabs(raw_dy) > 600) {
        g_prev_fingers = nf;
        return;
    }

    if (hypot(cx - g_touch_start_x, cy - g_touch_start_y) > (nf == 1 ? 30.0 : 48.0)) {
        g_touch_moved = true;
    }

    if (nf == 1) {
        if (g_3f_dragging) {
            g_3f_dragging = false;
            g_3f_drag_release_at = 0;
            post_mouse_button(kCGMouseButtonLeft, false, 1);
        }
        if (t < g_multi_release_until) { g_prev_fingers = nf; return; }
        double dist = hypot(raw_dx, raw_dy);
        if (dist >= 1.2) {
            double gain = 0.58 + fmin(1.65, pow(dist / 14.0, 1.25) * 0.52);
            double scale = gain * g_cfg.pointer_speed;
            post_mouse_move(raw_dx * scale, raw_dy * scale);
        }
    } else if (nf == 2) {
        double sep = hypot(active[0].x - active[1].x, active[0].y - active[1].y);
        double d_sep = (g_prev_2f_sep >= 0.0) ? (sep - g_prev_2f_sep) : 0.0;
        g_prev_2f_sep = sep;
        double d_cen = hypot(raw_dx, raw_dy);
        if (t < g_2f_block_until) { g_prev_fingers = nf; return; }

        // Distinguish Pinch-to-Zoom (fingers moving apart/together faster than centroid moves)
        // from Two-Finger Scroll (fingers moving in parallel)
        if (g_cfg.pinch_zoom && fabs(d_sep) > d_cen * 1.45 && fabs(d_sep) > 3.5) {
            g_pinch_accum += d_sep;
            if (t >= g_pinch_cooldown_until && fabs(g_pinch_accum) >= 95.0) {
                // macOS Cmd + '=' (keycode 24) / Cmd + '-' (keycode 27)
                post_key_combo(g_pinch_accum > 0 ? 24 : 27, kCGEventFlagMaskCommand);
                g_pinch_accum = 0.0;
                g_pinch_cooldown_until = t + 0.14;
            }
        } else if (d_cen >= 1.0) {
            g_pinch_accum *= 0.6;
            double dir = g_cfg.natural_scroll ? 1.0 : -1.0;
            double s = 0.42 * g_cfg.scroll_speed * dir;
            post_scroll(raw_dx * s, raw_dy * s);
            note_scroll_velocity(raw_dx * s, raw_dy * s, t);
        }
    } else if (nf == 3) {
        if (g_cfg.three_finger_drag) {
            g_3f_drag_release_at = 0;
            if (!g_3f_dragging) {
                // Needs a little travel first: otherwise a four-finger swipe whose last finger lands late
                // (or three fingers just resting) would click whatever is under the pointer
                g_3f_dx += raw_dx;
                g_3f_dy += raw_dy;
                if (hypot(g_3f_dx, g_3f_dy) < 24.0) { g_prev_fingers = nf; return; }
                g_3f_dragging = true;
                g_tp_click_count = 1;
                post_mouse_button(kCGMouseButtonLeft, true, 1);
            }
            double dist = hypot(raw_dx, raw_dy);
            if (dist >= 1.0) {
                double gain = 0.58 + fmin(1.40, pow(dist / 14.0, 1.2) * 0.45);
                post_mouse_move(raw_dx * gain * g_cfg.pointer_speed, raw_dy * gain * g_cfg.pointer_speed);
            }
        } else if (g_cfg.three_finger_gestures && !g_3f_triggered && t >= g_gesture_cooldown_until) {
            g_3f_dx += raw_dx;
            g_3f_dy += raw_dy;
            if (fabs(g_3f_dx) > 220.0 && fabs(g_3f_dx) > fabs(g_3f_dy) * 1.4) {
                post_key_combo(g_3f_dx > 0 ? 123 : 124, kCGEventFlagMaskControl);
                g_3f_triggered = true;
                g_gesture_cooldown_until = t + 0.45;
            } else if (g_3f_dy < -180.0 && fabs(g_3f_dy) > fabs(g_3f_dx) * 1.4) {
                post_key_combo(126, kCGEventFlagMaskControl);
                g_3f_triggered = true;
                g_gesture_cooldown_until = t + 0.45;
            } else if (g_3f_dy > 180.0 && fabs(g_3f_dy) > fabs(g_3f_dx) * 1.4) {
                post_key_combo(125, kCGEventFlagMaskControl); // App Expose
                g_3f_triggered = true;
                g_gesture_cooldown_until = t + 0.45;
            }
        }
    }

    g_prev_fingers = nf;
}

typedef struct { const char *zh; const char *en; } SpecialAction;
static const SpecialAction kSpecialActions[] = { // saved by index: only ever append
    {"不使用", "Do nothing"}, {"调度中心", "Mission Control"}, {"显示桌面", "Show desktop"},
    {"区域截图", "Screenshot of an area"}, {"搜索（⌘空格）", "Spotlight (⌘Space)"},
    {"锁定屏幕", "Lock screen"}, {"切换声音输出", "Switch sound output"}, {"开关摄像头", "Camera on / off"},
    {"系统听写（按两下 Control）", "Dictation (press Control twice)"},
    {"发送 F15（给语音输入软件用）", "Send F15 (for voice typing apps)"},
};
#define SPECIAL_ACTION_DICTATION 8
#define SPECIAL_ACTION_COUNT ((int)(sizeof(kSpecialActions) / sizeof(kSpecialActions[0])))

static NSString *special_title(int a) { return L(@(kSpecialActions[a].zh), @(kSpecialActions[a].en)); }

static void tap_control(void) {
    CGEventRef down = CGEventCreateKeyboardEvent(g_ev_src, 59, true);
    CGEventRef up = CGEventCreateKeyboardEvent(g_ev_src, 59, false);
    if (down && up) {
        CGEventSetFlags(down, kCGEventFlagMaskControl);
        CGEventSetFlags(up, 0);
        CGEventPost(kCGHIDEventTap, down);
        usleep(30000);
        CGEventPost(kCGHIDEventTap, up);
    }
    if (down) CFRelease(down);
    if (up) CFRelease(up);
}

static void run_special_action(int a) {
    switch (a) {
        case 1: post_key_combo(126, kCGEventFlagMaskControl); break;
        case 2: post_key_combo(103, 0); break;
        case 3: post_key_combo(21, kCGEventFlagMaskCommand | kCGEventFlagMaskShift); break;
        case 4: post_key_combo(49, kCGEventFlagMaskCommand); break;
        case 5: post_key_combo(12, kCGEventFlagMaskCommand | kCGEventFlagMaskControl); break;
        case 6: dispatch_async(dispatch_get_main_queue(), ^{
                    if (g_audio_bridge_active) stop_tnt_audio_bridge(true); else request_tnt_audio_bridge(true);
                }); break;
        case 7: set_hw_camera_async(!camera_present()); break;
        case 8: tap_control(); usleep(60000); tap_control(); break;
        case 9: post_key_combo(113, 0); break;
        default: break;
    }
}

static void kb_tp_report_cb(void *context, IOReturn result, void *sender,
                            IOHIDReportType type, uint32_t reportID,
                            uint8_t *report, CFIndex reportLength) {
    (void)context; (void)result; (void)sender; (void)type;

    // 1. Standard Keyboard (Report ID 1): track typing for palm rejection + PrintScreen screenshot
    if (reportID == 1 && reportLength >= 9) {
        bool has_normal_key = false;
        bool has_prtsc = false;
        uint8_t special = 0;
        stop_momentum();
        for (int i = 3; i < 9; i++) {
            uint8_t kc = report[i];
            if (kc == 0) continue;
            if (kc == 0x46) has_prtsc = true;
            if (kc >= SPECIAL_FIRST && kc < SPECIAL_FIRST + SPECIAL_COUNT) special = kc;
            // Regular typing keys (letters, numbers, space, enter, backspace, punctuation)
            if ((kc >= 0x04 && kc <= 0x38) && kc != 0x29) has_normal_key = true;
        }
        if (special && special != g_special_prev) {
            int idx = special - SPECIAL_FIRST;
            atomic_store(&g_special_last, idx);
            fprintf(stderr, "[tnt] Dedicated key %d (usage 0x%02x)\n", idx + 1, special);
            fflush(stderr);
            if (g_cfg.enable_hw_keys) run_special_action(atomic_load(&g_special_action[idx]));
        }
        g_special_prev = special;
        // Shortcuts (Cmd/Ctrl + key) are usually followed by a touchpad move: not typing
        if (has_normal_key && (report[1] & 0x99) == 0) {
            g_last_typing_time = now_sec();
        }
        if (g_cfg.enable_hw_keys && has_prtsc && !g_prev_prtsc) {
            // PrintScreen -> macOS region screenshot Cmd+Shift+4 (keycode 21 = '4')
            post_key_combo(21, kCGEventFlagMaskCommand | kCGEventFlagMaskShift);
        }
        g_prev_prtsc = has_prtsc;
        return;
    }

    // 2. Consumer Control (Report ID 9): Hardware Brightness +/- & Search/Home
    if (reportID == 9 && reportLength >= 3) {
        uint16_t usage = (uint16_t)(report[1] | (report[2] << 8));
        bool volume_key = (usage == 0x00E9 || usage == 0x00EA || usage == 0x00E2); // macOS handles these
        if (usage != 0 && usage != g_prev_consumer && !volume_key) {
            fprintf(stderr, "[tnt] Media key usage=0x%04x\n", usage);
            fflush(stderr);
        }
        if (g_cfg.enable_hw_keys && usage != 0 && usage != g_prev_consumer) {
            if (usage == 0x006F) { // Brightness Up
                set_hw_backlight_ui(bkl_mcu_to_ui(g_hw_bkl) + 10.0);
            } else if (usage == 0x0070) { // Brightness Down
                set_hw_backlight_ui(bkl_mcu_to_ui(g_hw_bkl) - 10.0);
            } else if (usage == 0x0221) { // AC Search -> Spotlight Cmd+Space
                post_key_combo(49, kCGEventFlagMaskCommand);
            } else if (usage == 0x0223) { // AC Home -> Mission Control Ctrl+Up
                post_key_combo(126, kCGEventFlagMaskControl);
            }
        }
        int dir = (usage == 0x006F) ? 1 : (usage == 0x0070) ? -1 : 0;
        if (!g_cfg.enable_hw_keys) dir = 0;
        if (dir != g_bkl_key_dir) g_bkl_key_next = now_sec() + 0.40;
        g_bkl_key_dir = dir;
        g_prev_consumer = usage;
        return;
    }

    // 3. Precision Touchpad (Report ID 2)
    if (reportID != 2 || reportLength < 8) return;

    g_last_tp_report_time = now_sec();

    uint8_t b1 = report[1];
    bool confidence = (b1 & 0x01) != 0;
    bool tip = (b1 & 0x02) != 0;
    uint8_t cid = (b1 >> 4) & 0x0F;

    int x = report[2] | ((report[3] & 0x0F) << 8);
    int y = ((report[3] & 0xF0) >> 4) | (report[4] << 4);
    uint16_t scan_time = (uint16_t)(report[5] | (report[6] << 8));
    uint8_t ccount = report[7] & 0x0F;
    bool button = (report[7] & 0x80) != 0;

    Contact c = { .active = tip, .confidence = confidence, .id = cid, .x = x, .y = y };

    if (ccount > 0) {
        if (g_fb.expected > 0 && g_fb.count > 0) process_tp_frame(&g_fb);
        memset(&g_fb, 0, sizeof(g_fb));
        g_fb.expected = ccount;
        g_fb.scan_time = scan_time;
        g_fb.button = button;
        g_fb.contacts[0] = c;
        g_fb.count = 1;
        if (g_fb.count >= g_fb.expected) {
            process_tp_frame(&g_fb);
            g_fb.expected = 0;
            g_fb.count = 0;
        }
    } else if (g_fb.expected > 0) {
        if (g_fb.count < MAX_CONTACTS) g_fb.contacts[g_fb.count++] = c;
        g_fb.button = g_fb.button || button;
        if (g_fb.count >= g_fb.expected) {
            process_tp_frame(&g_fb);
            g_fb.expected = 0;
            g_fb.count = 0;
        }
    } else {
        memset(&g_fb, 0, sizeof(g_fb));
        g_fb.button = button;
        g_fb.count = 1;
        g_fb.contacts[0] = c;
        process_tp_frame(&g_fb);
        g_fb.count = 0;
    }
}

// -------------------- Stylus Pen (Report ID 45) + 10-Point Touchscreen (Report ID 43) --------------------

static double map_pressure_curve(int raw_p) {
    double eff = fmax((double)raw_p - 20.0, 0.0) / fmax(g_cfg.pen_max_pressure - 20.0, 100.0);
    if (eff > 1.0) eff = 1.0;
    return fmin(fmax(0.18 + pow(eff, 0.55) * 0.82, 0.18), 1.0);
}

static CGPoint map_screen_raw(int raw_x, int raw_y, bool apply_pen_offset) {
    double nx = fmin(fmax((double)raw_x / PEN_MAX_X, 0.0), 1.0);
    double ny = fmin(fmax((double)raw_y / PEN_MAX_Y, 0.0), 1.0);
    double ox = apply_pen_offset ? g_cfg.pen_offset_x : 0.0;
    double oy = apply_pen_offset ? g_cfg.pen_offset_y : 0.0;
    return CGPointMake(
        g_tnt_display_bounds.origin.x + nx * g_tnt_display_bounds.size.width + ox,
        g_tnt_display_bounds.origin.y + ny * g_tnt_display_bounds.size.height + oy
    );
}

static void handle_touchscreen_report(uint8_t *r, CFIndex len, double t) {
    if (!g_cfg.enable_touchscreen || len < 52) return;

    // Hard palm-rejection lock: whenever stylus is active or recently left (<0.6s),
    // discard all finger/palm touchscreen reports!
    bool any_tip = false;
    for (int i = 0; i < MAX_TOUCH_SLOTS; i++) any_tip |= (r[1 + i * 5] & 0x10) != 0;
    if (g_pen_in_range || (t - g_pen_last_pkt_time) < 0.60) {
        release_ts_if_down(t);
        g_ts_wait_lift = any_tip;
        g_ts_last_pkt_time = t;
        return;
    }
    // Palm still resting after the pen left: it must lift once before touch counts again
    if (g_ts_wait_lift && any_tip && (t - g_ts_last_pkt_time) < 2.0) {
        g_ts_last_pkt_time = t;
        return;
    }
    g_ts_wait_lift = false;

    g_ts_last_pkt_time = t;
    if (!refresh_tnt_display_bounds(g_ts_prev_nf == 0)) { release_ts_if_down(t); return; }

    CGPoint pts[MAX_TOUCH_SLOTS];
    int nf = 0;
    for (int i = 0; i < MAX_TOUCH_SLOTS; i++) {
        uint8_t *slot = &r[1 + i * 5];
        bool tip = (slot[0] & 0x10) != 0;
        if (!tip) continue;
        int rx = slot[1] | (slot[2] << 8);
        int ry = slot[3] | (slot[4] << 8);
        if (rx <= 0 && ry <= 0) continue;
        pts[nf++] = map_screen_raw(rx, ry, false);
    }

    if (nf == 0) {
        if (g_ts_pending) { // lifted without moving: a tap
            g_ts_pending = false;
            post_abs_pointer(kCGEventLeftMouseDown, kCGMouseButtonLeft, g_ts_down_pt, g_ts_click_state, 0.0, t, false);
            usleep(10000);
            post_abs_pointer(kCGEventLeftMouseUp, kCGMouseButtonLeft, g_ts_down_pt, g_ts_click_state, 0.0, t, false);
            g_ts_last_tap_time = t;
            g_ts_last_tap_pos = g_ts_down_pt;
        } else if (g_ts_left_down) {
            g_ts_left_down = false;
            post_abs_pointer(kCGEventLeftMouseUp, kCGMouseButtonLeft, g_ts_last_pt, g_ts_click_state, 0.0, t, false);
        }
        g_ts_prev_nf = 0;
        g_ts_prev_sep = -1.0;
        g_ts_pinch_accum = 0.0;
        g_ts_rem_sx = g_ts_rem_sy = 0;
        g_ts_longpress_fired = false;
        return;
    }

    if (nf == 1) {
        CGPoint pt = pts[0];
        if (g_ts_prev_nf == 0) {
            // Hold the click back until we know what this is; pressing at once made every two-finger
            // scroll and every long-press click whatever was under the first finger.
            g_ts_down_time = t;
            g_ts_down_pt = pt;
            g_ts_last_pt = pt;
            g_ts_longpress_fired = false;
            double dt_tap = t - g_ts_last_tap_time;
            double dist_tap = hypot(pt.x - g_ts_last_tap_pos.x, pt.y - g_ts_last_tap_pos.y);
            g_ts_click_state = (dt_tap < 0.42 && dist_tap < 22.0) ? ((g_ts_click_state >= 2) ? 1 : 2) : 1;
            g_ts_pending = true;
            post_abs_pointer(kCGEventMouseMoved, kCGMouseButtonLeft, pt, 0, 0.0, t, false);
        } else if (g_ts_pending) {
            if (hypot(pt.x - g_ts_down_pt.x, pt.y - g_ts_down_pt.y) >= 6.0) {
                g_ts_pending = false;
                g_ts_left_down = true;
                g_ts_last_pt = pt;
                post_abs_pointer(kCGEventLeftMouseDown, kCGMouseButtonLeft, g_ts_down_pt, g_ts_click_state, 0.0, t, false);
                post_abs_pointer(kCGEventLeftMouseDragged, kCGMouseButtonLeft, pt, g_ts_click_state, 0.0, t, false);
            }
        } else if (g_ts_left_down) {
            if (hypot(pt.x - g_ts_last_pt.x, pt.y - g_ts_last_pt.y) >= 0.8) {
                g_ts_last_pt = pt;
                post_abs_pointer(kCGEventLeftMouseDragged, kCGMouseButtonLeft, pt, g_ts_click_state, 0.0, t, false);
            }
        }
        g_ts_prev_nf = 1;
    } else if (nf >= 2) {
        // Second finger down: this is a scroll/pinch, never a click
        g_ts_pending = false;
        if (g_ts_left_down) {
            g_ts_left_down = false;
            post_abs_pointer(kCGEventLeftMouseUp, kCGMouseButtonLeft, g_ts_last_pt, 1, 0.0, t, false);
        }
        double cx = (pts[0].x + pts[1].x) * 0.5;
        double cy = (pts[0].y + pts[1].y) * 0.5;
        double sep = hypot(pts[0].x - pts[1].x, pts[0].y - pts[1].y);

        if (g_ts_prev_nf < 2) {
            g_ts_last_cx = cx;
            g_ts_last_cy = cy;
            g_ts_prev_sep = sep;
            g_ts_pinch_accum = 0.0;
            post_abs_pointer(kCGEventMouseMoved, kCGMouseButtonLeft, CGPointMake(cx, cy), 0, 0.0, t, false);
        } else {
            double dx = cx - g_ts_last_cx;
            double dy = cy - g_ts_last_cy;
            double d_sep = sep - g_ts_prev_sep;
            double d_cen = hypot(dx, dy);
            g_ts_last_cx = cx;
            g_ts_last_cy = cy;
            g_ts_prev_sep = sep;

            if (g_cfg.pinch_zoom && fabs(d_sep) > d_cen * 1.45 && fabs(d_sep) > 1.8) {
                g_ts_pinch_accum += d_sep;
                if (t >= g_pinch_cooldown_until && fabs(g_ts_pinch_accum) >= 36.0) {
                    post_key_combo(g_ts_pinch_accum > 0 ? 24 : 27, kCGEventFlagMaskCommand);
                    g_ts_pinch_accum = 0.0;
                    g_pinch_cooldown_until = t + 0.14;
                }
            } else if (d_cen >= 0.6) {
                double dir = g_cfg.natural_scroll ? 1.0 : -1.0;
                g_ts_rem_sx += dx * 1.6 * dir;
                g_ts_rem_sy += dy * 1.6 * dir;
                int isx = (int)trunc(g_ts_rem_sx);
                int isy = (int)trunc(g_ts_rem_sy);
                if (isx != 0 || isy != 0) {
                    g_ts_rem_sx -= isx;
                    g_ts_rem_sy -= isy;
                    CGEventRef ev = CGEventCreateScrollWheelEvent(g_ev_src, kCGScrollEventUnitPixel, 2, isy, isx);
                    if (ev) {
                        CGEventSetIntegerValueField(ev, kCGEventSourceUserData, TNT_EVENT_TAG);
                        CGEventPost(kCGHIDEventTap, ev);
                        CFRelease(ev);
                    }
                }
            }
        }
        g_ts_prev_nf = nf;
    }
}

static void pen_ts_report_cb(void *context, IOReturn result, void *sender,
                             IOHIDReportType type, uint32_t reportID,
                             uint8_t *r, CFIndex len) {
    (void)context; (void)result; (void)sender; (void)type;
    double t = now_sec();

    // 10-Point Finger Touchscreen (Report ID 43)
    if (reportID == 43) {
        handle_touchscreen_report(r, len, t);
        return;
    }

    // Active Stylus Pen (Report ID 45)
    if (!g_cfg.enable_pen || reportID != 45 || len < 11) return;

    g_pen_last_pkt_time = t;
    if (g_ts_left_down || g_ts_pending || g_ts_prev_nf) { release_ts_if_down(t); g_ts_wait_lift = true; }

    int pressure = r[1] | ((r[2] & 0x0F) << 8);
    int flags = (r[2] >> 4) & 0x0F;
    bool tip = (flags & 0x01) != 0;
    bool in_range = (flags & 0x02) != 0;
    bool barrel = (flags & 0x04) != 0;
    bool eraser = (flags & 0x08) != 0;
    static bool logged_eraser = false;
    if (eraser && !logged_eraser) {
        logged_eraser = true;
        fprintf(stderr, "[tnt] Pen reports an eraser end\n");
        fflush(stderr);
    }
    if (g_cfg.pen_tablet) {
        tip = tip || eraser;
        g_pen_tilt_x = fmin(fmax((int8_t)r[3] / 90.0, -1.0), 1.0);
        g_pen_tilt_y = fmin(fmax((int8_t)r[4] / 90.0, -1.0), 1.0);
    }
    int raw_x = r[5] | (r[6] << 8);
    int raw_y = r[7] | (r[8] << 8);

    if (!in_range || (raw_x == 0 && raw_y == 0 && !tip)) {
        if (g_pen_tip_down) {
            g_pen_tip_down = false;
            if (hypot(g_pen_last_pt.x - g_pen_last_posted_pt.x, g_pen_last_pt.y - g_pen_last_posted_pt.y) > 0.3) {
                post_abs_pointer(kCGEventLeftMouseDragged, kCGMouseButtonLeft, g_pen_last_pt, g_pen_click_state, 0.18, t, true);
            }
            post_abs_pointer(kCGEventLeftMouseUp, kCGMouseButtonLeft, g_pen_last_pt, g_pen_click_state, 0.0, t, true);
            g_pen_last_was_tap = (g_pen_stroke_max_dist < 4.0);
            g_pen_last_tap_time = t;
            g_pen_last_tap_pos = g_pen_down_pos;
        }
        if (g_pen_right_down) {
            g_pen_right_down = false;
            post_abs_pointer(kCGEventRightMouseUp, kCGMouseButtonRight, g_pen_last_pt, 1, 0.0, t, true);
        }
        if (g_pen_in_range) post_pen_proximity(false);
        g_pen_in_range = false;
        g_pen_has_last_pt = false;
        return;
    }

    if (!refresh_tnt_display_bounds(!g_pen_in_range)) return;
    if (!g_pen_in_range || (eraser != g_pen_eraser && !g_pen_tip_down)) {
        if (g_pen_in_range) post_pen_proximity(false);
        g_pen_eraser = eraser;
        post_pen_proximity(true);
    }
    g_pen_in_range = true;

    CGPoint target = map_screen_raw(raw_x, raw_y, true);
    CGPoint pt = target;
    if (g_pen_has_last_pt) {
        double d = hypot(target.x - g_pen_last_pt.x, target.y - g_pen_last_pt.y);
        if (d < 0.8) {
            pt.x = g_pen_last_pt.x * 0.35 + target.x * 0.65;
            pt.y = g_pen_last_pt.y * 0.35 + target.y * 0.65;
        }
    }
    g_pen_last_pt = pt;
    g_pen_has_last_pt = true;

    double norm_p = tip ? map_pressure_curve(pressure) : 0.0;

    if (tip && !g_pen_tip_down && !g_pen_right_down) {
        g_pen_down_pos = pt;
        g_pen_stroke_max_dist = 0.0;
        if (hypot(pt.x - g_pen_last_posted_pt.x, pt.y - g_pen_last_posted_pt.y) > 1.0) {
            post_abs_pointer(kCGEventMouseMoved, kCGMouseButtonLeft, pt, 0, 0.0, t, true);
        }
        if (barrel) {
            g_pen_right_down = true;
            post_abs_pointer(kCGEventRightMouseDown, kCGMouseButtonRight, pt, 1, norm_p, t, true);
        } else {
            double dt_tap = t - g_pen_last_tap_time;
            double dist_tap = hypot(pt.x - g_pen_last_tap_pos.x, pt.y - g_pen_last_tap_pos.y);
            if (g_pen_last_was_tap && dt_tap < 0.32 && dist_tap < 5.0) {
                g_pen_click_state = (g_pen_click_state >= 2) ? 1 : 2;
            } else {
                g_pen_click_state = 1;
            }
            g_pen_tip_down = true;
            post_abs_pointer(kCGEventLeftMouseDown, kCGMouseButtonLeft, pt, g_pen_click_state, norm_p, t, true);
        }
    } else if (!tip && (g_pen_tip_down || g_pen_right_down)) {
        if (g_pen_tip_down) {
            g_pen_tip_down = false;
            if (hypot(pt.x - g_pen_last_posted_pt.x, pt.y - g_pen_last_posted_pt.y) > 0.3) {
                post_abs_pointer(kCGEventLeftMouseDragged, kCGMouseButtonLeft, pt, g_pen_click_state, 0.18, t, true);
            }
            post_abs_pointer(kCGEventLeftMouseUp, kCGMouseButtonLeft, pt, g_pen_click_state, 0.0, t, true);
            g_pen_last_was_tap = (g_pen_stroke_max_dist < 4.0);
            g_pen_last_tap_time = t;
            g_pen_last_tap_pos = g_pen_down_pos;
        }
        if (g_pen_right_down) {
            g_pen_right_down = false;
            post_abs_pointer(kCGEventRightMouseUp, kCGMouseButtonRight, pt, 1, 0.0, t, true);
        }
    } else if (g_pen_tip_down || g_pen_right_down) {
        double sd = hypot(pt.x - g_pen_down_pos.x, pt.y - g_pen_down_pos.y);
        if (sd > g_pen_stroke_max_dist) g_pen_stroke_max_dist = sd;
        double moved = hypot(pt.x - g_pen_last_posted_pt.x, pt.y - g_pen_last_posted_pt.y);
        if (moved >= 0.25) {
            if (g_pen_tip_down) {
                post_abs_pointer(kCGEventLeftMouseDragged, kCGMouseButtonLeft, pt, g_pen_click_state, norm_p, t, true);
            } else {
                post_abs_pointer(kCGEventRightMouseDragged, kCGMouseButtonRight, pt, 1, norm_p, t, true);
            }
        }
    } else {
        double since_post = t - g_pen_last_post_time;
        double moved = hypot(pt.x - g_pen_last_posted_pt.x, pt.y - g_pen_last_posted_pt.y);
        if (since_post >= 0.008 && moved >= 0.4) {
            post_abs_pointer(kCGEventMouseMoved, kCGMouseButtonLeft, pt, 0, 0.0, t, true);
        }
    }
}

// -------------------- HID Lifecycle --------------------

static void enable_ptp_mode(IOHIDDeviceRef dev) {
    uint8_t b8[2] = {8, 0x03};
    uint8_t b7[2] = {7, 0x03};
    IOReturn r8 = IOHIDDeviceSetReport(dev, kIOHIDReportTypeFeature, 8, b8, 2);
    IOReturn r7 = IOHIDDeviceSetReport(dev, kIOHIDReportTypeFeature, 7, b7, 2);
    fprintf(stderr, "[tnt] Touchpad PTP mode enabled (r8=0x%x, r7=0x%x)\n", r8, r7);
    fflush(stderr);
}

static void match_cb(void *ctx, IOReturn res, void *sender, IOHIDDeviceRef dev) {
    (void)ctx; (void)res; (void)sender;
    int up = get_int_prop(dev, CFSTR(kIOHIDPrimaryUsagePageKey));
    int u = get_int_prop(dev, CFSTR(kIOHIDPrimaryUsageKey));

    if (up == 1 && u == 6) {
        IOReturn r = IOHIDDeviceOpen(dev, kIOHIDOptionsTypeNone);
        if (r != kIOReturnSuccess) {
            fprintf(stderr, "[tnt] Failed to open touchpad HID: 0x%x\n", r);
            fflush(stderr);
            return;
        }
        g_tp_dev = dev;
        if (g_wd_timer) CFRunLoopTimerSetNextFireDate(g_wd_timer, CFAbsoluteTimeGetCurrent());
        restore_backlight_after_connect();
        enable_ptp_mode(dev);
        IOHIDDeviceRegisterInputReportCallback(dev, g_tp_buf, sizeof(g_tp_buf), kb_tp_report_cb, NULL);
        IOHIDDeviceScheduleWithRunLoop(dev, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
        fprintf(stderr, "[tnt] Connected: Touchpad + Keyboard (UP=1, U=6)\n");
        fflush(stderr);
        poll_hw_status_async();
    } else if (up == 13 && u == 4) {
        IOReturn r = IOHIDDeviceOpen(dev, kIOHIDOptionsTypeSeizeDevice);
        bool seized = (r == kIOReturnSuccess);
        if (!seized) r = IOHIDDeviceOpen(dev, kIOHIDOptionsTypeNone);
        if (r != kIOReturnSuccess) {
            fprintf(stderr, "[tnt] Failed to open pen/touchscreen HID: 0x%x\n", r);
            fflush(stderr);
            return;
        }
        g_pen_dev = dev;
        if (g_wd_timer) CFRunLoopTimerSetNextFireDate(g_wd_timer, CFAbsoluteTimeGetCurrent());
        refresh_tnt_display_bounds(true);
        IOHIDDeviceRegisterInputReportCallback(dev, g_pen_buf, sizeof(g_pen_buf), pen_ts_report_cb, NULL);
        IOHIDDeviceScheduleWithRunLoop(dev, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
        fprintf(stderr, "[tnt] Connected: Stylus + 10pt Touch (UP=13, U=4, seized=%d) -> display (%.0f,%.0f %.0fx%.0f)\n",
                seized ? 1 : 0,
                g_tnt_display_bounds.origin.x, g_tnt_display_bounds.origin.y,
                g_tnt_display_bounds.size.width, g_tnt_display_bounds.size.height);
        fflush(stderr);
        poll_hw_status_async();
    }
}

static void remove_cb(void *ctx, IOReturn res, void *sender, IOHIDDeviceRef dev) {
    (void)ctx; (void)res; (void)sender;
    double t = now_sec();
    if (dev == g_tp_dev) {
        g_tp_dev = NULL;
        // Unplugged mid-press: let go, or the Mac keeps dragging
        if (g_left_down || g_3f_dragging) post_mouse_button(kCGMouseButtonLeft, false, 1);
        if (g_right_down) post_mouse_button(kCGMouseButtonRight, false, 1);
        stop_momentum();
        g_bkl_key_dir = 0;
        g_special_prev = 0;
        g_prev_fingers = 0;
        g_phys_btn_down = false;
        g_had_phys_btn_in_touch = false;
        g_left_down = false;
        g_right_down = false;
        g_3f_dragging = false;
        mf_reset(&g_mf);
        reset_touch_tracking();
        fprintf(stderr, "[tnt] Disconnected: Touchpad\n");
        fflush(stderr);
    } else if (dev == g_pen_dev) {
        g_pen_dev = NULL;
        if (g_pen_tip_down) post_abs_pointer(kCGEventLeftMouseUp, kCGMouseButtonLeft, g_pen_last_pt, 1, 0.0, t, true);
        if (g_pen_right_down) post_abs_pointer(kCGEventRightMouseUp, kCGMouseButtonRight, g_pen_last_pt, 1, 0.0, t, true);
        if (g_pen_in_range) post_pen_proximity(false);
        release_ts_if_down(t);
        g_ts_wait_lift = false;
        g_pen_in_range = false;
        g_pen_tip_down = false;
        g_pen_right_down = false;
        g_pen_has_last_pt = false;
        g_ts_left_down = false;
        g_ts_prev_nf = 0;
        fprintf(stderr, "[tnt] Disconnected: Stylus + Touch\n");
        fflush(stderr);
    }
    if (!g_tp_dev && !g_pen_dev) {
        g_hw_bat_pct = -1;
        if (g_wd_timer) CFRunLoopTimerSetNextFireDate(g_wd_timer, FAR_FUTURE); // truly idle when unplugged
        dispatch_async(dispatch_get_main_queue(), ^{
            if (g_audio_bridge_active) stop_tnt_audio_bridge(true);
            refresh_menu_ui();
        });
    }
}

// Runs on its own thread. On the main thread an open menu (NSEventTrackingRunLoopMode) starved these
// DefaultMode sources: the touchpad froze and the click tap stalled, so no menu slider could be dragged.
static void hid_engine_main(void) {
    g_hid_rl = CFRunLoopGetCurrent();
    // 20ms watchdog (pen lift, drag release, long-press, key repeat): parked until a device connects
    g_wd_timer = CFRunLoopTimerCreateWithHandler(kCFAllocatorDefault, FAR_FUTURE, 0.02, 0, 0,
        ^(CFRunLoopTimerRef timer) { (void)timer; driver_watchdog_tick(); });
    CFRunLoopAddTimer(g_hid_rl, g_wd_timer, kCFRunLoopDefaultMode);
    g_mom_timer = CFRunLoopTimerCreateWithHandler(kCFAllocatorDefault, FAR_FUTURE, 0.008, 0, 0,
        ^(CFRunLoopTimerRef timer) { (void)timer; momentum_tick(); });
    CFRunLoopAddTimer(g_hid_rl, g_mom_timer, kCFRunLoopDefaultMode);

    g_ev_src = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
    if (g_ev_src) CGEventSourceSetLocalEventsSuppressionInterval(g_ev_src, 0.0);

    CGEventMask mask = CGEventMaskBit(kCGEventLeftMouseDown) |
                       CGEventMaskBit(kCGEventLeftMouseUp) |
                       CGEventMaskBit(kCGEventRightMouseDown) |
                       CGEventMaskBit(kCGEventRightMouseUp) |
                       CGEventMaskBit(kCGEventOtherMouseDown) |
                       CGEventMaskBit(kCGEventOtherMouseUp) |
                       CGEventMaskBit(kCGEventOtherMouseDragged);
    g_event_tap = CGEventTapCreate(kCGHIDEventTap, kCGHeadInsertEventTap,
                                   kCGEventTapOptionDefault, mask, suppress_native_cb, NULL);
    if (g_event_tap) {
        CFRunLoopSourceRef tap_src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, g_event_tap, 0);
        CFRunLoopAddSource(CFRunLoopGetCurrent(), tap_src, kCFRunLoopDefaultMode);
        CGEventTapEnable(g_event_tap, true);
        fprintf(stderr, "[tnt] Touchpad duplicate-click suppressor active\n");
    }

    if (g_cfg.debug) {
        CFMachPortRef dt = CGEventTapCreate(kCGSessionEventTap, kCGTailAppendEventTap, kCGEventTapOptionListenOnly,
            mask | CGEventMaskBit(kCGEventLeftMouseDragged), debug_listen_cb, NULL);
        if (dt) CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(NULL, dt, 0), kCFRunLoopDefaultMode);
    }

    g_hid_mgr = IOHIDManagerCreate(kCFAllocatorDefault, kIOHIDOptionsTypeNone);
    CFMutableDictionaryRef match = CFDictionaryCreateMutable(kCFAllocatorDefault, 0,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    int vid = TNT_VID, pid = TNT_PID;
    CFDictionarySetValue(match, CFSTR(kIOHIDVendorIDKey), CFNumberCreate(NULL, kCFNumberIntType, &vid));
    CFDictionarySetValue(match, CFSTR(kIOHIDProductIDKey), CFNumberCreate(NULL, kCFNumberIntType, &pid));
    IOHIDManagerSetDeviceMatching(g_hid_mgr, match);
    IOHIDManagerRegisterDeviceMatchingCallback(g_hid_mgr, match_cb, NULL);
    IOHIDManagerRegisterDeviceRemovalCallback(g_hid_mgr, remove_cb, NULL);
    IOHIDManagerScheduleWithRunLoop(g_hid_mgr, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);

    IOReturn ro = IOHIDManagerOpen(g_hid_mgr, kIOHIDOptionsTypeNone);
    if (ro != kIOReturnSuccess) {
        fprintf(stderr, "[tnt] IOHIDManagerOpen failed: 0x%x\n", ro);
    } else {
        fprintf(stderr, "[tnt] Running v" TNT_VERSION " (touch=%d, palm=%d, pinch=%d, 3fDrag=%d, pen=%d)\n",
                g_cfg.enable_touchscreen, g_cfg.palm_reject_typing,
                g_cfg.pinch_zoom, g_cfg.three_finger_drag, g_cfg.enable_pen);
    }
    fflush(stderr);

    CFRunLoopRun();
}

static void start_hid_engine(void) {
    if (g_hid_started) return;
    g_hid_started = true;
    NSThread *th = [[NSThread alloc] initWithBlock:^{ hid_engine_main(); }];
    th.name = @"com.ray.tnt.hid";
    th.qualityOfService = NSQualityOfServiceUserInteractive;
    [th start];
}

// -------------------- Native macOS Menu Bar UI (Cocoa) --------------------

static NSImage *createSmartisanLogoImage(void) {
    // Prefer external high-res official Smartisan logo PNG so icon can be swapped without re-signing
    NSString *extPath = [NSHomeDirectory() stringByAppendingPathComponent:
                         @"Library/Application Support/TNTGoDriver/logo.png"];
    if (![[NSFileManager defaultManager] fileExistsAtPath:extPath]) extPath = [NSBundle.mainBundle pathForResource:@"logo" ofType:@"png"];
    if (extPath) {
        NSImage *img = [[NSImage alloc] initWithContentsOfFile:extPath];
        if (img) {
            img.size = NSMakeSize(18, 18);
            img.template = NO; // Preserve official Smartisan red-circle white-hammer colors
            return img;
        }
    }
    NSImage *fallback = [NSImage imageWithSize:NSMakeSize(17, 17) flipped:NO drawingHandler:^BOOL(NSRect rect) {
        (void)rect;
        [[NSColor blackColor] set];
        NSBezierPath *ring = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(1.0, 1.0, 15.0, 15.0)];
        ring.lineWidth = 1.25;
        [ring stroke];
        NSBezierPath *handle = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(7.45, 3.2, 2.1, 6.6) xRadius:0.95 yRadius:0.95];
        [handle fill];
        return YES;
    }];
    fallback.template = YES;
    return fallback;
}

static void open_url(NSString *u) { [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:u]]; }

// Other TNT go drivers read the same touchpad: two at once means double movement and double clicks
static NSString *running_conflict(void) {
    NSDictionary *known = @{ @"dev.tntgo.mac": @"TNT Go (tntgo-mac)", @"com.tntgo.macdriver": @"TNT Go Bridge" };
    for (NSString *bid in known)
        if ([NSRunningApplication runningApplicationsWithBundleIdentifier:bid].count) return known[bid];
    return nil;
}

@interface TNTAppDelegate : NSObject <NSApplicationDelegate>
@property (strong) NSStatusItem *statusItem;
@property (strong) NSImage *smartisanIcon;
@property (strong) NSMenuItem *statusHeaderItem;
@property (strong) NSMenuItem *bklLabelItem;
@property (strong) NSSlider *bklSlider;
@property (strong) NSMenuItem *volLabelItem;
@property (strong) NSSlider *volSlider;
@property (strong) NSMenuItem *miAudioMac;
@property (strong) NSMenuItem *miAudioTntGo;
@property (strong) NSMenuItem *miTouchscreen;
@property (strong) NSMenuItem *miPalmReject;
@property (strong) NSMenuItem *miPinchZoom;
@property (strong) NSMenuItem *miThreeFingerDrag;
@property (strong) NSMenuItem *miFourFinger;
@property (strong) NSMenuItem *miConflict;
@property (strong) NSArray<NSMenuItem *> *permissionItems;
@property (strong) NSMenuItem *miPen;
@property (strong) NSMenuItem *miHwKeys;
@property (strong) NSMenuItem *miMomentum;
@property (strong) NSMenuItem *miPenTablet;
@property (strong) NSMenuItem *miCamera;
@property (strong) NSMutableArray<NSMenuItem *> *specialItems;
@property (strong) NSMenuItem *miPenSoft;
@property (strong) NSMenuItem *miPenNormal;
@property (strong) NSMenuItem *miPenFirm;
@property (assign) BOOL promptedTCC;
- (void)updateUI;
@end

@implementation TNTAppDelegate

- (void)loadPrefs {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if ([ud boolForKey:@"debug"]) g_cfg.debug = true; // defaults write com.ray.tnt-go-driver debug -bool YES
    if ([ud objectForKey:@"enable_touchscreen"]) g_cfg.enable_touchscreen = [ud boolForKey:@"enable_touchscreen"];
    if ([ud objectForKey:@"palm_reject_typing"]) g_cfg.palm_reject_typing = [ud boolForKey:@"palm_reject_typing"];
    if ([ud objectForKey:@"pinch_zoom"])         g_cfg.pinch_zoom         = [ud boolForKey:@"pinch_zoom"];
    if ([ud objectForKey:@"three_finger_drag"])  g_cfg.three_finger_drag  = [ud boolForKey:@"three_finger_drag"];
    if ([ud objectForKey:@"four_finger_gestures"]) g_cfg.four_finger_gestures = [ud boolForKey:@"four_finger_gestures"];
    if ([ud objectForKey:@"enable_pen"])         g_cfg.enable_pen         = [ud boolForKey:@"enable_pen"];
    if ([ud objectForKey:@"enable_hw_keys"])     g_cfg.enable_hw_keys     = [ud boolForKey:@"enable_hw_keys"];
    if ([ud objectForKey:@"momentum_scroll"])    g_cfg.momentum_scroll    = [ud boolForKey:@"momentum_scroll"];
    if ([ud objectForKey:@"pen_tablet"])         g_cfg.pen_tablet         = [ud boolForKey:@"pen_tablet"];
    if ([ud objectForKey:@"pen_offset_x"])       g_cfg.pen_offset_x       = [ud doubleForKey:@"pen_offset_x"];
    if ([ud objectForKey:@"pen_offset_y"])       g_cfg.pen_offset_y       = [ud doubleForKey:@"pen_offset_y"];
    NSArray *sk = [ud arrayForKey:@"special_keys"];
    for (int i = 0; i < SPECIAL_COUNT; i++) {
        int a = (i == SPECIAL_VOICE) ? SPECIAL_ACTION_DICTATION : 0;
        if (i < (int)sk.count && [sk[i] respondsToSelector:@selector(intValue)]) a = [sk[i] intValue];
        atomic_store(&g_special_action[i], (a >= 0 && a < SPECIAL_ACTION_COUNT) ? a : 0);
    }
    if ([ud objectForKey:@"pen_max_pressure"])   g_cfg.pen_max_pressure   = [ud doubleForKey:@"pen_max_pressure"];
}

- (void)savePrefs {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setBool:g_cfg.enable_touchscreen forKey:@"enable_touchscreen"];
    [ud setBool:g_cfg.palm_reject_typing forKey:@"palm_reject_typing"];
    [ud setBool:g_cfg.pinch_zoom         forKey:@"pinch_zoom"];
    [ud setBool:g_cfg.three_finger_drag  forKey:@"three_finger_drag"];
    [ud setBool:g_cfg.four_finger_gestures forKey:@"four_finger_gestures"];
    [ud setBool:g_cfg.enable_pen         forKey:@"enable_pen"];
    [ud setBool:g_cfg.enable_hw_keys     forKey:@"enable_hw_keys"];
    [ud setBool:g_cfg.momentum_scroll    forKey:@"momentum_scroll"];
    [ud setBool:g_cfg.pen_tablet         forKey:@"pen_tablet"];
    NSMutableArray *sk = [NSMutableArray array];
    for (int i = 0; i < SPECIAL_COUNT; i++) [sk addObject:@(atomic_load(&g_special_action[i]))];
    [ud setObject:sk forKey:@"special_keys"];
    [ud setDouble:g_cfg.pen_max_pressure forKey:@"pen_max_pressure"];
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    (void)notification;
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    [self loadPrefs];
    struct stat st;
    if (fstat(STDERR_FILENO, &st) == 0 && S_ISREG(st.st_mode) && st.st_size > 1024 * 1024) ftruncate(STDERR_FILENO, 0);
    g_serial_q = dispatch_queue_create("com.ray.tnt.serial", DISPATCH_QUEUE_SERIAL);

    self.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    self.smartisanIcon = createSmartisanLogoImage();
    self.statusItem.button.image = self.smartisanIcon;
    self.statusItem.button.imagePosition = NSImageLeft;
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"TNT Go"];

    self.statusHeaderItem = [[NSMenuItem alloc] initWithTitle:L(@"TNT Go: 检测中...", @"TNT Go: checking...") action:nil keyEquivalent:@""];
    [self.statusHeaderItem setEnabled:NO];
    [menu addItem:self.statusHeaderItem];

    self.miConflict = [[NSMenuItem alloc] initWithTitle:@"" action:nil keyEquivalent:@""];
    self.miConflict.enabled = NO;
    self.miConflict.hidden = YES;
    [menu addItem:self.miConflict];
    NSMenuItem *pIM = [[NSMenuItem alloc] initWithTitle:L(@"打开“输入监控”设置…", @"Open Input Monitoring settings…") action:@selector(onOpenInputMonitoring:) keyEquivalent:@""];
    NSMenuItem *pAX = [[NSMenuItem alloc] initWithTitle:L(@"打开“辅助功能”设置…", @"Open Accessibility settings…") action:@selector(onOpenAccessibility:) keyEquivalent:@""];
    self.permissionItems = @[pIM, pAX];
    for (NSMenuItem *it in self.permissionItems) { it.target = self; it.hidden = YES; [menu addItem:it]; }
    [menu addItem:[NSMenuItem separatorItem]];

    // Hardware LCD Backlight slider view
    self.bklLabelItem = [[NSMenuItem alloc] initWithTitle:L(@"屏幕硬件背光: 100%", @"Screen backlight: 100%") action:nil keyEquivalent:@""];
    [self.bklLabelItem setEnabled:NO];
    [menu addItem:self.bklLabelItem];

    NSView *sliderWrap = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 220, 28)];
    self.bklSlider = [[NSSlider alloc] initWithFrame:NSMakeRect(16, 4, 188, 20)];
    self.bklSlider.minValue = 0;
    self.bklSlider.maxValue = 100;
    self.bklSlider.doubleValue = bkl_mcu_to_ui(g_hw_bkl);
    self.bklSlider.target = self;
    self.bklSlider.action = @selector(onBklSlider:);
    self.bklSlider.continuous = YES; // live dimming; set_hw_backlight_ui coalesces
    [sliderWrap addSubview:self.bklSlider];
    NSMenuItem *sliderItem = [[NSMenuItem alloc] init];
    sliderItem.view = sliderWrap;
    [menu addItem:sliderItem];

    NSMenuItem *bklPresetMenu = [[NSMenuItem alloc] initWithTitle:L(@"快捷背光档位", @"Backlight presets") action:nil keyEquivalent:@""];
    NSMenu *bklSub = [[NSMenu alloc] init];
    NSArray *presets = @[@[L(@"25%（夜间）", @"25% (night)"), @25], @[L(@"50%（室内舒适）", @"50% (indoors)"), @50],
                         @[L(@"75%（明亮）", @"75% (bright)"), @75], @[L(@"100%（最亮）", @"100% (brightest)"), @100]];
    for (NSArray *p in presets) {
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:p[0] action:@selector(onBklPreset:) keyEquivalent:@""];
        it.target = self;
        it.tag = [p[1] integerValue];
        [bklSub addItem:it];
    }
    bklPresetMenu.submenu = bklSub;
    [menu addItem:bklPresetMenu];

    [menu addItem:[NSMenuItem separatorItem]];

    // Built-in Audio Output Switcher & Volume Slider (replaces eqMac!)
    self.miAudioMac = [[NSMenuItem alloc] initWithTitle:L(@"声音输出：Mac 扬声器（原生）", @"Sound output: Mac speakers") action:@selector(onAudioMac:) keyEquivalent:@""];
    self.miAudioMac.target = self;
    [menu addItem:self.miAudioMac];

    self.miAudioTntGo = [[NSMenuItem alloc] initWithTitle:L(@"声音输出：TNT Go 扬声器（可调音量）", @"Sound output: TNT Go speakers (with volume)") action:@selector(onAudioTntGo:) keyEquivalent:@""];
    self.miAudioTntGo.target = self;
    [menu addItem:self.miAudioTntGo];

    self.volLabelItem = [[NSMenuItem alloc] initWithTitle:L(@"扬声器音量: 50%", @"Volume: 50%") action:nil keyEquivalent:@""];
    [self.volLabelItem setEnabled:NO];
    [menu addItem:self.volLabelItem];

    NSView *volWrap = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 220, 28)];
    self.volSlider = [[NSSlider alloc] initWithFrame:NSMakeRect(16, 4, 188, 20)];
    self.volSlider.minValue = 0;
    self.volSlider.maxValue = 100;
    self.volSlider.doubleValue = 50;
    self.volSlider.target = self;
    self.volSlider.action = @selector(onVolSlider:);
    self.volSlider.continuous = YES;
    [volWrap addSubview:self.volSlider];
    NSMenuItem *volItem = [[NSMenuItem alloc] init];
    volItem.view = volWrap;
    [menu addItem:volItem];

    [menu addItem:[NSMenuItem separatorItem]];

    self.miTouchscreen = [[NSMenuItem alloc] initWithTitle:L(@"10点手指触控屏（笔靠近自动防误触）", @"Touchscreen (ignores your palm while the pen is near)") action:@selector(toggleTouchscreen:) keyEquivalent:@""];
    self.miTouchscreen.target = self;
    [menu addItem:self.miTouchscreen];

    self.miPalmReject = [[NSMenuItem alloc] initWithTitle:L(@"触控板：打字防误触", @"Touchpad: ignore touches while typing") action:@selector(togglePalmReject:) keyEquivalent:@""];
    self.miPalmReject.target = self;
    [menu addItem:self.miPalmReject];

    self.miPinchZoom = [[NSMenuItem alloc] initWithTitle:L(@"触控板/触屏：双指捏合缩放", @"Touchpad / touchscreen: pinch to zoom") action:@selector(togglePinch:) keyEquivalent:@""];
    self.miPinchZoom.target = self;
    [menu addItem:self.miPinchZoom];

    self.miThreeFingerDrag = [[NSMenuItem alloc] initWithTitle:L(@"触控板：三指拖移（关=三指切桌面）", @"Touchpad: three-finger drag (off = three-finger swipes)") action:@selector(toggle3fDrag:) keyEquivalent:@""];
    self.miThreeFingerDrag.target = self;
    [menu addItem:self.miThreeFingerDrag];

    self.miFourFinger = [[NSMenuItem alloc] initWithTitle:L(@"触控板：四指手势（滑动 / 捏合 / 张开）", @"Touchpad: four-finger gestures (swipe / pinch / spread)") action:@selector(toggle4f:) keyEquivalent:@""];
    self.miFourFinger.target = self;
    [menu addItem:self.miFourFinger];

    self.miPen = [[NSMenuItem alloc] initWithTitle:L(@"手写笔 1:1 副屏映射", @"Pen") action:@selector(togglePen:) keyEquivalent:@""];
    self.miPen.target = self;
    [menu addItem:self.miPen];

    self.miHwKeys = [[NSMenuItem alloc] initWithTitle:L(@"键盘：亮度键 / 截屏键 / 语音键 / 专用键", @"Keyboard: brightness, screenshot, voice and extra keys") action:@selector(toggleHwKeys:) keyEquivalent:@""];
    self.miHwKeys.target = self;
    [menu addItem:self.miHwKeys];

    self.miMomentum = [[NSMenuItem alloc] initWithTitle:L(@"触控板：惯性滚动", @"Touchpad: inertial scrolling") action:@selector(toggleMomentum:) keyEquivalent:@""];
    self.miMomentum.target = self;
    [menu insertItem:self.miMomentum atIndex:[menu indexOfItem:self.miPinchZoom] + 1];

    self.miPenTablet = [[NSMenuItem alloc] initWithTitle:L(@"手写笔：绘图软件模式（倾斜 / 橡皮擦）", @"Pen: drawing app mode (tilt / eraser)") action:@selector(togglePenTablet:) keyEquivalent:@""];
    self.miPenTablet.target = self;
    [menu insertItem:self.miPenTablet atIndex:[menu indexOfItem:self.miPen] + 1];

    // Dedicated keys: press one, then find it marked in this list and pick what it does
    NSMenuItem *skMenu = [[NSMenuItem alloc] initWithTitle:L(@"语音键和专用键设置", @"Voice key and extra keys") action:nil keyEquivalent:@""];
    NSMenu *skSub = [[NSMenu alloc] init];
    self.specialItems = [NSMutableArray array];
    for (int i = 0; i < SPECIAL_COUNT; i++) {
        NSMenuItem *k = [[NSMenuItem alloc] initWithTitle:@"" action:nil keyEquivalent:@""];
        NSMenu *acts = [[NSMenu alloc] init];
        for (int a = 0; a < SPECIAL_ACTION_COUNT; a++) {
            NSMenuItem *ai = [[NSMenuItem alloc] initWithTitle:special_title(a) action:@selector(onSpecialAction:) keyEquivalent:@""];
            ai.target = self;
            ai.tag = i * 100 + a;
            [acts addItem:ai];
        }
        k.submenu = acts;
        [skSub addItem:k];
        [self.specialItems addObject:k];
    }
    skMenu.submenu = skSub;
    [menu addItem:skMenu];

    // Stylus pressure sensitivity submenu
    NSMenuItem *penPMenu = [[NSMenuItem alloc] initWithTitle:L(@"手写笔压感灵敏度", @"Pen pressure") action:nil keyEquivalent:@""];
    NSMenu *penPSub = [[NSMenu alloc] init];
    self.miPenSoft = [[NSMenuItem alloc] initWithTitle:L(@"偏软（轻触即粗）", @"Soft") action:@selector(onPenPressure:) keyEquivalent:@""];
    self.miPenSoft.target = self; self.miPenSoft.tag = 1000;
    self.miPenNormal = [[NSMenuItem alloc] initWithTitle:L(@"标准（推荐）", @"Normal (recommended)") action:@selector(onPenPressure:) keyEquivalent:@""];
    self.miPenNormal.target = self; self.miPenNormal.tag = 1600;
    self.miPenFirm = [[NSMenuItem alloc] initWithTitle:L(@"偏硬（细腻笔锋）", @"Firm") action:@selector(onPenPressure:) keyEquivalent:@""];
    self.miPenFirm.target = self; self.miPenFirm.tag = 2600;
    [penPSub addItem:self.miPenSoft];
    [penPSub addItem:self.miPenNormal];
    [penPSub addItem:self.miPenFirm];
    penPMenu.submenu = penPSub;
    [menu addItem:penPMenu];

    [menu addItem:[NSMenuItem separatorItem]];

    // Hardware camera privacy control
    self.miCamera = [[NSMenuItem alloc] initWithTitle:L(@"前置摄像头（关闭=断电）", @"Camera (off = powered down)") action:@selector(toggleCamera:) keyEquivalent:@""];
    self.miCamera.target = self;
    [menu addItem:self.miCamera];

    NSMenuItem *refreshItem = [[NSMenuItem alloc] initWithTitle:L(@"立即刷新电量与背光", @"Refresh battery and backlight") action:@selector(onRefresh:) keyEquivalent:@""];
    refreshItem.target = self;
    [menu addItem:refreshItem];

    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *versionItem = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:L(@"版本 %s，查看更新…", @"Version %s, check for updates…"), TNT_VERSION]
                                                         action:@selector(onReleases:) keyEquivalent:@""];
    versionItem.target = self;
    [menu addItem:versionItem];

    NSMenuItem *restartItem = [[NSMenuItem alloc] initWithTitle:L(@"重启 TNT Go 驱动", @"Restart TNT Go Driver") action:@selector(onRestart:) keyEquivalent:@""];
    restartItem.target = self;
    [menu addItem:restartItem];

    NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:L(@"退出 TNT Go 驱动", @"Quit TNT Go Driver") action:@selector(onQuit:) keyEquivalent:@""];
    quitItem.target = self;
    [menu addItem:quitItem];

    self.statusItem.menu = menu;
    [self updateUI];

    // Permission check timer (checks immediately, then every 3s until granted)
    [self checkPermissionsAndStart];
    [NSTimer scheduledTimerWithTimeInterval:3.0 repeats:YES block:^(NSTimer * _Nonnull timer) {
        if (g_hid_started) { [timer invalidate]; return; }
        [self checkPermissionsAndStart];
    }];

    [[[NSWorkspace sharedWorkspace] notificationCenter] addObserver:self selector:@selector(onDidWake:)
                                                               name:NSWorkspaceDidWakeNotification object:nil];

    if (g_cfg.debug) { // self-test hook: post notification com.ray.tnt-go-driver.test with object = action number
        [[NSDistributedNotificationCenter defaultCenter] addObserverForName:@"com.ray.tnt-go-driver.test" object:nil queue:nil
            usingBlock:^(NSNotification *n) {
                NSInteger i = [menu indexOfItemWithTitle:n.object ?: @""]; // or a top-level menu item title
                if (i >= 0) [menu performActionForItemAtIndex:i];
                else run_special_action([n.object intValue]);
            }];
    }

    // Battery & backlight polling every 25s; audio UI sync every 2s
    [NSTimer scheduledTimerWithTimeInterval:25.0 repeats:YES block:^(NSTimer * _Nonnull timer) {
        (void)timer;
        if (g_tp_dev || g_pen_dev) poll_hw_status_async();
    }];
    [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(NSTimer * _Nonnull timer) {
        (void)timer;
        sync_audio_bridge_state();
        [self updateUI];
    }];
}

- (void)checkPermissionsAndStart {
    IOHIDAccessType hid_acc = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent);
    bool ax_ok = AXIsProcessTrusted();
    if (hid_acc == kIOHIDAccessTypeGranted && ax_ok) {
        start_hid_engine();
        poll_hw_status_async();
        [self updateUI];
        return;
    }
#ifdef TNT_NO_TCC_PROMPT // packaging tests: do not pop up system dialogs
    self.promptedTCC = YES;
#endif
    if (!self.promptedTCC) {
        fprintf(stderr, "[tnt] Waiting for macOS permissions (InputMonitoring=%d, Accessibility=%d)...\n",
                (int)hid_acc, ax_ok ? 1 : 0);
        fflush(stderr);
        if (hid_acc != kIOHIDAccessTypeGranted) IOHIDRequestAccess(kIOHIDRequestTypeListenEvent);
        if (!ax_ok) {
            NSDictionary *opts = @{ (__bridge id)kAXTrustedCheckOptionPrompt: @YES };
            AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts);
        }
        self.promptedTCC = YES;
    }
    [self updateUI];
}

- (void)updateUI {
    NSStatusBarButton *btn = self.statusItem.button;
    btn.image = self.smartisanIcon;
    btn.imagePosition = NSImageLeft;
    if (!g_hid_started) {
        btn.title = @" ⚠️";
        btn.appearsDisabled = NO;
        self.statusHeaderItem.title = L(@"等待系统隐私授权（输入监控 + 辅助功能）", @"Needs two permissions: Input Monitoring + Accessibility");
    } else if (g_tp_dev || g_pen_dev) {
        btn.appearsDisabled = NO;
        if (g_hw_bat_pct >= 0) {
            NSString *chg = (g_hw_bat_ma > 50) ? @"⚡" : (g_hw_bat_pct <= 15 ? @"🪫" : @"");
            btn.title = [NSString stringWithFormat:@" %@%d%%", chg, g_hw_bat_pct];
            double watts = fabs((g_hw_bat_mv / 1000.0) * (g_hw_bat_ma / 1000.0));
            NSString *chgTxt = (g_hw_bat_ma > 50) ? L(@"充电", @"charging") : L(@"放电", @"on battery");
            self.statusHeaderItem.title = [NSString stringWithFormat:@"TNT Go: %d%% (%@ %.1fW · %.1f°C · %d lux)",
                                           g_hw_bat_pct, chgTxt, watts, g_hw_bat_temp, g_hw_lux >= 0 ? g_hw_lux : 0];
        } else {
            btn.title = @"";
            self.statusHeaderItem.title = L(@"TNT Go 已连接", @"TNT Go connected");
        }
    } else {
        btn.title = @"";
        btn.appearsDisabled = YES;
        self.statusHeaderItem.title = L(@"TNT Go 未连接（待机中）", @"TNT Go not connected");
    }

    for (NSMenuItem *it in self.permissionItems) it.hidden = g_hid_started;
    NSString *other = running_conflict();
    self.miConflict.hidden = (other == nil);
    if (other) self.miConflict.title = [NSString stringWithFormat:L(@"⚠️ %@ 也在运行，请只保留一个", @"⚠️ %@ is also running: keep only one"), other];

    // Never write to a slider the user is currently dragging
    BOOL dragging = ([NSEvent pressedMouseButtons] & 1) != 0;
    double bklUi = bkl_mcu_to_ui(g_hw_bkl);
    self.bklLabelItem.title = [NSString stringWithFormat:L(@"屏幕硬件背光: %d%%", @"Screen backlight: %d%%"), (int)llround(bklUi)];
    if (!dragging) self.bklSlider.doubleValue = bklUi;

    AudioDeviceID curOut = get_default_output_device();
    AudioDeviceID macSpk = find_builtin_speaker();
    self.miAudioTntGo.state   = g_audio_bridge_active ? NSControlStateValueOn : NSControlStateValueOff;
    self.miAudioMac.state = (!g_audio_bridge_active && curOut == macSpk) ? NSControlStateValueOn : NSControlStateValueOff;
    int volPct = (int)llround(g_audio_vol_ui * 100.0);
    self.volLabelItem.title = [NSString stringWithFormat:L(@"%@音量: %d%%", @"%@volume: %d%%"),
                               g_audio_bridge_active ? @"TNT Go " : L(@"系统", @"System "), volPct];
    if (!dragging) self.volSlider.doubleValue = volPct;

    self.miTouchscreen.state     = g_cfg.enable_touchscreen ? NSControlStateValueOn : NSControlStateValueOff;
    self.miPalmReject.state      = g_cfg.palm_reject_typing ? NSControlStateValueOn : NSControlStateValueOff;
    self.miPinchZoom.state       = g_cfg.pinch_zoom         ? NSControlStateValueOn : NSControlStateValueOff;
    self.miThreeFingerDrag.state = g_cfg.three_finger_drag  ? NSControlStateValueOn : NSControlStateValueOff;
    self.miFourFinger.state      = g_cfg.four_finger_gestures ? NSControlStateValueOn : NSControlStateValueOff;
    self.miPen.state             = g_cfg.enable_pen         ? NSControlStateValueOn : NSControlStateValueOff;
    self.miHwKeys.state          = g_cfg.enable_hw_keys     ? NSControlStateValueOn : NSControlStateValueOff;

    self.miMomentum.state        = g_cfg.momentum_scroll    ? NSControlStateValueOn : NSControlStateValueOff;
    self.miPenTablet.state       = g_cfg.pen_tablet         ? NSControlStateValueOn : NSControlStateValueOff;
    self.miCamera.state          = camera_present()         ? NSControlStateValueOn : NSControlStateValueOff;
    int lastKey = atomic_load(&g_special_last);
    for (int i = 0; i < (int)self.specialItems.count; i++) {
        int a = atomic_load(&g_special_action[i]);
        NSString *name = (i == SPECIAL_VOICE) ? L(@"语音键", @"Voice key")
                                              : [NSString stringWithFormat:L(@"专用键 %d", @"Extra key %d"), i + 1];
        self.specialItems[i].title = [NSString stringWithFormat:L(@"%@：%@%@", @"%@: %@%@"), name, special_title(a),
                                      i == lastKey ? L(@"  ← 刚按的", @"  ← just pressed") : @""];
        for (NSMenuItem *ai in self.specialItems[i].submenu.itemArray)
            ai.state = (ai.tag % 100 == a) ? NSControlStateValueOn : NSControlStateValueOff;
    }

    self.miPenSoft.state   = (fabs(g_cfg.pen_max_pressure - 1000.0) < 50) ? NSControlStateValueOn : NSControlStateValueOff;
    self.miPenNormal.state = (fabs(g_cfg.pen_max_pressure - 1600.0) < 50) ? NSControlStateValueOn : NSControlStateValueOff;
    self.miPenFirm.state   = (fabs(g_cfg.pen_max_pressure - 2600.0) < 50) ? NSControlStateValueOn : NSControlStateValueOff;
}

- (void)onBklSlider:(NSSlider *)sender {
    if (g_cfg.debug) { fprintf(stderr, "[dbg] %.3f BKL slider action %.1f\n", now_sec(), sender.doubleValue); fflush(stderr); }
    set_hw_backlight_ui(sender.doubleValue);
    self.bklLabelItem.title = [NSString stringWithFormat:L(@"屏幕硬件背光: %d%%", @"Screen backlight: %d%%"), (int)llround(sender.doubleValue)];
}
- (void)onBklPreset:(NSMenuItem *)sender { set_hw_backlight_ui((double)sender.tag); }
- (void)onAudioMac:(id)s { (void)s; stop_tnt_audio_bridge(true); }
- (void)onAudioTntGo:(id)s {
    (void)s;
    bool no_bh = find_audio_device_by_name("BlackHole 2ch", true, true) == kAudioObjectUnknown;
    bool no_tnt = find_audio_device_by_name("Smartisan TNT go", true, false) == kAudioObjectUnknown;
    if (!no_bh && !no_tnt) { request_tnt_audio_bridge(true); return; }
    NSAlert *a = [[NSAlert alloc] init];
    if (no_tnt) {
        a.messageText = L(@"没有找到 TNT Go 的扬声器", @"TNT Go speakers not found");
        a.informativeText = L(@"请用支持数据和视频的 Type-C 线，接到 TNT Go 靠内侧的接口。", @"Use a USB-C cable that carries data and video, in the inner port of the TNT Go.");
        [a addButtonWithTitle:L(@"好", @"OK")];
    } else {
        a.messageText = L(@"调节 TNT Go 的音量需要 BlackHole 2ch", @"TNT Go volume needs BlackHole 2ch");
        a.informativeText = L(@"TNT Go 的扬声器只支持静音，不支持调音量。BlackHole 是免费开源的虚拟声卡，装好后再选一次就能调了。",
                              @"The TNT Go speakers can only mute. BlackHole is a free, open-source virtual sound card that adds the volume control. Install it, then choose this again.");
        [a addButtonWithTitle:L(@"去下载", @"Get BlackHole")];
        [a addButtonWithTitle:L(@"取消", @"Cancel")];
    }
    [NSApp activateIgnoringOtherApps:YES];
    if ([a runModal] == NSAlertFirstButtonReturn && !no_tnt) open_url(@BLACKHOLE_URL);
}
- (void)onVolSlider:(NSSlider *)sender {
    float v = (float)(sender.doubleValue / 100.0);
    if (g_cfg.debug) { fprintf(stderr, "[dbg] %.3f VOL slider action %.2f\n", now_sec(), v); fflush(stderr); }
    g_audio_vol_ui = v;
    AudioDeviceID target = g_audio_bridge_active ? g_bh_dev_id : get_default_output_device();
    if (target != kAudioObjectUnknown) {
        set_device_mute(target, kAudioDevicePropertyScopeOutput, v < 0.005f);
        set_device_volume(target, kAudioDevicePropertyScopeOutput, v);
    }
    int volPct = (int)llround(v * 100.0);
    self.volLabelItem.title = [NSString stringWithFormat:L(@"%@音量: %d%%", @"%@volume: %d%%"),
                               g_audio_bridge_active ? @"TNT Go " : L(@"系统", @"System "), volPct];
}
- (void)toggleTouchscreen:(id)s { (void)s; g_cfg.enable_touchscreen = !g_cfg.enable_touchscreen; [self savePrefs]; [self updateUI]; }
- (void)togglePalmReject:(id)s  { (void)s; g_cfg.palm_reject_typing = !g_cfg.palm_reject_typing; [self savePrefs]; [self updateUI]; }
- (void)togglePinch:(id)s       { (void)s; g_cfg.pinch_zoom         = !g_cfg.pinch_zoom;         [self savePrefs]; [self updateUI]; }
- (void)toggle3fDrag:(id)s      { (void)s; g_cfg.three_finger_drag  = !g_cfg.three_finger_drag;  [self savePrefs]; [self updateUI]; }
- (void)toggle4f:(id)s          { (void)s; g_cfg.four_finger_gestures = !g_cfg.four_finger_gestures; [self savePrefs]; [self updateUI]; }
- (void)onOpenInputMonitoring:(id)s { (void)s; open_url(@"x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"); }
- (void)onOpenAccessibility:(id)s   { (void)s; open_url(@"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"); }
- (void)onReleases:(id)s            { (void)s; open_url(@TNT_RELEASES_URL); }
- (void)togglePen:(id)s         { (void)s; g_cfg.enable_pen         = !g_cfg.enable_pen;         [self savePrefs]; [self updateUI]; }
- (void)toggleHwKeys:(id)s      { (void)s; g_cfg.enable_hw_keys     = !g_cfg.enable_hw_keys;     [self savePrefs]; [self updateUI]; }
- (void)onPenPressure:(NSMenuItem *)s { g_cfg.pen_max_pressure = (double)s.tag; [self savePrefs]; [self updateUI]; }
- (void)toggleCamera:(id)s {
    (void)s;
    set_hw_camera_async(!camera_present());
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ [self updateUI]; });
}
- (void)toggleMomentum:(id)s    { (void)s; g_cfg.momentum_scroll    = !g_cfg.momentum_scroll;    [self savePrefs]; [self updateUI]; }
- (void)togglePenTablet:(id)s   { (void)s; g_cfg.pen_tablet         = !g_cfg.pen_tablet;         [self savePrefs]; [self updateUI]; }
- (void)onSpecialAction:(NSMenuItem *)s {
    atomic_store(&g_special_action[s.tag / 100], (int)(s.tag % 100));
    [self savePrefs];
    [self updateUI];
}
- (void)onDidWake:(NSNotification *)n {
    (void)n;
    if (!g_hid_rl) return;
    // The pad can come back from sleep in plain-mouse mode
    CFRunLoopPerformBlock(g_hid_rl, kCFRunLoopDefaultMode, ^{
        g_tnt_display_bounds = CGRectZero;
        if (g_tp_dev) enable_ptp_mode(g_tp_dev);
    });
    CFRunLoopWakeUp(g_hid_rl);
    poll_hw_status_async();
}
- (void)onRefresh:(id)s { (void)s; poll_hw_status_async(); }
// launchd (KeepAlive.SuccessfulExit=false) respawns on non-zero exit only: 1 = restart, 0 = stay quit
- (void)onRestart:(id)s { (void)s; exit(1); }
- (void)onQuit:(id)s {
    (void)s;
    if (g_tp_dev || g_pen_dev) {
        NSAlert *a = [[NSAlert alloc] init];
        a.messageText = L(@"退出 TNT Go 驱动？", @"Quit TNT Go Driver?");
        a.informativeText = L(@"TNT Go 还连着。退出后它的触控板、触屏和手写笔可能无法正常使用，系统滑杆也可能拖不动，建议先拔线。\n\n重新打开：在“应用程序”文件夹里双击 TNTGoDriver。",
                              @"TNT Go is still connected. Without the driver its touchpad, touchscreen and pen may not work and sliders may stop responding, so unplug it first.\n\nTo start again, open TNTGoDriver in your Applications folder.");
        [a addButtonWithTitle:L(@"退出", @"Quit")];
        [a addButtonWithTitle:L(@"取消", @"Cancel")];
        [NSApp activateIgnoringOtherApps:YES];
        if ([a runModal] != NSAlertFirstButtonReturn) return;
    }
    // Let go of anything still pressed, on the thread that owns the HID state
    if (g_hid_rl) {
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        CFRunLoopPerformBlock(g_hid_rl, kCFRunLoopDefaultMode, ^{
            if (g_tp_dev) remove_cb(NULL, kIOReturnSuccess, NULL, g_tp_dev);
            if (g_pen_dev) remove_cb(NULL, kIOReturnSuccess, NULL, g_pen_dev);
            dispatch_semaphore_signal(done);
        });
        CFRunLoopWakeUp(g_hid_rl);
        dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC));
    }
    // Otherwise system sound stays routed into BlackHole with nobody reading it
    if (g_audio_bridge_active) stop_tnt_audio_bridge(true);
    fprintf(stderr, "[tnt] Quit from menu\n");
    fflush(stderr);
    exit(0);
}

@end

static void refresh_menu_ui(void) {
    if (g_app_delegate) [g_app_delegate updateUI];
}

// -------------------- Start-up: the app installs its own LaunchAgent --------------------

static int launchctl(NSArray<NSString *> *args) {
    NSTask *t = [[NSTask alloc] init];
    t.executableURL = [NSURL fileURLWithPath:@"/bin/launchctl"];
    t.arguments = args;
    t.standardOutput = t.standardError = NSFileHandle.fileHandleWithNullDevice;
    if (![t launchAndReturnError:nil]) return -1;
    [t waitUntilExit];
    return t.terminationStatus;
}

static NSString *agent_plist_path(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/LaunchAgents/" TNT_LABEL ".plist"];
}

// launchd keeps the driver alive after a crash and starts it at login. A plain login item cannot restart it.
static bool install_agent(NSString *exe) {
    NSString *log = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/tnt-go-driver.log"];
    NSDictionary *agent = @{
        @"Label": @TNT_LABEL,
        @"ProgramArguments": @[exe],
        @"RunAtLoad": @YES,
        @"KeepAlive": @{ @"SuccessfulExit": @NO }, // exit(0) is Quit: stay quit
        @"ThrottleInterval": @5,
        @"ProcessType": @"Interactive",
        @"StandardOutPath": log,
        @"StandardErrorPath": log,
    };
    NSString *path = agent_plist_path();
    for (NSString *dir in @[path.stringByDeletingLastPathComponent, log.stringByDeletingLastPathComponent])
        [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    if (![agent writeToURL:[NSURL fileURLWithPath:path] error:nil]) return false;

    NSString *domain = [NSString stringWithFormat:@"gui/%u", getuid()];
    launchctl(@[@"bootout", [domain stringByAppendingString:@"/" TNT_LABEL]]);
    for (int i = 0; i < 10; i++) { // launchd may still be tearing the old one down
        usleep(300000);
        if (launchctl(@[@"bootstrap", domain, path]) == 0) return true;
    }
    return false;
}

// A disk image, or the random read-only copy macOS runs a downloaded app from until it is moved
static bool in_temporary_place(NSString *exe) {
    struct statfs fs;
    return [exe containsString:@"/AppTranslocation/"] ||
           (statfs(exe.fileSystemRepresentation, &fs) == 0 && (fs.f_flags & MNT_RDONLY));
}

// Opened from Finder: hand over to the LaunchAgent, creating or re-pointing it when needed
static bool handed_over_to_launchd(void) {
    const char *svc = getenv("XPC_SERVICE_NAME");
    if (!svc || strncmp(svc, "application.", 12) != 0) return false;
    @autoreleasepool {
        NSString *exe = NSBundle.mainBundle.executablePath;
        if (in_temporary_place(exe)) {
            [NSApplication sharedApplication];
            [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
            NSAlert *a = [[NSAlert alloc] init];
            a.messageText = L(@"请先把 TNTGoDriver 拖到“应用程序”", @"Move TNTGoDriver to Applications first");
            a.informativeText = L(@"然后从“应用程序”里打开。直接在安装包里运行，重启后就不能自动启动了。",
                                  @"Then open it from there. Running it from the disk image would stop it from starting at login.");
            [NSApp activateIgnoringOtherApps:YES];
            [a runModal];
            return true;
        }
        NSDictionary *agent = [NSDictionary dictionaryWithContentsOfFile:agent_plist_path()];
        NSArray *prog = agent[@"ProgramArguments"];
        if ([prog isKindOfClass:NSArray.class] && [prog.firstObject isEqual:exe] &&
            launchctl(@[@"kickstart", [NSString stringWithFormat:@"gui/%u/" TNT_LABEL, getuid()]]) == 0) return true;
        return install_agent(exe);
    }
}

int main(int argc, const char **argv) {
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--debug") == 0) g_cfg.debug = true;
        if (strcmp(argv[i], "--version") == 0) { puts(TNT_VERSION); return 0; }
        if (strcmp(argv[i], "--install-agent") == 0) { // used by install.sh
            @autoreleasepool { return install_agent(NSBundle.mainBundle.executablePath) ? 0 : 1; }
        }
    }
    if (handed_over_to_launchd()) return 0;
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        g_app_delegate = [[TNTAppDelegate alloc] init];
        app.delegate = g_app_delegate;
        [app run];
    }
    return 0;
}
