/*
 * libredwood26_sharing.dylib — NX789J (SM8750 / iOS 26.6.2)
 *
 * Pure-BLE AirPods lid-open proximity popup fix for sharingd (0 PrivateFrameworks):
 *   1) Interposes _os_feature_enabled_impl (libSystem) to disable:
 *        - Sharing/ni_estimator
 *        - Sharing/AirPodsProxNiAsSampleProvider
 *      Bypasses missing Apple Rose UWB nearbyd so SDProximityController falls back
 *      to pure-BLE SFProximityEstimator.
 *   2) Interposes CFPreferencesCopyAppValue / CFPreferencesCopyValue (CoreFoundation)
 *      when sharingd queries com.apple.Sharing (or kCFPreferencesCurrentApplication)
 *      for ppPairRSSI / ppStatusRSSI / ppExitRSSI, relaxing stock -42 dBm thresholds
 *      to -54/-54/-68 dBm (overridable via /private/var/hakios/airpods_rssi.conf).
 *
 * Kill-switch: /var/jb/.sharing_prox_disabled
 * Debug log:   /private/var/hakios/.sharing_debug (strictly off by default, <=16 lines)
 */
#include <CoreFoundation/CoreFoundation.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "rw_sharing_core.h"

extern bool _os_feature_enabled_impl(const char *domain, const char *feature);

#define RW_SHARING_KILL_SWITCH "/var/jb/.sharing_prox_disabled"
#define RW_SHARING_DEBUG_FLAG  "/private/var/hakios/.sharing_debug"
#define RW_SHARING_DEBUG_LOG   "/private/var/tmp/rw_sharing.log"
#define RW_SHARING_RSSI_CONF   "/private/var/hakios/airpods_rssi.conf"

static rw_sharing_rssi_cfg_t g_rssi_cfg;
static atomic_bool g_enabled = false;
static atomic_bool g_debug = false;
static atomic_uint g_feat_hits = 0u;
static atomic_uint g_rssi_hits = 0u;
static atomic_uint g_log_lines = 0u;

static void rw_sharing_dbg(const char *msg) {
    if (!atomic_load_explicit(&g_debug, memory_order_relaxed)) {
        return;
    }
    if (atomic_fetch_add_explicit(&g_log_lines, 1u, memory_order_relaxed) >= 16u) {
        return;
    }
    int fd = open(RW_SHARING_DEBUG_LOG, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
    if (fd >= 0) {
        size_t len = strlen(msg);
        ssize_t w1 = write(fd, msg, len);
        ssize_t w2 = write(fd, "\n", 1u);
        (void)w1;
        (void)w2;
        close(fd);
    }
}

static void rw_sharing_load_conf(void) {
    rw_sharing_rssi_cfg_init(&g_rssi_cfg);
    int fd = open(RW_SHARING_RSSI_CONF, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        return;
    }
    char buf[512];
    ssize_t n = read(fd, buf, sizeof(buf) - 1u);
    close(fd);
    if (n > 0) {
        buf[n] = '\0';
        rw_sharing_rssi_cfg_parse(&g_rssi_cfg, buf);
    }
}

__attribute__((constructor))
static void rw_sharing_init(void) {
    const char *prog = getprogname();
    rw_sharing_load_conf();
    bool dbg = (access(RW_SHARING_DEBUG_FLAG, F_OK) == 0);
    atomic_store_explicit(&g_debug, dbg, memory_order_relaxed);

    if (access(RW_SHARING_KILL_SWITCH, F_OK) == 0) {
        atomic_store_explicit(&g_enabled, false, memory_order_relaxed);
        return;
    }
    if (!rw_sharing_is_target_process(prog)) {
        atomic_store_explicit(&g_enabled, false, memory_order_relaxed);
        return;
    }
    atomic_store_explicit(&g_enabled, true, memory_order_release);
    if (dbg) {
        char buf[192];
        snprintf(buf, sizeof(buf),
                 "rw_sharing: active pid=%d enable=%d pair=%lld status=%lld exit=%lld",
                 (int)getpid(), g_rssi_cfg.enable ? 1 : 0,
                 (long long)g_rssi_cfg.pair_rssi,
                 (long long)g_rssi_cfg.status_rssi,
                 (long long)g_rssi_cfg.exit_rssi);
        rw_sharing_dbg(buf);
    }
}

static bool rw_is_sharing_app_id(CFStringRef appID) {
    if (appID == kCFPreferencesCurrentApplication) {
        return true;
    }
    if (appID != NULL && CFGetTypeID(appID) == CFStringGetTypeID() &&
        CFEqual(appID, CFSTR("com.apple.Sharing"))) {
        return true;
    }
    return false;
}

static CFPropertyListRef rw_maybe_rssi_number(CFStringRef key, CFStringRef appID) {
    if (!atomic_load_explicit(&g_enabled, memory_order_acquire)) {
        return NULL;
    }
    if (!rw_is_sharing_app_id(appID) || key == NULL || CFGetTypeID(key) != CFStringGetTypeID()) {
        return NULL;
    }
    char kbuf[64];
    if (!CFStringGetCString(key, kbuf, (CFIndex)sizeof(kbuf), kCFStringEncodingUTF8)) {
        return NULL;
    }
    int64_t val = 0;
    if (!rw_sharing_rssi_override_for_key(kbuf, &g_rssi_cfg, &val)) {
        return NULL;
    }
    unsigned int hit = atomic_fetch_add_explicit(&g_rssi_hits, 1u, memory_order_relaxed) + 1u;
    if (hit <= 8u && atomic_load_explicit(&g_debug, memory_order_relaxed)) {
        char msg[160];
        snprintf(msg, sizeof(msg), "rw_sharing: %s -> %lld (hit %u)",
                 kbuf, (long long)val, hit);
        rw_sharing_dbg(msg);
    }
    return (CFPropertyListRef)CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &val);
}

