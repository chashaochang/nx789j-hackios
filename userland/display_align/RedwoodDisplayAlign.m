/*
 * RedwoodDisplayAlign.m -- SpringBoard display corner & app-switcher alignment tweak
 * for NX789J (iOS 26.6.2 / 23G90).
 *
 * Architecture:
 *   - Loaded ONLY in SpringBoard (com.apple.springboard) via TweakInject / ElleKit.
 *   - ZERO PrivateFrameworks static link dependencies (otool -L clean).
 *   - ZERO NSTimer / dispatch_source_set_timer (event/call-driven only).
 *   - Issue B: Aligns UIScreen / UITraitCollection / all SBSwitcherModifier cornerRadiiForIndex:
 *     / SBAppSwitcherPageView / SBFluidSwitcherItemContainer corners >= 20pt to 14.0pt default
 *     (configurable via /private/var/hakios/display_align.conf or RW_DISPLAY_CORNER_RADIUS),
 *     while protecting Dynamic Island (SBSystemAperture*) via thread-local guard.
 *   - Issue A: Eliminates 3rd-party App Switcher top/bottom black bars by disabling classic
 *     letterbox mode on iPhone and aspect-filling minor-letterbox snapshot views.
 */
#import <CoreFoundation/CoreFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <dispatch/dispatch.h>
#import <dlfcn.h>
#import <errno.h>
#import <fcntl.h>
#import <mach-o/dyld.h>
#import <math.h>
#import <notify.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <pthread.h>
#import <spawn.h>
#import <stdarg.h>
#import <stdbool.h>
#import <stdint.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <sys/stat.h>
#import <sys/sysctl.h>
#import <sys/wait.h>
#import <unistd.h>

#include "rw_display_align_core.h"
#include "rw_gamespace_core.h"

static const char *const kLogPath = "/private/var/tmp/rw_display_align.log";
static const char *const kConfigPath = "/private/var/hakios/display_align.conf";
static const char *const kDisableFlag1 = "/var/jb/.display_align_disabled";
static const char *const kDisableFlag2 = "/var/jb/.tweaks_disabled";

static pthread_mutex_t g_hook_lock = PTHREAD_MUTEX_INITIALIZER;
static bool g_disabled = false;
static bool g_corner_override = true;
static double g_target_radius = RW_DA_DEFAULT_CORNER_RADIUS;

static _Thread_local int t_in_system_aperture = 0;
static _Thread_local int t_in_classic_check = 0;
static _Thread_local int t_cr_call_depth = 0;
static _Thread_local bool t_cr_saw_icon_zoom = false;
static _Thread_local bool t_last_cr_was_icon_zoom = false;

/* First-hit diagnostic gates */
static int g_log_uiscreen = 0;
static int g_log_trait = 0;
static int g_log_cr_mod = 0;
static int g_log_cr_icon_zoom = 0;
static int g_log_page_cr = 0;
static int g_log_item_cr = 0;
static int g_log_sa_guard = 0;
static int g_log_classic = 0;
static int g_log_snap_frame = 0;
static int g_log_snap_cfg = 0;

/* Named hook completion tracking */
static bool g_hooked_uiscreen = false;
static bool g_hooked_trait = false;
static bool g_hooked_pageview = false;
static bool g_hooked_itemcont = false;
static bool g_hooked_sbapp = false;
static bool g_hooked_sbappinfo = false;
static bool g_hooked_snapview = false;
static bool g_hooked_sa_named = false;

static void
rw_da_write_log_buf(const char *buf, int n)
{
    if (n <= 0) {
        return;
    }
    static int g_da_debug = -1;
    if (g_da_debug < 0) {
        g_da_debug = (access("/private/var/hakios/.display_align_debug", F_OK) == 0) ? 1 : 0;
    }
    if (!g_da_debug) {
        return;
    }
    struct stat st;
    int lflags = O_WRONLY | O_CREAT | O_NOCTTY |
        ((stat(kLogPath, &st) == 0 && st.st_size > 65536) ? O_TRUNC : O_APPEND);
    int lfd = open(kLogPath, lflags, 0644);
    if (lfd >= 0) {
        (void)write(lfd, buf, (size_t)n);
        close(lfd);
    }
}

static void
rw_da_log(const char *fmt, ...) __attribute__((format(printf, 1, 2)));

static void
rw_da_log(const char *fmt, ...)
{
    char buf[512];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    if (n >= (int)sizeof(buf)) {
        n = (int)sizeof(buf) - 1;
    }
    rw_da_write_log_buf(buf, n);
}

static void
rw_da_log_once(int *gate, const char *fmt, ...) __attribute__((format(printf, 2, 3)));

static void
rw_da_log_once(int *gate, const char *fmt, ...)
{
    if (__atomic_load_n(gate, __ATOMIC_RELAXED) != 0) {
        return;
    }
    if (!__sync_bool_compare_and_swap(gate, 0, 1)) {
        return;
    }
    char buf[512];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    if (n >= (int)sizeof(buf)) {
        n = (int)sizeof(buf) - 1;
    }
    rw_da_write_log_buf(buf, n);
}

static bool
rw_da_imp_in_table(IMP imp, const IMP *tbl, size_t used)
{
    for (size_t i = 0u; i < used; i++) {
        if (tbl[i] == imp) {
            return true;
        }
    }
    return false;
}

static bool
rw_da_hook_method(
    Class cls,
    const char *sel_name,
    IMP repl,
    IMP *out_orig,
    unsigned int expected_min_args,
    const char *expected_ret_prefix)
{
    if (cls == Nil || sel_name == NULL || repl == NULL || out_orig == NULL) {
        return false;
    }
    SEL sel = sel_registerName(sel_name);
    Method m = class_getInstanceMethod(cls, sel);
    if (m == NULL) {
        return false;
    }
    if (expected_min_args > 0u && method_getNumberOfArguments(m) < expected_min_args) {
        return false;
    }
    const char *enc = method_getTypeEncoding(m);
    if (expected_ret_prefix != NULL) {
        if (enc == NULL || strncmp(enc, expected_ret_prefix, strlen(expected_ret_prefix)) != 0) {
            return false;
        }
    }

    Method own = NULL;
    unsigned int mcnt = 0u;
    Method *mlist = class_copyMethodList(cls, &mcnt);
    if (mlist != NULL) {
        for (unsigned int i = 0u; i < mcnt; i++) {
            if (method_getName(mlist[i]) == sel) {
                own = mlist[i];
                break;
            }
        }
        free(mlist);
    }
    if (own == NULL) {
        /* Inherited from superclass (e.g. UIView): NEVER call method_setImplementation on superclass Method! */
        IMP sup_imp = class_getMethodImplementation(cls, sel);
        if (sup_imp == repl) {
            return true;
        }
        __atomic_store_n(out_orig, sup_imp, __ATOMIC_RELEASE);
        return class_addMethod(cls, sel, repl, enc) ? true : false;
    }
    IMP cur_imp = method_getImplementation(own);
    if (cur_imp == repl) {
        return true;
    }
    __atomic_store_n(out_orig, cur_imp, __ATOMIC_RELEASE);
    method_setImplementation(own, repl);
    return true;
}

/* ---- Dynamic Island / SystemAperture thread-local guard slot tables ---- */
#define RW_DA_SA_V0_SLOTS  16u
#define RW_DA_SA_V1_SLOTS  16u
#define RW_DA_SA_VD_SLOTS  16u
#define RW_DA_SA_VR_SLOTS  12u
#define RW_DA_SA_D0_SLOTS  8u
#define RW_DA_SA_R0_SLOTS  12u

typedef void (*rw_sa_v0_fn)(id, SEL);
typedef void (*rw_sa_v1_fn)(id, SEL, id);
typedef void (*rw_sa_vd_fn)(id, SEL, double);
typedef void (*rw_sa_vr_fn)(id, SEL, CGRect);
typedef double (*rw_sa_d0_fn)(id, SEL);
typedef CGRect (*rw_sa_r0_fn)(id, SEL);

static IMP g_sa_v0_orig[RW_DA_SA_V0_SLOTS];
static IMP g_sa_v1_orig[RW_DA_SA_V1_SLOTS];
static IMP g_sa_vd_orig[RW_DA_SA_VD_SLOTS];
static IMP g_sa_vr_orig[RW_DA_SA_VR_SLOTS];
static IMP g_sa_d0_orig[RW_DA_SA_D0_SLOTS];
static IMP g_sa_r0_orig[RW_DA_SA_R0_SLOTS];

static size_t g_sa_v0_used = 0u;
static size_t g_sa_v1_used = 0u;
static size_t g_sa_vd_used = 0u;
static size_t g_sa_vr_used = 0u;
static size_t g_sa_d0_used = 0u;
static size_t g_sa_r0_used = 0u;

#define RW_LIST_16(M) \
    M(0) M(1) M(2) M(3) M(4) M(5) M(6) M(7) \
    M(8) M(9) M(10) M(11) M(12) M(13) M(14) M(15)

#define RW_LIST_12(M) \
    M(0) M(1) M(2) M(3) M(4) M(5) M(6) M(7) \
    M(8) M(9) M(10) M(11)

#define RW_LIST_8(M) \
    M(0) M(1) M(2) M(3) M(4) M(5) M(6) M(7)

#define RW_DEF_SA_V0(i) \
    static void rw_sa_v0_##i(id self, SEL _cmd) { \
        rw_sa_v0_fn orig = (rw_sa_v0_fn)__atomic_load_n(&g_sa_v0_orig[i], __ATOMIC_ACQUIRE); \
        t_in_system_aperture++; \
        @try { \
            if (orig) orig(self, _cmd); \
        } @finally { \
            t_in_system_aperture--; \
        } \
    }

#define RW_DEF_SA_V1(i) \
    static void rw_sa_v1_##i(id self, SEL _cmd, id a0) { \
        rw_sa_v1_fn orig = (rw_sa_v1_fn)__atomic_load_n(&g_sa_v1_orig[i], __ATOMIC_ACQUIRE); \
        t_in_system_aperture++; \
        @try { \
            if (orig) orig(self, _cmd, a0); \
        } @finally { \
            t_in_system_aperture--; \
        } \
    }

#define RW_DEF_SA_VD(i) \
    static void rw_sa_vd_##i(id self, SEL _cmd, double a0) { \
        rw_sa_vd_fn orig = (rw_sa_vd_fn)__atomic_load_n(&g_sa_vd_orig[i], __ATOMIC_ACQUIRE); \
        t_in_system_aperture++; \
        @try { \
            if (orig) orig(self, _cmd, a0); \
        } @finally { \
            t_in_system_aperture--; \
        } \
    }

#define RW_DEF_SA_VR(i) \
    static void rw_sa_vr_##i(id self, SEL _cmd, CGRect r) { \
        rw_sa_vr_fn orig = (rw_sa_vr_fn)__atomic_load_n(&g_sa_vr_orig[i], __ATOMIC_ACQUIRE); \
        t_in_system_aperture++; \
        @try { \
            if (orig) orig(self, _cmd, r); \
        } @finally { \
            t_in_system_aperture--; \
        } \
    }

#define RW_DEF_SA_D0(i) \
    static double rw_sa_d0_##i(id self, SEL _cmd) { \
        rw_sa_d0_fn orig = (rw_sa_d0_fn)__atomic_load_n(&g_sa_d0_orig[i], __ATOMIC_ACQUIRE); \
        double ret = 0.0; \
        t_in_system_aperture++; \
        @try { \
            if (orig) ret = orig(self, _cmd); \
        } @finally { \
            t_in_system_aperture--; \
        } \
        return ret; \
    }

#define RW_DEF_SA_R0(i) \
    static CGRect rw_sa_r0_##i(id self, SEL _cmd) { \
        rw_sa_r0_fn orig = (rw_sa_r0_fn)__atomic_load_n(&g_sa_r0_orig[i], __ATOMIC_ACQUIRE); \
        CGRect ret = CGRectZero; \
        t_in_system_aperture++; \
        @try { \
            if (orig) ret = orig(self, _cmd); \
        } @finally { \
            t_in_system_aperture--; \
        } \
        return ret; \
    }

RW_LIST_16(RW_DEF_SA_V0)
RW_LIST_16(RW_DEF_SA_V1)
RW_LIST_16(RW_DEF_SA_VD)
RW_LIST_12(RW_DEF_SA_VR)
RW_LIST_8(RW_DEF_SA_D0)
RW_LIST_12(RW_DEF_SA_R0)

#define RW_REF_SA_V0(i) (IMP)rw_sa_v0_##i,
#define RW_REF_SA_V1(i) (IMP)rw_sa_v1_##i,
#define RW_REF_SA_VD(i) (IMP)rw_sa_vd_##i,
#define RW_REF_SA_VR(i) (IMP)rw_sa_vr_##i,
#define RW_REF_SA_D0(i) (IMP)rw_sa_d0_##i,
#define RW_REF_SA_R0(i) (IMP)rw_sa_r0_##i,

static const IMP g_sa_v0_imps[RW_DA_SA_V0_SLOTS] = { RW_LIST_16(RW_REF_SA_V0) };
static const IMP g_sa_v1_imps[RW_DA_SA_V1_SLOTS] = { RW_LIST_16(RW_REF_SA_V1) };
static const IMP g_sa_vd_imps[RW_DA_SA_VD_SLOTS] = { RW_LIST_16(RW_REF_SA_VD) };
static const IMP g_sa_vr_imps[RW_DA_SA_VR_SLOTS] = { RW_LIST_12(RW_REF_SA_VR) };
static const IMP g_sa_d0_imps[RW_DA_SA_D0_SLOTS] = { RW_LIST_8(RW_REF_SA_D0) };
static const IMP g_sa_r0_imps[RW_DA_SA_R0_SLOTS] = { RW_LIST_12(RW_REF_SA_R0) };

static bool
rw_da_hook_sa_slot(
    Class cls,
    const char *sel_name,
    const IMP *imps,
    IMP *orig_array,
    size_t *used,
    size_t cap,
    unsigned int min_args,
    const char *ret_prefix)
{
    if (cls == Nil || sel_name == NULL) {
        return false;
    }
    SEL sel = sel_registerName(sel_name);
    Method m = class_getInstanceMethod(cls, sel);
    if (m == NULL) {
        return false;
    }
    IMP cur = method_getImplementation(m);
    if (rw_da_imp_in_table(cur, imps, *used)) {
        return true;
    }
    if (*used >= cap) {
        return false;
    }
    if (rw_da_hook_method(cls, sel_name, imps[*used], &orig_array[*used], min_args, ret_prefix)) {
        (*used)++;
        return true;
    }
    return false;
}

/* Custom-signature SystemAperture wrappers */
static void (*orig_sa_vc_updatePrefs)(id, SEL, unsigned int, id) = NULL;
static void (*orig_sa_vc_didChangeFrame)(id, SEL, id, CGRect) = NULL;
static void (*orig_sa_vc_didChangeCenter)(id, SEL, id, CGPoint) = NULL;
static void (*orig_sa_vc_willTransition)(id, SEL, CGSize, id) = NULL;
static CGRect (*orig_sa_ctrl_defaultIsland)(id, SEL, id) = NULL;
static void (*orig_sa_scene_willConnect)(id, SEL, id, id, id) = NULL;
static void (*orig_sa_ws_didUpdate)(id, SEL, id, id, long, id) = NULL;
static BOOL (*orig_sa_elem_handleResize)(id, SEL, id) = NULL;
static void (*orig_sa_elem_ensureAccessory)(id, SEL, id, CGRect) = NULL;

static void
hook_sa_vc_updatePrefs(id self, SEL _cmd, unsigned int reason, id updates)
{
    void (*orig)(id, SEL, unsigned int, id) = __atomic_load_n(&orig_sa_vc_updatePrefs, __ATOMIC_ACQUIRE);
    t_in_system_aperture++;
    @try {
        if (orig) orig(self, _cmd, reason, updates);
    } @finally {
        t_in_system_aperture--;
    }
}

static void
hook_sa_vc_didChangeFrame(id self, SEL _cmd, id view, CGRect frame)
{
    void (*orig)(id, SEL, id, CGRect) = __atomic_load_n(&orig_sa_vc_didChangeFrame, __ATOMIC_ACQUIRE);
    t_in_system_aperture++;
    @try {
        if (orig) orig(self, _cmd, view, frame);
    } @finally {
        t_in_system_aperture--;
    }
}

static void
hook_sa_vc_didChangeCenter(id self, SEL _cmd, id view, CGPoint center)
{
    void (*orig)(id, SEL, id, CGPoint) = __atomic_load_n(&orig_sa_vc_didChangeCenter, __ATOMIC_ACQUIRE);
    t_in_system_aperture++;
    @try {
        if (orig) orig(self, _cmd, view, center);
    } @finally {
        t_in_system_aperture--;
    }
}

static void
hook_sa_vc_willTransition(id self, SEL _cmd, CGSize size, id coord)
{
    void (*orig)(id, SEL, CGSize, id) = __atomic_load_n(&orig_sa_vc_willTransition, __ATOMIC_ACQUIRE);
    t_in_system_aperture++;
    @try {
        if (orig) orig(self, _cmd, size, coord);
    } @finally {
        t_in_system_aperture--;
    }
}

static CGRect
hook_sa_ctrl_defaultIsland(id self, SEL _cmd, id space)
{
    CGRect (*orig)(id, SEL, id) = __atomic_load_n(&orig_sa_ctrl_defaultIsland, __ATOMIC_ACQUIRE);
    CGRect r = CGRectZero;
    t_in_system_aperture++;
    @try {
        if (orig) r = orig(self, _cmd, space);
    } @finally {
        t_in_system_aperture--;
    }
    return r;
}

static void
hook_sa_scene_willConnect(id self, SEL _cmd, id scene, id session, id opts)
{
    void (*orig)(id, SEL, id, id, id) = __atomic_load_n(&orig_sa_scene_willConnect, __ATOMIC_ACQUIRE);
    t_in_system_aperture++;
    @try {
        if (orig) orig(self, _cmd, scene, session, opts);
    } @finally {
        t_in_system_aperture--;
    }
}

static void
hook_sa_ws_didUpdate(id self, SEL _cmd, id ws, id cs, long orient, id tc)
{
    void (*orig)(id, SEL, id, id, long, id) = __atomic_load_n(&orig_sa_ws_didUpdate, __ATOMIC_ACQUIRE);
    t_in_system_aperture++;
    @try {
        if (orig) orig(self, _cmd, ws, cs, orient, tc);
    } @finally {
        t_in_system_aperture--;
    }
}

static BOOL
hook_sa_elem_handleResize(id self, SEL _cmd, id action)
{
    BOOL (*orig)(id, SEL, id) = __atomic_load_n(&orig_sa_elem_handleResize, __ATOMIC_ACQUIRE);
    BOOL ret = NO;
    t_in_system_aperture++;
    @try {
        if (orig) ret = orig(self, _cmd, action);
    } @finally {
        t_in_system_aperture--;
    }
    return ret;
}

static void
hook_sa_elem_ensureAccessory(id self, SEL _cmd, id view, CGRect frame)
{
    void (*orig)(id, SEL, id, CGRect) = __atomic_load_n(&orig_sa_elem_ensureAccessory, __ATOMIC_ACQUIRE);
    t_in_system_aperture++;
    @try {
        if (orig) orig(self, _cmd, view, frame);
    } @finally {
        t_in_system_aperture--;
    }
}

/* ---- Game Space fullscreen: suppress Dynamic Island touch & visibility ---- */
static int g_gs_suppress_sa = 0;
static int g_gs_suppress_sa_last = -1;
static NSHashTable *g_sa_windows = nil;

static id (*orig_sa_sw_hitTest)(id, SEL, CGPoint, id) = NULL;
static id (*orig_sa_ssw_hitTest)(id, SEL, CGPoint, id) = NULL;
static id (*orig_sa_cv_hitTest)(id, SEL, CGPoint, id) = NULL;
static void (*orig_sa_sw_setAlpha)(id, SEL, CGFloat) = NULL;
static void (*orig_sa_ssw_setAlpha)(id, SEL, CGFloat) = NULL;
static BOOL (*orig_sa_vc_grShouldBegin)(id, SEL, id) = NULL;
static BOOL (*orig_sa_ctrl_grShouldBegin)(id, SEL, id) = NULL;

static inline bool
rw_gs_is_sa_object(id obj)
{
    const char *cn = (obj != nil) ? class_getName([obj class]) : NULL;
    return (cn != NULL && strstr(cn, "SystemAperture") != NULL);
}

static void
rw_gs_register_sa_window(id win)
{
    if (win == nil || ![NSThread isMainThread]) {
        return;
    }
    if (!rw_gs_is_sa_object(win) || ![win isKindOfClass:[UIWindow class]]) {
        return;
    }
    if (g_sa_windows == nil) {
        g_sa_windows = [NSHashTable weakObjectsHashTable];
    }
    [g_sa_windows addObject:win];
}

static id
hook_sa_sw_hitTest(id self, SEL _cmd, CGPoint pt, id event)
{
    if (rw_gs_is_sa_object(self)) {
        rw_gs_register_sa_window(self);
        if (__atomic_load_n(&g_gs_suppress_sa, __ATOMIC_ACQUIRE) != 0) {
            return nil;
        }
    }
    id (*orig)(id, SEL, CGPoint, id) = __atomic_load_n(&orig_sa_sw_hitTest, __ATOMIC_ACQUIRE);
    return orig ? orig(self, _cmd, pt, event) : nil;
}

static id
hook_sa_ssw_hitTest(id self, SEL _cmd, CGPoint pt, id event)
{
    if (rw_gs_is_sa_object(self)) {
        rw_gs_register_sa_window(self);
        if (__atomic_load_n(&g_gs_suppress_sa, __ATOMIC_ACQUIRE) != 0) {
            return nil;
        }
    }
    id (*orig)(id, SEL, CGPoint, id) = __atomic_load_n(&orig_sa_ssw_hitTest, __ATOMIC_ACQUIRE);
    return orig ? orig(self, _cmd, pt, event) : nil;
}

static id
hook_sa_cv_hitTest(id self, SEL _cmd, CGPoint pt, id event)
{
    if (rw_gs_is_sa_object(self) && __atomic_load_n(&g_gs_suppress_sa, __ATOMIC_ACQUIRE) != 0) {
        return nil;
    }
    id (*orig)(id, SEL, CGPoint, id) = __atomic_load_n(&orig_sa_cv_hitTest, __ATOMIC_ACQUIRE);
    return orig ? orig(self, _cmd, pt, event) : nil;
}

static void
hook_sa_sw_setAlpha(id self, SEL _cmd, CGFloat alpha)
{
    if (rw_gs_is_sa_object(self)) {
        rw_gs_register_sa_window(self);
        if (__atomic_load_n(&g_gs_suppress_sa, __ATOMIC_ACQUIRE) != 0) {
            alpha = 0.0;
        }
    }
    void (*orig)(id, SEL, CGFloat) = __atomic_load_n(&orig_sa_sw_setAlpha, __ATOMIC_ACQUIRE);
    if (orig) orig(self, _cmd, alpha);
}

static void
hook_sa_ssw_setAlpha(id self, SEL _cmd, CGFloat alpha)
{
    if (rw_gs_is_sa_object(self)) {
        rw_gs_register_sa_window(self);
        if (__atomic_load_n(&g_gs_suppress_sa, __ATOMIC_ACQUIRE) != 0) {
            alpha = 0.0;
        }
    }
    void (*orig)(id, SEL, CGFloat) = __atomic_load_n(&orig_sa_ssw_setAlpha, __ATOMIC_ACQUIRE);
    if (orig) orig(self, _cmd, alpha);
}

static BOOL
hook_sa_vc_grShouldBegin(id self, SEL _cmd, id gr)
{
    if (__atomic_load_n(&g_gs_suppress_sa, __ATOMIC_ACQUIRE) != 0) {
        return NO;
    }
    BOOL (*orig)(id, SEL, id) = __atomic_load_n(&orig_sa_vc_grShouldBegin, __ATOMIC_ACQUIRE);
    return orig ? orig(self, _cmd, gr) : YES;
}

