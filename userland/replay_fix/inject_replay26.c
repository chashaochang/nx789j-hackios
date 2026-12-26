/*
 * inject_replay26.c:
 *   1. Ensure `wirelessdisplay_max_count >= 2` in com.apple.coremedia so
 *      FigVirtualFramebufferServer allows concurrent AirPlay + Control Center
 *      Screen Recording on NX789J iOS 26.6.2 (23G90).
 *   2. Retry renamex_np / renameatx_np without RENAME_SECLUDE when HFSX
 *      (/private/var) returns ENOTSUP (45), unblocking assetsd Screen Recording
 *      save to Photos (PHPhotosErrorDomain 3302).
 *
 * Zero timers, zero idle wakeups, zero PrivateFrameworks links.
 */
#include <CoreFoundation/CoreFoundation.h>

#include <errno.h>
#include <fcntl.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "rw_replay26_core.h"

#ifndef RENAME_SECLUDE
#define RENAME_SECLUDE 0x00000001u
#endif

#define RW_REPLAY_DISABLE_PATH "/private/var/hakios/disable_replay_fix"
#define RW_REPLAY_DISABLE_PATH_JB "/var/jb/.replay_fix_disabled"

static uint32_t g_replay_caps = 0u;

#ifndef DYLD_INTERPOSE
#define DYLD_INTERPOSE(_replacement, _replacee) \
    __attribute__((used)) static struct { \
        const void *replacement; \
        const void *replacee; \
    } _interpose_##_replacee __attribute__((section("__DATA,__interpose"))) = { \
        (const void *)(unsigned long)&_replacement, \
        (const void *)(unsigned long)&_replacee, \
    };
#endif

static bool
rw_replay_path_is_disabled(const char *path)
{
    int fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) {
        return false;
    }
    struct stat st;
    bool disabled = false;
    if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_uid == 0 && (st.st_mode & 0022) == 0) {
        disabled = true;
    }
    close(fd);
    return disabled;
}

static bool
rw_replay_is_disabled(void)
{
    return rw_replay_path_is_disabled(RW_REPLAY_DISABLE_PATH_JB) ||
           rw_replay_path_is_disabled(RW_REPLAY_DISABLE_PATH);
}

static bool
rw_replay_has_cap(uint32_t cap)
{
    return (__atomic_load_n(&g_replay_caps, __ATOMIC_ACQUIRE) & cap) != 0u;
}

static bool
rw_is_wd_max_count_key(CFStringRef key, CFStringRef applicationID)
{
    if (key == NULL || applicationID == NULL) {
        return false;
    }
    if (CFGetTypeID(key) != CFStringGetTypeID() ||
        CFGetTypeID(applicationID) != CFStringGetTypeID()) {
        return false;
    }
    if (!CFEqual(key, CFSTR("wirelessdisplay_max_count"))) {
        return false;
    }
    return CFEqual(applicationID, CFSTR("com.apple.coremedia")) ||
           CFEqual(applicationID, kCFPreferencesAnyApplication);
}

static bool
rw_wd_value_needs_upgrade(CFPropertyListRef value)
{
    if (value == NULL) {
        return true;
    }
    CFTypeID tid = CFGetTypeID(value);
    if (tid == CFNumberGetTypeID()) {
        int32_t v = 0;
        if (CFNumberGetValue((CFNumberRef)value, kCFNumberSInt32Type, &v)) {
            return rw_replay_effective_wd_max_count(true, v, false) != v;
        }
        return true;
    }
    if (tid == CFBooleanGetTypeID()) {
        return value == kCFBooleanFalse;
    }
    return true;
}

static CFNumberRef
rw_create_min_wd_number(void)
{
    int32_t v = RW_REPLAY_MIN_WD_MAX_COUNT;
    return CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &v);
}

