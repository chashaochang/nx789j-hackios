#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#include <dispatch/dispatch.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

#include "rw_powerlog_core.h"

#define RW_PL_DISABLE_FLAG "/var/jb/.powerlog_disabled"
#define RW_PL_CONF_PATH    "/private/var/hakios/powerlog_ops.conf"
#define RW_PL_OPS_LOG      "/private/var/tmp/rw_powerlog_ops.log"
#define RW_PL_TRIP_LOG     "/private/var/tmp/rw_powerlog_trip.log"

static rw_pl_config_t g_pl_cfg;
static rw_pl_watchdog_t g_pl_wd;
static volatile int g_pl_hooked_op = 0;
static volatile int g_pl_hooked_core = 0;
static volatile int g_pl_hooked_subclasses = 0;
static volatile int g_pl_in_register = 0;
static volatile uint64_t g_pl_allow_hits = 0ULL;
static volatile uint64_t g_pl_deny_hits = 0ULL;
static char g_pl_last_op[96];
static pthread_mutex_t g_pl_log_lock = PTHREAD_MUTEX_INITIALIZER;
static IMP g_orig_op_is_enabled = NULL;
static IMP g_orig_op_init_deps = NULL;
static IMP g_orig_op_init_task_deps = NULL;
static IMP g_orig_core_register_op = NULL;
static IMP g_orig_core_reg_ops_super = NULL;
static IMP g_orig_core_reg_ops = NULL;
static IMP g_orig_core_start_ops_super = NULL;
static dispatch_source_t g_pl_wd_timer = NULL;

static inline bool
rw_pl_should_log(void)
{
    return g_pl_cfg.mode == RW_PL_MODE_DIAG || g_pl_cfg.log_ops;
}

static void
rw_pl_append_log(const char *path, const char *line)
{
    if (path == NULL || line == NULL) {
        return;
    }
    int fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
    if (fd >= 0) {
        (void)write(fd, line, strlen(line));
        (void)close(fd);
    }
}

static uint64_t
rw_pl_now_wall_ms(void)
{
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
        return 0ULL;
    }
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)ts.tv_nsec / 1000000ULL;
}

static uint64_t
rw_pl_self_cpu_us(void)
{
    struct rusage ru;
    if (getrusage(RUSAGE_SELF, &ru) != 0) {
        return 0ULL;
    }
    uint64_t u = (uint64_t)ru.ru_utime.tv_sec * 1000000ULL + (uint64_t)ru.ru_utime.tv_usec;
    uint64_t s = (uint64_t)ru.ru_stime.tv_sec * 1000000ULL + (uint64_t)ru.ru_stime.tv_usec;
    return u + s;
}

static void
rw_pl_load_config(void)
{
    rw_pl_config_init(&g_pl_cfg);
    int fd = open(RW_PL_CONF_PATH, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) {
        return;
    }
    char buf[4096];
    ssize_t n = read(fd, buf, sizeof(buf) - 1u);
    (void)close(fd);
    if (n > 0) {
        buf[n] = '\0';
        rw_pl_config_parse(&g_pl_cfg, buf);
    }
}

static void
rw_pl_record_op_tag(const char *tag, const char *op_name, bool allowed, uint64_t dur_us)
{
    if (op_name == NULL) {
        return;
    }
    pthread_mutex_lock(&g_pl_log_lock);
    strlcpy(g_pl_last_op, op_name, sizeof(g_pl_last_op));
    if (allowed) {
        g_pl_allow_hits++;
    } else {
        g_pl_deny_hits++;
    }
    if (rw_pl_should_log()) {
        char line[256];
        int n = snprintf(line, sizeof(line), "[pl:%s] %s allow=%d dur_us=%llu\n",
            tag ?: "op", op_name, allowed ? 1 : 0, (unsigned long long)dur_us);
        if (n > 0) {
            rw_pl_append_log(RW_PL_OPS_LOG, line);
        }
    }
    pthread_mutex_unlock(&g_pl_log_lock);
}

static const char *
rw_pl_name_of_obj(id obj)
{
    if (obj == nil) {
        return NULL;
    }
    if (object_isClass(obj)) {
        return class_getName((Class)obj);
    }
    if ([obj isKindOfClass:[NSString class]]) {
        return [(NSString *)obj UTF8String];
    }
    return object_getClassName(obj);
}