static BOOL
hook_sa_ctrl_grShouldBegin(id self, SEL _cmd, id gr)
{
    if (__atomic_load_n(&g_gs_suppress_sa, __ATOMIC_ACQUIRE) != 0) {
        return NO;
    }
    BOOL (*orig)(id, SEL, id) = __atomic_load_n(&orig_sa_ctrl_grShouldBegin, __ATOMIC_ACQUIRE);
    return orig ? orig(self, _cmd, gr) : YES;
}

static void
rw_gs_set_system_aperture_suppressed(bool suppress)
{
    int next = suppress ? 1 : 0;
    __atomic_store_n(&g_gs_suppress_sa, next, __ATOMIC_RELEASE);
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            rw_gs_set_system_aperture_suppressed(suppress);
        });
        return;
    }
    NSHashTable *targets = [NSHashTable weakObjectsHashTable];
    @try {
        UIApplication *app = [UIApplication sharedApplication];
        if (app != nil && [app respondsToSelector:@selector(connectedScenes)]) {
            for (UIScene *scene in [app connectedScenes]) {
                if ([scene isKindOfClass:[UIWindowScene class]]) {
                    UIWindowScene *ws = (UIWindowScene *)scene;
                    for (UIWindow *win in ws.windows) {
                        const char *cname = class_getName([win class]);
                        if (cname != NULL && strstr(cname, "SystemAperture") != NULL) {
                            rw_gs_register_sa_window(win);
                            [targets addObject:win];
                        }
                    }
                }
            }
        }
        if (g_sa_windows != nil) {
            for (UIWindow *win in [g_sa_windows allObjects]) {
                if (win != nil) {
                    [targets addObject:win];
                }
            }
        }
    } @catch (NSException *ex) {
        (void)ex;
    }
    unsigned int cnt = 0u;
    const char *firstCls = "none";
    for (UIWindow *win in [targets allObjects]) {
        @try {
            if (cnt == 0u) {
                const char *cn = class_getName([win class]);
                if (cn != NULL) firstCls = cn;
            }
            win.userInteractionEnabled = suppress ? NO : YES;
            win.alpha = suppress ? 0.0 : 1.0;
            cnt++;
        } @catch (NSException *ex) {
            (void)ex;
        }
    }
    if (g_gs_suppress_sa_last != next) {
        g_gs_suppress_sa_last = next;
        rw_da_log("[gamespace] sa_suppress=%d wins=%u cls=%s\n", next, cnt, firstCls);
    }
}

/* ---- Issue B: UIScreen / UITraitCollection / cornerRadiiForIndex: / PageView / ItemContainer ---- */
static double (*orig_uiScreenCornerRadius)(id, SEL) = NULL;
static double (*orig_uiScreenCornerRadiusIgnZoom)(id, SEL) = NULL;
static double (*orig_traitDisplayCornerRadius)(id, SEL) = NULL;
static void (*orig_pageViewSetCornerRadii)(id, SEL, rw_da_corner_radii_t) = NULL;
static void (*orig_itemContSetContentCornerRadii)(id, SEL, rw_da_corner_radii_t) = NULL;

static double
hook_uiScreenCornerRadius(id self, SEL _cmd)
{
    double (*orig)(id, SEL) = __atomic_load_n(&orig_uiScreenCornerRadius, __ATOMIC_ACQUIRE);
    double r = orig ? orig(self, _cmd) : 0.0;
    if (g_corner_override && r > RW_DA_DEFAULT_THRESHOLD) {
        if (t_in_system_aperture > 0) {
            rw_da_log_once(&g_log_sa_guard,
                "[display_align] SA guard preserved UIScreen._displayCornerRadius=%.2f\n", r);
            return r;
        }
        double clamped = rw_da_clamp_radius(r, g_target_radius, RW_DA_DEFAULT_THRESHOLD);
        if (clamped != r) {
            rw_da_log_once(&g_log_uiscreen,
                "[display_align] UIScreen._displayCornerRadius %.2f -> %.2f\n", r, clamped);
            return clamped;
        }
    }
    return r;
}

static double
hook_uiScreenCornerRadiusIgnZoom(id self, SEL _cmd)
{
    double (*orig)(id, SEL) = __atomic_load_n(&orig_uiScreenCornerRadiusIgnZoom, __ATOMIC_ACQUIRE);
    double r = orig ? orig(self, _cmd) : 0.0;
    if (g_corner_override && t_in_system_aperture == 0 && r > RW_DA_DEFAULT_THRESHOLD) {
        double clamped = rw_da_clamp_radius(r, g_target_radius, RW_DA_DEFAULT_THRESHOLD);
        if (clamped != r) {
            return clamped;
        }
    }
    return r;
}

static double
hook_traitDisplayCornerRadius(id self, SEL _cmd)
{
    double (*orig)(id, SEL) = __atomic_load_n(&orig_traitDisplayCornerRadius, __ATOMIC_ACQUIRE);
    double r = orig ? orig(self, _cmd) : 0.0;
    if (g_corner_override && r > RW_DA_DEFAULT_THRESHOLD) {
        if (t_in_system_aperture > 0) {
            rw_da_log_once(&g_log_sa_guard,
                "[display_align] SA guard preserved UITraitCollection.displayCornerRadius=%.2f\n", r);
            return r;
        }
        double clamped = rw_da_clamp_radius(r, g_target_radius, RW_DA_DEFAULT_THRESHOLD);
        if (clamped != r) {
            rw_da_log_once(&g_log_trait,
                "[display_align] UITraitCollection.displayCornerRadius %.2f -> %.2f\n", r, clamped);
            return clamped;
        }
    }
    return r;
}

static bool
rw_da_should_skip_view_corner_clamp(id viewObj, rw_da_corner_radii_t radii)
{
    if (t_last_cr_was_icon_zoom || (t_cr_call_depth > 0 && t_cr_saw_icon_zoom)) {
        return true;
    }
    if (rw_da_any_radius_exceeds(radii.topLeft, radii.bottomLeft,
                                 radii.bottomRight, radii.topRight,
                                 RW_DA_MAX_DISPLAY_CORNER_RADIUS)) {
        return true;
    }
    if (viewObj != nil && [viewObj isKindOfClass:[UIView class]]) {
        CATransform3D xf = ((UIView *)viewObj).layer.transform;
        if (fabs(xf.m11) > 0.001 || fabs(xf.m12) > 0.001) {
            double sx = hypot(xf.m11, xf.m12);
            double sy = hypot(xf.m21, xf.m22);
            if (sx < 0.65 || ((fabs(xf.m21) > 0.001 || fabs(xf.m22) > 0.001) && sy < 0.65)) {
                return true;
            }
        }
    }
    return false;
}

static void
hook_pageViewSetCornerRadii(id self, SEL _cmd, rw_da_corner_radii_t radii)
{
    void (*orig)(id, SEL, rw_da_corner_radii_t) =
        __atomic_load_n(&orig_pageViewSetCornerRadii, __ATOMIC_ACQUIRE);
    if (g_corner_override && t_in_system_aperture == 0 &&
        !rw_da_should_skip_view_corner_clamp(self, radii)) {
        rw_da_corner_radii_t before = radii;
        if (rw_da_clamp_radii(&radii.topLeft, &radii.bottomLeft, &radii.bottomRight, &radii.topRight,
                              g_target_radius, RW_DA_DEFAULT_THRESHOLD)) {
            rw_da_log_once(&g_log_page_cr,
                "[display_align] SBAppSwitcherPageView.setCornerRadii: (%.1f,%.1f,%.1f,%.1f) -> (%.1f,%.1f,%.1f,%.1f)\n",
                before.topLeft, before.bottomLeft, before.bottomRight, before.topRight,
                radii.topLeft, radii.bottomLeft, radii.bottomRight, radii.topRight);
        }
    }
    if (orig) {
        orig(self, _cmd, radii);
    }
}

static void
hook_itemContSetContentCornerRadii(id self, SEL _cmd, rw_da_corner_radii_t radii)
{
    void (*orig)(id, SEL, rw_da_corner_radii_t) =
        __atomic_load_n(&orig_itemContSetContentCornerRadii, __ATOMIC_ACQUIRE);
    if (g_corner_override && t_in_system_aperture == 0 &&
        !rw_da_should_skip_view_corner_clamp(self, radii)) {
        rw_da_corner_radii_t before = radii;
        if (rw_da_clamp_radii(&radii.topLeft, &radii.bottomLeft, &radii.bottomRight, &radii.topRight,
                              g_target_radius, RW_DA_DEFAULT_THRESHOLD)) {
            rw_da_log_once(&g_log_item_cr,
                "[display_align] SBFluidSwitcherItemContainer.setContentCornerRadii: (%.1f,%.1f,%.1f,%.1f) -> (%.1f,%.1f,%.1f,%.1f)\n",
                before.topLeft, before.bottomLeft, before.bottomRight, before.topRight,
                radii.topLeft, radii.bottomLeft, radii.bottomRight, radii.topRight);
        }
    }
    if (orig) {
        orig(self, _cmd, radii);
    }
}

/* Dynamic runtime scan slot table for all `cornerRadiiForIndex:` returning {UIRectCornerRadii=dddd} */
#define RW_DA_CR_SLOTS 160u

typedef rw_da_corner_radii_t (*rw_cr_fn)(id, SEL, NSUInteger);
static IMP g_cr_orig[RW_DA_CR_SLOTS];
static bool g_cr_is_icon_zoom[RW_DA_CR_SLOTS];
static size_t g_cr_used = 0u;

static rw_da_corner_radii_t
rw_da_cr_hook_common(size_t slot, id self, SEL _cmd, NSUInteger idx)
{
    if (t_cr_call_depth == 0) {
        t_cr_saw_icon_zoom = false;
        t_last_cr_was_icon_zoom = false;
    }
    if (__atomic_load_n(&g_cr_is_icon_zoom[slot], __ATOMIC_ACQUIRE)) {
        t_cr_saw_icon_zoom = true;
    }

    rw_cr_fn orig = (rw_cr_fn)__atomic_load_n(&g_cr_orig[slot], __ATOMIC_ACQUIRE);
    rw_da_corner_radii_t r = {0.0, 0.0, 0.0, 0.0};
    t_cr_call_depth++;
    @try {
        if (orig) {
            r = orig(self, _cmd, idx);
        }
    } @finally {
        t_cr_call_depth--;
        if (t_cr_call_depth == 0) {
            t_last_cr_was_icon_zoom = t_cr_saw_icon_zoom;
        }
    }

    if (g_corner_override && t_in_system_aperture == 0) {
        if (t_cr_saw_icon_zoom ||
            rw_da_any_radius_exceeds(r.topLeft, r.bottomLeft, r.bottomRight, r.topRight,
                                     RW_DA_MAX_DISPLAY_CORNER_RADIUS)) {
            if (r.topLeft >= RW_DA_DEFAULT_THRESHOLD ||
                r.bottomLeft >= RW_DA_DEFAULT_THRESHOLD ||
                r.bottomRight >= RW_DA_DEFAULT_THRESHOLD ||
                r.topRight >= RW_DA_DEFAULT_THRESHOLD) {
                rw_da_log_once(&g_log_cr_icon_zoom,
                    "[display_align] preserved icon-zoom cornerRadii (%s) (%.1f,%.1f,%.1f,%.1f)\n",
                    class_getName(object_getClass(self)),
                    r.topLeft, r.bottomLeft, r.bottomRight, r.topRight);
            }
        } else {
            rw_da_corner_radii_t before = r;
            if (rw_da_clamp_radii(&r.topLeft, &r.bottomLeft, &r.bottomRight, &r.topRight,
                                  g_target_radius, RW_DA_DEFAULT_THRESHOLD)) {
                rw_da_log_once(&g_log_cr_mod,
                    "[display_align] cornerRadiiForIndex: (%s) (%.1f,%.1f,%.1f,%.1f) -> (%.1f,%.1f,%.1f,%.1f)\n",
                    class_getName(object_getClass(self)),
                    before.topLeft, before.bottomLeft, before.bottomRight, before.topRight,
                    r.topLeft, r.bottomLeft, r.bottomRight, r.topRight);
            }
        }
    }
    return r;
}

#define RW_CR_DEF(i) \
    static rw_da_corner_radii_t rw_cr_hook_##i(id self, SEL _cmd, NSUInteger idx) { \
        return rw_da_cr_hook_common(i, self, _cmd, idx); \
    }

#define RW_CR_REF(i) (IMP)rw_cr_hook_##i,

/* Generate 160 slots (0..159) */
#define RW_CR_BLOCK_10(b, M) \
    M(b##0) M(b##1) M(b##2) M(b##3) M(b##4) M(b##5) M(b##6) M(b##7) M(b##8) M(b##9)

#define RW_CR_ALL_160(M) \
    M(0) M(1) M(2) M(3) M(4) M(5) M(6) M(7) M(8) M(9) \
    RW_CR_BLOCK_10(1, M) RW_CR_BLOCK_10(2, M) RW_CR_BLOCK_10(3, M) RW_CR_BLOCK_10(4, M) \
    RW_CR_BLOCK_10(5, M) RW_CR_BLOCK_10(6, M) RW_CR_BLOCK_10(7, M) RW_CR_BLOCK_10(8, M) \
    RW_CR_BLOCK_10(9, M) RW_CR_BLOCK_10(10, M) RW_CR_BLOCK_10(11, M) RW_CR_BLOCK_10(12, M) \
    RW_CR_BLOCK_10(13, M) RW_CR_BLOCK_10(14, M) RW_CR_BLOCK_10(15, M)

RW_CR_ALL_160(RW_CR_DEF)

static const IMP g_cr_imps[RW_DA_CR_SLOTS] = {
    RW_CR_ALL_160(RW_CR_REF)
};

/* ---- Issue A: SBApplication / SBApplicationInfo / SBAppSwitcherReusableSnapshotView ---- */
static BOOL (*orig_sbapp_isClassic)(id, SEL) = NULL;
static long (*orig_sbapp_classicMode)(id, SEL) = NULL;
static long (*orig_sbapp_defaultClassicMode)(id, SEL) = NULL;
static BOOL (*orig_sbapp_classicFullScreen)(id, SEL) = NULL;
static BOOL (*orig_sbappinfo_disablesClassic)(id, SEL) = NULL;
static CGRect (*orig_snap_frameForEntry)(id, SEL, id) = NULL;
static void (*orig_snap_configureIV)(id, SEL, id, id) = NULL;

static BOOL
hook_sbapp_isClassic(id self, SEL _cmd)
{
    BOOL (*orig)(id, SEL) = __atomic_load_n(&orig_sbapp_isClassic, __ATOMIC_ACQUIRE);
    if (t_in_classic_check > 0) {
        return orig ? orig(self, _cmd) : NO;
    }
    SEL padSel = sel_registerName("classicAppPhoneAppRunningOnPad");
    BOOL phoneOnPad = NO;
    t_in_classic_check++;
    @try {
        if (self != nil && [self respondsToSelector:padSel]) {
            phoneOnPad = ((BOOL (*)(id, SEL))objc_msgSend)(self, padSel);
        }
    } @finally {
        t_in_classic_check--;
    }
    if (phoneOnPad) {
        return orig ? orig(self, _cmd) : NO;
    }
    rw_da_log_once(&g_log_classic, "[display_align] SBApplication classic mode disabled (isClassic=NO)\n");
    return NO;
}

static long
hook_sbapp_classicMode(id self, SEL _cmd)
{
    long (*orig)(id, SEL) = __atomic_load_n(&orig_sbapp_classicMode, __ATOMIC_ACQUIRE);
    if (t_in_classic_check > 0) {
        return orig ? orig(self, _cmd) : 0L;
    }
    return 0L;
}

static long
hook_sbapp_defaultClassicMode(id self, SEL _cmd)
{
    long (*orig)(id, SEL) = __atomic_load_n(&orig_sbapp_defaultClassicMode, __ATOMIC_ACQUIRE);
    if (t_in_classic_check > 0) {
        return orig ? orig(self, _cmd) : 0L;
    }
    return 0L;
}

static BOOL
hook_sbapp_classicFullScreen(id self, SEL _cmd)
{
    (void)self;
    (void)_cmd;
    return YES;
}

static BOOL
hook_sbappinfo_disablesClassic(id self, SEL _cmd)
{
    (void)self;
    (void)_cmd;
    return YES;
}

static CGRect
hook_snap_frameForEntry(id self, SEL _cmd, id cacheEntry)
{
    CGRect (*orig)(id, SEL, id) = __atomic_load_n(&orig_snap_frameForEntry, __ATOMIC_ACQUIRE);
    CGRect frame = orig ? orig(self, _cmd, cacheEntry) : CGRectZero;
    if (self != nil) {
        CGRect b = [(UIView *)self bounds];
        if (rw_da_should_fill_snapshot_frame(frame.origin.x, frame.origin.y,
                                             frame.size.width, frame.size.height,
                                             b.size.width, b.size.height)) {
            rw_da_log_once(&g_log_snap_frame,
                "[display_align] _snapshotImageFrameForCacheEntry: (%.1f,%.1f %.1fx%.1f) -> bounds (%.1fx%.1f)\n",
                frame.origin.x, frame.origin.y, frame.size.width, frame.size.height,
                b.size.width, b.size.height);
            return b;
        }
    }
    return frame;
}

static void
hook_snap_configureIV(id self, SEL _cmd, id imageViewObj, id cacheEntry)
{
    void (*orig)(id, SEL, id, id) = __atomic_load_n(&orig_snap_configureIV, __ATOMIC_ACQUIRE);
    if (orig) {
        orig(self, _cmd, imageViewObj, cacheEntry);
    }
    if (imageViewObj == nil || ![imageViewObj isKindOfClass:[UIImageView class]]) {
        return;
    }
    UIImageView *iv = (UIImageView *)imageViewObj;
    UIImage *img = iv.image;
    if (img == nil) {
        return;
    }
    CGRect vb = iv.bounds;
    if (vb.size.width <= 1.0 || vb.size.height <= 1.0) {
        vb = [(UIView *)self bounds];
    }
    CGSize isz = img.size;
    if (rw_da_should_aspect_fill_image(isz.width, isz.height, vb.size.width, vb.size.height)) {
        iv.contentMode = UIViewContentModeScaleAspectFill;
        iv.clipsToBounds = YES;
        rw_da_log_once(&g_log_snap_cfg,
            "[display_align] _configureSnapshotImageView: aspectFill img=(%.1fx%.1f) view=(%.1fx%.1f)\n",
            isz.width, isz.height, vb.size.width, vb.size.height);
    }
}

/* ---- Game Space (event-driven foreground profile switcher & landscape safe-area override) ---- */
static pthread_mutex_t g_gs_lock = PTHREAD_MUTEX_INITIALIZER;
static rw_gs_cfg_t g_gs_cfg;
static bool g_gs_cfg_loaded = false;
static bool g_gs_disabled = false;
static bool g_gs_screen_off = false;
static bool g_gs_locked = false;
static uint64_t g_gs_cfg_gen = 1u;
static uint64_t g_gs_applied_gen = 0u;
static char g_gs_active_bid[RW_GS_BID_MAX];
static char g_gs_manual_exit_bid[RW_GS_BID_MAX];
static dispatch_queue_t g_gs_ctl_queue = nil;
static int g_gs_blank_tok = -1;
static int g_gs_lock_tok = -1;
static int g_gs_cfg_tok = -1;
static int g_gs_toggle_tok = -1;
static id g_gs_proc_obs = nil;
static id g_gs_scene_obs = nil;
static bool g_gs_monitors_installed = false;
static bool g_gs_hooked_front = false;

static void (*orig_sb_frontDisplayDidChange)(id, SEL, id) = NULL;

static void
rw_gs_reload_cfg_locked(bool clear_fs_log)
{
    (void)clear_fs_log;
    char buf[8192];
    rw_gs_cfg_t loaded;
    int fd = open(RW_GAMESPACE_CONF_PATH, O_RDONLY | O_NOCTTY);
    if (fd < 0) {
        if (errno == ENOENT) {
            rw_gs_cfg_defaults(&loaded);
        } else {
            rw_gs_cfg_empty(&loaded);
        }
    } else {
        ssize_t n = read(fd, buf, sizeof(buf) - 1);
        close(fd);
        if (n <= 0) {
            rw_gs_cfg_empty(&loaded);
        } else {
            buf[n] = '\0';
            if (!rw_gs_cfg_parse(buf, &loaded)) {
                rw_gs_cfg_defaults(&loaded);
            }
        }
    }
    bool changed = (!g_gs_cfg_loaded || memcmp(&g_gs_cfg, &loaded, sizeof(loaded)) != 0);
    g_gs_cfg = loaded;
    g_gs_cfg_loaded = true;
    if (changed) {
        g_gs_cfg_gen++;
    }
}

static void
rw_gs_load_initial_active_locked(void)
{
    char buf[512];
    int fd = open(RW_GAMESPACE_ACTIVE_PATH, O_RDONLY | O_NOCTTY);
    if (fd < 0) {
        return;
    }
    ssize_t n = read(fd, buf, sizeof(buf) - 1);
    close(fd);
    if (n <= 0) {
        return;
    }
    buf[n] = '\0';
    rw_gs_active_t act;
    if (rw_gs_active_parse(buf, &act) && act.active && act.bundle_id[0] != '\0') {
        snprintf(g_gs_active_bid, sizeof(g_gs_active_bid), "%s", act.bundle_id);
        g_gs_applied_gen = 0u;
    }
}

static void
rw_gs_spawn_ctl_async(NSArray<NSString *> *args)
{
    if (g_gs_ctl_queue == nil || args == nil || args.count == 0) {
        return;
    }
    dispatch_async(g_gs_ctl_queue, ^{
        const char *helper = "/var/jb/usr/libexec/rw-gamectl";
        if (access(helper, X_OK) != 0) {
            helper = "/var/jb/usr/bin/rw-gamectl";
            if (access(helper, X_OK) != 0) {
                return;
            }
        }
        NSUInteger cnt = args.count;
        if (cnt > 14) {
            return;
        }
        char *argv_exec[16];
        argv_exec[0] = (char *)helper;
        for (NSUInteger i = 0; i < cnt; i++) {
            argv_exec[i + 1] = (char *)[args[i] UTF8String];
        }
        argv_exec[cnt + 1] = NULL;
        char *const envp_exec[] = { (char *)"PATH=/var/jb/usr/bin:/usr/bin:/bin", NULL };
        pid_t pid = -1;
        int rc = posix_spawn(&pid, helper, NULL, NULL, argv_exec, envp_exec);
        if (rc == 0) {
            int status = 0;
            while (waitpid(pid, &status, 0) < 0) {
                if (errno != EINTR) break;
            }
        }
    });
}

static id
rw_gs_shared_instance(const char *clsName)
{
    Class cls = objc_getClass(clsName);
    if (cls == Nil) {
        return nil;
    }
    SEL s1 = sel_registerName("sharedInstanceIfExists");
    if ([cls respondsToSelector:s1]) {
        return ((id (*)(Class, SEL))objc_msgSend)(cls, s1);
    }
    SEL s2 = sel_registerName("sharedInstance");
    if ([cls respondsToSelector:s2]) {
        return ((id (*)(Class, SEL))objc_msgSend)(cls, s2);
    }
    return nil;
}

/* Forward declarations for Game Space in-game left pill & Liquid Glass drawer overlay */
static void rw_gs_overlay_show_for_game(const rw_gs_game_t *game);
static void rw_gs_overlay_hide_immediately(void);
static void rw_gs_overlay_toggle_drawer(void);
static void rw_gs_overlay_sync_orientation(void);

static void
rw_gs_reevaluate_on_main(const char *reason)
{
    char frontBuf[RW_GS_BID_MAX];
    frontBuf[0] = '\0';
    bool screenOff = false;
    bool locked = false;

    @try {
        id bl = rw_gs_shared_instance("SBBacklightController");
        SEL scrOnSel = sel_registerName("screenIsOn");
        if (bl != nil && [bl respondsToSelector:scrOnSel]) {
            screenOff = !((BOOL (*)(id, SEL))objc_msgSend)(bl, scrOnSel);
        }
        id lsm = rw_gs_shared_instance("SBLockScreenManager");
        SEL uiLockedSel = sel_registerName("isUILocked");
        SEL lsVisSel = sel_registerName("isLockScreenVisible");
        if (lsm != nil) {
            if ([lsm respondsToSelector:uiLockedSel] &&
                ((BOOL (*)(id, SEL))objc_msgSend)(lsm, uiLockedSel)) {
                locked = true;
            } else if ([lsm respondsToSelector:lsVisSel] &&
                       ((BOOL (*)(id, SEL))objc_msgSend)(lsm, lsVisSel)) {
                locked = true;
            }
        }
        UIApplication *app = [UIApplication sharedApplication];
        SEL frontSel = sel_registerName("_accessibilityFrontMostApplication");
        if (app != nil && [app respondsToSelector:frontSel]) {
            id frontApp = ((id (*)(id, SEL))objc_msgSend)(app, frontSel);
            SEL bidSel = sel_registerName("bundleIdentifier");
            if (frontApp != nil && [frontApp respondsToSelector:bidSel]) {
                NSString *bid = ((NSString *(*)(id, SEL))objc_msgSend)(frontApp, bidSel);
                if ([bid isKindOfClass:[NSString class]] && bid.length > 0 && bid.length < RW_GS_BID_MAX) {
                    snprintf(frontBuf, sizeof(frontBuf), "%s", [bid UTF8String]);
                }
            }
        }
    } @catch (NSException *ex) {
        (void)ex;
    }

    rw_gs_action_t act = RW_GS_ACT_NONE;
    char targetBid[RW_GS_BID_MAX];
    targetBid[0] = '\0';
    rw_gs_game_t activeGame;
    bool showOverlay = false;
    memset(&activeGame, 0, sizeof(activeGame));
    bool sentinelOff = (access(RW_GAMESPACE_DISABLE_SENTINEL, F_OK) == 0);

    pthread_mutex_lock(&g_gs_lock);
    if (!g_gs_cfg_loaded) {
        rw_gs_reload_cfg_locked(false);
    }
    if (g_gs_screen_off) screenOff = true;
    if (g_gs_locked) locked = true;
    if (g_gs_manual_exit_bid[0] != '\0') {
        if (frontBuf[0] == '\0' || strcmp(frontBuf, g_gs_manual_exit_bid) != 0) {
            g_gs_manual_exit_bid[0] = '\0';
        } else {
            frontBuf[0] = '\0';
        }
    }
    int gIdx = -1;
    act = rw_gs_eval_transition(&g_gs_cfg, (g_gs_disabled || sentinelOff),
                                screenOff, locked, frontBuf, g_gs_active_bid,
                                g_gs_cfg_gen, g_gs_applied_gen, &gIdx);
    if ((act == RW_GS_ACT_ENTER || act == RW_GS_ACT_SWITCH) && gIdx >= 0) {
        snprintf(targetBid, sizeof(targetBid), "%s", g_gs_cfg.games[gIdx].bundle_id);
        snprintf(g_gs_active_bid, sizeof(g_gs_active_bid), "%s", targetBid);
        g_gs_applied_gen = g_gs_cfg_gen;
        activeGame = g_gs_cfg.games[gIdx];
        showOverlay = !screenOff && !locked;
    } else if (act == RW_GS_ACT_EXIT) {
        snprintf(targetBid, sizeof(targetBid), "%s", g_gs_active_bid);
        g_gs_active_bid[0] = '\0';
        g_gs_applied_gen = g_gs_cfg_gen;
        showOverlay = false;
    } else if (g_gs_active_bid[0] != '\0' && !screenOff && !locked && !sentinelOff && !g_gs_disabled) {
        int curIdx = rw_gs_cfg_find(&g_gs_cfg, g_gs_active_bid);
        if (curIdx >= 0 && g_gs_cfg.games[curIdx].enabled) {
            activeGame = g_gs_cfg.games[curIdx];
            showOverlay = true;
        }
    }
    pthread_mutex_unlock(&g_gs_lock);

    if (act == RW_GS_ACT_ENTER || act == RW_GS_ACT_SWITCH) {
        NSString *nsBid = [NSString stringWithUTF8String:targetBid];
        if (nsBid != nil) {
            rw_da_log("[gamespace] %s(%s) bid=%s\n",
                      (act == RW_GS_ACT_ENTER) ? "enter" : "switch",
                      reason ? reason : "?", targetBid);
            rw_gs_spawn_ctl_async(@[@"gs-enter", nsBid]);
        }
    } else if (act == RW_GS_ACT_EXIT) {
        rw_da_log("[gamespace] exit(%s) prev=%s\n", reason ? reason : "?", targetBid);
        rw_gs_spawn_ctl_async(@[@"gs-exit"]);
    }

    rw_gs_set_system_aperture_suppressed(showOverlay && activeGame.fs_mode > RW_GS_FS_OFF);
    if (showOverlay) {
        rw_gs_overlay_show_for_game(&activeGame);
    } else {
        rw_gs_overlay_hide_immediately();
    }
}

static void
hook_sb_frontDisplayDidChange(id self, SEL _cmd, id display)
{
    void (*orig)(id, SEL, id) = __atomic_load_n(&orig_sb_frontDisplayDidChange, __ATOMIC_ACQUIRE);
    if (orig != NULL) {
        orig(self, _cmd, display);
    }
    if (!g_gs_disabled) {
        dispatch_async(dispatch_get_main_queue(), ^{
            rw_gs_reevaluate_on_main("front");
        });
    }
}

static void
rw_gs_install_hooks_locked(void)
{
    if (g_gs_disabled) {
        return;
    }
    if (!g_gs_hooked_front) {
        Class sbCls = objc_getClass("SpringBoard");
        if (sbCls != Nil) {
            g_gs_hooked_front = rw_da_hook_method(
                sbCls, "frontDisplayDidChange:",
                (IMP)hook_sb_frontDisplayDidChange,
                (IMP *)&orig_sb_frontDisplayDidChange, 3u, "v");
        }
    }
}

static void
rw_gs_start_monitors(void)
{
    if (g_gs_disabled || g_gs_monitors_installed) {
        return;
    }
    g_gs_monitors_installed = true;
    if (g_gs_ctl_queue == nil) {
        g_gs_ctl_queue = dispatch_queue_create("com.redwood.gamespace.ctl", DISPATCH_QUEUE_SERIAL);
    }
    pthread_mutex_lock(&g_gs_lock);
    rw_gs_reload_cfg_locked(false);
    rw_gs_load_initial_active_locked();
    bool hasStaleActive = (g_gs_active_bid[0] != '\0');
    pthread_mutex_unlock(&g_gs_lock);

    notify_register_dispatch("com.apple.springboard.hasBlankedScreen", &g_gs_blank_tok,
                             dispatch_get_main_queue(), ^(int token) {
        uint64_t state = 0;
        notify_get_state(token, &state);
        pthread_mutex_lock(&g_gs_lock);
        g_gs_screen_off = (state != 0);
        pthread_mutex_unlock(&g_gs_lock);
        rw_gs_reevaluate_on_main("blank");
    });
    if (g_gs_blank_tok >= 0) {
        uint64_t initBlank = 0;
        if (notify_get_state(g_gs_blank_tok, &initBlank) == NOTIFY_STATUS_OK) {
            pthread_mutex_lock(&g_gs_lock);
            g_gs_screen_off = (initBlank != 0);
            pthread_mutex_unlock(&g_gs_lock);
        }
    }

    notify_register_dispatch("com.apple.springboard.lockstate", &g_gs_lock_tok,
                             dispatch_get_main_queue(), ^(int token) {
        uint64_t state = 0;
        notify_get_state(token, &state);
        pthread_mutex_lock(&g_gs_lock);
        g_gs_locked = (state != 0);
        pthread_mutex_unlock(&g_gs_lock);
        rw_gs_reevaluate_on_main("lock");
    });
    if (g_gs_lock_tok >= 0) {
        uint64_t initLock = 0;
        if (notify_get_state(g_gs_lock_tok, &initLock) == NOTIFY_STATUS_OK) {
            pthread_mutex_lock(&g_gs_lock);
            g_gs_locked = (initLock != 0);
            pthread_mutex_unlock(&g_gs_lock);
        }
    }

    notify_register_dispatch(RW_NOTIFY_GAMESPACE, &g_gs_cfg_tok,
                             dispatch_get_main_queue(), ^(int token) {
        (void)token;
        pthread_mutex_lock(&g_gs_lock);
        rw_gs_reload_cfg_locked(true);
        pthread_mutex_unlock(&g_gs_lock);
        rw_gs_reevaluate_on_main("cfg");
    });

    g_gs_proc_obs = [[NSNotificationCenter defaultCenter]
        addObserverForName:@"SBApplicationProcessStateDidChange"
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *note) {
        (void)note;
        rw_gs_reevaluate_on_main("proc");
    }];

    g_gs_scene_obs = [[NSNotificationCenter defaultCenter]
        addObserverForName:UISceneDidActivateNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *note) {
        (void)note;
        rw_gs_reevaluate_on_main("scene");
        rw_gs_overlay_sync_orientation();
    }];
    [[NSNotificationCenter defaultCenter]
        addObserverForName:UIDeviceOrientationDidChangeNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *note) {
        (void)note;
        rw_gs_overlay_sync_orientation();
    }];
    notify_register_dispatch("com.redwood.gamespace.toggleDrawer", &g_gs_toggle_tok,
                             dispatch_get_main_queue(), ^(int token) {
        (void)token;
        rw_gs_overlay_toggle_drawer();
    });
    rw_da_log("[gamespace] monitors active (proc=%d scene=%d)\n",
              g_gs_proc_obs != nil ? 1 : 0, g_gs_scene_obs != nil ? 1 : 0);

    if (hasStaleActive) {
        rw_gs_reevaluate_on_main("boot_recover");
    }
}