static void
hook_CFPreferencesSetAppValue(CFStringRef key, CFPropertyListRef value, CFStringRef applicationID)
{
    CFNumberRef upgraded = NULL;
    if (rw_replay_has_cap(RW_REPLAY_CAP_COREMEDIA) &&
        rw_is_wd_max_count_key(key, applicationID) &&
        value != NULL &&
        rw_wd_value_needs_upgrade(value)) {
        upgraded = rw_create_min_wd_number();
        if (upgraded != NULL) {
            value = upgraded;
        }
    }
    CFPreferencesSetAppValue(key, value, applicationID);
    if (upgraded != NULL) {
        CFRelease(upgraded);
    }
}

static void
hook_CFPreferencesSetValue(CFStringRef key, CFPropertyListRef value, CFStringRef applicationID,
                           CFStringRef userName, CFStringRef hostName)
{
    CFNumberRef upgraded = NULL;
    if (rw_replay_has_cap(RW_REPLAY_CAP_COREMEDIA) &&
        rw_is_wd_max_count_key(key, applicationID) &&
        value != NULL &&
        rw_wd_value_needs_upgrade(value)) {
        upgraded = rw_create_min_wd_number();
        if (upgraded != NULL) {
            value = upgraded;
        }
    }
    CFPreferencesSetValue(key, value, applicationID, userName, hostName);
    if (upgraded != NULL) {
        CFRelease(upgraded);
    }
}

static CFPropertyListRef
hook_CFPreferencesCopyAppValue(CFStringRef key, CFStringRef applicationID)
{
    CFPropertyListRef cur = CFPreferencesCopyAppValue(key, applicationID);
    if (rw_replay_has_cap(RW_REPLAY_CAP_COREMEDIA) &&
        rw_is_wd_max_count_key(key, applicationID) &&
        rw_wd_value_needs_upgrade(cur)) {
        CFNumberRef upgraded = rw_create_min_wd_number();
        if (upgraded != NULL) {
            if (cur != NULL) {
                CFRelease(cur);
            }
            return upgraded;
        }
    }
    return cur;
}

static CFPropertyListRef
hook_CFPreferencesCopyValue(CFStringRef key, CFStringRef applicationID,
                            CFStringRef userName, CFStringRef hostName)
{
    CFPropertyListRef cur = CFPreferencesCopyValue(key, applicationID, userName, hostName);
    if (rw_replay_has_cap(RW_REPLAY_CAP_COREMEDIA) &&
        rw_is_wd_max_count_key(key, applicationID) &&
        rw_wd_value_needs_upgrade(cur)) {
        CFNumberRef upgraded = rw_create_min_wd_number();
        if (upgraded != NULL) {
            if (cur != NULL) {
                CFRelease(cur);
            }
            return upgraded;
        }
    }
    return cur;
}

static CFIndex
hook_CFPreferencesGetAppIntegerValue(CFStringRef key, CFStringRef applicationID,
                                     Boolean *keyExistsAndHasValidFormat)
{
    Boolean exists = false;
    CFIndex cur = CFPreferencesGetAppIntegerValue(key, applicationID, &exists);
    if (rw_replay_has_cap(RW_REPLAY_CAP_COREMEDIA) &&
        rw_is_wd_max_count_key(key, applicationID)) {
        int32_t cur32 = (cur > INT32_MAX) ? INT32_MAX : ((cur < INT32_MIN) ? INT32_MIN : (int32_t)cur);
        int32_t eff = rw_replay_effective_wd_max_count(exists != false, cur32, false);
        if (eff != cur32 || !exists) {
            if (keyExistsAndHasValidFormat != NULL) {
                *keyExistsAndHasValidFormat = true;
            }
            return (CFIndex)eff;
        }
    }
    if (keyExistsAndHasValidFormat != NULL) {
        *keyExistsAndHasValidFormat = exists;
    }
    return cur;
}