static id
rw_pl_filter_collection(const char *tag, id col)
{
    if (col == nil) {
        return nil;
    }
    if ([col isKindOfClass:[NSSet class]]) {
        bool is_mut = [col isKindOfClass:[NSMutableSet class]];
        NSMutableSet *out = [NSMutableSet setWithCapacity:[(NSSet *)col count]];
        for (id elem in (NSSet *)col) {
            const char *name = rw_pl_name_of_obj(elem);
            bool allow = rw_pl_op_allowed(name, &g_pl_cfg);
            if (allow) {
                [out addObject:elem];
            } else {
                rw_pl_record_op_tag(tag, name, false, 0ULL);
            }
        }
        return is_mut ? out : [out copy];
    }
    if ([col isKindOfClass:[NSArray class]]) {
        bool is_mut = [col isKindOfClass:[NSMutableArray class]];
        NSMutableArray *out = [NSMutableArray arrayWithCapacity:[(NSArray *)col count]];
        for (id elem in (NSArray *)col) {
            const char *name = rw_pl_name_of_obj(elem);
            bool allow = rw_pl_op_allowed(name, &g_pl_cfg);
            if (allow) {
                [out addObject:elem];
            } else {
                rw_pl_record_op_tag(tag, name, false, 0ULL);
            }
        }
        return is_mut ? out : [out copy];
    }
    if ([col isKindOfClass:[NSDictionary class]]) {
        bool is_mut = [col isKindOfClass:[NSMutableDictionary class]];
        NSDictionary *dict = (NSDictionary *)col;
        NSMutableDictionary *out = [NSMutableDictionary dictionaryWithCapacity:[dict count]];
        for (id key in dict) {
            id val = [dict objectForKey:key];
            const char *kname = rw_pl_name_of_obj(key);
            const char *vname = rw_pl_name_of_obj(val);
            bool allow = (kname != NULL && kname[0] != '\0' && (object_isClass(key) || [key isKindOfClass:[NSString class]]))
                ? rw_pl_op_allowed(kname, &g_pl_cfg)
                : rw_pl_op_allowed(vname, &g_pl_cfg);
            if (allow) {
                if (val != nil) {
                    [out setObject:val forKey:key];
                }
            } else {
                rw_pl_record_op_tag(tag, (kname != NULL && kname[0] != '\0') ? kname : vname, false, 0ULL);
            }
        }
        return is_mut ? out : [out copy];
    }
    return col;
}

static BOOL
rw_pl_deny_is_enabled(Class self, SEL _cmd)
{
    (void)_cmd;
    rw_pl_record_op_tag("sub-en", class_getName(self), false, 0ULL);
    return NO;
}

static void
rw_pl_deny_init_deps(id self, SEL _cmd)
{
    (void)_cmd;
    rw_pl_record_op_tag("sub-dep", object_getClassName(self), false, 0ULL);
}

static void
rw_pl_deny_init_task_deps(id self, SEL _cmd)
{
    (void)_cmd;
    rw_pl_record_op_tag("sub-tdep", object_getClassName(self), false, 0ULL);
}

static BOOL
rw_pl_hook_is_enabled(Class self, SEL _cmd)
{
    const char *cname = class_getName(self);
    bool allowed = rw_pl_op_allowed(cname, &g_pl_cfg);
    if (!allowed) {
        rw_pl_record_op_tag("en", cname, false, 0ULL);
        return NO;
    }
    BOOL ret = g_orig_op_is_enabled != NULL
        ? ((BOOL (*)(Class, SEL))g_orig_op_is_enabled)(self, _cmd)
        : YES;
    rw_pl_record_op_tag("en", cname, ret != NO, 0ULL);
    return ret;
}

static void
rw_pl_hook_init_deps(id self, SEL _cmd)
{
    const char *cname = object_getClassName(self);
    if (!rw_pl_op_allowed(cname, &g_pl_cfg)) {
        rw_pl_record_op_tag("dep", cname, false, 0ULL);
        return;
    }
    uint64_t t0 = rw_pl_self_cpu_us();
    if (g_orig_op_init_deps != NULL) {
        ((void (*)(id, SEL))g_orig_op_init_deps)(self, _cmd);
    }
    uint64_t t1 = rw_pl_self_cpu_us();
    rw_pl_record_op_tag("dep", cname, true, t1 >= t0 ? (t1 - t0) : 0ULL);
}

