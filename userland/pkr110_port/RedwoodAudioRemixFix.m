/*
 * RedwoodAudioRemixFix.dylib — NX789J (SM8750 / iOS 26.6.2)
 *
 * Prevents synchronous re-entrancy crash when -[AudioRemixSubscriber activate]
 * invokes -[AudioRemixSubscriber handleReceiveCompletion:] on the same stack.
 * Loaded via TweakInject strictly into VoiceMemos & Camera (0 B exec_inject delta).
 *
 * Kill-switch: /var/jb/.audioremix_fix_disabled
 * Debug log:   /private/var/hakios/.audioremix_debug (off by default, <= 8 lines)
 */
#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "rw_audioremix_core.h"

#define RW_AR_KILL_SWITCH "/var/jb/.audioremix_fix_disabled"
#define RW_AR_DEBUG_FLAG  "/private/var/hakios/.audioremix_debug"
#define RW_AR_DEBUG_LOG   "/private/var/tmp/rw_audioremix.log"

static atomic_int g_hooked = 0;
static atomic_bool g_debug = false;
static atomic_uint g_defer_logs = 0u;
static __thread int g_tls_activate_depth = 0;
static uintptr_t (*g_orig_activate)(id, SEL) = NULL;
static uintptr_t (*g_orig_handle_completion)(id, SEL, uintptr_t) = NULL;
static bool g_arg_is_obj = false;
static char g_handle_enc[64] = "none";

static void rw_ar_dbg(const char *msg) {
    if (!atomic_load_explicit(&g_debug, memory_order_relaxed)) {
        return;
    }
    int fd = open(RW_AR_DEBUG_LOG, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
    if (fd >= 0) {
        size_t len = strlen(msg);
        ssize_t w1 = write(fd, msg, len);
        ssize_t w2 = write(fd, "\n", 1u);
        (void)w1;
        (void)w2;
        close(fd);
    }
}

static uintptr_t rw_hook_activate(id self, SEL _cmd) {
    g_tls_activate_depth++;
    uintptr_t r = g_orig_activate(self, _cmd);
    g_tls_activate_depth--;
    return r;
}

static uintptr_t rw_hook_handle_completion(id self, SEL _cmd, uintptr_t arg) {
    if (!rw_audioremix_should_defer(g_tls_activate_depth)) {
        return g_orig_handle_completion(self, _cmd, arg);
    }
    unsigned int n = atomic_fetch_add_explicit(&g_defer_logs, 1u, memory_order_relaxed);
    if (n < 8u && atomic_load_explicit(&g_debug, memory_order_relaxed)) {
        char buf[192];
        snprintf(buf, sizeof(buf),
                 "rw_audioremix: deferred re-entrant handleReceiveCompletion: (enc=%s)",
                 g_handle_enc);
        rw_ar_dbg(buf);
    }
    typedef id (*retain_fn_t)(id, SEL);
    typedef void (*release_fn_t)(id, SEL);
    SEL sel_ret = sel_registerName("retain");
    SEL sel_rel = sel_registerName("release");
    retain_fn_t fn_ret = (retain_fn_t)objc_msgSend;
    release_fn_t fn_rel = (release_fn_t)objc_msgSend;

    if (self != nil) {
        (void)fn_ret(self, sel_ret);
    }
    id arg_obj = (g_arg_is_obj && arg != 0u) ? (id)arg : nil;
    if (arg_obj != nil) {
        (void)fn_ret(arg_obj, sel_ret);
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        g_orig_handle_completion(self, _cmd, arg);
        if (arg_obj != nil) {
            fn_rel(arg_obj, sel_rel);
        }
        if (self != nil) {
            fn_rel(self, sel_rel);
        }
    });
    return 0u;
}

static void rw_ar_try_install(void) {
    if (atomic_load_explicit(&g_hooked, memory_order_acquire)) {
        return;
    }
    Class cls = objc_getClass("AudioRemixSubscriber");
    if (cls == Nil) {
        return;
    }
    int expected = 0;
    if (!atomic_compare_exchange_strong_explicit(&g_hooked, &expected, 1,
                                                 memory_order_acq_rel,
                                                 memory_order_acquire)) {
        return;
    }
    Method m_act = class_getInstanceMethod(cls, sel_registerName("activate"));
    Method m_hdl = class_getInstanceMethod(cls, sel_registerName("handleReceiveCompletion:"));
    if (m_hdl != NULL) {
        const char *enc = method_getTypeEncoding(m_hdl);
        snprintf(g_handle_enc, sizeof(g_handle_enc), "%s", enc != NULL ? enc : "none");
        char arg_type[32] = "";
        method_getArgumentType(m_hdl, 2u, arg_type, sizeof(arg_type));
        g_arg_is_obj = rw_audioremix_arg_is_object(arg_type);
    }
    if (m_act != NULL && m_hdl != NULL) {
        g_orig_activate = (uintptr_t (*)(id, SEL))method_setImplementation(m_act, (IMP)rw_hook_activate);
        g_orig_handle_completion = (uintptr_t (*)(id, SEL, uintptr_t))method_setImplementation(m_hdl, (IMP)rw_hook_handle_completion);
        if (atomic_load_explicit(&g_debug, memory_order_relaxed)) {
            char buf[192];
            snprintf(buf, sizeof(buf),
                     "rw_audioremix: hooked AudioRemixSubscriber pid=%d enc=%s obj=%d",
                     (int)getpid(), g_handle_enc, g_arg_is_obj ? 1 : 0);
            rw_ar_dbg(buf);
        }
    }
}

static void rw_ar_on_image_added(const struct mach_header *mh, intptr_t vmaddr_slide) {
    (void)mh;
    (void)vmaddr_slide;
    if (!atomic_load_explicit(&g_hooked, memory_order_acquire)) {
        rw_ar_try_install();
    }
}

__attribute__((constructor))
static void rw_ar_init(void) {
    if (access(RW_AR_KILL_SWITCH, F_OK) == 0) {
        return;
    }
    atomic_store_explicit(&g_debug, access(RW_AR_DEBUG_FLAG, F_OK) == 0, memory_order_relaxed);
    rw_ar_try_install();
    if (!atomic_load_explicit(&g_hooked, memory_order_acquire)) {
        _dyld_register_func_for_add_image(rw_ar_on_image_added);
    }
}
