/*
 * RedwoodButtonBezel.m -- Align iOS 26.6.2 (23G90) hardware button bezel bulge
 * animations (SBButtonBezelGeometryInfo) and Volume HUD slider
 * (SBElasticVolumeViewController) to RedMagic 10 Pro (NX789J) physical button
 * positions on the right edge.
 *
 * Links ONLY public frameworks (Foundation, CoreGraphics, libobjc, libSystem.B).
 * ZERO PrivateFrameworks link dependencies; ZERO idle polling timers/threads.
 * Live-tunable via /private/var/hakios/button_bezel.conf (re-read only on press
 * when file mtime changes; instant effect without respring).
 */
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <pthread.h>
#import <stdbool.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <sys/stat.h>
#import <unistd.h>

static const char *const kDisableSentinel = "/var/jb/.buttonbezel_disabled";
static const char *const kConfigPath = "/private/var/hakios/button_bezel.conf";
static const char *const kLogPath = "/private/var/tmp/rw_buttonbezel.log";

/* UIRectEdge values on iOS */
#define RW_EDGE_TOP    (1UL << 0) /* 1 */
#define RW_EDGE_LEFT   (1UL << 1) /* 2 */
#define RW_EDGE_BOTTOM (1UL << 2) /* 4 */
#define RW_EDGE_RIGHT  (1UL << 3) /* 8 */

/* SBSHardwareButtonKind values observed on live iOS 26.6.2 (23G90) */
#define RW_BTN_DEFAULT    0L
#define RW_BTN_LOCK       2L
#define RW_BTN_VOL_UP     3L
#define RW_BTN_VOL_DOWN   4L
#define RW_BTN_ACTION     8L
#define RW_BTN_VOL_GROUP  10L

typedef struct {
    unsigned long edge; /* 2=left, 8=right */
    double y;           /* normalized top [0..1] */
    double h;           /* normalized height [0..1] */
} rw_btn_spec_t;

typedef struct {
    rw_btn_spec_t vol_up;
    rw_btn_spec_t vol_down;
    rw_btn_spec_t power;
    rw_btn_spec_t action;
    int move_volume_hud;
    double hud_y_offset;        /* optional fine offset in normalized units */
    double lock_droplet_height; /* pt; <=0 keeps stock iOS value */
    double vol_droplet_height;  /* pt; <=0 keeps stock iOS value */
    time_t mtime;
    int loaded;
} rw_bezel_cfg_t;

static pthread_mutex_t g_cfg_lock = PTHREAD_MUTEX_INITIALIZER;
static rw_bezel_cfg_t g_cfg;