static void
rw_pl_hook_init_task_deps(id self, SEL _cmd)
{
    const char *cname = object_getClassName(self);
    if (!rw_pl_op_allowed(cname, &g_pl_cfg)) {
        rw_pl_record_op_tag("tdep", cname, false, 0ULL);
        return;
    }
    uint64_t t0 = rw_pl_self_cpu_us();
    if (g_orig_op_init_task_deps != NULL) {
        ((void (*)(id, SEL))g_orig_op_init_task_deps)(self, _cmd);
    }
    uint64_t t1 = rw_pl_self_cpu_us();
    rw_pl_record_op_tag("tdep", cname, true, t1 >= t0 ? (t1 - t0) : 0ULL);
}

static void
rw_pl_hook_core_register_op(Class self, SEL _cmd, Class op_cls)
{
    const char *cname = (op_cls != Nil) ? class_getName(op_cls) : NULL;
    if (cname == NULL || !rw_pl_op_allowed(cname, &g_pl_cfg)) {
        rw_pl_record_op_tag("reg", cname ?: "null", false, 0ULL);
        return;
    }
    rw_pl_record_op_tag("reg", cname, true, 0ULL);
    if (g_orig_core_register_op != NULL) {
        ((void (*)(Class, SEL, Class))g_orig_core_register_op)(self, _cmd, op_cls);
    }
}

static id
rw_pl_hook_core_reg_ops_super(Class self, SEL _cmd, Class super_cls)
{
    id res = g_orig_core_reg_ops_super != NULL
        ? ((id (*)(Class, SEL, Class))g_orig_core_reg_ops_super)(self, _cmd, super_cls)
        : nil;
    return rw_pl_filter_collection("reg-sup", res);
}

static id
rw_pl_hook_core_reg_ops(Class self, SEL _cmd)
{
    id res = g_orig_core_reg_ops != NULL
        ? ((id (*)(Class, SEL))g_orig_core_reg_ops)(self, _cmd)
        : nil;
    return rw_pl_filter_collection("reg-all", res);
}

static void
rw_pl_hook_core_start_ops_super(id self, SEL _cmd, Class super_cls)
{
    const char *sname = (super_cls != Nil) ? class_getName(super_cls) : "null";
    uint64_t t0 = rw_pl_self_cpu_us();
    if (rw_pl_should_log()) {
        char line[192];
        snprintf(line, sizeof(line), "[pl:start] begin super=%s\n", sname);
        rw_pl_append_log(RW_PL_OPS_LOG, line);
    }
    if (g_orig_core_start_ops_super != NULL) {
        ((void (*)(id, SEL, Class))g_orig_core_start_ops_super)(self, _cmd, super_cls);
    }
    uint64_t t1 = rw_pl_self_cpu_us();
    if (rw_pl_should_log()) {
        char line[192];
        snprintf(line, sizeof(line), "[pl:start] end super=%s dur_us=%llu\n",
            sname, (unsigned long long)(t1 >= t0 ? (t1 - t0) : 0ULL));
        rw_pl_append_log(RW_PL_OPS_LOG, line);
    }
}

static bool
rw_pl_swizzle_class_method(Class cls, const char *sel_name, IMP repl, IMP *orig_out)
{
    Class meta = object_getClass((id)cls);
    if (meta == Nil) {
        return false;
    }
    Method m = class_getInstanceMethod(meta, sel_registerName(sel_name));
    if (m == NULL) {
        return false;
    }
    IMP cur = method_getImplementation(m);
    if (cur == repl) {
        return true;
    }
    if (orig_out != NULL && *orig_out == NULL) {
        *orig_out = cur;
    }
    (void)method_setImplementation(m, repl);
    return true;
}

static bool
rw_pl_swizzle_inst_method(Class cls, const char *sel_name, IMP repl, IMP *orig_out)
{
    Method m = class_getInstanceMethod(cls, sel_registerName(sel_name));
    if (m == NULL) {
        return false;
    }
    IMP cur = method_getImplementation(m);
    if (cur == repl) {
        return true;
    }
    if (orig_out != NULL && *orig_out == NULL) {
        *orig_out = cur;
    }
    (void)method_setImplementation(m, repl);
    return true;
}

