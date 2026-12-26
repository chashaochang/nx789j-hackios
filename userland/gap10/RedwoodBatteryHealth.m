#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach/mach.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>

#include "rw_battery_health_core.h"

extern kern_return_t bootstrap_look_up(mach_port_t bp, const char *service_name, mach_port_t *sp);

#define RW_BH_DISABLE_FLAG "/var/jb/.battery_health_disabled"

typedef uint32_t (*fn_io_get_matching_t)(uint32_t, CFDictionaryRef);
typedef CFDictionaryRef (*fn_io_service_matching_t)(const char *);
typedef int (*fn_io_reg_create_props_t)(uint32_t, CFMutableDictionaryRef *, CFAllocatorRef, uint32_t);
typedef int (*fn_io_obj_release_t)(uint32_t);
typedef CFTypeRef (*fn_iops_copy_info_t)(void);
typedef CFArrayRef (*fn_iops_copy_list_t)(CFTypeRef);
typedef CFDictionaryRef (*fn_iops_get_desc_t)(CFTypeRef, CFTypeRef);

static pthread_mutex_t g_bh_lock = PTHREAD_MUTEX_INITIALIZER;
static volatile int g_bh_hooked_res = 0;
static volatile int g_bh_hooked_bhui = 0;
static volatile int g_bh_hooked_usage_ui = 0;
static volatile int g_bh_hooked_charging_ui = 0;
static volatile int g_bh_in_register = 0;
static volatile int g_bh_async_pending = 0;
static IMP g_orig_bhui_get_info = NULL;
static IMP g_orig_bui_query_backend = NULL;
static IMP g_orig_bui_run_query = NULL;
static IMP g_orig_backend_query_backend = NULL;
static IMP g_orig_csp_refresh_ps = NULL;
static IMP g_orig_csp_ps_changed = NULL;

static void
rw_bh_read_cf_int(CFDictionaryRef d, CFStringRef key, int64_t *out, bool *found)
{
    if (d == NULL || key == NULL) {
        return;
    }
    CFTypeRef v = CFDictionaryGetValue(d, key);
    if (v != NULL && CFGetTypeID(v) == CFNumberGetTypeID()) {
        int64_t tmp = 0;
        if (CFNumberGetValue((CFNumberRef)v, kCFNumberSInt64Type, &tmp)) {
            if (out != NULL) {
                *out = tmp;
            }
            if (found != NULL) {
                *found = true;
            }
        }
    }
}

static void
rw_bh_read_cf_bool(CFDictionaryRef d, CFStringRef key, bool *out)
{
    if (d == NULL || key == NULL || out == NULL) {
        return;
    }
    CFTypeRef v = CFDictionaryGetValue(d, key);
    if (v != NULL && CFGetTypeID(v) == CFBooleanGetTypeID()) {
        *out = CFBooleanGetValue((CFBooleanRef)v) ? true : false;
    }
}

