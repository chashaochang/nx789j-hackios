/*
 * RedwoodCCUSBModeSupport.m -- SpringBoard-only ControlCenterServices module loader
 * hook for NX789J Apple USB Device Mode Control Center toggle.
 *
 * Links ONLY public frameworks (Foundation, CoreFoundation, libobjc, libSystem.B).
 * ZERO PrivateFrameworks link dependencies.
 * ZERO persistent timers, zero background wakeups.
 */
#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>
#import <fcntl.h>
#import <mach-o/dyld.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <stdarg.h>
#import <stdbool.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <sys/stat.h>
#import <time.h>
#import <unistd.h>

static NSString *const kRWUSBModeModuleIdentifier = @"com.redwood.control-center.USBModeModule";
static NSString *const kRWUSBModePrefsPath = @"/var/mobile/Library/Preferences/com.redwood.ccusbmode.plist";
static const char *const kRWUSBModeDisableSentinel = "/var/jb/.ccusbmode_disabled";
static const char *const kRWUSBModeLogPath = "/private/var/tmp/rw_usbmode.log";

static const char *const kRWUSBModeBundleSearchDirs[] = {
	"/var/jb/Library/ControlCenter/Bundles",
	"/redwood/ControlCenter/Bundles",
};

static const char *const kRWUSBModeBundlePaths[] = {
	"/var/jb/Library/ControlCenter/Bundles/RedwoodUSBModeModule.bundle",
	"/redwood/ControlCenter/Bundles/RedwoodUSBModeModule.bundle",
};

static volatile int g_usbmode_hooks_installed = 0;
static volatile int g_usbmode_auto_add_scheduled = 0;
static volatile int g_usbmode_logged_dirs = 0;
static volatile int g_usbmode_logged_allow = 0;

static NSArray<NSURL *> *(*orig_usbmode_defaultModuleDirectories)(id, SEL) = NULL;
static NSSet<NSString *> *(*orig_usbmode_defaultModuleIdentifierAllowedList)(id, SEL) = NULL;

/*
 * Non-static exported anchor symbol so RedwoodCCUSBModeSupport.dylib carries a
 * valid non-empty LC_DYLD_EXPORTS_TRIE (ld64 otherwise emits an empty 8-byte trie).
 */
__attribute__((visibility("default")))
int rw_ccusbmode_support_abi_version(void);

int
rw_ccusbmode_support_abi_version(void)
{
	return 1;
}

static const char *const kDebugFlag = "/private/var/hakios/.cc_usbmode_debug";
static bool g_ccusb_debug = false;

static void rw_ccusbmode_log(const char *fmt, ...) __attribute__((format(printf, 1, 2)));

static void
rw_ccusbmode_log(const char *fmt, ...)
{
	if (!g_ccusb_debug) {
		return;
	}
	char buf[512];
	struct timespec ts;
	va_list ap;
	int pos = 0;
	int n, fd;

	if (clock_gettime(CLOCK_MONOTONIC, &ts) == 0) {
		pos = snprintf(buf, sizeof(buf), "[%lld.%03ld] ",
		    (long long)ts.tv_sec, ts.tv_nsec / 1000000L);
		if (pos < 0 || pos >= (int)sizeof(buf)) {
			pos = 0;
		}
	}

	va_start(ap, fmt);
	n = vsnprintf(buf + pos, sizeof(buf) - (size_t)pos, fmt, ap);
	va_end(ap);
	if (n <= 0) {
		return;
	}
	int total = pos + n;
	if (total >= (int)sizeof(buf)) {
		total = (int)sizeof(buf) - 1;
		buf[total] = '\0';
	}

	fd = open("/dev/console", O_WRONLY | O_NOCTTY);
	if (fd >= 0) {
		(void)write(fd, buf, (size_t)total);
		close(fd);
	}

	struct stat st;
	int lflags = O_WRONLY | O_CREAT | O_NOCTTY |
	    ((stat(kRWUSBModeLogPath, &st) == 0 && st.st_size > 65536) ? O_TRUNC : O_APPEND);
	int lfd = open(kRWUSBModeLogPath, lflags, 0644);
	if (lfd >= 0) {
		(void)write(lfd, buf, (size_t)total);
		close(lfd);
	}
}