static void
rw_pl_patch_direct_method(Class target_cls, SEL sel, IMP repl, unsigned int *patched_out)
{
    if (target_cls == Nil || sel == NULL) {
        return;
    }
    unsigned int mcnt = 0;
    Method *mlist = class_copyMethodList(target_cls, &mcnt);
    if (mlist == NULL) {
        return;
    }
    for (unsigned int i = 0; i < mcnt; i++) {
        if (method_getName(mlist[i]) == sel) {
            if (method_getImplementation(mlist[i]) != repl) {
                (void)method_setImplementation(mlist[i], repl);
                if (patched_out != NULL) {
                    (*patched_out)++;
                }
            }
            break;
        }
    }
    free(mlist);
}

static void
rw_pl_neutralize_denied_subclasses(Class op_cls)
{
    if (op_cls == Nil) {
        return;
    }
    SEL s_en = sel_registerName("isEnabled");
    SEL s_dep = sel_registerName("initOperatorDependancies");
    SEL s_tdep = sel_registerName("initTaskOperatorDependancies");
    unsigned int count = 0;
    Class *classes = objc_copyClassList(&count);
    if (classes == NULL) {
        return;
    }
    unsigned int denied_cnt = 0;
    unsigned int patched_cnt = 0;
    for (unsigned int i = 0; i < count; i++) {
        Class c = classes[i];
        if (c == op_cls) {
            continue;
        }
        bool is_sub = false;
        for (Class sc = class_getSuperclass(c); sc != Nil; sc = class_getSuperclass(sc)) {
            if (sc == op_cls) {
                is_sub = true;
                break;
            }
        }
        if (!is_sub) {
            continue;
        }
        const char *cname = class_getName(c);
        if (rw_pl_op_allowed(cname, &g_pl_cfg)) {
            continue;
        }
        denied_cnt++;
        Class meta = object_getClass((id)c);
        rw_pl_patch_direct_method(meta, s_en, (IMP)rw_pl_deny_is_enabled, &patched_cnt);
        rw_pl_patch_direct_method(c, s_dep, (IMP)rw_pl_deny_init_deps, &patched_cnt);
        rw_pl_patch_direct_method(c, s_tdep, (IMP)rw_pl_deny_init_task_deps, &patched_cnt);
    }
    free(classes);
    if (rw_pl_should_log()) {
        char line[192];
        snprintf(line, sizeof(line), "[pl:scan] denied_subclasses=%u patched_overrides=%u\n",
            denied_cnt, patched_cnt);
        rw_pl_append_log(RW_PL_OPS_LOG, line);
    }
}

static void
rw_pl_try_install_hooks(void)
{
    if (__atomic_load_n(&g_pl_hooked_op, __ATOMIC_ACQUIRE) == 0) {
        Class op_cls = objc_getClass("PLOperator");
        if (op_cls != Nil && __sync_bool_compare_and_swap(&g_pl_hooked_op, 0, 1)) {
            (void)rw_pl_swizzle_class_method(op_cls, "isEnabled", (IMP)rw_pl_hook_is_enabled, &g_orig_op_is_enabled);
            (void)rw_pl_swizzle_inst_method(op_cls, "initOperatorDependancies", (IMP)rw_pl_hook_init_deps, &g_orig_op_init_deps);
            (void)rw_pl_swizzle_inst_method(op_cls, "initTaskOperatorDependancies", (IMP)rw_pl_hook_init_task_deps, &g_orig_op_init_task_deps);
            if (rw_pl_should_log()) {
                char line[192];
                snprintf(line, sizeof(line), "[pl] hooked PLOperator in %s pid=%d mode=%s\n",
                    getprogname() ?: "?", (int)getpid(), g_pl_cfg.mode == RW_PL_MODE_DIAG ? "diag" : "curated");
                rw_pl_append_log(RW_PL_OPS_LOG, line);
            }
        }
    }
    if (__atomic_load_n(&g_pl_hooked_core, __ATOMIC_ACQUIRE) == 0) {
        Class core_cls = objc_getClass("PLCoreOperator");
        if (core_cls != Nil && __sync_bool_compare_and_swap(&g_pl_hooked_core, 0, 1)) {
            (void)rw_pl_swizzle_class_method(core_cls, "registerOperator:", (IMP)rw_pl_hook_core_register_op, &g_orig_core_register_op);
            (void)rw_pl_swizzle_class_method(core_cls, "registeredOperatorsOfSuperClassType:", (IMP)rw_pl_hook_core_reg_ops_super, &g_orig_core_reg_ops_super);
            (void)rw_pl_swizzle_class_method(core_cls, "registeredOperators", (IMP)rw_pl_hook_core_reg_ops, &g_orig_core_reg_ops);
            (void)rw_pl_swizzle_inst_method(core_cls, "startOperatorsOfSuperClassType:", (IMP)rw_pl_hook_core_start_ops_super, &g_orig_core_start_ops_super);
            if (rw_pl_should_log()) {
                char line[192];
                snprintf(line, sizeof(line), "[pl] hooked PLCoreOperator in %s pid=%d\n",
                    getprogname() ?: "?", (int)getpid());
                rw_pl_append_log(RW_PL_OPS_LOG, line);
            }
        }
    }
    if (__atomic_load_n(&g_pl_hooked_subclasses, __ATOMIC_ACQUIRE) == 0) {
        Class op_cls = objc_getClass("PLOperator");
        Class lite_cls = objc_getClass("PLBatteryAgent");
        if (op_cls != Nil && lite_cls != Nil && __sync_bool_compare_and_swap(&g_pl_hooked_subclasses, 0, 1)) {
            rw_pl_neutralize_denied_subclasses(op_cls);
        }
    }
}