static void
rw_bh_read_live_metrics(rw_bh_metrics_t *m)
{
    static volatile int resolved = 0;
    static fn_io_get_matching_t fn_get_svc = NULL;
    static fn_io_service_matching_t fn_matching = NULL;
    static fn_io_reg_create_props_t fn_props = NULL;
    static fn_io_obj_release_t fn_release = NULL;
    static fn_iops_copy_info_t fn_iops_info = NULL;
    static fn_iops_copy_list_t fn_iops_list = NULL;
    static fn_iops_get_desc_t fn_iops_desc = NULL;

    memset(m, 0, sizeof(*m));
    m->design_mah = (int32_t)RW_BH_DEFAULT_DESIGN_MAH;

    if (!__atomic_load_n(&resolved, __ATOMIC_ACQUIRE)) {
        pthread_mutex_lock(&g_bh_lock);
        if (!__atomic_load_n(&resolved, __ATOMIC_RELAXED)) {
            void *h = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY | RTLD_LOCAL);
            if (h != NULL) {
                fn_get_svc = (fn_io_get_matching_t)dlsym(h, "IOServiceGetMatchingService");
                fn_matching = (fn_io_service_matching_t)dlsym(h, "IOServiceMatching");
                fn_props = (fn_io_reg_create_props_t)dlsym(h, "IORegistryEntryCreateCFProperties");
                fn_release = (fn_io_obj_release_t)dlsym(h, "IOObjectRelease");
                fn_iops_info = (fn_iops_copy_info_t)dlsym(h, "IOPSCopyPowerSourcesInfo");
                fn_iops_list = (fn_iops_copy_list_t)dlsym(h, "IOPSCopyPowerSourcesList");
                fn_iops_desc = (fn_iops_get_desc_t)dlsym(h, "IOPSGetPowerSourceDescription");
            }
            __atomic_store_n(&resolved, 1, __ATOMIC_RELEASE);
        }
        pthread_mutex_unlock(&g_bh_lock);
    }

    if (fn_get_svc != NULL && fn_matching != NULL && fn_props != NULL && fn_release != NULL) {
        CFDictionaryRef match = fn_matching("IOPMPowerSource");
        if (match != NULL) {
            uint32_t svc = fn_get_svc(0u, match);
            if (svc != 0u) {
                CFMutableDictionaryRef props = NULL;
                if (fn_props(svc, &props, kCFAllocatorDefault, 0u) == 0 && props != NULL) {
                    int64_t val = 0;
                    bool got = false;
                    rw_bh_read_cf_int(props, CFSTR("CurrentCapacity"), &val, &got);
                    if (got) m->current_capacity_pct = (int32_t)val;
                    got = false;
                    rw_bh_read_cf_int(props, CFSTR("AppleRawCurrentCapacity"), &val, &got);
                    if (got) m->raw_current_mah = (int32_t)val;
                    got = false;
                    rw_bh_read_cf_int(props, CFSTR("NominalChargeCapacity"), &val, &got);
                    if (got && val > 0) m->full_mah = (int32_t)val;
                    if (m->full_mah <= 0) {
                        got = false;
                        rw_bh_read_cf_int(props, CFSTR("AppleRawMaxCapacity"), &val, &got);
                        if (got && val > 0) m->full_mah = (int32_t)val;
                    }
                    got = false;
                    rw_bh_read_cf_int(props, CFSTR("DesignCapacity"), &val, &got);
                    if (got && val > 0) m->design_mah = (int32_t)val;
                    got = false;
                    rw_bh_read_cf_int(props, CFSTR("CycleCount"), &val, &got);
                    if (got && val >= 0) m->cycle_count = (uint32_t)val;
                    got = false;
                    rw_bh_read_cf_int(props, CFSTR("Temperature"), &val, &got);
                    if (got) m->temp_hundredths_c = (int32_t)val;
                    got = false;
                    rw_bh_read_cf_int(props, CFSTR("Voltage"), &val, &got);
                    if (got) m->batt_mv = (int32_t)val;
                    got = false;
                    rw_bh_read_cf_int(props, CFSTR("InstantAmperage"), &val, &got);
                    if (!got) rw_bh_read_cf_int(props, CFSTR("Amperage"), &val, &got);
                    if (got) m->instant_ma = (int32_t)val;

                    rw_bh_read_cf_bool(props, CFSTR("ExternalConnected"), &m->external_connected);
                    rw_bh_read_cf_bool(props, CFSTR("IsCharging"), &m->is_charging);
                    rw_bh_read_cf_bool(props, CFSTR("FullyCharged"), &m->fully_charged);
                    CFRelease(props);
                }
                (void)fn_release(svc);
            }
        }
    }

    if (m->current_capacity_pct == 0 && fn_iops_info != NULL && fn_iops_list != NULL && fn_iops_desc != NULL) {
        CFTypeRef info = fn_iops_info();
        if (info != NULL) {
            CFArrayRef list = fn_iops_list(info);
            if (list != NULL) {
                if (CFArrayGetCount(list) > 0) {
                    CFDictionaryRef d = fn_iops_desc(info, CFArrayGetValueAtIndex(list, 0));
                    if (d != NULL) {
                        int64_t val = 0;
                        bool got = false;
                        rw_bh_read_cf_int(d, CFSTR("Current Capacity"), &val, &got);
                        if (got) m->current_capacity_pct = (int32_t)val;
                        rw_bh_read_cf_bool(d, CFSTR("Is Charging"), &m->is_charging);
                        CFTypeRef pss = CFDictionaryGetValue(d, CFSTR("Power Source State"));
                        if (pss != NULL && CFGetTypeID(pss) == CFStringGetTypeID() &&
                            CFEqual((CFStringRef)pss, CFSTR("AC Power"))) {
                            m->external_connected = true;
                        }
                    }
                }
                CFRelease(list);
            }
            CFRelease(info);
        }
    }
}