/* ---- Game Space: in-game controls ---- */
static const char *const kRWGSUiConfPath = "/private/var/hakios/gamespace_ui.conf";
static const char *const kRWGSRmcAssetDir = "/var/jb/Applications/RedMagicControl.app";
static const double kRWGSPi = 3.14159265358979323846;

/* Reserve space outside the mask for the segmented edge and its glow. */
static const CGFloat kRWGSWingBoxW = 324.0;
static const CGFloat kRWGSTopX     = 242.0;
static const CGFloat kRWGSApexX    = 308.0;
static const CGFloat kRWGSApexFrac = 0.32;
static const CGFloat kRWGSBotX     = 180.0;
static const CGFloat kRWGSArcRad   = 36.0;

static bool
rw_gs_read_sysctl_str_buf(const char *name, char *buf, size_t sz)
{
    size_t len = sz - 1u;
    if (sysctlbyname(name, buf, &len, NULL, 0) != 0) {
        buf[0] = '\0';
        return false;
    }
    buf[len < sz ? len : sz - 1u] = '\0';
    return true;
}

static BOOL
rw_gs_load_double_swipe_pref(void)
{
    int fd = open(kRWGSUiConfPath, O_RDONLY | O_NOCTTY);
    if (fd < 0) {
        return NO;
    }
    char buf[128];
    ssize_t n = read(fd, buf, sizeof(buf) - 1);
    close(fd);
    if (n <= 0) {
        return NO;
    }
    buf[n] = '\0';
    return (strstr(buf, "double_swipe=1") != NULL);
}

static void
rw_gs_save_double_swipe_pref(BOOL enabled)
{
    char buf[64];
    int len = snprintf(buf, sizeof(buf), "double_swipe=%d\n", enabled ? 1 : 0);
    if (len <= 0) return;
    int fd = open(kRWGSUiConfPath, O_WRONLY | O_CREAT | O_TRUNC | O_NOCTTY, 0644);
    if (fd >= 0) {
        (void)write(fd, buf, (size_t)len);
        close(fd);
    }
}

// Rendered sRGB samples, not vendor design tokens. Rail colours are ordered
// from the broad shoulder to the narrow foot. Controls use a darker surface.
typedef struct {
    uint32_t accent, selected, rail[5];
} RWGSPalette;

static const RWGSPalette *rw_gs_palette(int mode)
{
    static const RWGSPalette palettes[] = {
        [RW_PERF_ECO]      = {0x53e7ef, 0x206d6c, {0x82fff0,0x60faf6,0x6efafd,0x6aa2fd,0x718ae9}},
        [RW_PERF_BALANCED] = {0xffc331, 0x674f06, {0xffeb60,0xffea59,0xffce5a,0xffa649,0xdd984a}},
        [RW_PERF_RISE]     = {0xff4552, 0x541414, {0xff9289,0xff665f,0xfa4f59,0xfc2c59,0xe91c59}},
        [RW_PERF_DIABLO]   = {0xff713b, 0x6a3316, {0xffb39b,0xfe8158,0xff683f,0xdc4130,0xc82e2a}},
    };
    return &palettes[mode >= 0 && mode <= 3 ? mode : RW_PERF_BALANCED];
}

static UIColor *rw_gs_color(uint32_t rgb)
{
    return [UIColor colorWithRed:(rgb >> 16) / 255.0 green:((rgb >> 8) & 255) / 255.0
                            blue:(rgb & 255) / 255.0 alpha:1.0];
}

static UIColor *rw_gs_theme_color(int mode)
{
    return rw_gs_color(rw_gs_palette(mode)->accent);
}

static NSString *
rw_gs_mode_title(int mode)
{
    switch (mode) {
    case RW_PERF_ECO:      return @"省电";
    case RW_PERF_BALANCED: return @"均衡";
    case RW_PERF_RISE:     return @"觉醒";
    case RW_PERF_DIABLO:   return @"破坏神";
    default:               return @"均衡";
    }
}

static NSString *
rw_gs_mode_asset_name(int mode)
{
    switch (mode) {
    case RW_PERF_ECO:      return @"rmc_mode_balanced@3x.png";
    case RW_PERF_BALANCED: return @"rmc_mode_perf@3x.png";
    case RW_PERF_RISE:     return @"rmc_mode_gaming@3x.png";
    case RW_PERF_DIABLO:   return @"rmc_mode_diablo@3x.png";
    default:               return @"rmc_mode_perf@3x.png";
    }
}

static UIImage *
rw_gs_load_rmc_asset(NSString *fileName)
{
    static NSMutableDictionary<NSString *, UIImage *> *cache = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [[NSMutableDictionary alloc] init];
    });
    UIImage *cached = cache[fileName];
    if (cached != nil) {
        return cached;
    }
    NSString *fullPath = [NSString stringWithFormat:@"%s/%@", kRWGSRmcAssetDir, fileName];
    UIImage *img = [UIImage imageWithContentsOfFile:fullPath];
    if (img != nil) {
        cache[fileName] = img;
    }
    return img;
}

static NSString *
rw_gs_fan_policy_title(int policy)
{
    switch (policy) {
    case RW_FAN_POLICY_OFF:    return @"已停转";
    case RW_FAN_POLICY_QUIET:  return @"静音温控";
    case RW_FAN_POLICY_AUTO:   return @"智能温控";
    case RW_FAN_POLICY_MANUAL: return @"手动定速";
    default:                   return @"智能温控";
    }
}

static NSString *
rw_gs_rgb_short_title(int mode)
{
    switch (mode) {
    case 0: return @"关灯";
    case 1: return @"常亮";
    case 2: return @"呼吸";
    case 3: return @"幻彩";
    case 4: return @"流光";
    case 5: return @"霓虹";
    default: return @"灯效";
    }
}

static NSString *
rw_gs_fs_short_title(int fsMode)
{
    return (fsMode > RW_GS_FS_OFF) ? @"禁灵动岛" : @"灵动岛开";
}

static void
rw_gs_haptic(UIImpactFeedbackStyle style)
{
    UIImpactFeedbackGenerator *gen = [[UIImpactFeedbackGenerator alloc] initWithStyle:style];
    [gen impactOccurred];
}

#include "RWGameSpaceGlyphs.h"

static UIBezierPath *
rw_gs_wing_polygon_path(CGFloat h, BOOL isRight, BOOL chamfered)
{
    if (!chamfered) {
        return [UIBezierPath bezierPathWithRoundedRect:CGRectMake(0.0, 0.0, kRWGSWingBoxW, h) cornerRadius:20.0];
    }
    CGFloat apexY = floor(h * kRWGSApexFrac);
    CGFloat topX = isRight ? (kRWGSWingBoxW - kRWGSTopX) : kRWGSTopX;
    CGFloat apexX = isRight ? (kRWGSWingBoxW - kRWGSApexX) : kRWGSApexX;
    CGFloat botX = isRight ? (kRWGSWingBoxW - kRWGSBotX) : kRWGSBotX;
    CGFloat edgeX = isRight ? kRWGSWingBoxW : 0.0;

    CGMutablePathRef mp = CGPathCreateMutable();
    CGPathMoveToPoint(mp, NULL, edgeX, 0.0);
    CGPathAddLineToPoint(mp, NULL, topX, 0.0);
    CGPathAddArcToPoint(mp, NULL, apexX, apexY, botX, h, kRWGSArcRad);
    CGPathAddLineToPoint(mp, NULL, botX, h);
    CGPathAddLineToPoint(mp, NULL, edgeX, h);
    CGPathCloseSubpath(mp);
    UIBezierPath *bp = [UIBezierPath bezierPathWithCGPath:mp];
    CGPathRelease(mp);
    return bp;
}

static void
rw_gs_rgb_components(UIColor *c, CGFloat *r, CGFloat *g, CGFloat *b)
{
    CGFloat a = 1.0;
    if (c == nil || ![c getRed:r green:g blue:b alpha:&a]) {
        *r = 0.92; *g = 0.72; *b = 0.18;
    }
}

/* Horizontal sections of the same rounded spine as the wing mask. */
static CGFloat rw_gs_rail_x(CGFloat y, CGFloat h)
{
    CGFloat apex = floor(h * kRWGSApexFrac);
    CGFloat up = (kRWGSApexX - kRWGSTopX) / apex;
    CGFloat down = (kRWGSBotX - kRWGSApexX) / (h - apex);
    CGFloat a = atan(up), b = atan(down);
    CGFloat tangent = kRWGSArcRad * tan((a - b) / 2);
    CGFloat y0 = apex - tangent * cos(a), y1 = apex + tangent * cos(b);
    if (y < y0) return kRWGSTopX + up * y;
    if (y > y1) return kRWGSBotX + down * (y - h);
    CGFloat dy = y - (y0 + kRWGSArcRad * sin(a));
    return kRWGSApexX - tangent * sin(a) - kRWGSArcRad * cos(a)
        + sqrt(fmax(0, kRWGSArcRad * kRWGSArcRad - dy * dy));
}

enum { RWGSRailCount = 17 };
@interface RWGSFrequencyRail : UIView
- (void)configureRight:(BOOL)right mode:(int)mode;
- (void)showFraction:(CGFloat)fraction;
@end

@implementation RWGSFrequencyRail {
    CAShapeLayer *_cells[RWGSRailCount];
    UIColor *_lit[RWGSRailCount];
    UIColor *_dark;
    CGFloat _fraction;
    int _count;
}
- (void)configureRight:(BOOL)right mode:(int)mode
{
    CGFloat h = self.bounds.size.height, pitch = h / RWGSRailCount;
    const uint32_t *stops = rw_gs_palette(mode)->rail;
    _dark = [UIColor colorWithWhite:0.15 alpha:0.88];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (int i = 0; i < RWGSRailCount; i++) {
        CGFloat top = i * pitch + 1.3, bottom = (i + 1) * pitch - 1.3;
        CGFloat mid = rw_gs_rail_x((top + bottom) / 2, h);
        if (right) mid = self.bounds.size.width - mid;
        CAShapeLayer *cell = _cells[i];
        if (!cell) {
            cell = _cells[i] = [CAShapeLayer layer];
            cell.contentsScale = UIScreen.mainScreen.scale;
            cell.strokeColor = [UIColor colorWithWhite:0.045 alpha:0.9].CGColor;
            cell.lineWidth = 1;
            cell.lineJoin = kCALineJoinRound;
            [self.layer addSublayer:cell];
        }
        cell.frame = CGRectMake(mid - 22, top - 1, 44, pitch);
        UIBezierPath *path = [UIBezierPath bezierPath];
        for (int side = 0; side < 2; side++) {
            for (int j = 0; j <= 8; j++) {
                CGFloat y = top + (bottom - top) * (side ? 8-j : j) / 8;
                CGFloat x = rw_gs_rail_x(y, h);
                if (right) x = self.bounds.size.width - x;
                CGFloat half = 11.5 - 8.5 * y / h;
                CGPoint pt = CGPointMake(x - mid + 22 + (side ? half : -half), y - top + 1);
                if (!side && !j) [path moveToPoint:pt];
                else [path addLineToPoint:pt];
            }
        }
        [path closePath];
        cell.path = path.CGPath;
        CGFloat t = i * 4.0 / (RWGSRailCount - 1);
        int j = MIN((int)t, 3);
        CGFloat f = t - j, r, g, b, r1, g1, b1;
        rw_gs_rgb_components(rw_gs_color(stops[j]), &r, &g, &b);
        rw_gs_rgb_components(rw_gs_color(stops[j+1]), &r1, &g1, &b1);
        _lit[i] = [UIColor colorWithRed:r+(r1-r)*f green:g+(g1-g)*f blue:b+(b1-b)*f alpha:1];
        cell.shadowColor = _lit[i].CGColor;
        cell.shadowPath = path.CGPath;
        cell.shadowOffset = CGSizeZero;
        cell.shadowRadius = 5;
        cell.shadowOpacity = 0;
        cell.fillColor = _dark.CGColor;
    }
    [CATransaction commit];
    _count = -1;
    [self showFraction:_fraction];
}
- (void)showFraction:(CGFloat)fraction
{
    _fraction = fraction;
    int n = (int)lround(fraction * RWGSRailCount);
    if (!_cells[0] || n == _count) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    int start = _count < 0 ? 0 : _count;
    for (int i = 0; i < RWGSRailCount; i++) {
        int level = RWGSRailCount - i;
        CAShapeLayer *cell = _cells[i];
        if (_count >= 0 && (level <= start) == (level <= n) && level != n && level != start) continue;
        UIColor *target = level <= n ? _lit[i] : _dark;
        if (level == n) {
            CGFloat r, g, b;
            rw_gs_rgb_components(target, &r, &g, &b);
            target = [UIColor colorWithRed:0.18 + r*0.82 green:0.18 + g*0.82 blue:0.18 + b*0.82 alpha:1];
        }
        CGColorRef previous = ((CAShapeLayer *)cell.presentationLayer).fillColor ?: cell.fillColor;
        CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"fillColor"];
        fade.fromValue = (__bridge id)previous;
        fade.toValue = (id)target.CGColor;
        fade.beginTime = CACurrentMediaTime() + 0.16 * abs(level - start) / fmax(1, abs(n-start));
        fade.duration = 0.13;
        fade.fillMode = kCAFillModeBackwards;
        cell.fillColor = target.CGColor;
        cell.shadowOpacity = level == n ? 0.65f : (level < n ? 0.32f : 0);
        if (UIAccessibilityIsReduceMotionEnabled()) [cell removeAnimationForKey:@"rwgs.level"];
        else [cell addAnimation:fade forKey:@"rwgs.level"];
    }
    [CATransaction commit];
    _count = n;
}
@end

static UIImage *
rw_gs_disc_base(CGSize sz, UIColor *theme)
{
    CGFloat tr, tg, tb;
    rw_gs_rgb_components(theme, &tr, &tg, &tb);
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.opaque = NO;
    fmt.scale = 3.0;
    UIGraphicsImageRenderer *ren = [[UIGraphicsImageRenderer alloc] initWithSize:sz format:fmt];
    return [ren imageWithActions:^(UIGraphicsImageRendererContext *rctx) {
        CGContextRef ctx = rctx.CGContext;
        CGFloat cx = sz.width * 0.5;
        CGFloat cy = sz.height * 0.52;

        /* 1. Soft perspective-squashed radial plasma bloom */
        CGContextSaveGState(ctx);
        CGContextTranslateCTM(ctx, cx, cy);
        CGContextScaleCTM(ctx, 1.0, 0.38);
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGFloat gColors[12] = {
            tr, tg, tb, 0.12,
            tr, tg, tb, 0.08,
            tr, tg, tb, 0.0
        };
        CGFloat locs[3] = { 0.0, 0.48, 1.0 };
        CGGradientRef grad = CGGradientCreateWithColorComponents(cs, gColors, locs, 3);
        CGContextDrawRadialGradient(ctx, grad, CGPointZero, 2.0, CGPointZero, sz.width * 0.50, 0);
        CGGradientRelease(grad);
        CGColorSpaceRelease(cs);
        CGContextRestoreGState(ctx);

        /* 2. Three thin concentric perspective orbital rings */
        const CGFloat rxs[3] = { sz.width * 0.44, sz.width * 0.34, sz.width * 0.22 };
        const CGFloat rys[3] = { 16.5, 12.6, 8.2 };
        const CGFloat rAs[3] = { 0.28, 0.44, 0.32 };
        for (int k = 0; k < 3; k++) {
            CGRect er = CGRectMake(cx - rxs[k], cy - rys[k], rxs[k] * 2.0, rys[k] * 2.0);
            CGContextBeginPath(ctx);
            CGContextAddEllipseInRect(ctx, er);
            CGContextSetLineWidth(ctx, (k == 1) ? 1.1 : 0.8);
            CGContextSetRGBStrokeColor(ctx, tr, tg, tb, rAs[k]);
            CGContextStrokePath(ctx);
        }

    }];
}