static void
rw_pl_on_image_added(const struct mach_header *hdr, intptr_t slide)
{
    (void)hdr;
    (void)slide;
    if (__atomic_load_n(&g_pl_in_register, __ATOMIC_ACQUIRE) != 0) {
        return;
    }
    rw_pl_try_install_hooks();
}

static void
rw_pl_start_watchdog(void)
{
    rw_pl_watchdog_init(&g_pl_wd);
    (void)rw_pl_watchdog_step(&g_pl_wd, rw_pl_now_wall_ms(), rw_pl_self_cpu_us(), NULL, NULL);

    dispatch_queue_t q = dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0);
    g_pl_wd_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    if (g_pl_wd_timer == NULL) {
        return;
    }
    dispatch_source_set_timer(
        g_pl_wd_timer,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)RW_PL_WATCHDOG_WIN_MS * NSEC_PER_MSEC),
        RW_PL_WATCHDOG_WIN_MS * NSEC_PER_MSEC,
        2000ULL * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(g_pl_wd_timer, ^{
        uint64_t dcpu = 0ULL, dwall = 0ULL;
        bool trip = rw_pl_watchdog_step(&g_pl_wd, rw_pl_now_wall_ms(), rw_pl_self_cpu_us(), &dcpu, &dwall);
        if (trip) {
            char line[256];
            snprintf(line, sizeof(line),
                "[pl-trip] pid=%d prog=%s dcpu_us=%llu dwall_ms=%llu allow=%llu deny=%llu last_op=%s -> _exit(0)\n",
                (int)getpid(), getprogname() ?: "?",
                (unsigned long long)dcpu, (unsigned long long)dwall,
                (unsigned long long)g_pl_allow_hits, (unsigned long long)g_pl_deny_hits,
                g_pl_last_op);
            rw_pl_append_log(RW_PL_TRIP_LOG, line);
            _exit(0);
        }
    });
    dispatch_resume(g_pl_wd_timer);
}

__attribute__((constructor))
static void
rw_powerlog_init(void)
{
    const char *prog = getprogname();
    if (!rw_pl_is_target_process(prog)) {
        return;
    }
    if (access(RW_PL_DISABLE_FLAG, F_OK) == 0) {
        return;
    }
    rw_pl_load_config();
    if (rw_pl_should_log()) {
        char line[256];
        snprintf(line, sizeof(line), "[pl] init prog=%s pid=%d mode=%s log=%d deny=%u allow=%u\n",
            prog ?: "?", (int)getpid(),
            g_pl_cfg.mode == RW_PL_MODE_DIAG ? "diag" : "curated",
            g_pl_cfg.log_ops ? 1 : 0,
            g_pl_cfg.deny_cnt, g_pl_cfg.allow_cnt);
        rw_pl_append_log(RW_PL_OPS_LOG, line);
    }
    rw_pl_try_install_hooks();
    __atomic_store_n(&g_pl_in_register, 1, __ATOMIC_RELEASE);
    _dyld_register_func_for_add_image(rw_pl_on_image_added);
    __atomic_store_n(&g_pl_in_register, 0, __ATOMIC_RELEASE);
    rw_pl_try_install_hooks();
    rw_pl_start_watchdog();
}