static void
rw_bh_load_summary(rw_bh_summary_t *out)
{
    rw_bh_metrics_t m;
    rw_bh_read_live_metrics(&m);
    rw_bh_build_summary(&m, out);
}

/* ---- BatteryUIResourceClass (+) data provider hooks (100% stock iOS 26 UI) ---- */

static int
rw_bh_res_max_capacity(id self, SEL _cmd, NSError **err)
{
    (void)self;
    (void)_cmd;
    if (err != NULL) {
        *err = nil;
    }
    rw_bh_summary_t s;
    rw_bh_load_summary(&s);
    return (int)s.max_capacity_pct;
}

static int
rw_bh_res_svc_state(id self, SEL _cmd)
{
    (void)self;
    (void)_cmd;
    rw_bh_summary_t s;
    rw_bh_load_summary(&s);
    /* BatteryUsageUI 23G90: 0 = Normal, 1 = Service recommended */
    return s.is_service_recommended ? 1 : 0;
}

static int
rw_bh_res_svc_flags(id self, SEL _cmd)
{
    (void)self;
    (void)_cmd;
    return 0;
}

static int
rw_bh_res_genuine_status(id self, SEL _cmd)
{
    (void)self;
    (void)_cmd;
    /* BatteryUsageUI 23G90: 1 = Genuine / trusted */
    return 1;
}

static int
rw_bh_res_mgmt_state(id self, SEL _cmd)
{
    (void)self;
    (void)_cmd;
    /* BatteryUsageUI 23G90: 2 = Normal peak performance (non-zero clears spinner) */
    return 2;
}

static BOOL
rw_bh_res_is_unverified(id self, SEL _cmd, int st, int sv)
{
    (void)self;
    (void)_cmd;
    (void)st;
    (void)sv;
    return NO;
}

static BOOL
rw_bh_res_data_unavailable(id self, SEL _cmd)
{
    (void)self;
    (void)_cmd;
    return NO;
}

static void
rw_bh_bhui_get_info(id self, SEL _cmd)
{
    if (g_orig_bhui_get_info != NULL) {
        ((void (*)(id, SEL))g_orig_bhui_get_info)(self, _cmd);
    }
    if (access(RW_BH_DISABLE_FLAG, F_OK) == 0) {
        return;
    }
    rw_bh_summary_t s;
    rw_bh_load_summary(&s);
    SEL s_set_cyc = sel_registerName("setBatteryCycleCount:");
    if ([self respondsToSelector:s_set_cyc]) {
        NSNumber *cyc = [NSNumber numberWithUnsignedInt:s.cycle_count];
        ((void (*)(id, SEL, id))objc_msgSend)(self, s_set_cyc, cyc);
    }
}

/* ---- BatteryUsageUI fast-fallback (ONLY when powerlogHelperd is absent) & ChargingStateProvider ---- */

static bool
rw_bh_powerlog_absent(void)
{
    mach_port_t port = MACH_PORT_NULL;
    kern_return_t kr = bootstrap_look_up(bootstrap_port, "com.apple.powerlogHelperd.XPCService", &port);
    if (port != MACH_PORT_NULL) {
        (void)mach_port_deallocate(mach_task_self(), port);
    }
    return kr != KERN_SUCCESS || port == MACH_PORT_NULL;
}