/* Draw the tapered sweep once in its own circular plane. Only that plane's
 * child rotates. The projection, base rings and caption remain stationary. */
static UIImage *rw_gs_orbit(UIColor *theme, BOOL inner)
{
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(112, 112)];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *rctx) {
        CGContextRef c = rctx.CGContext;
        CGContextTranslateCTM(c, 56, 56);
        CGFloat r, g, b;
        rw_gs_rgb_components(theme, &r, &g, &b);
        CGFloat radius = inner ? 32 : 46;
        CGFloat sweep = (inner ? -1.18 : 1.45) * kRWGSPi;
        CGContextSetLineCap(c, kCGLineCapRound);
        for (int pass = 0; pass < 2; pass++) {
            for (int i = 0; i < 90; i++) {
                CGFloat t = (i + 1) / 90.0;
                CGFloat a = (t - 1) * sweep;
                CGFloat f = t * t;
                CGFloat mix = pass ? 0.28 * f : 0;
                CGContextBeginPath(c);
                CGContextMoveToPoint(c, radius * cos(a - sweep/90), radius * sin(a - sweep/90));
                CGContextAddLineToPoint(c, radius * cos(a), radius * sin(a));
                CGContextSetLineWidth(c, (inner ? 0.65 : 1) * (pass ? 1.5 + 8*f : 4 + 12*f));
                CGContextSetRGBStrokeColor(c, r+(1-r)*mix, g+(1-g)*mix, b+(1-b)*mix,
                                           pass ? 0.05 + 0.82*f : 0.04*f);
                CGContextStrokePath(c);
            }
        }
    }];
}

@interface RWGSDisc : UIImageView
- (void)applyTheme:(UIColor *)theme;
- (void)animateForGPU:(BOOL)gpu;
- (void)stop;
@end

@implementation RWGSDisc {
    UIImageView *_rings[2];
}
- (instancetype)initWithFrame:(CGRect)frame
{
    if ((self = [super initWithFrame:frame])) {
        for (int i = 0; i < 2; i++) {
            UIView *plane = [[UIView alloc] initWithFrame:CGRectMake(0,0,112,112)];
            plane.center = CGPointMake(56, i ? 17 : 29);
            plane.transform = CGAffineTransformMakeScale(1, 0.33);
            _rings[i] = [[UIImageView alloc] initWithFrame:plane.bounds];
            [plane addSubview:_rings[i]];
            [self addSubview:plane];
        }
    }
    return self;
}
- (void)applyTheme:(UIColor *)theme
{
    self.image = rw_gs_disc_base(self.bounds.size, theme);
    for (int i = 0; i < 2; i++) _rings[i].image = rw_gs_orbit(theme, i != 0);
}
- (void)animateForGPU:(BOOL)gpu
{
    if (UIAccessibilityIsReduceMotionEnabled()) return;
    for (int i = 0; i < 2; i++) {
        CABasicAnimation *spin = [CABasicAnimation animationWithKeyPath:@"transform.rotation.z"];
        CGFloat phase = (gpu ? 0.8 : 0.15) * kRWGSPi + i * kRWGSPi;
        spin.fromValue = @(phase);
        spin.toValue = @(phase + (i ? -2 : 2) * kRWGSPi);
        spin.duration = (gpu ? 2.1 : 2.4) * (i ? 0.66 : 1.0);
        spin.repeatCount = HUGE_VALF;
        spin.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];
        [_rings[i].layer addAnimation:spin forKey:@"rwgs.orbit"];
    }
}
- (void)stop
{
    for (int i = 0; i < 2; i++) [_rings[i].layer removeAnimationForKey:@"rwgs.orbit"];
}
@end

/* 1. Smoked Translucent Glass Mode Card (real metallic PNG emblem + label OUTSIDE below) */
@interface RWGameSpaceModeCard : UIControl
- (instancetype)initWithFrame:(CGRect)frame mode:(int)mode title:(NSString *)title;
- (void)applySelected:(BOOL)selected theme:(UIColor *)theme;
@end

@implementation RWGameSpaceModeCard {
    UIView *_box;
    UIImageView *_iconView;
    UILabel *_titleLbl;
    UIView *_level[4];
    int _mode;
}

- (instancetype)initWithFrame:(CGRect)frame mode:(int)mode title:(NSString *)title
{
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        CGFloat w = frame.size.width;
        CGFloat boxH = 46.0;

        _box = [[UIView alloc] initWithFrame:CGRectMake(0.0, 0.0, w, boxH)];
        _box.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.13];
        _box.layer.cornerRadius = 11.0;
        _box.layer.cornerCurve = kCACornerCurveContinuous;
        _box.layer.borderWidth = 0.0;
        _box.userInteractionEnabled = NO;
        [self addSubview:_box];

        UIImage *asset = rw_gs_load_rmc_asset(rw_gs_mode_asset_name(mode));
        _mode = mode;
        CGFloat iconSz = asset ? 38.0 : 25.0;
        _iconView = [[UIImageView alloc] initWithFrame:CGRectMake(floor((w - iconSz) * 0.5) - 19, floor((boxH - iconSz) * 0.5), iconSz, iconSz)];
        _iconView.contentMode = UIViewContentModeScaleAspectFit;
        _iconView.image = asset
            ? [asset imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal]
            : rw_gs_glyph((RWGSGlyph)(GSEco + mode), 22);
        _iconView.tintColor = [UIColor whiteColor];
        _iconView.userInteractionEnabled = NO;
        [_box addSubview:_iconView];

        /* One to four slanted marks encode the preset index, not live load. */
        for (int i = 0; i < 4; i++) {
            UIView *mark = [[UIView alloc] initWithFrame:CGRectMake(57 + 8 * i, 17, 5, 12)];
            mark.transform = CGAffineTransformMake(1, 0, -0.24, 1, 0, 0);
            [_box addSubview:mark];
            _level[i] = mark;
        }
        _titleLbl = [[UILabel alloc] initWithFrame:CGRectMake(0.0, boxH + 4.0, w, 15.0)];
        _titleLbl.text = title;
        self.isAccessibilityElement = YES;
        self.accessibilityLabel = title;
        _titleLbl.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightMedium];
        _titleLbl.textColor = [UIColor colorWithWhite:0.80 alpha:1.0];
        _titleLbl.textAlignment = NSTextAlignmentCenter;
        _titleLbl.userInteractionEnabled = NO;
        [self addSubview:_titleLbl];
    }
    return self;
}

- (void)setHighlighted:(BOOL)highlighted
{
    [super setHighlighted:highlighted];
    [UIView animateWithDuration:0.08 animations:^{
        self->_box.transform = highlighted ? CGAffineTransformMakeScale(0.95, 0.95) : CGAffineTransformIdentity;
        self.alpha = highlighted ? 0.80 : 1.0;
    }];
}

- (void)applySelected:(BOOL)selected theme:(UIColor *)theme
{
    self.selected = selected;
    self.accessibilityTraits = UIAccessibilityTraitButton | (selected ? UIAccessibilityTraitSelected : 0);
    UIColor *bg = selected
        ? [theme colorWithAlphaComponent:0.18]
        : [UIColor colorWithWhite:1.0 alpha:0.13];
    CGColorRef border = selected
        ? [theme colorWithAlphaComponent:0.64].CGColor
        : [UIColor clearColor].CGColor;
    [UIView animateWithDuration:0.16 animations:^{
        self->_box.backgroundColor = bg;
        self->_box.layer.borderWidth = selected ? 0.85 : 0.0;
        self->_box.layer.borderColor = border;
        self->_iconView.alpha = selected ? 1.0 : 0.78;
        for (int i = 0; i < 4; i++) {
            self->_level[i].backgroundColor = i > self->_mode
                ? [UIColor colorWithWhite:1 alpha:0.16]
                : (selected ? theme : [UIColor colorWithWhite:1 alpha:0.65]);
        }
        self->_titleLbl.textColor = selected ? [UIColor whiteColor] : [UIColor colorWithWhite:0.78 alpha:1.0];
    }];
}

@end

/* Right-hand controls keep a larger hit area around the icon and caption. */
@interface RWGameSpaceQuickTile : UIControl
@property(nonatomic, readonly) UIImageView *iconView;
- (instancetype)initWithFrame:(CGRect)frame title:(NSString *)title glyph:(RWGSGlyph)glyph;
- (void)setTitleText:(NSString *)title;
- (void)applyActive:(BOOL)active theme:(UIColor *)theme;
@end

@implementation RWGameSpaceQuickTile {
    UIView *_box;
    UIImageView *_iconView;
    UILabel *_titleLbl;
}

- (instancetype)initWithFrame:(CGRect)frame title:(NSString *)title glyph:(RWGSGlyph)glyph
{
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        CGFloat w = frame.size.width;
        CGFloat boxSz = 42.0;
        CGFloat bx = floor((w - boxSz) * 0.5);

        _box = [[UIView alloc] initWithFrame:CGRectMake(bx, 0.0, boxSz, boxSz)];
        _box.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14];
        _box.layer.cornerRadius = 9.0;
        _box.layer.cornerCurve = kCACornerCurveContinuous;
        _box.layer.borderWidth = 0.0;
        _box.userInteractionEnabled = NO;
        [self addSubview:_box];

        _iconView = [[UIImageView alloc] initWithFrame:CGRectMake(9, 9, 24, 24)];
        _iconView.contentMode = UIViewContentModeScaleAspectFit;
        _iconView.image = rw_gs_glyph(glyph, 24);
        _iconView.tintColor = [UIColor colorWithWhite:0.90 alpha:1.0];
        _iconView.userInteractionEnabled = NO;
        [_box addSubview:_iconView];

        _titleLbl = [[UILabel alloc] initWithFrame:CGRectMake(-4.0, boxSz + 4.0, w + 8.0, 13.0)];
        _titleLbl.text = title;
        self.isAccessibilityElement = YES;
        self.accessibilityLabel = title;
        _titleLbl.font = [UIFont systemFontOfSize:9.5 weight:UIFontWeightMedium];
        _titleLbl.textColor = [UIColor colorWithWhite:0.80 alpha:1.0];
        _titleLbl.textAlignment = NSTextAlignmentCenter;
        _titleLbl.adjustsFontSizeToFitWidth = YES;
        _titleLbl.minimumScaleFactor = 0.80;
        _titleLbl.userInteractionEnabled = NO;
        [self addSubview:_titleLbl];
    }
    return self;
}

- (void)setTitleText:(NSString *)title
{
    _titleLbl.text = title;
    self.accessibilityLabel = title;
}

- (void)setHighlighted:(BOOL)highlighted
{
    [super setHighlighted:highlighted];
    [UIView animateWithDuration:0.08 animations:^{
        self->_box.transform = highlighted ? CGAffineTransformMakeScale(0.92, 0.92) : CGAffineTransformIdentity;
        self.alpha = highlighted ? 0.80 : 1.0;
    }];
}

- (void)applyActive:(BOOL)active theme:(UIColor *)theme
{
    self.selected = active;
    self.accessibilityTraits = UIAccessibilityTraitButton | (active ? UIAccessibilityTraitSelected : 0);
    UIColor *bg = active
        ? theme
        : [UIColor colorWithWhite:1.0 alpha:0.14];
    CGColorRef border = active
        ? [theme colorWithAlphaComponent:0.62].CGColor
        : [UIColor clearColor].CGColor;
    [UIView animateWithDuration:0.16 animations:^{
        self->_box.backgroundColor = bg;
        self->_box.layer.borderWidth = active ? 0.5 : 0.0;
        self->_box.layer.borderColor = border;
        self->_iconView.tintColor = active ? [UIColor whiteColor] : [UIColor colorWithWhite:0.74 alpha:1.0];
        self->_titleLbl.textColor = active ? [UIColor whiteColor] : [UIColor colorWithWhite:0.78 alpha:1.0];
    }];
}

@end

/* 3. Tapered Wing Axis Divider (`────── CPU ──────` / `────── GPU ──────`) */
@interface RWGameSpaceAxisLabel : UIView
- (instancetype)initWithFrame:(CGRect)frame caption:(NSString *)caption;
- (void)applyTheme:(UIColor *)theme;
@end

@implementation RWGameSpaceAxisLabel {
    CAGradientLayer *_leftLine;
    CAGradientLayer *_rightLine;
    UILabel *_lbl;
    NSString *_caption;
}

- (instancetype)initWithFrame:(CGRect)frame caption:(NSString *)caption
{
    self = [super initWithFrame:frame];
    if (self) {
        self.userInteractionEnabled = NO;
        _caption = caption;
        CGFloat w = frame.size.width;
        CGFloat h = frame.size.height;
        CGFloat midY = floor(h * 0.5);

        _leftLine = [CAGradientLayer layer];
        _leftLine.frame = CGRectMake(0.0, midY, w * 0.5 - 20.0, 1.0);
        _leftLine.startPoint = CGPointMake(0.0, 0.5);
        _leftLine.endPoint = CGPointMake(1.0, 0.5);
        [self.layer addSublayer:_leftLine];

        _rightLine = [CAGradientLayer layer];
        _rightLine.frame = CGRectMake(w * 0.5 + 20.0, midY, w * 0.5 - 20.0, 1.0);
        _rightLine.startPoint = CGPointMake(0.0, 0.5);
        _rightLine.endPoint = CGPointMake(1.0, 0.5);
        [self.layer addSublayer:_rightLine];

        _lbl = [[UILabel alloc] initWithFrame:CGRectMake(w * 0.5 - 20.0, 0.0, 40.0, h)];
        _lbl.textAlignment = NSTextAlignmentCenter;
        [self addSubview:_lbl];
        [self applyTheme:[UIColor colorWithRed:0.92 green:0.72 blue:0.18 alpha:1.0]];
    }
    return self;
}

- (void)applyTheme:(UIColor *)theme
{
    _leftLine.colors = @[ (id)[theme colorWithAlphaComponent:0.0].CGColor,
                          (id)[theme colorWithAlphaComponent:0.72].CGColor ];
    _rightLine.colors = @[ (id)[theme colorWithAlphaComponent:0.72].CGColor,
                           (id)[theme colorWithAlphaComponent:0.0].CGColor ];
    _lbl.attributedText = [[NSAttributedString alloc] initWithString:_caption
        attributes:@{
            NSFontAttributeName: [UIFont systemFontOfSize:9.5 weight:UIFontWeightBold],
            NSForegroundColorAttributeName: theme,
            NSKernAttributeName: @1.2
        }];
}

@end

/* Chamfered performance and cooling selectors. */
@interface RWGameSpaceHexPill : UIControl
- (instancetype)initWithFrame:(CGRect)frame title:(NSString *)title;
- (void)setTitleText:(NSString *)title;
- (void)applyTheme:(UIColor *)theme;
@end

@implementation RWGameSpaceHexPill {
    CAShapeLayer *_shape;
    UILabel *_titleLbl;
    UIImageView *_chev;
}

- (instancetype)initWithFrame:(CGRect)frame title:(NSString *)title
{
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        CGFloat w = frame.size.width;
        CGFloat h = frame.size.height;
        CGFloat ch = 9.0;

        UIBezierPath *path = [UIBezierPath bezierPath];
        [path moveToPoint:CGPointMake(ch, 1.0)];
        [path addLineToPoint:CGPointMake(w - ch, 1.0)];
        [path addLineToPoint:CGPointMake(w - 1.0, h * 0.5)];
        [path addLineToPoint:CGPointMake(w - ch, h - 1.0)];
        [path addLineToPoint:CGPointMake(ch, h - 1.0)];
        [path addLineToPoint:CGPointMake(1.0, h * 0.5)];
        [path closePath];

        _shape = [CAShapeLayer layer];
        _shape.path = path.CGPath;
        _shape.fillColor = [UIColor colorWithRed:0.03 green:0.04 blue:0.06 alpha:0.86].CGColor;
        _shape.lineWidth = 1.25;
        _shape.lineJoin = kCALineJoinRound;
        [self.layer addSublayer:_shape];

        _titleLbl = [[UILabel alloc] initWithFrame:CGRectMake(8.0, 0.0, w - 16.0, h)];
        _titleLbl.text = title;
        _titleLbl.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
        _titleLbl.textColor = [UIColor whiteColor];
        _titleLbl.textAlignment = NSTextAlignmentCenter;
        _titleLbl.adjustsFontSizeToFitWidth = YES;
        _titleLbl.minimumScaleFactor = 0.80;
        _titleLbl.userInteractionEnabled = NO;
        [self addSubview:_titleLbl];

        _chev = [[UIImageView alloc] initWithFrame:CGRectMake(floor((w - 12.0) * 0.5), h + 1.0, 12.0, 7.0)];
        _chev.contentMode = UIViewContentModeScaleToFill;
        _chev.image = rw_gs_glyph(GSFold, 12);
        _chev.tintColor = [UIColor colorWithWhite:0.92 alpha:0.88];
        _chev.userInteractionEnabled = NO;
        [self addSubview:_chev];
    }
    return self;
}

- (void)setTitleText:(NSString *)title
{
    _titleLbl.text = title;
}

- (void)setHighlighted:(BOOL)highlighted
{
    [super setHighlighted:highlighted];
    [UIView animateWithDuration:0.08 animations:^{
        self.transform = highlighted ? CGAffineTransformMakeScale(0.95, 0.95) : CGAffineTransformIdentity;
        self.alpha = highlighted ? 0.78 : 1.0;
    }];
}

- (void)applyTheme:(UIColor *)theme
{
    _shape.strokeColor = [theme colorWithAlphaComponent:0.88].CGColor;
    _chev.tintColor = [UIColor colorWithWhite:0.94 alpha:0.88];
}

@end

/* Mirrored scales taper towards the two lower bevels. */
enum { kRWGSFineBars = 15 };

@interface RWGameSpaceFineBar : UIView
- (instancetype)initWithFrame:(CGRect)frame right:(BOOL)right;
@property (nonatomic, assign) BOOL interactive;
@property (nonatomic, readonly) BOOL tracking;
@property (nonatomic, copy) void (^onValuePicked)(CGFloat frac, BOOL ended);
- (void)setValue:(CGFloat)frac;
@end

@implementation RWGameSpaceFineBar {
    UIView *_bars[kRWGSFineBars];
}

- (instancetype)initWithFrame:(CGRect)frame right:(BOOL)right
{
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        CGFloat w = frame.size.width;
        CGFloat h = frame.size.height;
        CGFloat step = h / kRWGSFineBars;
        for (int i = 0; i < kRWGSFineBars; i++) {
            CGFloat length = 10 + (w - 12) * i / (kRWGSFineBars - 1);
            CGFloat x = right ? w - length - 1 : 1;
            CGFloat y = h - (i + 1) * step;
            UIView *b = [[UIView alloc] initWithFrame:CGRectMake(x, y, length, step * 0.60)];
            b.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.18];
            b.userInteractionEnabled = NO;
            [self addSubview:b];
            _bars[i] = b;
        }
    }
    return self;
}

- (void)setValue:(CGFloat)frac
{
    CGFloat f = frac;
    if (f < 0.0) f = 0.0;
    if (f > 1.0) f = 1.0;
    int lit = (f <= 0.005) ? 0 : (int)ceil(f * (CGFloat)kRWGSFineBars);
    if (lit > kRWGSFineBars) lit = kRWGSFineBars;
    for (int i = 0; i < kRWGSFineBars; i++) {
        _bars[i].backgroundColor = (i < lit)
            ? [UIColor colorWithWhite:0.97 alpha:0.96]
            : [UIColor colorWithWhite:1.0 alpha:0.18];
    }
}