static bool
rw_ccusbmode_bundle_exists_on_disk(void)
{
	struct stat st;
	for (size_t i = 0; i < sizeof(kRWUSBModeBundlePaths) / sizeof(kRWUSBModeBundlePaths[0]); i++) {
		if (stat(kRWUSBModeBundlePaths[i], &st) == 0 && S_ISDIR(st.st_mode)) {
			return true;
		}
	}
	return false;
}

static NSArray<NSURL *> *
hook_usbmode_defaultModuleDirectories(id self, SEL _cmd)
{
	NSArray<NSURL *> *base = orig_usbmode_defaultModuleDirectories != NULL
	    ? orig_usbmode_defaultModuleDirectories(self, _cmd)
	    : @[];
	NSMutableArray<NSURL *> *out = [NSMutableArray arrayWithArray:base ?: @[]];
	int added = 0;

	for (size_t i = 0; i < sizeof(kRWUSBModeBundleSearchDirs) / sizeof(kRWUSBModeBundleSearchDirs[0]); i++) {
		struct stat st;
		if (stat(kRWUSBModeBundleSearchDirs[i], &st) == 0 && S_ISDIR(st.st_mode)) {
			NSString *path = [NSString stringWithUTF8String:kRWUSBModeBundleSearchDirs[i]];
			NSURL *url = [NSURL fileURLWithPath:path isDirectory:YES];
			if (url != nil && ![out containsObject:url]) {
				[out addObject:url];
				added++;
			}
		}
	}
	if (__atomic_exchange_n(&g_usbmode_logged_dirs, 1, __ATOMIC_ACQ_REL) == 0) {
		rw_ccusbmode_log("[cc-usbmode-sup] _defaultModuleDirectories added=%d total=%lu bundle=%d\n",
		    added, (unsigned long)[out count], rw_ccusbmode_bundle_exists_on_disk() ? 1 : 0);
	}
	return [out copy];
}

static NSSet<NSString *> *
hook_usbmode_defaultModuleIdentifierAllowedList(id self, SEL _cmd)
{
	NSSet<NSString *> *base = orig_usbmode_defaultModuleIdentifierAllowedList != NULL
	    ? orig_usbmode_defaultModuleIdentifierAllowedList(self, _cmd)
	    : [NSSet set];
	if (base == nil) {
		base = [NSSet set];
	}
	BOOL had = [base containsObject:kRWUSBModeModuleIdentifier];
	NSSet<NSString *> *res = had ? base : [base setByAddingObject:kRWUSBModeModuleIdentifier];
	if (__atomic_exchange_n(&g_usbmode_logged_allow, 1, __ATOMIC_ACQ_REL) == 0) {
		rw_ccusbmode_log("[cc-usbmode-sup] _defaultModuleIdentifierAllowedList had=%d total=%lu\n",
		    had ? 1 : 0, (unsigned long)[res count]);
	}
	return res;
}

static void
rw_ccusbmode_mark_auto_added(void)
{
	NSMutableDictionary *dict = [NSMutableDictionary dictionaryWithContentsOfFile:kRWUSBModePrefsPath];
	if (![dict isKindOfClass:[NSMutableDictionary class]]) {
		dict = [NSMutableDictionary dictionary];
	}
	dict[@"didAutoAddOnce"] = @YES;
	[dict writeToFile:kRWUSBModePrefsPath atomically:YES];
}

static bool
rw_ccusbmode_already_auto_added(void)
{
	NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:kRWUSBModePrefsPath];
	if ([dict isKindOfClass:[NSDictionary class]]) {
		id v = dict[@"didAutoAddOnce"];
		if ([v isKindOfClass:[NSNumber class]] && [v boolValue]) {
			return true;
		}
	}
	return false;
}