static NSDictionary *
rw_bh_make_battery_fallback_response(void)
{
    rw_bh_metrics_t m;
    rw_bh_read_live_metrics(&m);
    int level = (int)rw_bh_clamp_level_pct(m.current_capacity_pct, 100);
    double now_ts = (double)time(NULL);
    NSNumber *nTs = @(now_ts);
    NSNumber *nLvl = @(level);
    NSArray *emptyArr = @[];
    NSDictionary *pt = @{
        @"PLBatteryUITimestampKey": nTs,
        @"PLBatteryUIBatteryLevelsKey": nLvl,
    };
    NSDictionary *g24Inner = @{
        @"PLBatteryUIBatteryLevelsKey": @[pt],
        @"PLBatteryUIQueryTime": nTs,
        @"PLBatteryUIGraphScreenOnUsageTimeKey": @0,
        @"PLBatteryUIGraphScreenOffUsageTimeKey": @0,
    };
    NSDictionary *g24 = @{
        @"PLBatteryUIAppArrayKey": emptyArr,
        @"PLBatteryUIGraphKey": g24Inner,
    };
    NSDictionary *gdays = @{
        @"PLBatteryUIAppArrayKey": emptyArr,
        @"PLBatteryUIGraphKey": @{},
    };
    return @{
        @"PLBatteryUIXPCVersionKey": @1.0,
        @"PLBatteryUIQueryTime": nTs,
        @"PLBatteryUIAppArrayKey": emptyArr,
        @"PLBatteryUISuggestionArrayKey": emptyArr,
        @"PLBatteryUILastChargeKey": pt,
        @"PLBatteryUIGraph24hrs": g24,
        @"PLBatteryUIGraphDays": gdays,
    };
}

static void
rw_bui_run_query(id self, SEL _cmd)
{
    if (access(RW_BH_DISABLE_FLAG, F_OK) != 0 && rw_bh_powerlog_absent()) {
        NSDictionary *resp = rw_bh_make_battery_fallback_response();
        SEL s_set = sel_registerName("setQueryResult:");
        if (resp != nil && [self respondsToSelector:s_set]) {
            ((void (*)(id, SEL, id))objc_msgSend)(self, s_set, resp);
        }
        return;
    }
    if (g_orig_bui_run_query != NULL) {
        ((void (*)(id, SEL))g_orig_bui_run_query)(self, _cmd);
    }
}

static void
rw_bui_query_backend(id self, SEL _cmd, id query, void (^completion)(id))
{
    if (access(RW_BH_DISABLE_FLAG, F_OK) != 0 && rw_bh_powerlog_absent()) {
        if (completion != nil) {
            void (^copied)(id) = [completion copy];
            dispatch_async(dispatch_get_main_queue(), ^{
                @autoreleasepool {
                    copied(rw_bh_make_battery_fallback_response());
                }
            });
        }
        return;
    }
    if (g_orig_bui_query_backend != NULL) {
        ((void (*)(id, SEL, id, void (^)(id)))g_orig_bui_query_backend)(self, _cmd, query, completion);
    }
}

static void
rw_bui_backend_query_backend(id self, SEL _cmd, id query, void (^completion)(id))
{
    if (access(RW_BH_DISABLE_FLAG, F_OK) != 0 && rw_bh_powerlog_absent()) {
        if (completion != nil) {
            void (^copied)(id) = [completion copy];
            dispatch_async(dispatch_get_main_queue(), ^{
                @autoreleasepool {
                    copied(rw_bh_make_battery_fallback_response());
                }
            });
        }
        return;
    }
    if (g_orig_backend_query_backend != NULL) {
        ((void (*)(id, SEL, id, void (^)(id)))g_orig_backend_query_backend)(self, _cmd, query, completion);
    }
}

static BOOL
rw_csp_iconography_supported(id self, SEL _cmd)
{
    (void)self;
    (void)_cmd;
    return YES;
}

static id
rw_csp_charging_icon_dict(id self, SEL _cmd)
{
    (void)self;
    (void)_cmd;
    rw_bh_metrics_t m;
    rw_bh_read_live_metrics(&m);
    const char *st = rw_bh_charging_icon_status(m.external_connected, m.is_charging, m.fully_charged);
    int pct = (int)rw_bh_clamp_level_pct(m.current_capacity_pct, 0);
    return @{
        @"chargeStatus": [NSString stringWithUTF8String:st],
        @"uisoc": @(pct),
    };
}