- (void)_dispatchTouch:(UITouch *)touch ended:(BOOL)ended
{
    if (!_interactive || touch == nil || _onValuePicked == nil) return;
    CGPoint pt = [touch locationInView:self];
    CGFloat h = self.bounds.size.height;
    if (h <= 1.0) return;
    CGFloat frac = 1.0 - (pt.y / h);
    if (frac < 0.0) frac = 0.0;
    if (frac > 1.0) frac = 1.0;
    [self setValue:frac];
    _onValuePicked(frac, ended);
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event
{
    (void)event;
    _tracking = _interactive;
    if (_interactive) [self _dispatchTouch:[touches anyObject] ended:NO];
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event
{
    (void)event;
    if (_interactive) [self _dispatchTouch:[touches anyObject] ended:NO];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event
{
    (void)event;
    _tracking = NO;
    if (_interactive) [self _dispatchTouch:[touches anyObject] ended:YES];
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event
{
    _tracking = NO;
    [super touchesCancelled:touches withEvent:event];
}
@end

/* 6. Direct-touch Pure Monochrome Edge Pill Grabber (NO red stripe, case-friendly 56x168pt zone) */
static int g_gs_handle_down_logged = 0;

@interface RWGameSpaceHandleView : UIView
@property (nonatomic, weak) UIView *coordSpaceView;
@property (nonatomic, weak) UIView *pillView;
@property (nonatomic, assign) BOOL swipeArmed;
@property (nonatomic, copy) void (^onSwipeInward)(void);
@property (nonatomic, copy) void (^onTapWhileArmed)(void);
@property (nonatomic, copy) void (^onVisualState)(int state);
@end

@implementation RWGameSpaceHandleView {
    UITouch *_activeTouch;
    CGPoint _startPt;
    CGFloat _maxDx;
    BOOL _fired;
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event
{
    (void)event;
    UITouch *t = [touches anyObject];
    if (t == nil) return;
    _activeTouch = t;
    _startPt = [t locationInView:_coordSpaceView ?: self];
    _maxDx = 0.0;
    _fired = NO;
    if (g_gs_handle_down_logged < 12) {
        g_gs_handle_down_logged++;
        rw_da_log("[gamespace] handle_down x=%.1f y=%.1f armed=%d\n",
                  _startPt.x, _startPt.y, _swipeArmed ? 1 : 0);
    }
    if (!_swipeArmed && _onVisualState != nil) {
        _onVisualState(2);
    }
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event
{
    (void)event;
    if (_activeTouch == nil || ![touches containsObject:_activeTouch]) return;
    CGPoint cur = [_activeTouch locationInView:_coordSpaceView ?: self];
    CGFloat dx = cur.x - _startPt.x;
    CGFloat dy = fabs(cur.y - _startPt.y);
    if (dx > _maxDx) _maxDx = dx;
    if (!_fired && _pillView != nil) {
        CGFloat pull = (dx > 0.0) ? fmin(dx * 0.28, 9.0) : 0.0;
        CGFloat sx = _swipeArmed ? 1.16 : 1.08;
        _pillView.transform = CGAffineTransformTranslate(CGAffineTransformMakeScale(sx, 1.03), pull, 0.0);
    }
    if (!_fired && dx >= 10.0 && dx >= dy * 0.45) {
        _fired = YES;
        if (_onSwipeInward != nil) _onSwipeInward();
    }
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event
{
    (void)event;
    if (_activeTouch == nil || ![touches containsObject:_activeTouch]) return;
    CGPoint cur = [_activeTouch locationInView:_coordSpaceView ?: self];
    CGFloat dx = cur.x - _startPt.x;
    CGFloat dy = fabs(cur.y - _startPt.y);
    if (dx > _maxDx) _maxDx = dx;
    if (!_fired) {
        if ((dx >= 8.0 || _maxDx >= 10.0) && fmax(dx, _maxDx) >= dy * 0.40) {
            _fired = YES;
            if (_onSwipeInward != nil) _onSwipeInward();
        } else if (_swipeArmed && hypot(dx, dy) < 22.0) {
            _fired = YES;
            if (_onTapWhileArmed != nil) _onTapWhileArmed();
        }
    }
    _activeTouch = nil;
    if (_onVisualState != nil) _onVisualState(_swipeArmed ? 1 : 0);
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event
{
    (void)event;
    if (_activeTouch != nil && ![touches containsObject:_activeTouch]) return;
    _activeTouch = nil;
    _fired = NO;
    if (_onVisualState != nil) _onVisualState(_swipeArmed ? 1 : 0);
}

@end

@interface RWGameSpaceOverlayWindow : UIWindow
@property (nonatomic, weak) UIView *handleHitView;
@property (nonatomic, assign) BOOL drawerOpen;
@end

@implementation RWGameSpaceOverlayWindow

+ (BOOL)_isSecure { return YES; }
- (BOOL)_shouldCreateContextAsSecure { return YES; }
- (BOOL)canBecomeKeyWindow { return NO; }

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event
{
    if (self.hidden || self.alpha < 0.01) return nil;
    if (!self.drawerOpen) {
        UIView *hv = self.handleHitView;
        if (hv == nil || hv.hidden || hv.superview == nil) return nil;
        CGPoint localPt = [self convertPoint:point toView:hv];
        return CGRectContainsPoint(hv.bounds, localPt) ? hv : nil;
    }
    return [super hitTest:point withEvent:event];
}

@end

@interface RWGameSpaceRootVC : UIViewController
@end

@implementation RWGameSpaceRootVC
- (BOOL)_canShowWhileLocked { return NO; }
- (BOOL)shouldAutorotate { return NO; }
@end

/* SpringBoard already owns the system audio controller. Resolve it at
 * runtime and restrict both reads and writes to media (never the ringer). */
static BOOL rw_gs_media_volume(float *value, BOOL write)
{
    Class cls = NSClassFromString(@"AVSystemController");
    SEL shared = sel_registerName("sharedAVSystemController");
    SEL get = sel_registerName("getVolume:forCategory:");
    SEL set = sel_registerName("setVolumeTo:forCategory:");
    if (![cls respondsToSelector:shared]) return NO;
    id audio = ((id (*)(Class, SEL))objc_msgSend)(cls, shared);
    if (![audio respondsToSelector:get] || ![audio respondsToSelector:set]) return NO;
    if (write && !((BOOL (*)(id,SEL,float,id))objc_msgSend)(audio, set, *value, @"Audio/Video")) return NO;
    return ((BOOL (*)(id,SEL,float *,id))objc_msgSend)(audio, get, value, @"Audio/Video")
        && isfinite(*value) && *value >= 0 && *value <= 1;
}

@interface RWGameSpaceOverlayController : NSObject
+ (instancetype)shared;
- (void)showForGame:(const rw_gs_game_t *)game;
- (void)hideImmediately;
- (void)toggleDrawer;
- (void)syncOrientation;
@end

@implementation RWGameSpaceOverlayController {
    RWGameSpaceOverlayWindow *_window;
    UIView *_orientRoot;
    RWGameSpaceHandleView *_handleHitView;
    UIView *_handlePill;
    UIView *_backdropView;
    UIView *_bottomScrim;
    CAGradientLayer *_bottomScrimGrad;

    /* Left Cockpit Wing */
    UIView *_leftWing;
    UIView *_leftClip;
    UIVisualEffectView *_leftBlur;
    CAGradientLayer *_leftBgGrad;
    CAGradientLayer *_leftSpotGrad;
    CAShapeLayer *_leftMask;
    RWGSFrequencyRail *_leftRailView;
    UIView *_leftHeaderLine;
    UIButton *_leftTopGuardBtn;
    RWGameSpaceModeCard *_modeCards[4];
    RWGSFrequencyLabel *_cpuValLbl;
    RWGSDisc *_cpuVortexView;
    RWGameSpaceAxisLabel *_cpuAxis;
    RWGameSpaceHexPill *_modeHexPill;
    RWGameSpaceFineBar *_brightBar;
    UILabel *_brightLbl;

    /* Right Cockpit Wing */
    UIView *_rightWing;
    UIView *_rightClip;
    UIVisualEffectView *_rightBlur;
    CAGradientLayer *_rightBgGrad;
    CAGradientLayer *_rightSpotGrad;
    CAShapeLayer *_rightMask;
    RWGSFrequencyRail *_rightRailView;
    UIView *_rightHeaderLine;
    UIButton *_rightTopBtns[4];
    RWGSFrequencyLabel *_gpuValLbl;
    RWGSDisc *_gpuVortexView;
    RWGameSpaceAxisLabel *_gpuAxis;
    RWGameSpaceHexPill *_coolHexPill;
    RWGameSpaceFineBar *_rightBar;
    UIImageView *_fanIconView;
    UIImageView *_rightBarIcon;
    BOOL _adjustFan;
    BOOL _hideStats;
    float _lastAudible;
    int _restoreFanPolicy;
    CFTimeInterval _watchStart;
    UILabel *_rightBarLabel;
    RWGameSpaceQuickTile *_quickTiles[8];

    /* Center Telemetry & Branding */
    UIView *_topPill;
    UILabel *_topTelemLbl;
    UIView *_toastPill;
    UILabel *_toastLbl;
    UILabel *_brandLbl;

    rw_gs_game_t _game;
    int _cachedThemeMode;
    CGFloat _cachedRailH;
    CADisplayLink *_readoutLink;
    CFTimeInterval _nextReadout;
    int _railMode;
    BOOL _visible;
    BOOL _drawerOpen;
    BOOL _doubleSwipeGuard;
    BOOL _swipeArmed;
    BOOL _fanSpinning;
    uint64_t _armGen;
    uint64_t _toastGen;
    UIInterfaceOrientation _lastOrient;
}

+ (instancetype)shared
{
    static RWGameSpaceOverlayController *inst = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        inst = [[RWGameSpaceOverlayController alloc] init];
        inst->_cachedThemeMode = -1;
    });
    return inst;
}

- (UIWindowScene *)_findActiveScene
{
    UIApplication *app = [UIApplication sharedApplication];
    if (!app) return nil;
    UIScreen *mainScreen = [UIScreen mainScreen];
    UIWindowScene *best = nil;
    int bestScore = -1;
    const char *bestCls = "none";
    const char *bestDel = "none";
    unsigned long bestWins = 0ul;
    UIWindowScene *fallback = nil;
    for (UIScene *sc in app.connectedScenes) {
        if (![sc isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = (UIWindowScene *)sc;
        if (fallback == nil || ws.screen == mainScreen) {
            fallback = ws;
        }
        if (ws.screen != mainScreen) continue;
        const char *scCls = class_getName([ws class]);
        const char *delCls = (ws.delegate != nil) ? class_getName([ws.delegate class]) : "";
        if ((scCls != NULL && (strstr(scCls, "SystemAperture") != NULL ||
                               strstr(scCls, "Continuity") != NULL ||
                               strstr(scCls, "Ambient") != NULL)) ||
            (delCls != NULL && (strstr(delCls, "SystemAperture") != NULL ||
                                strstr(delCls, "Continuity") != NULL ||
                                strstr(delCls, "Ambient") != NULL))) {
            continue;
        }
        int score = 0;
        if (ws.activationState == UISceneActivationStateForegroundActive) score += 10;
        if (scCls != NULL && strcmp(scCls, "SBWindowScene") == 0) score += 20;
        bool hasMainWin = false;
        for (UIWindow *win in ws.windows) {
            const char *wCls = class_getName([win class]);
            if (wCls != NULL && (strstr(wCls, "SBHomeScreenWindow") != NULL ||
                                 strstr(wCls, "SBMainScreenActiveInterfaceOrientationWindow") != NULL ||
                                 strstr(wCls, "SBRootWindow") != NULL)) {
                hasMainWin = true;
                break;
            }
        }
        if (hasMainWin) score += 100;
        if (score > bestScore) {
            best = ws;
            bestScore = score;
            bestCls = (scCls != NULL) ? scCls : "?";
            bestDel = (delCls != NULL && delCls[0] != '\0') ? delCls : "none";
            bestWins = (unsigned long)ws.windows.count;
        }
    }
    UIWindowScene *chosen = best ?: fallback;
    if (chosen != nil) {
        if (best == nil) {
            const char *scCls = class_getName([chosen class]);
            const char *delCls = (chosen.delegate != nil) ? class_getName([chosen.delegate class]) : "none";
            bestCls = (scCls != NULL) ? scCls : "?";
            bestDel = (delCls != NULL && delCls[0] != '\0') ? delCls : "none";
            bestWins = (unsigned long)chosen.windows.count;
        }
        rw_da_log("[gamespace] overlay_scene cls=%s del=%s score=%d wins=%lu\n",
                  bestCls, bestDel, bestScore, bestWins);
    }
    return chosen;
}

- (UIInterfaceOrientation)_currentOrientation
{
    UIInterfaceOrientation ori = UIInterfaceOrientationUnknown;
    UIApplication *app = [UIApplication sharedApplication];
    SEL actSel = sel_registerName("activeInterfaceOrientation");
    if (app != nil && [app respondsToSelector:actSel]) {
        ori = (UIInterfaceOrientation)((long (*)(id, SEL))objc_msgSend)(app, actSel);
    }
    if (ori == UIInterfaceOrientationUnknown) {
        UIDeviceOrientation dori = [UIDevice currentDevice].orientation;
        if (dori == UIDeviceOrientationLandscapeLeft) ori = UIInterfaceOrientationLandscapeRight;
        else if (dori == UIDeviceOrientationLandscapeRight) ori = UIInterfaceOrientationLandscapeLeft;
        else if (dori == UIDeviceOrientationPortraitUpsideDown) ori = UIInterfaceOrientationPortraitUpsideDown;
        else ori = UIInterfaceOrientationPortrait;
    }
    if (ori == UIInterfaceOrientationUnknown) {
        ori = UIInterfaceOrientationLandscapeRight;
    }
    return ori;
}

- (UIButton *)_makeCircleBtn:(CGRect)frame glyph:(RWGSGlyph)glyph label:(NSString *)label
{
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
    btn.accessibilityLabel = label;
    btn.frame = frame;
    btn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.15];
    btn.layer.cornerRadius = frame.size.height * 0.5;
    btn.layer.borderWidth = 0.0;
    btn.tintColor = [UIColor whiteColor];
    [btn setImage:rw_gs_glyph(glyph, 19) forState:UIControlStateNormal];
    return btn;
}

/* Pure monochrome neutral edge pill (ZERO red stripe, ZERO border) */
- (void)_setPillVisual:(int)state
{
    if (_handlePill == nil) return;
    if (state == 1) {
        [UIView animateWithDuration:0.16 delay:0.0 usingSpringWithDamping:0.80 initialSpringVelocity:0.4 options:UIViewAnimationOptionCurveEaseOut animations:^{
            self->_handlePill.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.95];
            /* Keep the original start point covered for the second edge swipe. */
            self->_handlePill.transform = CGAffineTransformMakeScale(1.65, 1.03);
        } completion:nil];
    } else if (state == 2) {
        [UIView animateWithDuration:0.10 animations:^{
            self->_handlePill.backgroundColor = [UIColor colorWithWhite:0.96 alpha:0.74];
            self->_handlePill.transform = CGAffineTransformMakeScale(1.08, 1.02);
        }];
    } else {
        [UIView animateWithDuration:0.22 animations:^{
            self->_handlePill.backgroundColor = [UIColor colorWithWhite:0.86 alpha:0.34];
            self->_handlePill.transform = CGAffineTransformIdentity;
        }];
    }
}

- (void)_disarmDoubleSwipe
{
    _swipeArmed = NO;
    if (_handleHitView != nil) _handleHitView.swipeArmed = NO;
    _armGen++;
    [self _setPillVisual:0];
}

- (void)_armDoubleSwipe
{
    _swipeArmed = YES;
    if (_handleHitView != nil) _handleHitView.swipeArmed = YES;
    uint64_t gen = ++_armGen;
    rw_gs_haptic(UIImpactFeedbackStyleLight);
    [self _setPillVisual:1];
    rw_da_log("[gamespace] swipe_armed bid=%s\n", _game.bundle_id);

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3500LL * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (self->_armGen == gen && self->_swipeArmed && !self->_drawerOpen) {
            [self _disarmDoubleSwipe];
        }
    });
}

- (void)_showToast:(NSString *)text
{
    if (_toastPill == nil || _toastLbl == nil) return;
    _toastLbl.text = text;
    [_toastLbl sizeToFit];
    CGFloat w = _toastLbl.bounds.size.width + 26.0;
    if (w < 96.0) w = 96.0;
    CGFloat ow = _orientRoot.bounds.size.width;
    CGFloat oh = _orientRoot.bounds.size.height;
    _toastPill.frame = CGRectMake(floor((ow - w) * 0.5), oh - 58.0, w, 24.0);
    _toastLbl.frame = _toastPill.bounds;
    _toastPill.hidden = NO;

    uint64_t gen = ++_toastGen;
    [UIView animateWithDuration:0.16 animations:^{
        self->_toastPill.alpha = 1.0;
    }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2400LL * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (self->_toastGen == gen) {
            [UIView animateWithDuration:0.22 animations:^{
                self->_toastPill.alpha = 0.0;
            } completion:^(BOOL finished) {
                (void)finished;
                if (self->_toastGen == gen) self->_toastPill.hidden = YES;
            }];
        }
    });
}

- (void)_syncFanSpinAllowed
{
    if (_fanIconView == nil) return;
    if (!_drawerOpen || !_fanSpinning || UIAccessibilityIsReduceMotionEnabled()) {
        [_fanIconView.layer removeAnimationForKey:@"rwgs.fanSpin"];
        return;
    }
    if ([_fanIconView.layer animationForKey:@"rwgs.fanSpin"] != nil) return;
    CABasicAnimation *spin = [CABasicAnimation animationWithKeyPath:@"transform.rotation.z"];
    spin.fromValue = @(0.0);
    spin.toValue = @(2.0 * kRWGSPi);
    spin.duration = 0.72;
    spin.repeatCount = HUGE_VALF;
    spin.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];
    spin.removedOnCompletion = NO;
    [_fanIconView.layer addAnimation:spin forKey:@"rwgs.fanSpin"];
}

- (UIView *)_makeWingContainerIsRight:(BOOL)isRight
                               outClip:(UIView *__strong *)outClip
                               outBlur:(UIVisualEffectView *__strong *)outBlur
                             outBgGrad:(CAGradientLayer *__strong *)outBgGrad
                           outSpotGrad:(CAGradientLayer *__strong *)outSpotGrad
                               outMask:(CAShapeLayer *__strong *)outMask
                               outRail:(RWGSFrequencyRail *__strong *)outRail
                             outHeader:(UIView *__strong *)outHeader
{
    UIView *wing = [[UIView alloc] initWithFrame:CGRectMake(0.0, 0.0, kRWGSWingBoxW, 405.33)];
    wing.backgroundColor = [UIColor clearColor];
    wing.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    wing.hidden = YES;

    UIView *clip = [[UIView alloc] initWithFrame:wing.bounds];
    clip.backgroundColor = [UIColor clearColor];
    CAShapeLayer *mask = [CAShapeLayer layer];
    clip.layer.mask = mask;
    [wing addSubview:clip];

    UIVisualEffectView *blur = [[UIVisualEffectView alloc]
        initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
    blur.frame = clip.bounds;
    blur.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    blur.userInteractionEnabled = NO;
    [clip addSubview:blur];

    CAGradientLayer *bgGrad = [CAGradientLayer layer];
    bgGrad.frame = clip.bounds;
    bgGrad.startPoint = CGPointMake(isRight ? 1.0 : 0.0, 0.5);
    bgGrad.endPoint = CGPointMake(isRight ? 0.0 : 1.0, 0.5);
    bgGrad.colors = @[
        (id)[UIColor colorWithRed:0.015 green:0.018 blue:0.028 alpha:0.90].CGColor,
        (id)[UIColor colorWithRed:0.024 green:0.028 blue:0.042 alpha:0.80].CGColor,
    ];
    [clip.layer addSublayer:bgGrad];

    CAGradientLayer *spotGrad = [CAGradientLayer layer];
    spotGrad.type = kCAGradientLayerRadial;
    spotGrad.startPoint = CGPointMake(0.5, 0.5);
    spotGrad.endPoint = CGPointMake(1.0, 1.0);
    spotGrad.locations = @[@0.0, @0.45, @1.0];
    CGFloat spotX = isRight ? 132.0 : 192.0;
    spotGrad.frame = CGRectMake(spotX - 135.0, 136.0 - 115.0, 270.0, 230.0);
    [clip.layer addSublayer:spotGrad];

    UIView *hdrLine = [[UIView alloc] initWithFrame:CGRectMake(isRight ? 82.0 : 14.0, 56.0, 228.0, 0.6)];
    hdrLine.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
    hdrLine.userInteractionEnabled = NO;
    [clip addSubview:hdrLine];

    /* Unclipped louvered mechanical rail sitting directly over the wing diagonal edge */
    RWGSFrequencyRail *rail = [[RWGSFrequencyRail alloc] initWithFrame:wing.bounds];
    rail.userInteractionEnabled = NO;
    rail.contentMode = UIViewContentModeScaleToFill;
    [wing addSubview:rail];

    *outClip = clip;
    *outBlur = blur;
    *outBgGrad = bgGrad;
    *outSpotGrad = spotGrad;
    *outMask = mask;
    *outRail = rail;
    *outHeader = hdrLine;
    return wing;
}

- (void)_buildLeftWingContents
{
    /* Top-left actions. */
    UIButton *exitBtn = [self _makeCircleBtn:CGRectMake(14.0, 10.0, 36.0, 36.0) glyph:GSHome label:@"恢复日常"];
    [exitBtn addTarget:self action:@selector(_restoreDailyTap) forControlEvents:UIControlEventTouchUpInside];
    [_leftWing addSubview:exitBtn];

    UIButton *refBtn = [self _makeCircleBtn:CGRectMake(59.0, 10.0, 36.0, 36.0) glyph:GSRefresh label:@"刷新数据"];
    [refBtn addTarget:self action:@selector(_refreshTelemetryTap) forControlEvents:UIControlEventTouchUpInside];
    [_leftWing addSubview:refBtn];

    _leftTopGuardBtn = [self _makeCircleBtn:CGRectMake(104.0, 10.0, 36.0, 36.0) glyph:GSGuard label:@"防误触"];
    [_leftTopGuardBtn addTarget:self action:@selector(_toggleGuardTap) forControlEvents:UIControlEventTouchUpInside];
    [_leftWing addSubview:_leftTopGuardBtn];

    UIButton *closeBtn = [self _makeCircleBtn:CGRectMake(149.0, 10.0, 36.0, 36.0) glyph:GSClose label:@"关闭面板"];
    [closeBtn addTarget:self action:@selector(_closeDrawer) forControlEvents:UIControlEventTouchUpInside];
    [_leftWing addSubview:closeBtn];

    /* Far-left 4 smoked translucent mode cards with real RedMagicControl metallic PNG emblems */
    static NSString *const kModeTitles[4] = { @"省电", @"均衡", @"觉醒", @"破坏神" };
    for (int i = 0; i < 4; i++) {
        RWGameSpaceModeCard *mc = [[RWGameSpaceModeCard alloc]
            initWithFrame:CGRectMake(14.0, 72.0 + (CGFloat)i * 74.0, 100.0, 65.0)
                     mode:i
                    title:kModeTitles[i]];
        mc.tag = i;
        [mc addTarget:self action:@selector(_modeCardTap:) forControlEvents:UIControlEventTouchUpInside];
        [_leftWing addSubview:mc];
        _modeCards[i] = mc;
    }

    /* Inner-left CPU holographic vortex HUD (center x = 184) */
    _cpuValLbl = [[RWGSFrequencyLabel alloc] initWithFrame:CGRectMake(128.0, 68.0, 112.0, 32.0)];
    _cpuValLbl.text = @"--";
    _cpuValLbl.layer.shadowRadius = 6.0;
    _cpuValLbl.layer.shadowOpacity = 0.45f;
    _cpuValLbl.layer.shadowOffset = CGSizeZero;
    [_leftWing addSubview:_cpuValLbl];

    UILabel *ghzLbl = [[UILabel alloc] initWithFrame:CGRectMake(128.0, 99.0, 112.0, 12.0)];
    ghzLbl.text = @"GHz";
    ghzLbl.font = [UIFont systemFontOfSize:10.0 weight:UIFontWeightMedium];
    ghzLbl.textColor = [UIColor colorWithWhite:0.84 alpha:1.0];
    ghzLbl.textAlignment = NSTextAlignmentCenter;
    [_leftWing addSubview:ghzLbl];

    _cpuVortexView = [[RWGSDisc alloc] initWithFrame:CGRectMake(128.0, 108.0, 112.0, 52.0)];
    _cpuVortexView.contentMode = UIViewContentModeScaleAspectFit;
    _cpuVortexView.userInteractionEnabled = NO;
    [_leftWing addSubview:_cpuVortexView];

    _cpuAxis = [[RWGameSpaceAxisLabel alloc] initWithFrame:CGRectMake(132.0, 163.0, 104.0, 14.0) caption:@"CPU"];
    [_leftWing addSubview:_cpuAxis];

    _modeHexPill = [[RWGameSpaceHexPill alloc] initWithFrame:CGRectMake(132.0, 187.0, 104.0, 32.0) title:@"均衡"];
    [_modeHexPill addTarget:self action:@selector(_cycleModeTap) forControlEvents:UIControlEventTouchUpInside];
    [_leftWing addSubview:_modeHexPill];

    /* Tapered interactive Screen Brightness slider (public UIScreen.brightness) */
    _brightBar = [[RWGameSpaceFineBar alloc] initWithFrame:CGRectMake(156.0, 250.0, 56.0, 96.0) right:NO];
    _brightBar.interactive = YES;
    __weak typeof(self) weakSelf = self;
    _brightBar.onValuePicked = ^(CGFloat frac, BOOL ended) {
        __strong typeof(weakSelf) s = weakSelf;
        if (s == nil) return;
        CGFloat clamped = (frac < 0.04) ? 0.04 : ((frac > 1.0) ? 1.0 : frac);
        [UIScreen mainScreen].brightness = clamped;
        s->_brightLbl.text = [NSString stringWithFormat:@"%d%%", (int)lround(clamped * 100.0)];
        if (ended) rw_gs_haptic(UIImpactFeedbackStyleLight);
    };
    [_leftWing addSubview:_brightBar];

    UIImageView *sunIcon = [[UIImageView alloc] initWithFrame:CGRectMake(155.0, 350.0, 18.0, 18.0)];
    sunIcon.contentMode = UIViewContentModeScaleAspectFit;
    sunIcon.image = rw_gs_glyph(GSSun, 15);
    sunIcon.tintColor = [UIColor colorWithWhite:0.94 alpha:1.0];
    [_leftWing addSubview:sunIcon];

    _brightLbl = [[UILabel alloc] initWithFrame:CGRectMake(134.0, 371.0, 60.0, 12.0)];
    _brightLbl.text = @"--%";
    _brightLbl.font = [UIFont monospacedDigitSystemFontOfSize:9.5 weight:UIFontWeightMedium];
    _brightLbl.textColor = [UIColor colorWithWhite:0.74 alpha:1.0];
    _brightLbl.textAlignment = NSTextAlignmentCenter;
    [_leftWing addSubview:_brightLbl];
}

- (void)_buildRightWingContents
{
    /* Top-right 4 mirrored dark frosted circle buttons */
    static const RWGSGlyph topGlyphs[] = { GSBlade, GSPrism, GSDisplay, GSFold };
    static NSString *const topLabels[] = { @"切换风速或音量调节", @"切换灯效", @"切换显示区域", @"收起面板" };
    for (int i = 0; i < 4; i++) {
        UIButton *b = [self _makeCircleBtn:CGRectMake(139.0 + (CGFloat)i * 45.0, 10.0, 36.0, 36.0)
                                       glyph:topGlyphs[i] label:topLabels[i]];
        b.tag = i;
        [b addTarget:self action:@selector(_rightTopBtnTap:) forControlEvents:UIControlEventTouchUpInside];
        [_rightWing addSubview:b];
        _rightTopBtns[i] = b;
    }

    /* Inner-right GPU holographic vortex HUD (center x = 140) */
    _gpuValLbl = [[RWGSFrequencyLabel alloc] initWithFrame:CGRectMake(84.0, 68.0, 112.0, 32.0)];
    _gpuValLbl.text = @"--";
    _gpuValLbl.layer.shadowRadius = 6.0;
    _gpuValLbl.layer.shadowOpacity = 0.45f;
    _gpuValLbl.layer.shadowOffset = CGSizeZero;
    [_rightWing addSubview:_gpuValLbl];

    UILabel *mhzLbl = [[UILabel alloc] initWithFrame:CGRectMake(84.0, 99.0, 112.0, 12.0)];
    mhzLbl.text = @"MHz";
    mhzLbl.font = [UIFont systemFontOfSize:10.0 weight:UIFontWeightMedium];
    mhzLbl.textColor = [UIColor colorWithWhite:0.84 alpha:1.0];
    mhzLbl.textAlignment = NSTextAlignmentCenter;
    [_rightWing addSubview:mhzLbl];

    _gpuVortexView = [[RWGSDisc alloc] initWithFrame:CGRectMake(84.0, 108.0, 112.0, 52.0)];
    _gpuVortexView.contentMode = UIViewContentModeScaleAspectFit;
    _gpuVortexView.userInteractionEnabled = NO;
    [_rightWing addSubview:_gpuVortexView];

    _gpuAxis = [[RWGameSpaceAxisLabel alloc] initWithFrame:CGRectMake(88.0, 163.0, 104.0, 14.0) caption:@"GPU"];
    [_rightWing addSubview:_gpuAxis];

    _coolHexPill = [[RWGameSpaceHexPill alloc] initWithFrame:CGRectMake(88.0, 187.0, 104.0, 32.0) title:@"智能温控"];
    [_coolHexPill addTarget:self action:@selector(_cycleFanPolicyTap) forControlEvents:UIControlEventTouchUpInside];
    [_rightWing addSubview:_coolHexPill];

    /* Media volume by default. The header fan button selects manual duty. */
    _rightBar = [[RWGameSpaceFineBar alloc] initWithFrame:CGRectMake(112.0, 250.0, 56.0, 96.0) right:YES];
    _rightBar.interactive = YES;
    __weak typeof(self) weakSelf = self;
    _rightBar.onValuePicked = ^(CGFloat frac, BOOL ended) {
        __strong typeof(weakSelf) s = weakSelf;
        if (s == nil) return;
        if (!s->_adjustFan) {
            s->_rightBarLabel.text = [NSString stringWithFormat:@"%d%%", (int)lround(frac * 100)];
            if (ended) [s _setMediaVolume:frac];
            return;
        }
        if (!ended) return;
        if (frac < 0.12) {
            s->_game.fan_policy = RW_FAN_POLICY_OFF;
            s->_game.fan_duty = 0;
        } else {
            int duty = (int)lround(frac * 100.0 / 5.0) * 5;
            if (duty < 40) duty = 40;
            if (duty > 100) duty = 100;
            s->_game.fan_policy = RW_FAN_POLICY_MANUAL;
            s->_game.fan_duty = duty;
        }
        rw_gs_haptic(UIImpactFeedbackStyleLight);
        [s _commitPolicy];
    };
    [_rightWing addSubview:_rightBar];

    _rightBarIcon = [[UIImageView alloc] initWithFrame:CGRectMake(149.0, 348.0, 22.0, 22.0)];
    _rightBarIcon.contentMode = UIViewContentModeCenter;
    _rightBarIcon.tintColor = UIColor.whiteColor;
    [_rightWing addSubview:_rightBarIcon];

    _rightBarLabel = [[UILabel alloc] initWithFrame:CGRectMake(130.0, 372.0, 60.0, 12.0)];
    _rightBarLabel.text = @"--";
    _rightBarLabel.font = [UIFont monospacedDigitSystemFontOfSize:9.5 weight:UIFontWeightMedium];
    _rightBarLabel.textColor = [UIColor colorWithWhite:0.74 alpha:1.0];
    _rightBarLabel.textAlignment = NSTextAlignmentCenter;
    [_rightWing addSubview:_rightBarLabel];

    /* Four rows of tools aligned to the right edge. */
    static NSString *const kQuickTitles[8] = {
        @"风扇",     @"数据面板",
        @"媒体静音", @"流光灯效",
        @"禁灵动岛", @"防误触",
        @"秒表",     @"退出空间"
    };
    static const RWGSGlyph quickGlyphs[] = {
        GSBlade, GSInfo, GSMute, GSPrism, GSDisplay, GSGuard, GSWatch, GSExit
    };
    for (int i = 0; i < 8; i++) {
        int col = i % 2;
        int row = i / 2;
        CGFloat x = 199.0 + (CGFloat)col * 60.0;
        CGFloat y = 73.0 + (CGFloat)row * 78.0;
        RWGameSpaceQuickTile *qt = [[RWGameSpaceQuickTile alloc]
            initWithFrame:CGRectMake(x, y, 56.0, 66.0)
                    title:kQuickTitles[i]
                   glyph:quickGlyphs[i]];
        qt.tag = i;
        [qt addTarget:self action:@selector(_quickTileTap:) forControlEvents:UIControlEventTouchUpInside];
        [_rightWing addSubview:qt];
        _quickTiles[i] = qt;
    }
    _fanIconView = _quickTiles[0].iconView;
}

- (void)_ensureWindow
{
    if (_window != nil) return;
    _doubleSwipeGuard = rw_gs_load_double_swipe_pref();

    UIWindowScene *ws = [self _findActiveScene];
    CGRect sb = ws ? ws.coordinateSpace.bounds : [UIScreen mainScreen].bounds;
    if (sb.size.width < 100.0 || sb.size.height < 100.0) {
        sb = CGRectMake(0.0, 0.0, 405.33, 896.0);
    }
    _window = ws
        ? [[RWGameSpaceOverlayWindow alloc] initWithWindowScene:ws]
        : [[RWGameSpaceOverlayWindow alloc] initWithFrame:sb];
    _window.frame = sb;
    _window.windowLevel = 1000002.0;
    _window.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _window.backgroundColor = [UIColor clearColor];
    _window.opaque = NO;
    _window.hidden = YES;

    RWGameSpaceRootVC *vc = [[RWGameSpaceRootVC alloc] init];
    vc.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    vc.view.backgroundColor = [UIColor clearColor];
    _window.rootViewController = vc;

    _orientRoot = [[UIView alloc] initWithFrame:sb];
    _orientRoot.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _orientRoot.backgroundColor = [UIColor clearColor];
    [vc.view addSubview:_orientRoot];

    _backdropView = [[UIView alloc] initWithFrame:sb];
    _backdropView.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.18];
    _backdropView.alpha = 0.0;
    _backdropView.hidden = YES;
    UITapGestureRecognizer *bgTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(_closeDrawer)];
    [_backdropView addGestureRecognizer:bgTap];
    [_orientRoot addSubview:_backdropView];

    _bottomScrim = [[UIView alloc] initWithFrame:CGRectMake(0.0, sb.size.height - 52.0, sb.size.width, 52.0)];
    _bottomScrim.userInteractionEnabled = NO;
    _bottomScrim.hidden = YES;
    _bottomScrim.alpha = 0.0;
    _bottomScrimGrad = [CAGradientLayer layer];
    _bottomScrimGrad.startPoint = CGPointMake(0.5, 0.0);
    _bottomScrimGrad.endPoint = CGPointMake(0.5, 1.0);
    _bottomScrimGrad.colors = @[
        (id)[UIColor clearColor].CGColor,
        (id)[UIColor colorWithWhite:0.0 alpha:0.62].CGColor,
    ];
    [_bottomScrim.layer addSublayer:_bottomScrimGrad];
    [_orientRoot addSubview:_bottomScrim];

    /* Pure monochrome translucent edge pill (NO red core stripe, NO border) */
    _handleHitView = [[RWGameSpaceHandleView alloc] initWithFrame:CGRectMake(0.0, 20.0, 56.0, 168.0)];
    _handleHitView.backgroundColor = [UIColor clearColor];
    _handleHitView.userInteractionEnabled = YES;
    _handleHitView.exclusiveTouch = YES;
    _handleHitView.coordSpaceView = _orientRoot;

    _handlePill = [[UIView alloc] initWithFrame:CGRectMake(7.0, 42.0, 4.0, 84.0)];
    _handlePill.backgroundColor = [UIColor colorWithWhite:0.86 alpha:0.34];
    _handlePill.layer.cornerRadius = 2.0;
    _handlePill.layer.cornerCurve = kCACornerCurveContinuous;
    _handlePill.layer.borderWidth = 0.0;
    _handlePill.userInteractionEnabled = NO;
    [_handleHitView addSubview:_handlePill];
    _handleHitView.pillView = _handlePill;

    __weak typeof(self) weakSelf = self;
    _handleHitView.onSwipeInward = ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (s == nil || !s->_visible || s->_drawerOpen) return;
        if (!s->_doubleSwipeGuard || s->_swipeArmed) {
            [s _disarmDoubleSwipe];
            [s _openDrawer];
        } else {
            [s _armDoubleSwipe];
        }
    };
    _handleHitView.onTapWhileArmed = ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (s == nil || !s->_visible || s->_drawerOpen) return;
        [s _disarmDoubleSwipe];
        [s _openDrawer];
    };
    _handleHitView.onVisualState = ^(int state) {
        __strong typeof(weakSelf) s = weakSelf;
        if (s == nil || s->_drawerOpen) return;
        [s _setPillVisual:state];
    };
    [_orientRoot addSubview:_handleHitView];
    _window.handleHitView = _handleHitView;

    /* Landscape wings. */
    UIView *lc = nil, *lh = nil;
    UIVisualEffectView *lb = nil;
    CAGradientLayer *lbg = nil, *lsp = nil;
    CAShapeLayer *lm = nil;
    RWGSFrequencyRail *lr = nil;
    _leftWing = [self _makeWingContainerIsRight:NO outClip:&lc outBlur:&lb outBgGrad:&lbg outSpotGrad:&lsp outMask:&lm outRail:&lr outHeader:&lh];
    _leftClip = lc; _leftBlur = lb; _leftBgGrad = lbg; _leftSpotGrad = lsp; _leftMask = lm; _leftRailView = lr; _leftHeaderLine = lh;
    UIPanGestureRecognizer *lPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(_handleLeftClosePan:)];
    lPan.cancelsTouchesInView = NO;
    [_leftWing addGestureRecognizer:lPan];
    [_orientRoot addSubview:_leftWing];

    UIView *rc = nil, *rh = nil;
    UIVisualEffectView *rb = nil;
    CAGradientLayer *rbg = nil, *rsp = nil;
    CAShapeLayer *rm = nil;
    RWGSFrequencyRail *rr = nil;
    _rightWing = [self _makeWingContainerIsRight:YES outClip:&rc outBlur:&rb outBgGrad:&rbg outSpotGrad:&rsp outMask:&rm outRail:&rr outHeader:&rh];
    _rightClip = rc; _rightBlur = rb; _rightBgGrad = rbg; _rightSpotGrad = rsp; _rightMask = rm; _rightRailView = rr; _rightHeaderLine = rh;
    UIPanGestureRecognizer *rPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(_handleRightClosePan:)];
    rPan.cancelsTouchesInView = NO;
    [_rightWing addGestureRecognizer:rPan];
    [_orientRoot addSubview:_rightWing];

    [self _buildLeftWingContents];
    [self _buildRightWingContents];

    /* Top center compact smoked telemetry pill */
    _topPill = [[UIView alloc] initWithFrame:CGRectMake(258.0, 15.0, 260.0, 24.0)];
    _topPill.backgroundColor = [UIColor colorWithRed:0.10 green:0.12 blue:0.16 alpha:0.68];
    _topPill.layer.cornerRadius = 12.0;
    _topPill.layer.cornerCurve = kCACornerCurveContinuous;
    _topPill.layer.borderWidth = 0.0;
    _topPill.userInteractionEnabled = NO;
    _topPill.hidden = YES;
    _topPill.alpha = 0.0;
    [_orientRoot addSubview:_topPill];

    _topTelemLbl = [[UILabel alloc] initWithFrame:_topPill.bounds];
    _topTelemLbl.textColor = [UIColor colorWithWhite:0.94 alpha:1.0];
    _topTelemLbl.textAlignment = NSTextAlignmentCenter;
    _topTelemLbl.adjustsFontSizeToFitWidth = YES;
    _topTelemLbl.minimumScaleFactor = 0.78;
    [_topPill addSubview:_topTelemLbl];

    /* Transient toast capsule above bottom brand line */
    _toastPill = [[UIView alloc] initWithFrame:CGRectMake(348.0, 342.0, 160.0, 24.0)];
    _toastPill.backgroundColor = [UIColor colorWithRed:0.06 green:0.07 blue:0.10 alpha:0.84];
    _toastPill.layer.cornerRadius = 12.0;
    _toastPill.layer.borderWidth = 0.0;
    _toastPill.userInteractionEnabled = NO;
    _toastPill.hidden = YES;
    _toastPill.alpha = 0.0;
    [_orientRoot addSubview:_toastPill];

    _toastLbl = [[UILabel alloc] initWithFrame:_toastPill.bounds];
    _toastLbl.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightMedium];
    _toastLbl.textColor = [UIColor whiteColor];
    _toastLbl.textAlignment = NSTextAlignmentCenter;
    [_toastPill addSubview:_toastLbl];

    /* Bottom center clean REDMAGIC wordmark + game name */
    _brandLbl = [[UILabel alloc] initWithFrame:CGRectMake(258.0, 375.0, 380.0, 18.0)];
    _brandLbl.textAlignment = NSTextAlignmentCenter;
    _brandLbl.userInteractionEnabled = NO;
    _brandLbl.hidden = YES;
    _brandLbl.alpha = 0.0;
    [_orientRoot addSubview:_brandLbl];
}