static void
rw_ccusbmode_try_auto_add(int attempt)
{
	bool already = rw_ccusbmode_already_auto_added();
	bool exists = rw_ccusbmode_bundle_exists_on_disk();
	if (attempt > 6 || already || !exists) {
		if (attempt == 1) {
			rw_ccusbmode_log("[cc-usbmode-sup] auto-add skipped (already_added=%d bundle=%d)\n",
			    already ? 1 : 0, exists ? 1 : 0);
		}
		return;
	}

	Class repoCls = objc_getClass("CCSModuleRepository");
	Class opCls = objc_getClass("CCSControlCenterOperationService");
	Class reqCls = objc_getClass("CCSIconElementRequest");
	if (repoCls == Nil || opCls == Nil || reqCls == Nil) {
		if (attempt < 6) {
			dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4LL * NSEC_PER_SEC),
			    dispatch_get_main_queue(), ^{
				    rw_ccusbmode_try_auto_add(attempt + 1);
			    });
		}
		return;
	}

	id repo = ((id (*)(Class, SEL))objc_msgSend)(repoCls, sel_registerName("sharedInstance"));
	NSSet *loadable = repo != nil
	    ? ((NSSet *(*)(id, SEL))objc_msgSend)(repo, sel_registerName("loadableModuleIdentifiers"))
	    : nil;
	id svc = ((id (*)(Class, SEL))objc_msgSend)(opCls, sel_registerName("sharedService"));
	id del = svc != nil ? ((id (*)(id, SEL))objc_msgSend)(svc, sel_registerName("delegate")) : nil;

	if (del == nil || loadable == nil || ![loadable containsObject:kRWUSBModeModuleIdentifier]) {
		if (attempt == 1) {
			rw_ccusbmode_log("[cc-usbmode-sup] auto-add wait attempt=%d del=%d loadable=%d total_loadable=%lu\n",
			    attempt, del != nil ? 1 : 0,
			    (loadable != nil && [loadable containsObject:kRWUSBModeModuleIdentifier]) ? 1 : 0,
			    (unsigned long)(loadable != nil ? [loadable count] : 0UL));
		}
		if (attempt < 6) {
			dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4LL * NSEC_PER_SEC),
			    dispatch_get_main_queue(), ^{
				    rw_ccusbmode_try_auto_add(attempt + 1);
			    });
		} else {
			rw_ccusbmode_log("[cc-usbmode-sup] auto-add skipped after %d attempts (del=%d loadable=%d)\n",
			    attempt, del != nil ? 1 : 0,
			    (loadable != nil && [loadable containsObject:kRWUSBModeModuleIdentifier]) ? 1 : 0);
		}
		return;
	}

	rw_ccusbmode_log("[cc-usbmode-sup] sending CCSIconElementRequest intent=2 id=%s (attempt=%d)\n",
	    [kRWUSBModeModuleIdentifier UTF8String], attempt);

	SEL initSel = sel_registerName("initWithIntent:moduleIdentifier:containerBundleIdentifier:size:");
	id allocReq = ((id (*)(Class, SEL))objc_msgSend)(reqCls, sel_registerName("alloc"));
	if (allocReq == nil || !((BOOL (*)(id, SEL, SEL))objc_msgSend)(allocReq, sel_registerName("respondsToSelector:"), initSel)) {
		rw_ccusbmode_log("[cc-usbmode] CCSIconElementRequest init selector unavailable; user can add via Gallery\n");
		return;
	}
	id req = ((id (*)(id, SEL, long long, id, id, unsigned long long))objc_msgSend)(
	    allocReq, initSel, 2LL, kRWUSBModeModuleIdentifier, @"com.apple.springboard", 0ULL);
	if (req == nil) {
		return;
	}

	SEL handleSel = sel_registerName("handleIconElementRequest:completionHandler:");
	if (!((BOOL (*)(id, SEL, SEL))objc_msgSend)(svc, sel_registerName("respondsToSelector:"), handleSel)) {
		return;
	}
	((void (*)(id, SEL, id, void (^)(BOOL, NSError *)))objc_msgSend)(
	    svc,
	    handleSel,
	    req,
	    ^(BOOL success, NSError *error) {
		    NSString *errDesc = [error isKindOfClass:[NSError class]]
		        ? ([error localizedDescription] ?: @"?")
		        : nil;
		    long errCode = [error isKindOfClass:[NSError class]] ? (long)error.code : 0L;
		    dispatch_async(dispatch_get_main_queue(), ^{
			    rw_ccusbmode_mark_auto_added();
			    if (success && errDesc == nil) {
				    rw_ccusbmode_log("[cc-usbmode] auto-added %s to Control Center (1x1)\n",
				        [kRWUSBModeModuleIdentifier UTF8String]);
			    } else if (errDesc != nil) {
				    rw_ccusbmode_log("[cc-usbmode] auto-add finished (ok=%d note=%s code=%ld)\n",
				        success ? 1 : 0, [errDesc UTF8String] ?: "?", errCode);
			    } else {
				    rw_ccusbmode_log("[cc-usbmode] auto-add finished (ok=%d already_present)\n",
				        success ? 1 : 0);
			    }
		    });
	    });
}