static void
rw_csp_refresh_power_source(id self, SEL _cmd)
{
    if (g_orig_csp_refresh_ps != NULL) {
        ((void (*)(id, SEL))g_orig_csp_refresh_ps)(self, _cmd);
    }
    if (access(RW_BH_DISABLE_FLAG, F_OK) == 0) {
        return;
    }
    rw_bh_metrics_t m;
    rw_bh_read_live_metrics(&m);
    BOOL ext = (m.external_connected || m.is_charging) ? YES : NO;
    SEL s_ext = sel_registerName("setIsExternallyConnected:");
    if ([self respondsToSelector:s_ext]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(self, s_ext, ext);
    }
    SEL s_soc = sel_registerName("setUisocLevel:");
    if (m.current_capacity_pct > 0 && [self respondsToSelector:s_soc]) {
        ((void (*)(id, SEL, int))objc_msgSend)(self, s_soc, (int)rw_bh_clamp_level_pct(m.current_capacity_pct, 0));
    }
}

static void
rw_csp_power_source_changed(id self, SEL _cmd)
{
    if (g_orig_csp_ps_changed != NULL) {
        ((void (*)(id, SEL))g_orig_csp_ps_changed)(self, _cmd);
    }
    if (access(RW_BH_DISABLE_FLAG, F_OK) == 0) {
        return;
    }
    SEL s_ref = sel_registerName("refreshChargingState");
    if ([self respondsToSelector:s_ref]) {
        ((void (*)(id, SEL))objc_msgSend)(self, s_ref);
    }
    SEL s_cmp = sel_registerName("computeStates");
    if ([self respondsToSelector:s_cmp]) {
        ((void (*)(id, SEL))objc_msgSend)(self, s_cmp);
    }
}