- (void)_updateRailArtworkIfNeededForMode:(int)mode height:(CGFloat)h chamfered:(BOOL)chamfered
{
    if (!chamfered) {
        _leftRailView.hidden = YES;
        _rightRailView.hidden = YES;
        return;
    }
    _leftRailView.hidden = NO;
    _rightRailView.hidden = NO;
    if (_railMode == mode && fabs(_cachedRailH - h) < 0.5) {
        return;
    }
    [_leftRailView configureRight:NO mode:mode];
    [_rightRailView configureRight:YES mode:mode];
    _railMode = mode;
    _cachedRailH = h;
}

- (void)_layoutForOrientation:(UIInterfaceOrientation)ori
{
    if (_window == nil || _orientRoot == nil) return;
    CGRect sb = _window.bounds;
    CGFloat minSide = (sb.size.width < sb.size.height) ? sb.size.width : sb.size.height;
    CGFloat maxSide = (sb.size.width > sb.size.height) ? sb.size.width : sb.size.height;
    BOOL isLand = (ori == UIInterfaceOrientationLandscapeRight || ori == UIInterfaceOrientationLandscapeLeft);
    CGFloat ow = isLand ? maxSide : minSide;
    CGFloat oh = isLand ? minSide : maxSide;

    CGAffineTransform tf = CGAffineTransformIdentity;
    if (ori == UIInterfaceOrientationLandscapeRight) tf = CGAffineTransformMakeRotation(M_PI_2);
    else if (ori == UIInterfaceOrientationLandscapeLeft) tf = CGAffineTransformMakeRotation(-M_PI_2);
    else if (ori == UIInterfaceOrientationPortraitUpsideDown) tf = CGAffineTransformMakeRotation(M_PI);

    _orientRoot.transform = CGAffineTransformIdentity;
    _orientRoot.bounds = CGRectMake(0.0, 0.0, ow, oh);
    _orientRoot.center = CGPointMake(sb.size.width * 0.5, sb.size.height * 0.5);
    _orientRoot.transform = tf;

    _backdropView.frame = _orientRoot.bounds;
    _bottomScrim.frame = CGRectMake(0.0, oh - 48.0, ow, 48.0);
    _bottomScrimGrad.frame = _bottomScrim.bounds;

    CGFloat pillY = isLand ? 20.0 : 124.0;
    _handleHitView.frame = CGRectMake(0.0, pillY, 56.0, 168.0);

    int p = (_game.perf_mode >= 0 && _game.perf_mode <= 3) ? _game.perf_mode : 1;
    if (ow >= 660.0) {
        CGFloat wingH = oh;
        _leftWing.transform = CGAffineTransformIdentity;
        _rightWing.transform = CGAffineTransformIdentity;
        _leftWing.bounds = CGRectMake(0.0, 0.0, kRWGSWingBoxW, wingH);
        _rightWing.bounds = CGRectMake(0.0, 0.0, kRWGSWingBoxW, wingH);
        _leftClip.frame = _leftWing.bounds;
        _rightClip.frame = _rightWing.bounds;
        _leftBlur.frame = _leftWing.bounds;
        _rightBlur.frame = _rightWing.bounds;
        _leftBgGrad.frame = _leftWing.bounds;
        _rightBgGrad.frame = _rightWing.bounds;
        _leftRailView.frame = _leftWing.bounds;
        _rightRailView.frame = _rightWing.bounds;
        _leftMask.path = rw_gs_wing_polygon_path(wingH, NO, YES).CGPath;
        _rightMask.path = rw_gs_wing_polygon_path(wingH, YES, YES).CGPath;
        [self _updateRailArtworkIfNeededForMode:p height:wingH chamfered:YES];

        CGFloat openLCX = kRWGSWingBoxW * 0.5;
        CGFloat openRCX = ow - kRWGSWingBoxW * 0.5;
        CGFloat closedLCX = -(kRWGSWingBoxW * 0.5 + 24.0);
        CGFloat closedRCX = ow + kRWGSWingBoxW * 0.5 + 24.0;
        _leftWing.center = CGPointMake(_drawerOpen ? openLCX : closedLCX, wingH * 0.5);
        _rightWing.center = CGPointMake(_drawerOpen ? openRCX : closedRCX, wingH * 0.5);

        [self _layoutTopPillForWidth:ow];
        _brandLbl.frame = CGRectMake(floor((ow - 380.0) * 0.5), oh - 28.0, 380.0, 18.0);
    } else {
        CGFloat wingH = 392.0;
        _leftWing.bounds = CGRectMake(0.0, 0.0, kRWGSWingBoxW, wingH);
        _rightWing.bounds = CGRectMake(0.0, 0.0, kRWGSWingBoxW, wingH);
        _leftClip.frame = _leftWing.bounds;
        _rightClip.frame = _rightWing.bounds;
        _leftBlur.frame = _leftWing.bounds;
        _rightBlur.frame = _rightWing.bounds;
        _leftBgGrad.frame = _leftWing.bounds;
        _rightBgGrad.frame = _rightWing.bounds;
        _leftMask.path = rw_gs_wing_polygon_path(wingH, NO, NO).CGPath;
        _rightMask.path = rw_gs_wing_polygon_path(wingH, YES, NO).CGPath;
        [self _updateRailArtworkIfNeededForMode:p height:wingH chamfered:NO];

        CGFloat sc = (ow - 24.0) / kRWGSWingBoxW;
        if (sc > 1.0) sc = 1.0;
        _leftWing.transform = CGAffineTransformMakeScale(sc, sc);
        _rightWing.transform = CGAffineTransformMakeScale(sc, sc);
        _leftWing.center = CGPointMake(_drawerOpen ? ow * 0.5 : -(kRWGSWingBoxW + 24.0), 58.0 + wingH * sc * 0.5);
        _rightWing.center = CGPointMake(_drawerOpen ? ow * 0.5 : (ow + kRWGSWingBoxW + 24.0), 70.0 + wingH * sc * 1.5);

        [self _layoutTopPillForWidth:ow];
        _brandLbl.frame = CGRectMake(floor((ow - 300.0) * 0.5), oh - 32.0, 300.0, 18.0);
    }
    _lastOrient = ori;
}

- (void)_layoutTopPillForWidth:(CGFloat)ow
{
    if (_topPill == nil || _topTelemLbl == nil) return;
    [_topTelemLbl sizeToFit];
    CGFloat maxW = (ow >= 660.0) ? (ow - 2.0 * kRWGSTopX - 18.0) : (ow - 28.0);
    if (maxW < 200.0) maxW = 200.0;
    CGFloat w = _topTelemLbl.bounds.size.width + 26.0;
    if (w > maxW) w = maxW;
    if (w < 190.0) w = 190.0;
    _topPill.frame = CGRectMake(floor((ow - w) * 0.5), 15.0, w, 24.0);
    _topTelemLbl.frame = _topPill.bounds;
}

- (void)_applyThemeMode:(int)mode
{
    UIColor *theme = rw_gs_theme_color(mode);
    NSArray *spotColors = @[
        (id)[theme colorWithAlphaComponent:0.38].CGColor,
        (id)[theme colorWithAlphaComponent:0.13].CGColor,
        (id)[theme colorWithAlphaComponent:0.0].CGColor,
    ];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _leftSpotGrad.colors = spotColors;
    _rightSpotGrad.colors = spotColors;
    _cpuValLbl.layer.shadowColor = theme.CGColor;
    _gpuValLbl.layer.shadowColor = theme.CGColor;
    [CATransaction commit];

    [_cpuAxis applyTheme:theme];
    [_gpuAxis applyTheme:theme];
    [_modeHexPill applyTheme:theme];
    [_coolHexPill applyTheme:theme];

    BOOL chamfered = (_orientRoot.bounds.size.width >= 660.0);
    CGFloat h = _leftWing.bounds.size.height;
    [self _updateRailArtworkIfNeededForMode:mode height:h chamfered:chamfered];
    if (_cachedThemeMode != mode) {
        _cachedThemeMode = mode;
        [_cpuVortexView applyTheme:theme];
        [_gpuVortexView applyTheme:theme];
    }
}

- (void)_syncMediaVolume
{
    if (_rightBar.tracking) return;
    float volume = 0;
    BOOL valid = rw_gs_media_volume(&volume, NO);
    BOOL muted = valid && volume < 0.001f;
    if (valid && !muted) _lastAudible = volume;
    _quickTiles[2].enabled = valid;
    if (_quickTiles[2].selected != muted) {
        [_quickTiles[2] applyActive:muted theme:rw_gs_color(rw_gs_palette(_game.perf_mode)->selected)];
    }
    _rightBar.interactive = _adjustFan || valid;
    if (_adjustFan) {
        int duty = _game.fan_policy == RW_FAN_POLICY_OFF ? 0 : _game.fan_duty;
        [_rightBar setValue:duty / 100.0];
        _rightBarLabel.text = [NSString stringWithFormat:@"手动 %d%%", duty];
    } else {
        [_rightBar setValue:valid ? volume : 0];
        _rightBarLabel.text = valid ? [NSString stringWithFormat:@"%d%%", (int)lround(volume * 100)] : @"--";
    }
}

- (void)_setMediaVolume:(float)volume
{
    if (!rw_gs_media_volume(&volume, YES)) [self _showToast:@"媒体音量暂不可用"];
    else rw_gs_haptic(UIImpactFeedbackStyleLight);
    [self _syncMediaVolume];
}

- (void)_updateWatch
{
    if (!_watchStart) return;
    int elapsed = (int)(CACurrentMediaTime() - _watchStart);
    [_quickTiles[6] setTitleText:[NSString stringWithFormat:@"%02d:%02d", elapsed/60, elapsed%60]];
}