static int
hook_renamex_np(const char *from, const char *to, unsigned int flags)
{
    int rc = renamex_np(from, to, flags);
    if (rc == -1 && rw_replay_has_cap(RW_REPLAY_CAP_SECLUDE_RENAME)) {
        int saved_err = errno;
        unsigned int retry_flags = 0u;
        if (rw_replay_should_retry_plain_rename(rc, saved_err, flags, RENAME_SECLUDE, &retry_flags)) {
            return renamex_np(from, to, retry_flags);
        }
        errno = saved_err;
    }
    return rc;
}

static int
hook_renameatx_np(int fromfd, const char *from, int tofd, const char *to, unsigned int flags)
{
    int rc = renameatx_np(fromfd, from, tofd, to, flags);
    if (rc == -1 && rw_replay_has_cap(RW_REPLAY_CAP_SECLUDE_RENAME)) {
        int saved_err = errno;
        unsigned int retry_flags = 0u;
        if (rw_replay_should_retry_plain_rename(rc, saved_err, flags, RENAME_SECLUDE, &retry_flags)) {
            return renameatx_np(fromfd, from, tofd, to, retry_flags);
        }
        errno = saved_err;
    }
    return rc;
}

DYLD_INTERPOSE(hook_CFPreferencesSetAppValue, CFPreferencesSetAppValue)
DYLD_INTERPOSE(hook_CFPreferencesSetValue, CFPreferencesSetValue)
DYLD_INTERPOSE(hook_CFPreferencesCopyAppValue, CFPreferencesCopyAppValue)
DYLD_INTERPOSE(hook_CFPreferencesCopyValue, CFPreferencesCopyValue)
DYLD_INTERPOSE(hook_CFPreferencesGetAppIntegerValue, CFPreferencesGetAppIntegerValue)
DYLD_INTERPOSE(hook_renamex_np, renamex_np)
DYLD_INTERPOSE(hook_renameatx_np, renameatx_np)

__attribute__((constructor))
static void
rw_replay26_init(void)
{
    uint32_t caps = rw_replay_is_disabled() ? 0u : rw_replay_process_caps(getprogname());
    __atomic_store_n(&g_replay_caps, caps, __ATOMIC_RELEASE);
    if ((caps & RW_REPLAY_CAP_COREMEDIA) == 0u) {
        return;
    }

    CFNumberRef min_num = rw_create_min_wd_number();
    if (min_num == NULL) {
        return;
    }

    bool changed_app = false;
    CFPropertyListRef cur = CFPreferencesCopyAppValue(
        CFSTR("wirelessdisplay_max_count"), CFSTR("com.apple.coremedia"));
    if (cur != NULL) {
        if (rw_wd_value_needs_upgrade(cur)) {
            CFPreferencesSetAppValue(
                CFSTR("wirelessdisplay_max_count"), min_num, CFSTR("com.apple.coremedia"));
            changed_app = true;
        }
        CFRelease(cur);
    }
    if (changed_app) {
        CFPreferencesAppSynchronize(CFSTR("com.apple.coremedia"));
    }

    bool changed_host = false;
    CFPropertyListRef cur_host = CFPreferencesCopyValue(
        CFSTR("wirelessdisplay_max_count"), CFSTR("com.apple.coremedia"),
        kCFPreferencesCurrentUser, kCFPreferencesCurrentHost);
    if (cur_host != NULL) {
        if (rw_wd_value_needs_upgrade(cur_host)) {
            CFPreferencesSetValue(
                CFSTR("wirelessdisplay_max_count"), min_num, CFSTR("com.apple.coremedia"),
                kCFPreferencesCurrentUser, kCFPreferencesCurrentHost);
            changed_host = true;
        }
        CFRelease(cur_host);
    }
    if (changed_host) {
        CFPreferencesSynchronize(
            CFSTR("com.apple.coremedia"), kCFPreferencesCurrentUser, kCFPreferencesCurrentHost);
    }
    CFRelease(min_num);
}