static bool
rw_bh_hook_inst_method(Class cls, const char *sel_name, IMP repl, IMP *orig_out)
{
    if (cls == Nil || sel_name == NULL || repl == NULL) {
        return false;
    }
    SEL s = sel_registerName(sel_name);
    Method m = class_getInstanceMethod(cls, s);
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
rw_bh_hook_class_method(Class cls, const char *sel_name, IMP repl, IMP *orig_out)
{
    if (cls == Nil) {
        return false;
    }
    Class meta = object_getClass((id)cls);
    return rw_bh_hook_inst_method(meta, sel_name, repl, orig_out);
}

static void
rw_bh_try_install_hooks(void)
{
    if (access(RW_BH_DISABLE_FLAG, F_OK) == 0) {
        return;
    }
    if (!__atomic_load_n(&g_bh_hooked_res, __ATOMIC_ACQUIRE)) {
        Class c = objc_getClass("BatteryUIResourceClass");
        if (c != Nil && __sync_bool_compare_and_swap(&g_bh_hooked_res, 0, 1)) {
            (void)rw_bh_hook_class_method(c, "getBatteryMaximumCapacityPercentWithError:",
                                          (IMP)rw_bh_res_max_capacity, NULL);
            (void)rw_bh_hook_class_method(c, "getBatteryHealthServiceState",
                                          (IMP)rw_bh_res_svc_state, NULL);
            (void)rw_bh_hook_class_method(c, "getBatteryHealthServiceFlags",
                                          (IMP)rw_bh_res_svc_flags, NULL);
            (void)rw_bh_hook_class_method(c, "genuineBatteryStatus",
                                          (IMP)rw_bh_res_genuine_status, NULL);
            (void)rw_bh_hook_class_method(c, "getManagementState",
                                          (IMP)rw_bh_res_mgmt_state, NULL);
            (void)rw_bh_hook_class_method(c, "isBatteryUnverifiedWithStatus:state:",
                                          (IMP)rw_bh_res_is_unverified, NULL);
            (void)rw_bh_hook_class_method(c, "batteryDataUnavailable",
                                          (IMP)rw_bh_res_data_unavailable, NULL);
        }
    }
    if (!__atomic_load_n(&g_bh_hooked_bhui, __ATOMIC_ACQUIRE)) {
        Class c = objc_getClass("BatteryHealthUIController");
        if (c != Nil && __sync_bool_compare_and_swap(&g_bh_hooked_bhui, 0, 1)) {
            (void)rw_bh_hook_inst_method(c, "getBatteryInformation",
                                         (IMP)rw_bh_bhui_get_info, &g_orig_bhui_get_info);
        }
    }
    if (!__atomic_load_n(&g_bh_hooked_usage_ui, __ATOMIC_ACQUIRE)) {
        Class qmCls = objc_getClass("BatteryUsageQueryModule");
        Class bmCls = objc_getClass("PLBatteryUIBackendModel");
        if ((qmCls != Nil || bmCls != Nil) && __sync_bool_compare_and_swap(&g_bh_hooked_usage_ui, 0, 1)) {
            if (qmCls != Nil) {
                (void)rw_bh_hook_inst_method(qmCls, "queryBackend:withCompletion:",
                                             (IMP)rw_bui_query_backend, &g_orig_bui_query_backend);
            }
            if (bmCls != Nil) {
                (void)rw_bh_hook_inst_method(bmCls, "runQuery",
                                             (IMP)rw_bui_run_query, &g_orig_bui_run_query);
                (void)rw_bh_hook_inst_method(bmCls, "queryBackend:withCompletion:",
                                             (IMP)rw_bui_backend_query_backend, &g_orig_backend_query_backend);
            }
        }
    }
    if (!__atomic_load_n(&g_bh_hooked_charging_ui, __ATOMIC_ACQUIRE)) {
        Class cspCls = objc_getClass("ChargingStateProvider");
        if (cspCls != Nil && __sync_bool_compare_and_swap(&g_bh_hooked_charging_ui, 0, 1)) {
            (void)rw_bh_hook_class_method(cspCls, "isChargingIconographySupported",
                                          (IMP)rw_csp_iconography_supported, NULL);
            (void)rw_bh_hook_class_method(cspCls, "chargingIconStateDictionary",
                                          (IMP)rw_csp_charging_icon_dict, NULL);
            (void)rw_bh_hook_inst_method(cspCls, "refreshPowerSource",
                                         (IMP)rw_csp_refresh_power_source, &g_orig_csp_refresh_ps);
            (void)rw_bh_hook_inst_method(cspCls, "powerSourceChanged",
                                         (IMP)rw_csp_power_source_changed, &g_orig_csp_ps_changed);
        }
    }
}

static inline bool
rw_bh_all_hooks_installed(void)
{
    return __atomic_load_n(&g_bh_hooked_res, __ATOMIC_ACQUIRE) &&
           __atomic_load_n(&g_bh_hooked_bhui, __ATOMIC_ACQUIRE) &&
           __atomic_load_n(&g_bh_hooked_usage_ui, __ATOMIC_ACQUIRE) &&
           __atomic_load_n(&g_bh_hooked_charging_ui, __ATOMIC_ACQUIRE);
}

static void
rw_bh_on_image_added(const struct mach_header *hdr, intptr_t slide)
{
    (void)hdr;
    (void)slide;
    if (__atomic_load_n(&g_bh_in_register, __ATOMIC_ACQUIRE) != 0) {
        return;
    }
    if (rw_bh_all_hooks_installed()) {
        return;
    }
    rw_bh_try_install_hooks();
    if (!rw_bh_all_hooks_installed() &&
        __atomic_exchange_n(&g_bh_async_pending, 1, __ATOMIC_ACQ_REL) == 0) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __atomic_store_n(&g_bh_async_pending, 0, __ATOMIC_RELEASE);
            rw_bh_try_install_hooks();
        });
    }
}

__attribute__((constructor))
static void
rw_battery_health_init(void)
{
    const char *prog = getprogname();
    if (prog == NULL || strcmp(prog, "Preferences") != 0) {
        return;
    }
    if (access(RW_BH_DISABLE_FLAG, F_OK) == 0) {
        return;
    }
    rw_bh_try_install_hooks();
    [[NSNotificationCenter defaultCenter] addObserverForName:NSBundleDidLoadNotification
                                                      object:nil
                                                       queue:nil
                                                  usingBlock:^(NSNotification *note) {
        (void)note;
        rw_bh_try_install_hooks();
    }];
    __atomic_store_n(&g_bh_in_register, 1, __ATOMIC_RELEASE);
    _dyld_register_func_for_add_image(rw_bh_on_image_added);
    __atomic_store_n(&g_bh_in_register, 0, __ATOMIC_RELEASE);
    rw_bh_try_install_hooks();
}