- (void)_syncControlsFromGame
{
    int p = (_game.perf_mode >= 0 && _game.perf_mode <= 3) ? _game.perf_mode : 1;
    UIColor *theme = rw_gs_theme_color(p);
    [self _applyThemeMode:p];

    for (int i = 0; i < 4; i++) {
        [_modeCards[i] applySelected:(i == p) theme:theme];
    }
    [_modeHexPill setTitleText:rw_gs_mode_title(p)];
    [_coolHexPill setTitleText:rw_gs_fan_policy_title(_game.fan_policy)];

    /* Left top guard circle indicator */
    _leftTopGuardBtn.backgroundColor = _doubleSwipeGuard
        ? [theme colorWithAlphaComponent:0.42]
        : [UIColor colorWithWhite:1.0 alpha:0.15];

    /* Right top quick indicator circles */
    int rgbMode = (_game.rgb_mode >= 0 && _game.rgb_mode <= 5) ? _game.rgb_mode : 4;
    int fsIdx = rw_ctrl_clamp_int(_game.fs_mode, 0, 2);
    _rightTopBtns[0].backgroundColor = _adjustFan
        ? [theme colorWithAlphaComponent:0.36]
        : [UIColor colorWithWhite:1.0 alpha:0.15];
    _rightTopBtns[1].backgroundColor = (rgbMode != 0)
        ? [theme colorWithAlphaComponent:0.36]
        : [UIColor colorWithWhite:1.0 alpha:0.15];
    _rightTopBtns[2].backgroundColor = (fsIdx != 0)
        ? [theme colorWithAlphaComponent:0.36]
        : [UIColor colorWithWhite:1.0 alpha:0.15];

    /* Brightness slider tracks live screen brightness */
    CGFloat br = [UIScreen mainScreen].brightness;
    if (br < 0.0) br = 0.0;
    if (br > 1.0) br = 1.0;
    [_brightBar setValue:br];
    _brightLbl.text = [NSString stringWithFormat:@"%d%%", (int)lround(br * 100.0)];

    _rightBarIcon.image = rw_gs_glyph(_adjustFan ? GSBlade : GSSpeaker, 18);
    _rightBar.accessibilityLabel = _adjustFan ? @"手动风速" : @"媒体音量";
    _topPill.hidden = _hideStats;
    UIColor *surface = rw_gs_color(rw_gs_palette(p)->selected);
    [_quickTiles[0] applyActive:(_game.fan_policy != RW_FAN_POLICY_OFF) theme:surface];
    [_quickTiles[1] applyActive:!_hideStats theme:surface];
    [_quickTiles[2] applyActive:_quickTiles[2].selected theme:surface];
    [self _syncMediaVolume];
    [_quickTiles[3] setTitleText:rw_gs_rgb_short_title(rgbMode)];
    [_quickTiles[3] applyActive:(rgbMode != 0) theme:surface];
    [_quickTiles[4] setTitleText:rw_gs_fs_short_title(fsIdx)];
    [_quickTiles[4] applyActive:(fsIdx != 0) theme:surface];
    [_quickTiles[5] applyActive:_doubleSwipeGuard theme:surface];
    [_quickTiles[6] applyActive:(_watchStart > 0) theme:surface];
    [_quickTiles[7] applyActive:NO theme:surface];

    NSString *name = [NSString stringWithUTF8String:_game.display_name];
    if (name.length == 0) name = [NSString stringWithUTF8String:_game.bundle_id];
    NSMutableAttributedString *bAttr = [[NSMutableAttributedString alloc] init];
    [bAttr appendAttributedString:[[NSAttributedString alloc] initWithString:@"REDMAGIC"
        attributes:@{
            NSFontAttributeName: [UIFont systemFontOfSize:10.0 weight:UIFontWeightSemibold],
            NSForegroundColorAttributeName: [UIColor colorWithWhite:0.92 alpha:0.92],
            NSKernAttributeName: @2.2
        }]];
    [bAttr appendAttributedString:[[NSAttributedString alloc] initWithString:[NSString stringWithFormat:@"  ·  %@", name]
        attributes:@{
            NSFontAttributeName: [UIFont systemFontOfSize:10.5 weight:UIFontWeightMedium],
            NSForegroundColorAttributeName: [UIColor colorWithWhite:0.86 alpha:0.92]
        }]];
    _brandLbl.attributedText = bAttr;
}

- (NSAttributedString *)_makeTopTelemStringWithSoc:(NSString *)soc batt:(NSString *)batt pct:(NSString *)pct rpm:(uint32_t)rpm
{
    NSMutableAttributedString *s = [[NSMutableAttributedString alloc] init];
    NSDictionary *txtAttrs = @{
        NSFontAttributeName: [UIFont monospacedDigitSystemFontOfSize:10.5 weight:UIFontWeightMedium],
        NSForegroundColorAttributeName: [UIColor colorWithWhite:0.95 alpha:0.96],
    };
    NSArray<NSArray<NSString *> *> *items = @[
        @[ @"thermometer.medium", soc ],
        @[ @"battery.50percent",  pct ],
        @[ @"flame.fill",         batt ],
        @[ @"fanblades.fill",     [NSString stringWithFormat:@"%u RPM", rpm] ],
    ];
    UIColor *iconTint = [UIColor colorWithWhite:0.86 alpha:0.92];
    UIImageSymbolConfiguration *icfg = [UIImageSymbolConfiguration configurationWithPointSize:9.5 weight:UIImageSymbolWeightMedium];
    for (NSUInteger i = 0; i < items.count; i++) {
        if (i > 0) {
            [s appendAttributedString:[[NSAttributedString alloc] initWithString:@"   " attributes:txtAttrs]];
        }
        UIImage *img = [UIImage systemImageNamed:items[i][0] withConfiguration:icfg];
        if (img != nil) {
            UIImage *tinted = [img imageWithTintColor:iconTint renderingMode:UIImageRenderingModeAlwaysOriginal];
            NSTextAttachment *att = [[NSTextAttachment alloc] init];
            att.image = tinted;
            att.bounds = CGRectMake(0.0, -1.5, tinted.size.width * 0.92, tinted.size.height * 0.92);
            [s appendAttributedString:[NSAttributedString attributedStringWithAttachment:att]];
            [s appendAttributedString:[[NSAttributedString alloc] initWithString:@" " attributes:txtAttrs]];
        }
        [s appendAttributedString:[[NSAttributedString alloc] initWithString:items[i][1] attributes:txtAttrs]];
    }
    return s;
}

/* The display link only exists while the overlay is on screen. */
- (void)_readoutFrame:(CADisplayLink *)link
{
    if (!_drawerOpen || !_visible || link.timestamp < _nextReadout) return;
    _nextReadout = link.timestamp + 0.45;
    [self _refreshTelemetry];
}

- (void)_stopReadouts
{
    [_cpuVortexView stop];
    [_gpuVortexView stop];
    [_readoutLink invalidate];
    _readoutLink = nil;
}

- (void)_refreshTelemetry
{
    rw_control_telem_t t;
    char buf[2048];
    memset(&t, 0, sizeof(t));
    t.soc_dc = -2730;
    t.batt_dc = -2730;
    t.fan_batt_dc = -2730;
    t.fan_soc_dc = -2730;
    t.fan_batt_soc = -1;
    if (rw_gs_read_sysctl_str_buf("hw.nx789j_cpu_stats", buf, sizeof(buf))) {
        (void)rw_control_parse_cpu_stats(buf, &t);
    }
    if (rw_gs_read_sysctl_str_buf("hw.nx789j_gpu_stats", buf, sizeof(buf))) {
        (void)rw_control_parse_gpu_stats(buf, &t);
    }
    if (rw_gs_read_sysctl_str_buf("hw.nx789j_fan_stats", buf, sizeof(buf))) {
        (void)rw_control_parse_fan_stats(buf, &t);
    }
    if (rw_gs_read_sysctl_str_buf("hw.nx789j_rgb_stats", buf, sizeof(buf))) {
        (void)rw_control_parse_rgb_stats(buf, &t);
    }

    double pCur = (t.cpu_valid && t.prime_cur_khz > 0) ? ((double)t.prime_cur_khz / 1000000.0) : 0.0;
    _cpuValLbl.text = (pCur > 0.0) ? [NSString stringWithFormat:@"%.2f", pCur] : @"--";
    CGFloat cpuProg = rw_gs_frequency_fraction(t.prime_cur_khz, 1017600, 4320000);
    [_leftRailView showFraction:cpuProg];

    int gMhz = t.gpu_valid ? t.gpu_cur_mhz : 0;
    _gpuValLbl.text = t.gpu_valid ? [NSString stringWithFormat:@"%d", gMhz] : @"--";
    CGFloat gpuProg = rw_gs_frequency_fraction(gMhz, 160, t.gpu_max_mhz > 160 ? t.gpu_max_mhz : 1100);
    [_rightRailView showFraction:gpuProg];

    [self _syncMediaVolume];
    [self _updateWatch];
    /* Update live brightness slider */
    CGFloat br = [UIScreen mainScreen].brightness;
    if (br < 0.0) br = 0.0;
    if (br > 1.0) br = 1.0;
    [_brightBar setValue:br];
    _brightLbl.text = [NSString stringWithFormat:@"%d%%", (int)lround(br * 100.0)];

    /* Update top telemetry pill */
    int sdc = (t.soc_dc > -2000) ? t.soc_dc : t.fan_soc_dc;
    int bdc = (t.batt_dc > -2000) ? t.batt_dc : t.fan_batt_dc;
    uint32_t rpm = t.fan_valid ? t.fan_rpm : 0u;
    NSString *socStr = (sdc > -2000) ? [NSString stringWithFormat:@"%.0f°C", (double)sdc / 10.0] : @"--°C";
    NSString *battStr = (bdc > -2000) ? [NSString stringWithFormat:@"电池%.0f°C", (double)bdc / 10.0] : @"电池--°C";
    NSString *pctStr = (t.fan_batt_soc >= 0) ? [NSString stringWithFormat:@"%d%%", t.fan_batt_soc] : @"--%";
    _topTelemLbl.attributedText = [self _makeTopTelemStringWithSoc:socStr batt:battStr pct:pctStr rpm:rpm];
    [self _layoutTopPillForWidth:_orientRoot.bounds.size.width];

    _fanSpinning = (rpm > 0u);
    [self _syncFanSpinAllowed];
}

- (void)_refreshTelemetryTap
{
    rw_gs_haptic(UIImpactFeedbackStyleLight);
    [self _refreshTelemetry];
}

- (void)_toggleGuardTap
{
    rw_gs_haptic(UIImpactFeedbackStyleLight);
    _doubleSwipeGuard = !_doubleSwipeGuard;
    rw_gs_save_double_swipe_pref(_doubleSwipeGuard);
    [self _syncControlsFromGame];
    [self _showToast:_doubleSwipeGuard ? @"防误触已开启（连滑两次）" : @"防误触已关闭（单滑即开）"];
    rw_da_log("[gamespace] double_swipe=%d\n", _doubleSwipeGuard ? 1 : 0);
}

- (void)_rightTopBtnTap:(UIButton *)sender
{
    switch ((int)sender.tag) {
    case 0:
        _adjustFan = !_adjustFan;
        [self _syncControlsFromGame];
        [self _showToast:_adjustFan ? @"右侧滑动调风速 · 再点风扇返回音量" : @"媒体音量"];
        break;
    case 1: { /* 灯效切换 */
        rw_gs_haptic(UIImpactFeedbackStyleLight);
        static const int kRgbOrder[6] = { 4, 5, 1, 2, 3, 0 };
        int cur = rw_ctrl_clamp_int(_game.rgb_mode, 0, 5);
        int next = 4;
        for (int i = 0; i < 6; i++) {
            if (kRgbOrder[i] == cur) { next = kRgbOrder[(i + 1) % 6]; break; }
        }
        _game.rgb_mode = next;
        [self _commitPolicy];
        break;
    }
    case 2: /* 禁灵动岛防误触 */
        rw_gs_haptic(UIImpactFeedbackStyleLight);
        _game.fs_mode = (_game.fs_mode > RW_GS_FS_OFF) ? RW_GS_FS_OFF : RW_GS_FS_LANDSCAPE_KEEP_BOTTOM;
        [self _commitPolicy];
        rw_gs_set_system_aperture_suppressed(_game.fs_mode > RW_GS_FS_OFF);
        [self _showToast:(_game.fs_mode > RW_GS_FS_OFF) ? @"已禁止灵动岛误触" : @"已恢复灵动岛"];
        break;
    default:
        [self _closeDrawer];
        break;
    }
}

- (void)_handleLeftClosePan:(UIPanGestureRecognizer *)pan
{
    CGPoint tr = [pan translationInView:_orientRoot];
    CGPoint vel = [pan velocityInView:_orientRoot];
    if (pan.state == UIGestureRecognizerStateEnded && (tr.x <= -40.0 || vel.x <= -240.0)) {
        [self _closeDrawer];
    }
}

- (void)_handleRightClosePan:(UIPanGestureRecognizer *)pan
{
    CGPoint tr = [pan translationInView:_orientRoot];
    CGPoint vel = [pan velocityInView:_orientRoot];
    if (pan.state == UIGestureRecognizerStateEnded && (tr.x >= 40.0 || vel.x >= 240.0)) {
        [self _closeDrawer];
    }
}

- (void)_openDrawer
{
    if (!_visible || _drawerOpen) return;
    _drawerOpen = YES;
    _adjustFan = NO;
    _window.drawerOpen = YES;
    _swipeArmed = NO;
    if (_handleHitView != nil) _handleHitView.swipeArmed = NO;
    _armGen++;
    rw_gs_haptic(UIImpactFeedbackStyleLight);
    [self _layoutForOrientation:[self _currentOrientation]];
    [self _syncControlsFromGame];
    [self _refreshTelemetry];

    [_cpuVortexView animateForGPU:NO];
    [_gpuVortexView animateForGPU:YES];
    _nextReadout = CACurrentMediaTime() + 0.45;
    _readoutLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(_readoutFrame:)];
    _readoutLink.preferredFramesPerSecond = 2;
    [_readoutLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];

    _backdropView.hidden = NO;
    _bottomScrim.hidden = NO;
    _leftWing.hidden = NO;
    _rightWing.hidden = NO;
    _topPill.hidden = _hideStats;
    _brandLbl.hidden = NO;
    _handleHitView.hidden = YES;

    CGFloat ow = _orientRoot.bounds.size.width;
    BOOL dual = (ow >= 660.0);
    CGPoint lEnd = _leftWing.center;
    CGPoint rEnd = _rightWing.center;
    if (dual) {
        lEnd.x = kRWGSWingBoxW * 0.5;
        rEnd.x = ow - kRWGSWingBoxW * 0.5;
        _leftWing.center = CGPointMake(-(kRWGSWingBoxW * 0.5 + 24.0), lEnd.y);
        _rightWing.center = CGPointMake(ow + kRWGSWingBoxW * 0.5 + 24.0, rEnd.y);
    } else {
        lEnd.x = ow * 0.5;
        rEnd.x = ow * 0.5;
        _leftWing.center = CGPointMake(-(kRWGSWingBoxW + 24.0), lEnd.y);
        _rightWing.center = CGPointMake(ow + kRWGSWingBoxW + 24.0, rEnd.y);
    }

    [UIView animateWithDuration:0.24 delay:0.0 usingSpringWithDamping:0.88 initialSpringVelocity:0.35 options:UIViewAnimationOptionCurveEaseOut animations:^{
        self->_backdropView.alpha = 1.0;
        self->_bottomScrim.alpha = 1.0;
        self->_leftWing.center = lEnd;
        self->_rightWing.center = rEnd;
        self->_topPill.alpha = 1.0;
        self->_brandLbl.alpha = 1.0;
    } completion:nil];
    rw_da_log("[gamespace] drawer open bid=%s mode=%d win_h=%d win_a=%.2f hp_h=%d lw_h=%d lw=(%.0f,%.0f,%.0f,%.0f)\n",
              _game.bundle_id, _game.perf_mode,
              _window.hidden ? 1 : 0, (double)_window.alpha,
              _handleHitView.hidden ? 1 : 0, _leftWing.hidden ? 1 : 0,
              lEnd.x, lEnd.y, _leftWing.bounds.size.width, _leftWing.bounds.size.height);
}

- (void)_closeDrawer
{
    if (!_drawerOpen) return;
    _drawerOpen = NO;
    [self _stopReadouts];
    _window.drawerOpen = NO;
    [self _syncFanSpinAllowed];
    rw_da_log("[gamespace] drawer close bid=%s\n", _game.bundle_id);

    CGFloat ow = _orientRoot.bounds.size.width;
    BOOL dual = (ow >= 660.0);
    CGPoint lEnd = _leftWing.center;
    CGPoint rEnd = _rightWing.center;
    lEnd.x = dual ? -(kRWGSWingBoxW * 0.5 + 24.0) : -(kRWGSWingBoxW + 24.0);
    rEnd.x = dual ? (ow + kRWGSWingBoxW * 0.5 + 24.0) : (ow + kRWGSWingBoxW + 24.0);

    [UIView animateWithDuration:0.18 delay:0.0 options:UIViewAnimationOptionCurveEaseIn animations:^{
        self->_backdropView.alpha = 0.0;
        self->_bottomScrim.alpha = 0.0;
        self->_leftWing.center = lEnd;
        self->_rightWing.center = rEnd;
        self->_topPill.alpha = 0.0;
        self->_brandLbl.alpha = 0.0;
        self->_toastPill.alpha = 0.0;
    } completion:^(BOOL finished) {
        (void)finished;
        if (!self->_drawerOpen) {
            self->_backdropView.hidden = YES;
            self->_bottomScrim.hidden = YES;
            self->_leftWing.hidden = YES;
            self->_rightWing.hidden = YES;
            self->_topPill.hidden = YES;
            self->_brandLbl.hidden = YES;
            self->_toastPill.hidden = YES;
            self->_handleHitView.hidden = !self->_visible;
            [self _setPillVisual:0];
        }
    }];
}

- (void)_commitPolicy
{
    _game.enabled = 1;
    rw_gs_game_clamp(&_game);
    [self _syncControlsFromGame];

    pthread_mutex_lock(&g_gs_lock);
    (void)rw_gs_cfg_upsert(&g_gs_cfg, &_game);
    g_gs_cfg_gen++;
    pthread_mutex_unlock(&g_gs_lock);

    rw_gs_spawn_ctl_async(@[
        @"gs-set",
        [NSString stringWithUTF8String:_game.bundle_id],
        [NSString stringWithUTF8String:_game.display_name],
        @"1",
        [NSString stringWithFormat:@"%d", _game.perf_mode],
        [NSString stringWithFormat:@"%d", _game.fan_policy],
        [NSString stringWithFormat:@"%d", _game.fan_duty],
        [NSString stringWithFormat:@"%d", _game.rgb_mode],
        [NSString stringWithFormat:@"%d", _game.fs_mode],
        [NSString stringWithFormat:@"%d", _game.fs_margin_pt],
    ]);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 240LL * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (self->_drawerOpen) [self _refreshTelemetry];
    });
}

- (void)_modeCardTap:(RWGameSpaceModeCard *)sender
{
    rw_gs_haptic(UIImpactFeedbackStyleMedium);
    _game.perf_mode = rw_ctrl_clamp_int((int)sender.tag, 0, 3);
    [self _commitPolicy];
    [self _refreshTelemetry];
}

- (void)_cycleModeTap
{
    rw_gs_haptic(UIImpactFeedbackStyleMedium);
    _game.perf_mode = (_game.perf_mode + 1) % 4;
    [self _commitPolicy];
    [self _refreshTelemetry];
}

- (void)_cycleFanPolicyTap
{
    rw_gs_haptic(UIImpactFeedbackStyleLight);
    if (_game.fan_policy == RW_FAN_POLICY_AUTO) {
        _game.fan_policy = RW_FAN_POLICY_QUIET;
    } else if (_game.fan_policy == RW_FAN_POLICY_QUIET) {
        _game.fan_policy = RW_FAN_POLICY_MANUAL;
        if (_game.fan_duty < RW_FAN_DUTY_MIN_RUN) _game.fan_duty = 80;
    } else if (_game.fan_policy == RW_FAN_POLICY_MANUAL) {
        _game.fan_policy = RW_FAN_POLICY_OFF;
    } else {
        _game.fan_policy = RW_FAN_POLICY_AUTO;
    }
    [self _commitPolicy];
}

- (void)_quickTileTap:(RWGameSpaceQuickTile *)sender
{
    switch ((int)sender.tag) {
    case 0:
        rw_gs_haptic(UIImpactFeedbackStyleLight);
        if (_game.fan_policy == RW_FAN_POLICY_OFF) {
            _game.fan_policy = _restoreFanPolicy > 0 ? _restoreFanPolicy : RW_FAN_POLICY_AUTO;
        } else {
            _restoreFanPolicy = _game.fan_policy;
            _game.fan_policy = RW_FAN_POLICY_OFF;
        }
        [self _commitPolicy];
        break;
    case 1:
        _hideStats = !_hideStats;
        [self _syncControlsFromGame];
        break;
    case 2:
        if (sender.selected && !_lastAudible) [self _showToast:@"请滑动右侧音量条设置音量"];
        else [self _setMediaVolume:sender.selected ? _lastAudible : 0];
        break;
    case 3: { /* 流光灯效 */
        rw_gs_haptic(UIImpactFeedbackStyleLight);
        static const int kRgbOrder[6] = { 4, 5, 1, 2, 3, 0 };
        int cur = rw_ctrl_clamp_int(_game.rgb_mode, 0, 5);
        int next = 4;
        for (int i = 0; i < 6; i++) {
            if (kRgbOrder[i] == cur) { next = kRgbOrder[(i + 1) % 6]; break; }
        }
        _game.rgb_mode = next;
        [self _commitPolicy];
        break;
    }
    case 4: /* 禁灵动岛防误触 */
        rw_gs_haptic(UIImpactFeedbackStyleLight);
        _game.fs_mode = (_game.fs_mode > RW_GS_FS_OFF) ? RW_GS_FS_OFF : RW_GS_FS_LANDSCAPE_KEEP_BOTTOM;
        [self _commitPolicy];
        rw_gs_set_system_aperture_suppressed(_game.fs_mode > RW_GS_FS_OFF);
        [self _showToast:(_game.fs_mode > RW_GS_FS_OFF) ? @"已禁止灵动岛误触" : @"已恢复灵动岛"];
        break;
    case 5: /* 防误触 */
        [self _toggleGuardTap];
        break;
    case 6:
        if (_watchStart) {
            [self _updateWatch];
            _watchStart = 0;
        } else {
            _watchStart = CACurrentMediaTime();
            [self _updateWatch];
        }
        [self _syncControlsFromGame];
        break;
    case 7: /* 退出空间 */
        [self _restoreDailyTap];
        break;
    default:
        break;
    }
}

- (void)_restoreDailyTap
{
    rw_gs_haptic(UIImpactFeedbackStyleMedium);
    [self _closeDrawer];
    pthread_mutex_lock(&g_gs_lock);
    const char *exitBid = (g_gs_active_bid[0] != '\0') ? g_gs_active_bid : _game.bundle_id;
    if (exitBid != NULL && exitBid[0] != '\0') {
        snprintf(g_gs_manual_exit_bid, sizeof(g_gs_manual_exit_bid), "%s", exitBid);
    }
    g_gs_active_bid[0] = '\0';
    pthread_mutex_unlock(&g_gs_lock);
    rw_gs_set_system_aperture_suppressed(false);
    rw_gs_spawn_ctl_async(@[@"gs-exit"]);
    [self hideImmediately];
}

- (void)showForGame:(const rw_gs_game_t *)game
{
    if (game == NULL || game->bundle_id[0] == '\0') return;
    [self _ensureWindow];
    _game = *game;
    _visible = YES;
    _window.hidden = NO;
    _handleHitView.hidden = _drawerOpen;
    [self _layoutForOrientation:[self _currentOrientation]];
    if (_drawerOpen) {
        [self _syncControlsFromGame];
        [self _refreshTelemetry];
        [self _syncFanSpinAllowed];
    }
}