static bool my_os_feature_enabled_impl(const char *domain, const char *feature) {
    if (atomic_load_explicit(&g_enabled, memory_order_acquire) &&
        rw_sharing_should_disable_feature(domain, feature)) {
        unsigned int hit = atomic_fetch_add_explicit(&g_feat_hits, 1u, memory_order_relaxed) + 1u;
        if (hit <= 8u && atomic_load_explicit(&g_debug, memory_order_relaxed)) {
            char msg[160];
            snprintf(msg, sizeof(msg), "rw_sharing: %s/%s -> false (hit %u)",
                     domain, feature, hit);
            rw_sharing_dbg(msg);
        }
        return false;
    }
    return _os_feature_enabled_impl(domain, feature);
}

static CFPropertyListRef my_CFPreferencesCopyAppValue(CFStringRef key, CFStringRef appID) {
    CFPropertyListRef orig = CFPreferencesCopyAppValue(key, appID);
    if (orig != NULL) {
        return orig;
    }
    return rw_maybe_rssi_number(key, appID);
}

static CFPropertyListRef my_CFPreferencesCopyValue(
    CFStringRef key, CFStringRef appID, CFStringRef userName, CFStringRef hostName) {
    CFPropertyListRef orig = CFPreferencesCopyValue(key, appID, userName, hostName);
    if (orig != NULL) {
        return orig;
    }
    return rw_maybe_rssi_number(key, appID);
}

#define RW_DYLD_INTERPOSE(_replacement, _replacee) \
    __attribute__((used)) static const struct { \
        const void *replacement; \
        const void *replacee; \
    } _rw_interpose_##_replacee __attribute__((section("__AUTH_CONST,__interpose,interposing"))) = { \
        (const void *)(uintptr_t)&_replacement, \
        (const void *)(uintptr_t)&_replacee \
    }

RW_DYLD_INTERPOSE(my_os_feature_enabled_impl, _os_feature_enabled_impl);
RW_DYLD_INTERPOSE(my_CFPreferencesCopyAppValue, CFPreferencesCopyAppValue);
RW_DYLD_INTERPOSE(my_CFPreferencesCopyValue, CFPreferencesCopyValue);
