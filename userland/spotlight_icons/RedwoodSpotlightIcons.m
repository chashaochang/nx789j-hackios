/*
 * RedwoodSpotlightIcons.m -- Flat bitmap icon rendering & software renderer
 * enablement for Spotlight (mirrors libredwood26 SpringBoard icon hooks).
 *
 * ZERO PrivateFrameworks link dependencies.
 * Active ONLY inside Spotlight.
 */
#import <CoreFoundation/CoreFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <os/lock.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static const char *const kDebugFlag = "/private/var/hakios/.spotlight_icons_debug";
static const char *const kLogPath = "/private/var/tmp/rw_spotlight_icons.log";
static bool g_sp_debug = false;
static os_unfair_lock g_lock = OS_UNFAIR_LOCK_INIT;
static int g_sb_hooked = 0;

static void sp_log(const char *fmt, ...) __attribute__((format(printf, 1, 2)));

static void
sp_log(const char *fmt, ...)
{
    if (!g_sp_debug) {
        return;
    }
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    if (n <= 0) {
        return;
    }
    if (n >= (int)sizeof(buf)) {
        n = (int)sizeof(buf) - 1;
    }
    struct stat st;
    int flags = O_WRONLY | O_CREAT | O_NOCTTY |
        ((stat(kLogPath, &st) == 0 && st.st_size > 65536) ? O_TRUNC : O_APPEND);
    int fd = open(kLogPath, flags, 0644);
    if (fd >= 0) {
        (void)write(fd, buf, (size_t)n);
        close(fd);
    }
}

static BOOL sp_ret_no(id self, SEL _cmd)
{
    (void)self;
    (void)_cmd;
    return NO;
}

static BOOL sp_ret_yes(id self, SEL _cmd)
{
    (void)self;
    (void)_cmd;
    return YES;
}

static int
sp_swizzle_inst(Class cls, const char *sel_name, IMP repl)
{
    SEL s = sel_registerName(sel_name);
    Method m = cls != Nil ? class_getInstanceMethod(cls, s) : NULL;
    if (m == NULL) {
        return 0;
    }
    if (method_getImplementation(m) == repl) {
        return 1;
    }
    Class sup = class_getSuperclass(cls);
    Method sm = sup != Nil ? class_getInstanceMethod(sup, s) : NULL;
    if (sm != NULL && method_getImplementation(m) == method_getImplementation(sm)) {
        if (class_addMethod(cls, s, repl, method_getTypeEncoding(m))) {
            return 1;
        }
    }
    method_setImplementation(m, repl);
    return 1;
}

static int
sp_swizzle_class(Class cls, const char *sel_name, IMP repl)
{
    Class meta = cls != Nil ? object_getClass((id)cls) : Nil;
    return sp_swizzle_inst(meta, sel_name, repl);
}

static void
sp_apply_hooks(void)
{
    int cnt = 0;
    int hooked_now = 0;
    os_unfair_lock_lock(&g_lock);
    if (!g_sb_hooked) {
        Class sbiv = objc_getClass("SBIconImageView");
        if (sbiv != Nil) {
            cnt += sp_swizzle_inst(sbiv, "shouldDisplayImageLayer", (IMP)sp_ret_no);
            cnt += sp_swizzle_inst(sbiv, "prefersFlatImageLayers", (IMP)sp_ret_yes);
            cnt += sp_swizzle_inst(sbiv, "shouldForceBitmapImages", (IMP)sp_ret_yes);
            cnt += sp_swizzle_class(sbiv, "allowsImageLayer", (IMP)sp_ret_no);
            __atomic_store_n(&g_sb_hooked, 1, __ATOMIC_RELEASE);
            hooked_now = 1;
        }
    }
    os_unfair_lock_unlock(&g_lock);

    if (hooked_now) {
        sp_log("[sp-icons] pid=%d SBIconImageView hooks=%d/4\n", getpid(), cnt);
    }
}

static void
sp_image_added(const struct mach_header *mh, intptr_t slide)
{
    (void)mh;
    (void)slide;
    if (__atomic_load_n(&g_sb_hooked, __ATOMIC_ACQUIRE) != 0) {
        return;
    }
    sp_apply_hooks();
}

__attribute__((constructor))
static void
rw_spotlight_icons_init(void)
{
    const char *prog = getprogname();
    if (prog == NULL || strcmp(prog, "Spotlight") != 0) {
        return;
    }
    g_sp_debug = (access(kDebugFlag, F_OK) == 0);
    setenv("FORCE_SOFTWARE_RENDERER", "1", 1);
    sp_log("[sp-icons] init pid=%d FORCE_SOFTWARE_RENDERER=1\n", getpid());
    sp_apply_hooks();
    if (__atomic_load_n(&g_sb_hooked, __ATOMIC_ACQUIRE) == 0) {
        _dyld_register_func_for_add_image(sp_image_added);
    }
}