- (void)hideImmediately
{
    _visible = NO;
    _drawerOpen = NO;
    _restoreFanPolicy = 0;
    _watchStart = 0;
    [_quickTiles[6] setTitleText:@"秒表"];
    [self _stopReadouts];
    _swipeArmed = NO;
    if (_handleHitView != nil) _handleHitView.swipeArmed = NO;
    _armGen++;
    _toastGen++;
    [self _syncFanSpinAllowed];
    if (_window != nil) {
        _window.drawerOpen = NO;
        _window.hidden = YES;
        _backdropView.alpha = 0.0;
        _backdropView.hidden = YES;
        _bottomScrim.alpha = 0.0;
        _bottomScrim.hidden = YES;
        _leftWing.hidden = YES;
        _rightWing.hidden = YES;
        _topPill.alpha = 0.0;
        _topPill.hidden = YES;
        _brandLbl.alpha = 0.0;
        _brandLbl.hidden = YES;
        _toastPill.alpha = 0.0;
        _toastPill.hidden = YES;
        _handleHitView.hidden = YES;
        [self _setPillVisual:0];
    }
}

- (void)toggleDrawer
{
    if (!_visible) return;
    if (_drawerOpen) [self _closeDrawer];
    else [self _openDrawer];
}

- (void)syncOrientation
{
    if (!_visible || _window == nil) return;
    UIInterfaceOrientation ori = [self _currentOrientation];
    if (ori != _lastOrient) {
        [self _layoutForOrientation:ori];
    }
}

@end

static void
rw_gs_overlay_show_for_game(const rw_gs_game_t *game)
{
    [[RWGameSpaceOverlayController shared] showForGame:game];
}

static void
rw_gs_overlay_hide_immediately(void)
{
    [[RWGameSpaceOverlayController shared] hideImmediately];
}

static void
rw_gs_overlay_toggle_drawer(void)
{
    [[RWGameSpaceOverlayController shared] toggleDrawer];
}

static void
rw_gs_overlay_sync_orientation(void)
{
    [[RWGameSpaceOverlayController shared] syncOrientation];
}

/* ---- Hook Installation ---- */
static void
rw_da_install_system_aperture_guards_locked(void)
{
    if (g_hooked_sa_named) {
        return;
    }
    Class vc = objc_getClass("SBSystemApertureViewController");
    Class cv = objc_getClass("SBSystemApertureContainerView");
    Class ctrl = objc_getClass("SBSystemApertureController");
    Class sd = objc_getClass("SBSystemApertureWindowSceneDelegate");
    Class es = objc_getClass("SBUISystemApertureElementSource");
    Class gm = objc_getClass("_SBSystemApertureGainMapView");
    Class lm = objc_getClass("SBUISystemApertureLayoutMetrics");
    Class sw = objc_getClass("SBSystemApertureWindow");
    Class ssw = objc_getClass("SBUISystemApertureSecureWindow");

    if (vc != Nil) {
        (void)rw_da_hook_sa_slot(vc, "_setBlobRadius:", g_sa_vd_imps, g_sa_vd_orig, &g_sa_vd_used, RW_DA_SA_VD_SLOTS, 3u, "v");
        (void)rw_da_hook_sa_slot(vc, "systemApertureManagerRequestsHostNeedsLayout:", g_sa_v1_imps, g_sa_v1_orig, &g_sa_v1_used, RW_DA_SA_V1_SLOTS, 3u, "v");
        (void)rw_da_hook_sa_slot(vc, "viewWillLayoutSubviews", g_sa_v0_imps, g_sa_v0_orig, &g_sa_v0_used, RW_DA_SA_V0_SLOTS, 2u, "v");
        (void)rw_da_hook_sa_slot(vc, "viewDidLayoutSubviews", g_sa_v0_imps, g_sa_v0_orig, &g_sa_v0_used, RW_DA_SA_V0_SLOTS, 2u, "v");
        (void)rw_da_hook_method(vc, "_updatePreferencesForReasonSystemApertureManager:updates:", (IMP)hook_sa_vc_updatePrefs, (IMP *)&orig_sa_vc_updatePrefs, 4u, "v");
        (void)rw_da_hook_method(vc, "systemApertureContainerView:didChangeFrame:", (IMP)hook_sa_vc_didChangeFrame, (IMP *)&orig_sa_vc_didChangeFrame, 4u, "v");
        (void)rw_da_hook_method(vc, "systemApertureContainerView:didChangeCenter:", (IMP)hook_sa_vc_didChangeCenter, (IMP *)&orig_sa_vc_didChangeCenter, 4u, "v");
        (void)rw_da_hook_method(vc, "viewWillTransitionToSize:withTransitionCoordinator:", (IMP)hook_sa_vc_willTransition, (IMP *)&orig_sa_vc_willTransition, 4u, "v");
        (void)rw_da_hook_method(vc, "gestureRecognizerShouldBegin:", (IMP)hook_sa_vc_grShouldBegin, (IMP *)&orig_sa_vc_grShouldBegin, 3u, "B");
    }
    if (cv != Nil) {
        (void)rw_da_hook_sa_slot(cv, "setBounds:", g_sa_vr_imps, g_sa_vr_orig, &g_sa_vr_used, RW_DA_SA_VR_SLOTS, 3u, "v");
        (void)rw_da_hook_sa_slot(cv, "setFrame:", g_sa_vr_imps, g_sa_vr_orig, &g_sa_vr_used, RW_DA_SA_VR_SLOTS, 3u, "v");
        (void)rw_da_hook_sa_slot(cv, "_layoutHitTestViewWithBounds:", g_sa_vr_imps, g_sa_vr_orig, &g_sa_vr_used, RW_DA_SA_VR_SLOTS, 3u, "v");
        (void)rw_da_hook_sa_slot(cv, "_setCornerRadius:", g_sa_vd_imps, g_sa_vd_orig, &g_sa_vd_used, RW_DA_SA_VD_SLOTS, 3u, "v");
        (void)rw_da_hook_sa_slot(cv, "_setContinuousCornerRadius:", g_sa_vd_imps, g_sa_vd_orig, &g_sa_vd_used, RW_DA_SA_VD_SLOTS, 3u, "v");
        (void)rw_da_hook_sa_slot(cv, "setIDCornerRadius:", g_sa_vd_imps, g_sa_vd_orig, &g_sa_vd_used, RW_DA_SA_VD_SLOTS, 3u, "v");
        (void)rw_da_hook_sa_slot(cv, "layoutSubviews", g_sa_v0_imps, g_sa_v0_orig, &g_sa_v0_used, RW_DA_SA_V0_SLOTS, 2u, "v");
        (void)rw_da_hook_sa_slot(cv, "traitCollectionDidChange:", g_sa_v1_imps, g_sa_v1_orig, &g_sa_v1_used, RW_DA_SA_V1_SLOTS, 3u, "v");
        (void)rw_da_hook_method(cv, "hitTest:withEvent:", (IMP)hook_sa_cv_hitTest, (IMP *)&orig_sa_cv_hitTest, 4u, "@");
    }
    if (ctrl != Nil) {
        (void)rw_da_hook_sa_slot(ctrl, "createHighLevelSystemApertureWindowWithWindowScene:", g_sa_v1_imps, g_sa_v1_orig, &g_sa_v1_used, RW_DA_SA_V1_SLOTS, 3u, "v");
        (void)rw_da_hook_sa_slot(ctrl, "_ensureSystemAperturesOnCorrectDisplays", g_sa_v0_imps, g_sa_v0_orig, &g_sa_v0_used, RW_DA_SA_V0_SLOTS, 2u, "v");
        (void)rw_da_hook_sa_slot(ctrl, "highLevelContinuitySystemApertureWindowSceneDidConnect:", g_sa_v1_imps, g_sa_v1_orig, &g_sa_v1_used, RW_DA_SA_V1_SLOTS, 3u, "v");
        (void)rw_da_hook_sa_slot(ctrl, "_updateVisibilityForCloningAndSnapshots", g_sa_v0_imps, g_sa_v0_orig, &g_sa_v0_used, RW_DA_SA_V0_SLOTS, 2u, "v");
        (void)rw_da_hook_method(ctrl, "defaultIslandFrameInCoordinateSpace:", (IMP)hook_sa_ctrl_defaultIsland, (IMP *)&orig_sa_ctrl_defaultIsland, 3u, "{CGRect");
        (void)rw_da_hook_method(ctrl, "gestureRecognizerShouldBegin:", (IMP)hook_sa_ctrl_grShouldBegin, (IMP *)&orig_sa_ctrl_grShouldBegin, 3u, "B");
    }
    if (sd != Nil) {
        (void)rw_da_hook_method(sd, "scene:willConnectToSession:options:", (IMP)hook_sa_scene_willConnect, (IMP *)&orig_sa_scene_willConnect, 5u, "v");
        (void)rw_da_hook_method(sd, "windowScene:didUpdateCoordinateSpace:interfaceOrientation:traitCollection:", (IMP)hook_sa_ws_didUpdate, (IMP *)&orig_sa_ws_didUpdate, 6u, "v");
        (void)rw_da_hook_sa_slot(sd, "sceneWillEnterForeground:", g_sa_v1_imps, g_sa_v1_orig, &g_sa_v1_used, RW_DA_SA_V1_SLOTS, 3u, "v");
    }
    if (es != Nil) {
        (void)rw_da_hook_sa_slot(es, "_updateTraitCollectionForElementIfNeeded", g_sa_v0_imps, g_sa_v0_orig, &g_sa_v0_used, RW_DA_SA_V0_SLOTS, 2u, "v");
        (void)rw_da_hook_sa_slot(es, "_animateWithSceneResizeAction:", g_sa_v1_imps, g_sa_v1_orig, &g_sa_v1_used, RW_DA_SA_V1_SLOTS, 3u, "v");
        (void)rw_da_hook_sa_slot(es, "_contentSizeCategoryDidChange", g_sa_v0_imps, g_sa_v0_orig, &g_sa_v0_used, RW_DA_SA_V0_SLOTS, 2u, "v");
        (void)rw_da_hook_sa_slot(es, "anchorFrameForLeadingView", g_sa_r0_imps, g_sa_r0_orig, &g_sa_r0_used, RW_DA_SA_R0_SLOTS, 2u, "{CGRect");
        (void)rw_da_hook_sa_slot(es, "anchorFrameForTrailingView", g_sa_r0_imps, g_sa_r0_orig, &g_sa_r0_used, RW_DA_SA_R0_SLOTS, 2u, "{CGRect");
        (void)rw_da_hook_sa_slot(es, "anchorFrameForMinimalView", g_sa_r0_imps, g_sa_r0_orig, &g_sa_r0_used, RW_DA_SA_R0_SLOTS, 2u, "{CGRect");
        (void)rw_da_hook_sa_slot(es, "anchorFrameForDetachedMinimalView", g_sa_r0_imps, g_sa_r0_orig, &g_sa_r0_used, RW_DA_SA_R0_SLOTS, 2u, "{CGRect");
        (void)rw_da_hook_method(es, "_handleSceneResizeAction:", (IMP)hook_sa_elem_handleResize, (IMP *)&orig_sa_elem_handleResize, 3u, "B");
        (void)rw_da_hook_method(es, "_ensureAccessoryView:hasLayoutFrame:", (IMP)hook_sa_elem_ensureAccessory, (IMP *)&orig_sa_elem_ensureAccessory, 4u, "v");
    }
    if (gm != Nil) {
        (void)rw_da_hook_sa_slot(gm, "_setCornerRadius:", g_sa_vd_imps, g_sa_vd_orig, &g_sa_vd_used, RW_DA_SA_VD_SLOTS, 3u, "v");
        (void)rw_da_hook_sa_slot(gm, "_setContinuousCornerRadius:", g_sa_vd_imps, g_sa_vd_orig, &g_sa_vd_used, RW_DA_SA_VD_SLOTS, 3u, "v");
        (void)rw_da_hook_sa_slot(gm, "setIDCornerRadius:", g_sa_vd_imps, g_sa_vd_orig, &g_sa_vd_used, RW_DA_SA_VD_SLOTS, 3u, "v");
    }
    if (lm != Nil) {
        (void)rw_da_hook_sa_slot(lm, "maximumContinuousCornerRadius", g_sa_d0_imps, g_sa_d0_orig, &g_sa_d0_used, RW_DA_SA_D0_SLOTS, 2u, "d");
        (void)rw_da_hook_sa_slot(lm, "minimumContinuousCornerRadius", g_sa_d0_imps, g_sa_d0_orig, &g_sa_d0_used, RW_DA_SA_D0_SLOTS, 2u, "d");
        (void)rw_da_hook_sa_slot(lm, "_minimumScreenEdgeInset", g_sa_d0_imps, g_sa_d0_orig, &g_sa_d0_used, RW_DA_SA_D0_SLOTS, 2u, "d");
    }
    if (sw != Nil) {
        (void)rw_da_hook_sa_slot(sw, "layoutSubviews", g_sa_v0_imps, g_sa_v0_orig, &g_sa_v0_used, RW_DA_SA_V0_SLOTS, 2u, "v");
        (void)rw_da_hook_method(sw, "hitTest:withEvent:", (IMP)hook_sa_sw_hitTest, (IMP *)&orig_sa_sw_hitTest, 4u, "@");
        (void)rw_da_hook_method(sw, "setAlpha:", (IMP)hook_sa_sw_setAlpha, (IMP *)&orig_sa_sw_setAlpha, 3u, "v");
    }
    if (ssw != Nil) {
        (void)rw_da_hook_sa_slot(ssw, "layoutSubviews", g_sa_v0_imps, g_sa_v0_orig, &g_sa_v0_used, RW_DA_SA_V0_SLOTS, 2u, "v");
        (void)rw_da_hook_method(ssw, "hitTest:withEvent:", (IMP)hook_sa_ssw_hitTest, (IMP *)&orig_sa_ssw_hitTest, 4u, "@");
        (void)rw_da_hook_method(ssw, "setAlpha:", (IMP)hook_sa_ssw_setAlpha, (IMP *)&orig_sa_ssw_setAlpha, 3u, "v");
    }
    if (vc != Nil && cv != Nil && ctrl != Nil) {
        g_hooked_sa_named = true;
    }
}

static size_t
rw_da_scan_corner_radii_classes_locked(void)
{
    unsigned int clsCount = 0u;
    Class *classes = objc_copyClassList(&clsCount);
    if (classes == NULL) {
        return g_cr_used;
    }

    SEL crSel = sel_registerName("cornerRadiiForIndex:");
    for (unsigned int i = 0u; i < clsCount; i++) {
        Class cls = classes[i];
        if (cls == Nil) {
            continue;
        }
        const char *cname = class_getName(cls);
        if (cname != NULL && strstr(cname, "SystemAperture") != NULL) {
            continue;
        }
        unsigned int mCount = 0u;
        Method *methods = class_copyMethodList(cls, &mCount);
        if (methods == NULL) {
            continue;
        }
        for (unsigned int j = 0u; j < mCount; j++) {
            Method m = methods[j];
            if (method_getName(m) != crSel) {
                continue;
            }
            const char *enc = method_getTypeEncoding(m);
            if (enc == NULL || strncmp(enc, "{UIRectCornerRadii=dddd}", 24) != 0) {
                continue;
            }
            if (method_getNumberOfArguments(m) != 3u) {
                continue;
            }
            IMP cur = method_getImplementation(m);
            if (rw_da_imp_in_table(cur, g_cr_imps, g_cr_used)) {
                break;
            }
            if (g_cr_used >= RW_DA_CR_SLOTS) {
                rw_da_log("[display_align] WARN: CR slot cap (%u) reached at %s\n",
                          (unsigned)RW_DA_CR_SLOTS, cname ? cname : "?");
                break;
            }
            size_t slot = g_cr_used++;
            bool is_iz = rw_da_is_icon_zoom_modifier_class(cname);
            __atomic_store_n(&g_cr_is_icon_zoom[slot], is_iz, __ATOMIC_RELEASE);
            __atomic_store_n(&g_cr_orig[slot], cur, __ATOMIC_RELEASE);
            method_setImplementation(m, g_cr_imps[slot]);
            break;
        }
        free(methods);
    }
    free(classes);
    return g_cr_used;
}

static void
rw_da_install_all_hooks(const char *reason)
{
    if (g_disabled) {
        return;
    }
    pthread_mutex_lock(&g_hook_lock);

    rw_da_install_system_aperture_guards_locked();

    if (!g_hooked_uiscreen) {
        Class scr = objc_getClass("UIScreen");
        if (scr != Nil) {
            bool ok1 = rw_da_hook_method(scr, "_displayCornerRadius",
                                         (IMP)hook_uiScreenCornerRadius,
                                         (IMP *)&orig_uiScreenCornerRadius, 2u, "d");
            bool ok2 = rw_da_hook_method(scr, "_displayCornerRadiusIgnoringZoom",
                                         (IMP)hook_uiScreenCornerRadiusIgnZoom,
                                         (IMP *)&orig_uiScreenCornerRadiusIgnZoom, 2u, "d");
            g_hooked_uiscreen = ok1 && ok2;
        }
    }

    if (!g_hooked_trait) {
        Class tc = objc_getClass("UITraitCollection");
        if (tc != Nil) {
            g_hooked_trait = rw_da_hook_method(tc, "displayCornerRadius",
                                               (IMP)hook_traitDisplayCornerRadius,
                                               (IMP *)&orig_traitDisplayCornerRadius, 2u, "d");
        }
    }

    if (!g_hooked_pageview) {
        Class pv = objc_getClass("SBAppSwitcherPageView");
        if (pv != Nil) {
            g_hooked_pageview = rw_da_hook_method(pv, "setCornerRadii:",
                                                  (IMP)hook_pageViewSetCornerRadii,
                                                  (IMP *)&orig_pageViewSetCornerRadii, 3u, "v");
        }
    }

    if (!g_hooked_itemcont) {
        Class ic = objc_getClass("SBFluidSwitcherItemContainer");
        if (ic != Nil) {
            g_hooked_itemcont = rw_da_hook_method(ic, "setContentCornerRadii:",
                                                  (IMP)hook_itemContSetContentCornerRadii,
                                                  (IMP *)&orig_itemContSetContentCornerRadii, 3u, "v");
        }
    }

    if (!g_hooked_sbapp) {
        Class app = objc_getClass("SBApplication");
        if (app != Nil) {
            bool a1 = rw_da_hook_method(app, "isClassic",
                                        (IMP)hook_sbapp_isClassic, (IMP *)&orig_sbapp_isClassic, 2u, "B");
            bool a2 = rw_da_hook_method(app, "_classicMode",
                                        (IMP)hook_sbapp_classicMode, (IMP *)&orig_sbapp_classicMode, 2u, "q");
            bool a3 = rw_da_hook_method(app, "_defaultClassicMode",
                                        (IMP)hook_sbapp_defaultClassicMode, (IMP *)&orig_sbapp_defaultClassicMode, 2u, "q");
            bool a4 = rw_da_hook_method(app, "classicAppFullScreen",
                                        (IMP)hook_sbapp_classicFullScreen, (IMP *)&orig_sbapp_classicFullScreen, 2u, "B");
            g_hooked_sbapp = a1 && a2 && a3 && a4;
        }
    }

    if (!g_hooked_sbappinfo) {
        Class info = objc_getClass("SBApplicationInfo");
        if (info != Nil) {
            g_hooked_sbappinfo = rw_da_hook_method(info, "disablesClassicMode",
                                                   (IMP)hook_sbappinfo_disablesClassic,
                                                   (IMP *)&orig_sbappinfo_disablesClassic, 2u, "B");
        }
    }

    if (!g_hooked_snapview) {
        Class sv = objc_getClass("SBAppSwitcherReusableSnapshotView");
        if (sv != Nil) {
            bool s1 = rw_da_hook_method(sv, "_snapshotImageFrameForCacheEntry:",
                                        (IMP)hook_snap_frameForEntry,
                                        (IMP *)&orig_snap_frameForEntry, 3u, "{CGRect");
            bool s2 = rw_da_hook_method(sv, "_configureSnapshotImageView:cacheEntry:",
                                        (IMP)hook_snap_configureIV,
                                        (IMP *)&orig_snap_configureIV, 4u, "v");
            g_hooked_snapview = s1 && s2;
        }
    }

    size_t prev_cr = g_cr_used;
    size_t cr_total = rw_da_scan_corner_radii_classes_locked();
    rw_gs_install_hooks_locked();

    if (strcmp(reason, "init") == 0 || strcmp(reason, "main") == 0 || cr_total != prev_cr) {
        rw_da_log("[display_align] hooks(%s): target=%.1fpt en=%d scr=%d tc=%d pv=%d ic=%d "
                  "cr=%zu sbapp=%d info=%d snap=%d sa=%d(v0=%zu,v1=%zu,vd=%zu,vr=%zu,d0=%zu,r0=%zu) "
                  "gs=%d(front=%d)\n",
                  reason, g_target_radius, g_corner_override ? 1 : 0,
                  g_hooked_uiscreen ? 1 : 0, g_hooked_trait ? 1 : 0,
                  g_hooked_pageview ? 1 : 0, g_hooked_itemcont ? 1 : 0,
                  cr_total, g_hooked_sbapp ? 1 : 0, g_hooked_sbappinfo ? 1 : 0,
                  g_hooked_snapview ? 1 : 0, g_hooked_sa_named ? 1 : 0,
                  g_sa_v0_used, g_sa_v1_used, g_sa_vd_used,
                  g_sa_vr_used, g_sa_d0_used, g_sa_r0_used,
                  g_gs_disabled ? 0 : 1,
                  g_gs_hooked_front ? 1 : 0);
    }

    pthread_mutex_unlock(&g_hook_lock);
}

static void
rw_da_on_image_loaded(const struct mach_header *mh, intptr_t slide)
{
    (void)slide;
    if (g_disabled) {
        return;
    }
    Dl_info info;
    if (mh != NULL && dladdr(mh, &info) != 0 && info.dli_fname != NULL) {
        const char *fn = info.dli_fname;
        if (strstr(fn, "SpringBoard") == NULL &&
            strstr(fn, "SystemAperture") == NULL &&
            strstr(fn, "UIKitCore") == NULL &&
            strstr(fn, "UIKitServices") == NULL) {
            return;
        }
    }
    rw_da_install_all_hooks("dyld");
}

static bool
rw_da_load_config_radius(double *out_radius, bool *out_override_enabled)
{
    int fd = open(kConfigPath, O_RDONLY | O_NOCTTY);
    if (fd < 0) {
        return false;
    }
    char buf[4096];
    size_t total = 0u;
    while (total < sizeof(buf)) {
        ssize_t n = read(fd, buf + total, sizeof(buf) - total);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            close(fd);
            return false;
        }
        if (n == 0) {
            break;
        }
        total += (size_t)n;
    }
    close(fd);
    return rw_da_parse_corner_radius_conf_buf(buf, total, out_radius, out_override_enabled);
}

__attribute__((constructor))
static void
rw_display_align_entry(void)
{
    @autoreleasepool {
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
        if (![bid isEqualToString:@"com.apple.springboard"]) {
            return;
        }
        if (access(kDisableFlag1, F_OK) == 0 || access(kDisableFlag2, F_OK) == 0) {
            g_disabled = true;
            g_gs_disabled = true;
            rw_da_log("[display_align] disabled via kill-switch file\n");
            return;
        }
        g_gs_disabled = (access(RW_GAMESPACE_DISABLE_SENTINEL, F_OK) == 0);
        if (!g_gs_disabled) {
            pthread_mutex_lock(&g_gs_lock);
            rw_gs_reload_cfg_locked(false);
            pthread_mutex_unlock(&g_gs_lock);
        }
        const char *env_val = getenv("RW_DISPLAY_CORNER_RADIUS");
        double cfg_radius = RW_DA_DEFAULT_CORNER_RADIUS;
        bool cfg_override = true;
        if (env_val != NULL && env_val[0] != '\0') {
            g_target_radius = rw_da_parse_corner_radius_env(env_val, &g_corner_override);
        } else if (rw_da_load_config_radius(&cfg_radius, &cfg_override)) {
            g_target_radius = cfg_radius;
            g_corner_override = cfg_override;
            rw_da_log("[display_align] loaded %s: target=%.1fpt en=%d\n",
                      kConfigPath, g_target_radius, g_corner_override ? 1 : 0);
        } else {
            g_target_radius = RW_DA_DEFAULT_CORNER_RADIUS;
            g_corner_override = true;
        }

        rw_da_install_all_hooks("init");
        _dyld_register_func_for_add_image(rw_da_on_image_loaded);
        dispatch_async(dispatch_get_main_queue(), ^{
            rw_da_install_all_hooks("main");
            rw_gs_start_monitors();
        });
    }
}