static void rw_log(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void rw_log(const char *fmt, ...) {
    static int g_dbg = -1;
    if (g_dbg < 0) {
        g_dbg = (access("/private/var/hakios/.buttonbezel_debug", F_OK) == 0) ? 1 : 0;
    }
    if (!g_dbg) return;
    FILE *fp = fopen(kLogPath, "a");
    if (!fp) return;
    va_list ap;
    va_start(ap, fmt);
    vfprintf(fp, fmt, ap);
    va_end(ap);
    fclose(fp);
}

static void cfg_set_defaults(rw_bezel_cfg_t *c) {
    /*
     * RedMagic 10 Pro (NX789J, 163.42mm body, 6.85" OLED 1216x2688 @3x = 405.33x896pt)
     * Right edge top-to-bottom:
     *   - Top trigger (~0.10..0.20)
     *   - Fan exhaust vent (~0.24..0.29)
     *   - Volume rocker (~0.350..0.477): Vol+ upper half, Vol- lower half
     *   - Round Power button (~0.525..0.577)
     *   - Red Game Space switch (~0.620..0.675)
     */
    c->vol_up   = (rw_btn_spec_t){ RW_EDGE_RIGHT, 0.350, 0.060 };
    c->vol_down = (rw_btn_spec_t){ RW_EDGE_RIGHT, 0.415, 0.060 };
    c->power    = (rw_btn_spec_t){ RW_EDGE_RIGHT, 0.504, 0.032 };
    c->action   = (rw_btn_spec_t){ RW_EDGE_RIGHT, 0.620, 0.055 };
    c->move_volume_hud = 1;
    c->hud_y_offset = 0.0;
    c->lock_droplet_height = 46.0;
    c->vol_droplet_height = 0.0;
    c->mtime = 0;
    c->loaded = 1;
}

static unsigned long parse_edge_str(const char *s, unsigned long def_edge) {
    if (!s) return def_edge;
    if (strcmp(s, "left") == 0 || strcmp(s, "2") == 0) return RW_EDGE_LEFT;
    if (strcmp(s, "right") == 0 || strcmp(s, "8") == 0) return RW_EDGE_RIGHT;
    return def_edge;
}

static double clamp_d(double v, double lo, double hi) {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

static void cfg_reload_if_needed_locked(void) {
    if (!g_cfg.loaded) {
        cfg_set_defaults(&g_cfg);
    }
    struct stat st;
    if (stat(kConfigPath, &st) != 0) {
        return;
    }
    if (st.st_mtime == g_cfg.mtime) {
        return;
    }
    cfg_set_defaults(&g_cfg);
    g_cfg.mtime = st.st_mtime;

    FILE *fp = fopen(kConfigPath, "r");
    if (!fp) return;
    char line[256];
    while (fgets(line, sizeof(line), fp)) {
        char *p = line;
        while (*p == ' ' || *p == '\t') p++;
        if (*p == '#' || *p == '\n' || *p == '\r' || *p == '\0') continue;
        char key[64] = {0}, val[128] = {0};
        if (sscanf(p, "%63[^= \t] = %127[^\r\n]", key, val) != 2) continue;
        if (strcmp(key, "vol_up_edge") == 0) g_cfg.vol_up.edge = parse_edge_str(val, RW_EDGE_RIGHT);
        else if (strcmp(key, "vol_up_y") == 0) g_cfg.vol_up.y = clamp_d(atof(val), 0.02, 0.95);
        else if (strcmp(key, "vol_up_h") == 0) g_cfg.vol_up.h = clamp_d(atof(val), 0.01, 0.25);
        else if (strcmp(key, "vol_down_edge") == 0) g_cfg.vol_down.edge = parse_edge_str(val, RW_EDGE_RIGHT);
        else if (strcmp(key, "vol_down_y") == 0) g_cfg.vol_down.y = clamp_d(atof(val), 0.02, 0.95);
        else if (strcmp(key, "vol_down_h") == 0) g_cfg.vol_down.h = clamp_d(atof(val), 0.01, 0.25);
        else if (strcmp(key, "power_edge") == 0) g_cfg.power.edge = parse_edge_str(val, RW_EDGE_RIGHT);
        else if (strcmp(key, "power_y") == 0) g_cfg.power.y = clamp_d(atof(val), 0.02, 0.95);
        else if (strcmp(key, "power_h") == 0) g_cfg.power.h = clamp_d(atof(val), 0.01, 0.25);
        else if (strcmp(key, "action_edge") == 0) g_cfg.action.edge = parse_edge_str(val, RW_EDGE_RIGHT);
        else if (strcmp(key, "action_y") == 0) g_cfg.action.y = clamp_d(atof(val), 0.02, 0.95);
        else if (strcmp(key, "action_h") == 0) g_cfg.action.h = clamp_d(atof(val), 0.01, 0.25);
        else if (strcmp(key, "move_volume_hud") == 0) g_cfg.move_volume_hud = atoi(val) != 0 ? 1 : 0;
        else if (strcmp(key, "hud_y_offset") == 0) g_cfg.hud_y_offset = clamp_d(atof(val), -0.4, 0.4);
        else if (strcmp(key, "lock_droplet_height") == 0) g_cfg.lock_droplet_height = clamp_d(atof(val), 0.0, 200.0);
        else if (strcmp(key, "vol_droplet_height") == 0) g_cfg.vol_droplet_height = clamp_d(atof(val), 0.0, 200.0);
    }
    fclose(fp);
    rw_log("[btnbezel] reloaded cfg: vol+=(%lu,%.3f,%.3f) vol-=(%lu,%.3f,%.3f) pwr=(%lu,%.3f,%.3f) lock_dh=%.1f hud=%d\n",
           g_cfg.vol_up.edge, g_cfg.vol_up.y, g_cfg.vol_up.h,
           g_cfg.vol_down.edge, g_cfg.vol_down.y, g_cfg.vol_down.h,
           g_cfg.power.edge, g_cfg.power.y, g_cfg.power.h,
           g_cfg.lock_droplet_height, g_cfg.move_volume_hud);
}

static bool get_spec_for_button(long btn, rw_btn_spec_t *out) {
    pthread_mutex_lock(&g_cfg_lock);
    cfg_reload_if_needed_locked();
    bool matched = true;
    switch (btn) {
        case RW_BTN_DEFAULT:
        case RW_BTN_LOCK:
            *out = g_cfg.power;
            break;
        case RW_BTN_VOL_UP:
            *out = g_cfg.vol_up;
            break;
        case RW_BTN_VOL_DOWN:
            *out = g_cfg.vol_down;
            break;
        case RW_BTN_ACTION:
            *out = g_cfg.action;
            break;
        case RW_BTN_VOL_GROUP: {
            double top = g_cfg.vol_up.y < g_cfg.vol_down.y ? g_cfg.vol_up.y : g_cfg.vol_down.y;
            double bot_u = g_cfg.vol_up.y + g_cfg.vol_up.h;
            double bot_d = g_cfg.vol_down.y + g_cfg.vol_down.h;
            double bot = bot_u > bot_d ? bot_u : bot_d;
            out->edge = g_cfg.vol_up.edge;
            out->y = top;
            out->h = bot - top;
            break;
        }
        default:
            matched = false;
            break;
    }
    pthread_mutex_unlock(&g_cfg_lock);
    return matched;
}

static void get_volume_hud_cfg(int *move_hud, unsigned long *edge, double *center_y_norm) {
    pthread_mutex_lock(&g_cfg_lock);
    cfg_reload_if_needed_locked();
    double top = g_cfg.vol_up.y < g_cfg.vol_down.y ? g_cfg.vol_up.y : g_cfg.vol_down.y;
    double bot_u = g_cfg.vol_up.y + g_cfg.vol_up.h;
    double bot_d = g_cfg.vol_down.y + g_cfg.vol_down.h;
    double bot = bot_u > bot_d ? bot_u : bot_d;
    *move_hud = g_cfg.move_volume_hud;
    *edge = g_cfg.vol_up.edge;
    *center_y_norm = clamp_d((top + bot) * 0.5 + g_cfg.hud_y_offset, 0.12, 0.88);
    pthread_mutex_unlock(&g_cfg_lock);
}

/* ---- Original IMP pointers ---- */
static unsigned long (*orig_buttonScreenEdgeForButton)(id, SEL, long) = NULL;
static CGRect (*orig_normalizedButtonHWRectForButton)(id, SEL, long) = NULL;
static CGRect (*orig_buttonHWRectOnBounds)(id, SEL, long, CGRect) = NULL;
static CGPoint (*orig_centerForState)(id, SEL, long, CGSize, CGRect) = NULL;
static CGPoint (*orig_centerForInteracting)(id, SEL) = NULL;
static double (*orig_lockDropletHeight)(id, SEL) = NULL;
static double (*orig_volumeDropletHeight)(id, SEL) = NULL;

static Class g_elastic_vol_cls = Nil;
static volatile int g_press_log_cnt = 0;
static volatile int g_dh_log_cnt = 0;

static double hook_lockDropletHeight(id self, SEL _cmd) {
    double orig = orig_lockDropletHeight ? orig_lockDropletHeight(self, _cmd) : 100.0;
    pthread_mutex_lock(&g_cfg_lock);
    cfg_reload_if_needed_locked();
    double custom = g_cfg.lock_droplet_height;
    pthread_mutex_unlock(&g_cfg_lock);
    double res = (custom > 0.0) ? custom : orig;
    if (__atomic_fetch_add(&g_dh_log_cnt, 1, __ATOMIC_RELAXED) < 6) {
        rw_log("[btnbezel] lockDropletHeight %.1f -> %.1f\n", orig, res);
    }
    return res;
}

static double hook_volumeDropletHeight(id self, SEL _cmd) {
    double orig = orig_volumeDropletHeight ? orig_volumeDropletHeight(self, _cmd) : 70.0;
    pthread_mutex_lock(&g_cfg_lock);
    cfg_reload_if_needed_locked();
    double custom = g_cfg.vol_droplet_height;
    pthread_mutex_unlock(&g_cfg_lock);
    return (custom > 0.0) ? custom : orig;
}

static unsigned long hook_buttonScreenEdgeForButton(id self, SEL _cmd, long btn) {
    rw_btn_spec_t spec;
    if (get_spec_for_button(btn, &spec)) {
        if (__atomic_fetch_add(&g_press_log_cnt, 1, __ATOMIC_RELAXED) < 12) {
            rw_log("[btnbezel] edge(btn=%ld) -> %lu\n", btn, spec.edge);
        }
        return spec.edge;
    }
    return orig_buttonScreenEdgeForButton ? orig_buttonScreenEdgeForButton(self, _cmd, btn) : RW_EDGE_RIGHT;
}

static CGRect hook_normalizedButtonHWRectForButton(id self, SEL _cmd, long btn) {
    rw_btn_spec_t spec;
    if (get_spec_for_button(btn, &spec)) {
        double x = (spec.edge == RW_EDGE_RIGHT) ? 1.0 : 0.0;
        return CGRectMake(x, spec.y, 0.0, spec.h);
    }
    return orig_normalizedButtonHWRectForButton ? orig_normalizedButtonHWRectForButton(self, _cmd, btn) : CGRectZero;
}

static CGRect hook_buttonHWRectOnBounds(id self, SEL _cmd, long btn, CGRect bounds) {
    rw_btn_spec_t spec;
    if (get_spec_for_button(btn, &spec)) {
        double x = (spec.edge == RW_EDGE_RIGHT) ? (bounds.origin.x + bounds.size.width) : bounds.origin.x;
        double y = bounds.origin.y + spec.y * bounds.size.height;
        double h = spec.h * bounds.size.height;
        return CGRectMake(x, y, 0.0, h);
    }
    return orig_buttonHWRectOnBounds ? orig_buttonHWRectOnBounds(self, _cmd, btn, bounds) : CGRectZero;
}

static volatile int g_hud_log_cnt = 0;

static CGPoint hook_centerForState(id self, SEL _cmd, long state, CGSize sliderSize, CGRect bounds) {
    CGPoint orig_pt = orig_centerForState ? orig_centerForState(self, _cmd, state, sliderSize, bounds) : CGPointZero;
    CGPoint pt = orig_pt;
    if (g_elastic_vol_cls == Nil) {
        g_elastic_vol_cls = objc_getClass("SBElasticVolumeViewController");
    }
    if (g_elastic_vol_cls != Nil && [self isKindOfClass:g_elastic_vol_cls]) {
        int move_hud = 0;
        unsigned long edge = RW_EDGE_RIGHT;
        double cy_norm = 0.41;
        get_volume_hud_cfg(&move_hud, &edge, &cy_norm);
        /* Portrait vertical HUD: mirror X from left edge -> right edge, align Y to volume rocker */
        if (move_hud && edge == RW_EDGE_RIGHT && bounds.size.width < bounds.size.height) {
            if (pt.x < bounds.size.width * 0.5) {
                pt.x = bounds.size.width - pt.x;
            }
            double half_h = sliderSize.height * 0.5;
            double min_y = half_h + 48.0;
            double max_y = bounds.size.height - half_h - 48.0;
            double target_y = cy_norm * bounds.size.height;
            if (max_y > min_y) {
                pt.y = clamp_d(target_y, min_y, max_y);
            }
        }
        if (__atomic_fetch_add(&g_hud_log_cnt, 1, __ATOMIC_RELAXED) < 10) {
            rw_log("[btnbezel] hud state=%ld sz=(%.1f,%.1f) b=(%.1f,%.1f) (%.1f,%.1f)->(%.1f,%.1f)\n",
                   state, sliderSize.width, sliderSize.height, bounds.size.width, bounds.size.height,
                   orig_pt.x, orig_pt.y, pt.x, pt.y);
        }
    }
    return pt;
}

static CGPoint hook_centerForInteracting(id self, SEL _cmd) {
    CGPoint pt = orig_centerForInteracting ? orig_centerForInteracting(self, _cmd) : CGPointZero;
    if (g_elastic_vol_cls == Nil) {
        g_elastic_vol_cls = objc_getClass("SBElasticVolumeViewController");
    }
    if (g_elastic_vol_cls != Nil && [self isKindOfClass:g_elastic_vol_cls]) {
        int move_hud = 0;
        unsigned long edge = RW_EDGE_RIGHT;
        double cy_norm = 0.41;
        get_volume_hud_cfg(&move_hud, &edge, &cy_norm);
        if (move_hud && edge == RW_EDGE_RIGHT) {
            id view = ((id (*)(id, SEL))objc_msgSend)(self, sel_registerName("view"));
            if (view != nil) {
                CGRect b = ((CGRect (*)(id, SEL))objc_msgSend)(view, sel_registerName("bounds"));
                if (b.size.width < b.size.height && pt.x < b.size.width * 0.5) {
                    pt.x = b.size.width - pt.x;
                    pt.y = clamp_d(cy_norm * b.size.height, 120.0, b.size.height - 120.0);
                }
            }
        }
    }
    return pt;
}

static bool swizzle_inst(Class cls, const char *sel_name, IMP replacement, IMP *orig_out) {
    if (!cls) return false;
    SEL s = sel_registerName(sel_name);
    Method m = class_getInstanceMethod(cls, s);
    if (!m) return false;
    *orig_out = method_setImplementation(m, replacement);
    return *orig_out != NULL;
}

static volatile int g_hooks_done = 0;

static void install_hooks(void) {
    if (__atomic_load_n(&g_hooks_done, __ATOMIC_ACQUIRE)) return;
    int ok = 0;
    Class geomCls = objc_getClass("SBButtonBezelGeometryInfo");
    if (geomCls) {
        ok += swizzle_inst(geomCls, "buttonScreenEdgeForButton:",
                           (IMP)hook_buttonScreenEdgeForButton, (IMP *)&orig_buttonScreenEdgeForButton) ? 1 : 0;
        ok += swizzle_inst(geomCls, "normalizedButtonHWRectForButton:",
                           (IMP)hook_normalizedButtonHWRectForButton, (IMP *)&orig_normalizedButtonHWRectForButton) ? 1 : 0;
        ok += swizzle_inst(geomCls, "buttonHWRectForButton:onEmbeddedDisplayBounds:",
                           (IMP)hook_buttonHWRectOnBounds, (IMP *)&orig_buttonHWRectOnBounds) ? 1 : 0;
    }
    Class hudCls = objc_getClass("SBElasticValueViewController");
    g_elastic_vol_cls = objc_getClass("SBElasticVolumeViewController");
    if (hudCls) {
        ok += swizzle_inst(hudCls, "centerForState:sliderSize:bounds:",
                           (IMP)hook_centerForState, (IMP *)&orig_centerForState) ? 1 : 0;
        ok += swizzle_inst(hudCls, "centerForElasticHUDWhenInInteractingState",
                           (IMP)hook_centerForInteracting, (IMP *)&orig_centerForInteracting) ? 1 : 0;
    }
    Class hintSettingsCls = objc_getClass("SBHardwareButtonHintPrototypeSettings");
    if (hintSettingsCls) {
        ok += swizzle_inst(hintSettingsCls, "lockDropletHeight",
                           (IMP)hook_lockDropletHeight, (IMP *)&orig_lockDropletHeight) ? 1 : 0;
        ok += swizzle_inst(hintSettingsCls, "volumeDropletHeight",
                           (IMP)hook_volumeDropletHeight, (IMP *)&orig_volumeDropletHeight) ? 1 : 0;
    }
    if (ok > 0) {
        __atomic_store_n(&g_hooks_done, 1, __ATOMIC_RELEASE);
    }
    rw_log("[btnbezel] installed %d/7 hooks (geom=%p hud=%p vol=%p hint=%p)\n",
           ok, (__bridge void *)geomCls, (__bridge void *)hudCls,
           (__bridge void *)g_elastic_vol_cls, (__bridge void *)hintSettingsCls);
}

__attribute__((constructor))
static void rw_button_bezel_init(void) {
    const char *prog = getprogname();
    if (!prog || strcmp(prog, "SpringBoard") != 0) return;
    struct stat st;
    if (stat(kDisableSentinel, &st) == 0) return;

    pthread_mutex_lock(&g_cfg_lock);
    cfg_set_defaults(&g_cfg);
    cfg_reload_if_needed_locked();
    pthread_mutex_unlock(&g_cfg_lock);

    install_hooks();
    if (!__atomic_load_n(&g_hooks_done, __ATOMIC_ACQUIRE)) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            install_hooks();
        });
    }
}