static void
rw_ccusbmode_install_hooks_if_ready(void)
{
	if (__atomic_load_n(&g_usbmode_hooks_installed, __ATOMIC_ACQUIRE) != 0) {
		return;
	}
	Class repoCls = objc_getClass("CCSModuleRepository");
	if (repoCls == Nil) {
		return;
	}
	if (__atomic_exchange_n(&g_usbmode_hooks_installed, 1, __ATOMIC_ACQ_REL) != 0) {
		return;
	}

	int ok_dirs = 0;
	int ok_allow = 0;

	Method mDirs = class_getClassMethod(repoCls, sel_registerName("_defaultModuleDirectories"));
	if (mDirs != NULL) {
		orig_usbmode_defaultModuleDirectories = (NSArray<NSURL *> *(*)(id, SEL))method_getImplementation(mDirs);
		method_setImplementation(mDirs, (IMP)hook_usbmode_defaultModuleDirectories);
		ok_dirs = 1;
	}

	Method mAllow = class_getClassMethod(repoCls, sel_registerName("_defaultModuleIdentifierAllowedList"));
	if (mAllow != NULL) {
		orig_usbmode_defaultModuleIdentifierAllowedList = (NSSet<NSString *> *(*)(id, SEL))method_getImplementation(mAllow);
		method_setImplementation(mAllow, (IMP)hook_usbmode_defaultModuleIdentifierAllowedList);
		ok_allow = 1;
	}

	rw_ccusbmode_log("[cc-usbmode-sup] CCSModuleRepository hooked in SpringBoard (dirs=%d allow=%d bundle=%d auto_added=%d)\n",
	    ok_dirs, ok_allow, rw_ccusbmode_bundle_exists_on_disk() ? 1 : 0,
	    rw_ccusbmode_already_auto_added() ? 1 : 0);

	if (ok_dirs && ok_allow && !rw_ccusbmode_already_auto_added() &&
	    __atomic_exchange_n(&g_usbmode_auto_add_scheduled, 1, __ATOMIC_ACQ_REL) == 0) {
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 7LL * NSEC_PER_SEC),
		    dispatch_get_main_queue(), ^{
			    rw_ccusbmode_try_auto_add(1);
		    });
	}
}

static void
rw_ccusbmode_on_image_added(const struct mach_header *mh, intptr_t slide)
{
	(void)mh;
	(void)slide;
	rw_ccusbmode_install_hooks_if_ready();
}

__attribute__((constructor))
static void
rw_ccusbmode_support_init(void)
{
	@autoreleasepool {
		struct stat st;
		const char *prog = getprogname();
		NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
		BOOL isSB = (prog != NULL && strcmp(prog, "SpringBoard") == 0) ||
		    [bid isEqualToString:@"com.apple.springboard"];
		if (!isSB) {
			return;
		}
		g_ccusb_debug = (access(kDebugFlag, F_OK) == 0);
		if (stat(kRWUSBModeDisableSentinel, &st) == 0) {
			rw_ccusbmode_log("[cc-usbmode-sup] disabled via %s\n", kRWUSBModeDisableSentinel);
			return;
		}
		rw_ccusbmode_log("[cc-usbmode-sup] support init in SpringBoard (pid=%d uid=%u bundle=%d abi=%d)\n",
		    (int)getpid(), (unsigned)getuid(),
		    rw_ccusbmode_bundle_exists_on_disk() ? 1 : 0,
		    rw_ccusbmode_support_abi_version());
		rw_ccusbmode_install_hooks_if_ready();
		_dyld_register_func_for_add_image(rw_ccusbmode_on_image_added);
	}
}
