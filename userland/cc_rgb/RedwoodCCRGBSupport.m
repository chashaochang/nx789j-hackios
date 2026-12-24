/*
 * RedwoodCCRGBSupport.m -- SpringBoard-only ControlCenterServices module loader
 * hook for NX789J AW22127 RGB Lighting Control Center toggle.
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
#import <unistd.h>

static NSString *const kRWRGBModuleIdentifier = @"com.redwood.control-center.RGBModule";
static NSString *const kRWRGBPrefsPath = @"/var/mobile/Library/Preferences/com.redwood.ccrgb.plist";
static const char *const kRWRGBDisableSentinel = "/var/jb/.ccrgb_disabled";

static const char *const kRWRGBBundleSearchDirs[] = {
	"/var/jb/Library/ControlCenter/Bundles",
	"/redwood/ControlCenter/Bundles",
};

static const char *const kRWRGBBundlePaths[] = {
	"/var/jb/Library/ControlCenter/Bundles/RedwoodRGBModule.bundle",
	"/redwood/ControlCenter/Bundles/RedwoodRGBModule.bundle",
};

static volatile int g_rgb_hooks_installed = 0;
static volatile int g_rgb_auto_add_scheduled = 0;

static NSArray<NSURL *> *(*orig_rgb_defaultModuleDirectories)(id, SEL) = NULL;
static NSSet<NSString *> *(*orig_rgb_defaultModuleIdentifierAllowedList)(id, SEL) = NULL;

__attribute__((visibility("default")))
int rw_ccrgb_support_abi_version(void);

int
rw_ccrgb_support_abi_version(void)
{
	return 1;
}

static void rw_ccrgb_log(const char *fmt, ...) __attribute__((format(printf, 1, 2)));

static void
rw_ccrgb_log(const char *fmt, ...)
{
	char buf[320];
	va_list ap;
	int n, fd;

	va_start(ap, fmt);
	n = vsnprintf(buf, sizeof(buf), fmt, ap);
	va_end(ap);
	if (n <= 0) {
		return;
	}
	if (n >= (int)sizeof(buf)) {
		n = (int)sizeof(buf) - 1;
	}
	fd = open("/dev/console", O_WRONLY | O_NOCTTY);
	if (fd >= 0) {
		(void)write(fd, buf, (size_t)n);
		close(fd);
	}
}

static bool
rw_ccrgb_bundle_exists(void)
{
	struct stat st;
	for (size_t i = 0; i < sizeof(kRWRGBBundlePaths) / sizeof(kRWRGBBundlePaths[0]); i++) {
		if (stat(kRWRGBBundlePaths[i], &st) == 0 && S_ISDIR(st.st_mode)) {
			return true;
		}
	}
	return false;
}

static NSArray<NSURL *> *
hook_rgb_defaultModuleDirectories(id self, SEL _cmd)
{
	NSArray<NSURL *> *base = orig_rgb_defaultModuleDirectories != NULL
	    ? orig_rgb_defaultModuleDirectories(self, _cmd)
	    : @[];
	NSMutableArray<NSURL *> *out = [NSMutableArray arrayWithArray:base ?: @[]];
	for (size_t i = 0; i < sizeof(kRWRGBBundleSearchDirs) / sizeof(kRWRGBBundleSearchDirs[0]); i++) {
		struct stat st;
		if (stat(kRWRGBBundleSearchDirs[i], &st) == 0 && S_ISDIR(st.st_mode)) {
			NSString *path = [NSString stringWithUTF8String:kRWRGBBundleSearchDirs[i]];
			NSURL *url = [NSURL fileURLWithPath:path isDirectory:YES];
			if (url != nil && ![out containsObject:url]) {
				[out addObject:url];
			}
		}
	}
	return [out copy];
}

static NSSet<NSString *> *
hook_rgb_defaultModuleIdentifierAllowedList(id self, SEL _cmd)
{
	NSSet<NSString *> *base = orig_rgb_defaultModuleIdentifierAllowedList != NULL
	    ? orig_rgb_defaultModuleIdentifierAllowedList(self, _cmd)
	    : [NSSet set];
	if (base == nil) {
		base = [NSSet set];
	}
	if ([base containsObject:kRWRGBModuleIdentifier]) {
		return base;
	}
	return [base setByAddingObject:kRWRGBModuleIdentifier];
}

static void
rw_ccrgb_mark_auto_added(void)
{
	NSMutableDictionary *dict = [NSMutableDictionary dictionaryWithContentsOfFile:kRWRGBPrefsPath];
	if (![dict isKindOfClass:[NSMutableDictionary class]]) {
		dict = [NSMutableDictionary dictionary];
	}
	dict[@"didAutoAddOnce"] = @YES;
	[dict writeToFile:kRWRGBPrefsPath atomically:YES];
}

static bool
rw_ccrgb_already_auto_added(void)
{
	NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:kRWRGBPrefsPath];
	if ([dict isKindOfClass:[NSDictionary class]]) {
		id v = dict[@"didAutoAddOnce"];
		if ([v isKindOfClass:[NSNumber class]] && [v boolValue]) {
			return true;
		}
	}
	return false;
}

static void
rw_ccrgb_try_auto_add(int attempt)
{
	if (attempt > 6 || rw_ccrgb_already_auto_added() || !rw_ccrgb_bundle_exists()) {
		return;
	}
	Class repoCls = objc_getClass("CCSModuleRepository");
	Class opCls = objc_getClass("CCSControlCenterOperationService");
	Class reqCls = objc_getClass("CCSIconElementRequest");
	if (repoCls == Nil || opCls == Nil || reqCls == Nil) {
		if (attempt < 6) {
			dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4LL * NSEC_PER_SEC),
			    dispatch_get_main_queue(), ^{
				    rw_ccrgb_try_auto_add(attempt + 1);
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
	if (del == nil || loadable == nil || ![loadable containsObject:kRWRGBModuleIdentifier]) {
		if (attempt < 6) {
			dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4LL * NSEC_PER_SEC),
			    dispatch_get_main_queue(), ^{
				    rw_ccrgb_try_auto_add(attempt + 1);
			    });
		}
		return;
	}
	SEL initSel = sel_registerName("initWithIntent:moduleIdentifier:containerBundleIdentifier:size:");
	id allocReq = ((id (*)(Class, SEL))objc_msgSend)(reqCls, sel_registerName("alloc"));
	if (allocReq == nil || !((BOOL (*)(id, SEL, SEL))objc_msgSend)(allocReq, sel_registerName("respondsToSelector:"), initSel)) {
		return;
	}
	id req = ((id (*)(id, SEL, long long, id, id, unsigned long long))objc_msgSend)(
	    allocReq, initSel, 2LL, kRWRGBModuleIdentifier, @"com.apple.springboard", 0ULL);
	if (req == nil) {
		return;
	}
	SEL handleSel = sel_registerName("handleIconElementRequest:completionHandler:");
	if (!((BOOL (*)(id, SEL, SEL))objc_msgSend)(svc, sel_registerName("respondsToSelector:"), handleSel)) {
		return;
	}
	((void (*)(id, SEL, id, void (^)(BOOL, NSError *)))objc_msgSend)(
	    svc, handleSel, req, ^(BOOL success, NSError *error) {
		    (void)error;
		    dispatch_async(dispatch_get_main_queue(), ^{
			    rw_ccrgb_mark_auto_added();
			    rw_ccrgb_log("[cc-rgb] auto-add finished (ok=%d)\n", success ? 1 : 0);
		    });
	    });
}

static void
rw_ccrgb_install_hooks_if_ready(void)
{
	if (__atomic_load_n(&g_rgb_hooks_installed, __ATOMIC_ACQUIRE) != 0) {
		return;
	}
	Class repoCls = objc_getClass("CCSModuleRepository");
	if (repoCls == Nil) {
		return;
	}
	if (__atomic_exchange_n(&g_rgb_hooks_installed, 1, __ATOMIC_ACQ_REL) != 0) {
		return;
	}

	int ok_dirs = 0, ok_allow = 0;
	Method mDirs = class_getClassMethod(repoCls, sel_registerName("_defaultModuleDirectories"));
	if (mDirs != NULL) {
		orig_rgb_defaultModuleDirectories = (NSArray<NSURL *> *(*)(id, SEL))method_getImplementation(mDirs);
		method_setImplementation(mDirs, (IMP)hook_rgb_defaultModuleDirectories);
		ok_dirs = 1;
	}
	Method mAllow = class_getClassMethod(repoCls, sel_registerName("_defaultModuleIdentifierAllowedList"));
	if (mAllow != NULL) {
		orig_rgb_defaultModuleIdentifierAllowedList = (NSSet<NSString *> *(*)(id, SEL))method_getImplementation(mAllow);
		method_setImplementation(mAllow, (IMP)hook_rgb_defaultModuleIdentifierAllowedList);
		ok_allow = 1;
	}
	rw_ccrgb_log("[cc-rgb] CCSModuleRepository hooked (dirs=%d allow=%d bundle=%d)\n",
	    ok_dirs, ok_allow, rw_ccrgb_bundle_exists() ? 1 : 0);

	if (ok_dirs && ok_allow && !rw_ccrgb_already_auto_added() &&
	    __atomic_exchange_n(&g_rgb_auto_add_scheduled, 1, __ATOMIC_ACQ_REL) == 0) {
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 8LL * NSEC_PER_SEC),
		    dispatch_get_main_queue(), ^{
			    rw_ccrgb_try_auto_add(1);
		    });
	}
}

static void
rw_ccrgb_on_image_added(const struct mach_header *mh, intptr_t slide)
{
	(void)mh;
	(void)slide;
	rw_ccrgb_install_hooks_if_ready();
}

__attribute__((constructor))
static void
rw_ccrgb_support_init(void)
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
		if (stat(kRWRGBDisableSentinel, &st) == 0) {
			return;
		}
		rw_ccrgb_install_hooks_if_ready();
		_dyld_register_func_for_add_image(rw_ccrgb_on_image_added);
	}
}
