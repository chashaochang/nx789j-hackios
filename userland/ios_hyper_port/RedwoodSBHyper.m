/*
 * RedwoodSBHyper.m -- Zero-polling SpringBoard enhancements ported from melvincarroz/ios-hyper:
 *   1. Native iOS Low Power Mode notify -> rw-gamectl lowpower 0|1 (serial queue, 0 polling).
 *   2. Control Center Bluetooth cold-boot manager re-bind + IOFirstPublish one-shot sync.
 *   3. Opt-in Home Screen wiggle-mode "+" local IPA shortcut (gated by
 *      /private/var/hakios/enable_wiggle_ipa_menu; native Add Widget untouched by default).
 *
 * Non-ARC, public UIKit/Foundation/CoreFoundation/libobjc/libSystem ONLY (0 PrivateFrameworks),
 * zero periodic timers, debug logs gated by /private/var/hakios/.sb_hyper_debug.
 */
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <notify.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <spawn.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include "rw_sb_hyper_core.h"

extern char **environ;

#define RW_SB_HYPER_DISABLE_ALL       "/var/jb/.sb_hyper_disabled"
#define RW_SB_HYPER_DISABLE_LP        "/var/jb/.sb_hyper_lowpower_disabled"
#define RW_SB_HYPER_DISABLE_BT        "/var/jb/.sb_hyper_bt_disabled"
#define RW_SB_HYPER_DISABLE_PUI_ICON  "/var/jb/.sb_hyper_pui_icon_disabled"
#define RW_SB_HYPER_DEBUG_FLAG        "/private/var/hakios/.sb_hyper_debug"
#define RW_SB_HYPER_ENABLE_WIGGLE_IPA "/private/var/hakios/enable_wiggle_ipa_menu"
#define RW_SB_GAMECTL_PATH            "/var/jb/usr/libexec/rw-gamectl"
#define RW_SB_LP_NOTIFY_NAME          "com.apple.system.lowpowermode"
#define RW_SB_BT_MAX_ATTEMPTS         8
#define RW_SB_BT_RETRY_SEC            3

static bool g_sb_debug = false;

static bool
sb_path_exists(const char *path)
{
	struct stat st;
	return path != NULL && stat(path, &st) == 0;
}

static void
sb_dbg(const char *fmt, ...) __attribute__((format(printf, 1, 2)));

static void
sb_dbg(const char *fmt, ...)
{
	if (!g_sb_debug) {
		return;
	}
	char line[320];
	int n = snprintf(line, sizeof(line), "sb-hyper: ");
	va_list ap;
	va_start(ap, fmt);
	n += vsnprintf(line + n, sizeof(line) - (size_t)n, fmt, ap);
	va_end(ap);
	if (n > (int)sizeof(line) - 2) {
		n = (int)sizeof(line) - 2;
	}
	line[n++] = '\n';
	int fd = open("/dev/console", O_WRONLY | O_NOCTTY | O_NONBLOCK | O_CLOEXEC);
	if (fd >= 0) {
		(void)write(fd, line, (size_t)n);
		close(fd);
	}
}

/* ---- 1. Low Power Mode bridge (event-driven notify_register_dispatch) ---- */

static int g_lp_token = -1;
static int g_lp_last_told = -1;

static void
sb_lp_apply_token(int token)
{
	uint64_t state = 0ULL;
	int on = 0;

	if (notify_get_state(token, &state) != NOTIFY_STATUS_OK) {
		return;
	}
	if (!rw_sb_lp_should_apply(g_lp_last_told, state, &on)) {
		return;
	}
	g_lp_last_told = on;

	if (access(RW_SB_GAMECTL_PATH, X_OK) != 0) {
		sb_dbg("lowpower=%d skipped (rw-gamectl missing)", on);
		return;
	}
	const char *arg_val = on ? "1" : "0";
	char *argv[] = { (char *)"rw-gamectl", (char *)"lowpower", (char *)arg_val, NULL };
	pid_t pid = 0;
	int rc = posix_spawn(&pid, RW_SB_GAMECTL_PATH, NULL, NULL, argv, environ);
	if (rc == 0 && pid > 0) {
		int status = 0;
		pid_t w;
		do {
			w = waitpid(pid, &status, 0);
		} while (w < 0 && errno == EINTR);
		sb_dbg("lowpower=%d applied (status=%d)", on, status);
	} else {
		sb_dbg("lowpower=%d posix_spawn failed (rc=%d)", on, rc);
	}
}

static void
sb_lp_start(void)
{
	if (sb_path_exists(RW_SB_HYPER_DISABLE_LP)) {
		return;
	}
	dispatch_queue_t q = dispatch_queue_create("com.nx789j.sbhyper.lowpower", DISPATCH_QUEUE_SERIAL);
	if (q == NULL) {
		return;
	}
	if (notify_register_dispatch(RW_SB_LP_NOTIFY_NAME, &g_lp_token, q, ^(int t) {
		sb_lp_apply_token(t);
	}) == NOTIFY_STATUS_OK) {
		dispatch_async(q, ^{
			sb_lp_apply_token(g_lp_token);
		});
	}
	dispatch_release(q);
}

/* ---- 2. Control Center Bluetooth cold-boot manager re-bind + IOFirstPublish ---- */

typedef void *rw_io_notify_port_t;
typedef uint32_t rw_io_object_t;
typedef uint32_t rw_io_iterator_t;
typedef void (*rw_io_matching_cb_t)(void *refcon, rw_io_iterator_t iterator);

struct rw_iokit_syms {
	rw_io_notify_port_t (*port_create)(mach_port_t main_port);
	void (*port_set_queue)(rw_io_notify_port_t port, dispatch_queue_t queue);
	void (*port_destroy)(rw_io_notify_port_t port);
	CFMutableDictionaryRef (*service_name_matching)(const char *name);
	int (*add_matching_notification)(
	    rw_io_notify_port_t port, const char *type, CFDictionaryRef matching,
	    rw_io_matching_cb_t cb, void *refcon, rw_io_iterator_t *notification);
	rw_io_object_t (*iterator_next)(rw_io_iterator_t iterator);
	int (*object_release)(rw_io_object_t object);
};

static struct rw_iokit_syms g_iok;
static rw_io_notify_port_t g_bt_port = NULL;
static rw_io_iterator_t g_bt_iter = 0u;
static int g_bt_hooked = 0;
static int g_bt_sync_started = 0;
static int (*orig_cc_bt_current_state)(id, SEL) = NULL;

static int
sb_objc_int(id obj, const char *sel_name)
{
	return ((int (*)(id, SEL))objc_msgSend)(obj, sel_registerName(sel_name));
}

static bool
sb_objc_bool(id obj, const char *sel_name)
{
	return ((BOOL (*)(id, SEL))objc_msgSend)(obj, sel_registerName(sel_name)) != NO;
}

static int
hook_cc_bt_current_state(id button, SEL _cmd)
{
	Class cls = object_getClass(button);
	Ivar ivar = (cls != Nil) ? class_getInstanceVariable(cls, "_bluetoothManager") : NULL;
	if (ivar != NULL && object_getIvar(button, ivar) == nil) {
		Class btCls = objc_getClass("BluetoothManager");
		if (btCls != Nil) {
			id mgr = ((id (*)(id, SEL))objc_msgSend)((id)btCls, sel_registerName("sharedInstance"));
			if (mgr != nil) {
				@try {
					[button setValue:mgr forKey:@"_bluetoothManager"];
					sb_dbg("cc bt button bound late BluetoothManager");
				} @catch (id exc) {
					(void)exc;
				}
			}
		}
	}
	return orig_cc_bt_current_state(button, _cmd);
}

static void
sb_bt_try_hook_button(void)
{
	if (__atomic_load_n(&g_bt_hooked, __ATOMIC_ACQUIRE) != 0) {
		return;
	}
	Class cls = objc_getClass("CCUIBluetoothModuleViewController");
	if (cls == Nil) {
		return;
	}
	Method m = class_getInstanceMethod(cls, sel_registerName("_currentState"));
	if (m == NULL || class_getInstanceVariable(cls, "_bluetoothManager") == NULL) {
		return;
	}
	int expected = 0;
	if (!__atomic_compare_exchange_n(&g_bt_hooked, &expected, 1, false, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
		return;
	}
	orig_cc_bt_current_state = (int (*)(id, SEL))method_setImplementation(m, (IMP)hook_cc_bt_current_state);
	sb_dbg("hooked CCUIBluetoothModuleViewController._currentState");
}

static void
sb_bt_on_image_added(const struct mach_header *mh, intptr_t vmaddr_slide)
{
	(void)mh;
	(void)vmaddr_slide;
	sb_bt_try_hook_button();
}

static void
sb_bt_sync_step(int attempt, int unavail_streak, bool ended_denylist)
{
	sb_bt_try_hook_button();
	if (attempt >= RW_SB_BT_MAX_ATTEMPTS) {
		sb_dbg("bt sync stopped at max attempts=%d", attempt);
		return;
	}
	Class btCls = objc_getClass("BluetoothManager");
	if (btCls == Nil) {
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)RW_SB_BT_RETRY_SEC * NSEC_PER_SEC),
		    dispatch_get_main_queue(), ^{
			    sb_bt_sync_step(attempt + 1, unavail_streak, ended_denylist);
		    });
		return;
	}
	static const char *const kNeed[] = {
		"available", "bluetoothState", "powerState", "denylistEnabled",
		"setDenylistEnabled:", "_attach", "_cleanup:", "_updateBluetoothState",
	};
	for (size_t i = 0; i < sizeof(kNeed) / sizeof(kNeed[0]); i++) {
		if (class_getInstanceMethod(btCls, sel_registerName(kNeed[i])) == NULL) {
			sb_dbg("BluetoothManager missing -%s", kNeed[i]);
			return;
		}
	}
	id mgr = ((id (*)(id, SEL))objc_msgSend)((id)btCls, sel_registerName("sharedInstance"));
	if (mgr == nil) {
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)RW_SB_BT_RETRY_SEC * NSEC_PER_SEC),
		    dispatch_get_main_queue(), ^{
			    sb_bt_sync_step(attempt + 1, unavail_streak, ended_denylist);
		    });
		return;
	}

	bool avail = sb_objc_bool(mgr, "available");
	int state = sb_objc_int(mgr, "bluetoothState");
	int power = sb_objc_int(mgr, "powerState");
	bool deny = sb_objc_bool(mgr, "denylistEnabled");
	uint64_t up_s = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / NSEC_PER_SEC;
	int next_unavail = avail ? 0 : (unavail_streak + 1);
	bool next_ended = ended_denylist;

	rw_sbbt_action_t act = rw_sb_bt_decide_action(
	    avail, state, power, deny, ended_denylist, up_s, next_unavail, attempt, RW_SB_BT_MAX_ATTEMPTS);

	switch (act) {
	case RW_SBBT_DONE:
		sb_dbg("bt sync done (avail=%d state=%d power=%d deny=%d attempt=%d)",
		    avail ? 1 : 0, state, power, deny ? 1 : 0, attempt);
		return;
	case RW_SBBT_REATTACH:
		((void (*)(id, SEL, BOOL))objc_msgSend)(mgr, sel_registerName("_cleanup:"), YES);
		(void)sb_objc_bool(mgr, "_attach");
		sb_dbg("bt reattach (streak=%d)", next_unavail);
		break;
	case RW_SBBT_CLEAR_DENYLIST:
		next_ended = true;
		((void (*)(id, SEL, BOOL))objc_msgSend)(mgr, sel_registerName("setDenylistEnabled:"), NO);
		sb_dbg("bt cleared stale cold-boot denylist (up=%llus)", (unsigned long long)up_s);
		break;
	case RW_SBBT_REFRESH_STATE:
		((void (*)(id, SEL))objc_msgSend)(mgr, sel_registerName("_updateBluetoothState"));
		sb_dbg("bt refreshed state (prev=%d)", state);
		break;
	case RW_SBBT_WAIT:
	default:
		break;
	}

	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)RW_SB_BT_RETRY_SEC * NSEC_PER_SEC),
	    dispatch_get_main_queue(), ^{
		    sb_bt_sync_step(attempt + 1, next_unavail, next_ended);
	    });
}

static void
sb_bt_kick_sync_once(void)
{
	int expected = 0;
	if (!__atomic_compare_exchange_n(&g_bt_sync_started, &expected, 1, false, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
		return;
	}
	if (g_bt_iter != 0u && g_iok.object_release != NULL) {
		(void)g_iok.object_release(g_bt_iter);
		g_bt_iter = 0u;
	}
	if (g_bt_port != NULL && g_iok.port_destroy != NULL) {
		g_iok.port_destroy(g_bt_port);
		g_bt_port = NULL;
	}
	dispatch_async(dispatch_get_main_queue(), ^{
		sb_bt_sync_step(0, 0, false);
	});
}

static bool
sb_drain_io_iterator(rw_io_iterator_t iter)
{
	bool seen = false;
	rw_io_object_t obj;
	while ((obj = g_iok.iterator_next(iter)) != 0u) {
		seen = true;
		(void)g_iok.object_release(obj);
	}
	return seen;
}

static void
sb_bt_iokit_matched(void *refcon, rw_io_iterator_t iterator)
{
	(void)refcon;
	if (sb_drain_io_iterator(iterator)) {
		sb_bt_kick_sync_once();
	}
}

static bool
sb_resolve_iokit(void)
{
	g_iok.port_create = dlsym(RTLD_DEFAULT, "IONotificationPortCreate");
	g_iok.port_set_queue = dlsym(RTLD_DEFAULT, "IONotificationPortSetDispatchQueue");
	g_iok.port_destroy = dlsym(RTLD_DEFAULT, "IONotificationPortDestroy");
	g_iok.service_name_matching = dlsym(RTLD_DEFAULT, "IOServiceNameMatching");
	g_iok.add_matching_notification = dlsym(RTLD_DEFAULT, "IOServiceAddMatchingNotification");
	g_iok.iterator_next = dlsym(RTLD_DEFAULT, "IOIteratorNext");
	g_iok.object_release = dlsym(RTLD_DEFAULT, "IOObjectRelease");
	return g_iok.port_create != NULL &&
	       g_iok.port_set_queue != NULL &&
	       g_iok.port_destroy != NULL &&
	       g_iok.service_name_matching != NULL &&
	       g_iok.add_matching_notification != NULL &&
	       g_iok.iterator_next != NULL &&
	       g_iok.object_release != NULL;
}

static void
sb_bt_start(void)
{
	if (sb_path_exists(RW_SB_HYPER_DISABLE_BT)) {
		return;
	}
	sb_bt_try_hook_button();
	_dyld_register_func_for_add_image(sb_bt_on_image_added);

	if (!sb_resolve_iokit()) {
		sb_dbg("IOKit notification symbols unavailable");
		return;
	}
	dispatch_queue_t q = dispatch_queue_create("com.nx789j.sbhyper.bt", DISPATCH_QUEUE_SERIAL);
	if (q == NULL) {
		return;
	}
	g_bt_port = g_iok.port_create(0u);
	if (g_bt_port == NULL) {
		dispatch_release(q);
		return;
	}
	g_iok.port_set_queue(g_bt_port, q);
	dispatch_release(q);

	CFMutableDictionaryRef match = g_iok.service_name_matching("bluetooth");
	if (match == NULL) {
		g_iok.port_destroy(g_bt_port);
		g_bt_port = NULL;
		return;
	}
	int kr = g_iok.add_matching_notification(
	    g_bt_port, "IOFirstPublish", match, sb_bt_iokit_matched, NULL, &g_bt_iter);
	if (kr != 0) {
		g_iok.port_destroy(g_bt_port);
		g_bt_port = NULL;
		g_bt_iter = 0u;
		return;
	}
	/* Required by IOKit to arm the notification; kick sync right away if already published. */
	if (sb_drain_io_iterator(g_bt_iter)) {
		sb_bt_kick_sync_once();
	}
}

/* ---- 3. Opt-in Home Screen wiggle-mode "+" local IPA shortcut ---- */

static void (*orig_edit_btn_send_actions)(id, SEL, UIControlEvents) = NULL;
static int g_wiggle_hooked = 0;

static UIViewController *
sb_top_vc_for_view(UIView *v)
{
	UIWindow *w = v.window;
	if (w == nil) {
		for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
			if (![scene isKindOfClass:[UIWindowScene class]]) {
				continue;
			}
			for (UIWindow *cand in ((UIWindowScene *)scene).windows) {
				if (cand.isKeyWindow) {
					w = cand;
					break;
				}
			}
			if (w != nil) {
				break;
			}
		}
	}
	UIViewController *vc = w.rootViewController;
	while (vc.presentedViewController != nil && !vc.presentedViewController.isBeingDismissed) {
		vc = vc.presentedViewController;
	}
	return vc;
}

static void
sb_open_local_ipa_installer(void)
{
	Class wsCls = objc_getClass("LSApplicationWorkspace");
	if (wsCls == Nil) {
		return;
	}
	id ws = ((id (*)(id, SEL))objc_msgSend)((id)wsCls, sel_registerName("defaultWorkspace"));
	SEL openSel = sel_registerName("openApplicationWithBundleID:");
	if (ws == nil || ![ws respondsToSelector:openSel]) {
		return;
	}
	static NSString *const kCandidates[] = {
		@"com.redwood.RedwoodIPAInstaller",
		@"com.nx789j.RedwoodIPAInstaller",
		@"com.redwood.ipainstaller",
		@"com.nx789j.ipainstaller",
	};
	for (size_t i = 0; i < sizeof(kCandidates) / sizeof(kCandidates[0]); i++) {
		if (((BOOL (*)(id, SEL, id))objc_msgSend)(ws, openSel, kCandidates[i])) {
			return;
		}
	}
}

static void
hook_edit_btn_send_actions(id self, SEL _cmd, UIControlEvents events)
{
	if ((events & UIControlEventTouchUpInside) == 0 || ![self isKindOfClass:[UIView class]]) {
		orig_edit_btn_send_actions(self, _cmd, events);
		return;
	}
	UIView *btn = (UIView *)self;
	UIViewController *top = sb_top_vc_for_view(btn);
	if (top == nil) {
		orig_edit_btn_send_actions(self, _cmd, events);
		return;
	}
	UIAlertController *sheet = [UIAlertController alertControllerWithTitle:nil
	                                                               message:nil
	                                                        preferredStyle:UIAlertControllerStyleActionSheet];
	[sheet addAction:[UIAlertAction actionWithTitle:@"添加小组件"
	                                          style:UIAlertActionStyleDefault
	                                        handler:^(UIAlertAction *a) {
		                                        (void)a;
		                                        orig_edit_btn_send_actions(self, _cmd, events);
	                                        }]];
	[sheet addAction:[UIAlertAction actionWithTitle:@"安装本地 IPA"
	                                          style:UIAlertActionStyleDefault
	                                        handler:^(UIAlertAction *a) {
		                                        (void)a;
		                                        sb_open_local_ipa_installer();
	                                        }]];
	[sheet addAction:[UIAlertAction actionWithTitle:@"取消"
	                                          style:UIAlertActionStyleCancel
	                                        handler:nil]];
	UIPopoverPresentationController *pop = sheet.popoverPresentationController;
	if (pop != nil) {
		pop.sourceView = btn;
		pop.sourceRect = btn.bounds;
	}
	[top presentViewController:sheet animated:YES completion:nil];
}

static void
sb_wiggle_try_hook(void)
{
	if (__atomic_load_n(&g_wiggle_hooked, __ATOMIC_ACQUIRE) != 0) {
		return;
	}
	Class cls = objc_getClass("SBHEditingWidgetButton");
	if (cls == Nil) {
		return;
	}
	Method m = class_getInstanceMethod(cls, sel_registerName("sendActionsForControlEvents:"));
	if (m == NULL) {
		return;
	}
	int expected = 0;
	if (!__atomic_compare_exchange_n(&g_wiggle_hooked, &expected, 1, false, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
		return;
	}
	orig_edit_btn_send_actions = (void (*)(id, SEL, UIControlEvents))method_setImplementation(
	    m, (IMP)hook_edit_btn_send_actions);
	sb_dbg("opt-in wiggle IPA menu hooked");
}

static void
sb_wiggle_on_image_added(const struct mach_header *mh, intptr_t vmaddr_slide)
{
	(void)mh;
	(void)vmaddr_slide;
	sb_wiggle_try_hook();
}

static void
sb_wiggle_start_opt_in(void)
{
	if (!sb_path_exists(RW_SB_HYPER_ENABLE_WIGGLE_IPA)) {
		return;
	}
	sb_wiggle_try_hook();
	_dyld_register_func_for_add_image(sb_wiggle_on_image_added);
}

/* ---- 4. Home Screen Customize sheet CGImage fallback for PUIStylePickerHomeScreenItemView ---- */

#define RW_PUI_FALLBACK_TAG 0x52574943L

static int g_pui_icon_hooked = 0;
static volatile uint64_t g_pui_tint_gen = 0;
static dispatch_queue_t g_pui_tint_q = NULL;
static dispatch_once_t g_pui_tint_q_once;
static void (*orig_pui_update_weather_icon)(id, SEL, id, id) = NULL;
static void (*orig_pui_set_tint_color)(id, SEL, id) = NULL;

static id
pui_item_icon_layer(id item)
{
	SEL s = sel_registerName("iconLayer");
	if (item == nil || ![item respondsToSelector:s]) {
		return nil;
	}
	return ((id (*)(id, SEL))objc_msgSend)(item, s);
}

static CGImageRef
pui_extract_cgimage(id image)
{
	if (image == nil) {
		return NULL;
	}
	SEL s1 = sel_registerName("CGImage");
	if ([image respondsToSelector:s1]) {
		CGImageRef cg = ((CGImageRef (*)(id, SEL))objc_msgSend)(image, s1);
		if (cg != NULL) {
			return cg;
		}
	}
	SEL s2 = sel_registerName("cgImage");
	if ([image respondsToSelector:s2]) {
		return ((CGImageRef (*)(id, SEL))objc_msgSend)(image, s2);
	}
	return NULL;
}

static CGFloat
pui_item_scale(id item)
{
	if (item != nil && [item isKindOfClass:[UIView class]]) {
		CGFloat s = ((UIView *)item).traitCollection.displayScale;
		if (s > 0.0) {
			return s;
		}
	}
	return 3.0;
}

static CGSize
pui_item_icon_size(id item)
{
	SEL s = sel_registerName("iconSize");
	if (item != nil && [item respondsToSelector:s]) {
		CGSize sz = ((CGSize (*)(id, SEL))objc_msgSend)(item, s);
		if (sz.width > 0.0 && sz.height > 0.0) {
			return sz;
		}
	}
	return CGSizeMake(0.0, 0.0);
}

static void
pui_apply_fallback_image(id item, UIView *host, id image, CGFloat scale)
{
	if (host == nil) {
		return;
	}
	CGImageRef cg = pui_extract_cgimage(image);
	if (cg == NULL) {
		return;
	}
	UIImage *uiImg = [UIImage imageWithCGImage:cg scale:scale orientation:UIImageOrientationUp];
	if (uiImg == nil) {
		return;
	}
	CGRect frame = host.bounds;
	if (frame.size.width <= 0.0 || frame.size.height <= 0.0) {
		CGSize sz = pui_item_icon_size(item);
		if (sz.width > 0.0 && sz.height > 0.0) {
			frame = CGRectMake(0.0, 0.0, sz.width, sz.height);
		}
	}
	UIView *existing = [host viewWithTag:RW_PUI_FALLBACK_TAG];
	UIImageView *iv = [existing isKindOfClass:[UIImageView class]] ? (UIImageView *)existing : nil;
	if (iv == nil) {
		iv = [[UIImageView alloc] initWithFrame:frame];
		iv.tag = RW_PUI_FALLBACK_TAG;
		iv.contentMode = UIViewContentModeScaleAspectFit;
		iv.userInteractionEnabled = NO;
		iv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
		[host addSubview:iv];
		[iv release];
	} else {
		iv.frame = frame;
	}
	iv.image = uiImg;
}

static void
hook_pui_update_weather_icon(id self, SEL _cmd, id weatherIconView, id image)
{
	if (orig_pui_update_weather_icon != NULL) {
		orig_pui_update_weather_icon(self, _cmd, weatherIconView, image);
	}
	if (![weatherIconView isKindOfClass:[UIView class]]) {
		return;
	}
	UIView *host = (UIView *)weatherIconView;
	if (pui_item_icon_layer(self) != nil) {
		UIView *stale = [host viewWithTag:RW_PUI_FALLBACK_TAG];
		if (stale != nil) {
			[stale removeFromSuperview];
		}
		return;
	}
	if (image == nil) {
		return;
	}
	pui_apply_fallback_image(self, host, image, pui_item_scale(self));
	sb_dbg("pui icon CGImage fallback applied");
}

static void
hook_pui_set_tint_color(id self, SEL _cmd, id tintColor)
{
	if (orig_pui_set_tint_color != NULL) {
		orig_pui_set_tint_color(self, _cmd, tintColor);
	}
	if (tintColor == nil || ![tintColor isKindOfClass:[UIColor class]]) {
		return;
	}
	if (pui_item_icon_layer(self) != nil) {
		return;
	}
	SEL sImgView = sel_registerName("imageView");
	if (![self respondsToSelector:sImgView]) {
		return;
	}
	id hostObj = ((id (*)(id, SEL))objc_msgSend)(self, sImgView);
	if (![hostObj isKindOfClass:[UIView class]]) {
		return;
	}
	UIView *host = (UIView *)hostObj;
	if ([host viewWithTag:RW_PUI_FALLBACK_TAG] == nil) {
		return;
	}
	id styleOpt = nil;
	SEL sEffOpt = sel_registerName("_effectiveStyleTypeOption");
	SEL sOpt = sel_registerName("styleTypeOption");
	if ([self respondsToSelector:sEffOpt]) {
		styleOpt = ((id (*)(id, SEL))objc_msgSend)(self, sEffOpt);
	} else if ([self respondsToSelector:sOpt]) {
		styleOpt = ((id (*)(id, SEL))objc_msgSend)(self, sOpt);
	}
	if (![styleOpt isKindOfClass:[NSString class]] || ![(NSString *)styleOpt isEqualToString:@"accent"]) {
		return;
	}

	CGSize sz = pui_item_icon_size(self);
	if (sz.width <= 0.0 || sz.height <= 0.0) {
		sz = host.bounds.size;
	}
	if (sz.width <= 0.0 || sz.height <= 0.0) {
		return;
	}
	CGFloat scale = pui_item_scale(self);
	long appearance = 0L;
	SEL sDescApp = sel_registerName("_descriptorAppearanceForStyleTypeOption:styleTypeVariant:");
	SEL sVarOpt = sel_registerName("styleVariantOption");
	if ([self respondsToSelector:sDescApp] && [self respondsToSelector:sVarOpt]) {
		id varOpt = ((id (*)(id, SEL))objc_msgSend)(self, sVarOpt);
		appearance = ((long (*)(id, SEL, id, id))objc_msgSend)(self, sDescApp, styleOpt, varOpt);
	} else if ([self isKindOfClass:[UIView class]] &&
	           ((UIView *)self).traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark) {
		appearance = 1L;
	}

	dispatch_once(&g_pui_tint_q_once, ^{
		g_pui_tint_q = dispatch_queue_create("com.nx789j.sbhyper.pui_tint", DISPATCH_QUEUE_SERIAL);
	});
	if (g_pui_tint_q == NULL) {
		return;
	}
	uint64_t gen = __atomic_add_fetch(&g_pui_tint_gen, 1ULL, __ATOMIC_RELAXED);
	id retainedSelf = [self retain];
	id retainedTint = [tintColor retain];
	dispatch_async(g_pui_tint_q, ^{
		if (__atomic_load_n(&g_pui_tint_gen, __ATOMIC_RELAXED) != gen) {
			[retainedTint release];
			[retainedSelf release];
			return;
		}
		NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
		id prepared = nil;
		Class cISIcon = objc_getClass("ISIcon");
		Class cISDesc = objc_getClass("ISImageDescriptor");
		Class cIFColor = objc_getClass("IFColor");
		if (cISIcon != Nil && cISDesc != Nil && cIFColor != Nil) {
			id icon = ((id (*)(id, SEL, id))objc_msgSend)(
			    [cISIcon alloc], sel_registerName("initWithBundleIdentifier:"), @"com.apple.weather");
			id desc = ((id (*)(id, SEL, CGSize, double))objc_msgSend)(
			    [cISDesc alloc], sel_registerName("initWithSize:scale:"), sz, (double)scale);
			CGColorRef cgcol = ((CGColorRef (*)(id, SEL))objc_msgSend)(retainedTint, sel_registerName("CGColor"));
			if (icon != nil && desc != nil && cgcol != NULL) {
				((void (*)(id, SEL, long))objc_msgSend)(desc, sel_registerName("setAppearance:"), appearance);
				((void (*)(id, SEL, long))objc_msgSend)(desc, sel_registerName("setAppearanceVariant:"), 2L);
				id ifcol = ((id (*)(id, SEL, CGColorRef))objc_msgSend)(
				    [cIFColor alloc], sel_registerName("initWithCGColor:"), cgcol);
				if (ifcol != nil) {
					((void (*)(id, SEL, id))objc_msgSend)(desc, sel_registerName("setTintColor:"), ifcol);
					id raw = ((id (*)(id, SEL, id))objc_msgSend)(
					    icon, sel_registerName("prepareImageForDescriptor:"), desc);
					if (raw != nil) {
						prepared = [raw retain];
					}
					[ifcol release];
				}
			}
			[desc release];
			[icon release];
		}
		[pool drain];
		if (prepared == nil) {
			[retainedTint release];
			[retainedSelf release];
			return;
		}
		dispatch_async(dispatch_get_main_queue(), ^{
			if (__atomic_load_n(&g_pui_tint_gen, __ATOMIC_RELAXED) == gen &&
			    pui_item_icon_layer(retainedSelf) == nil) {
				SEL sIV = sel_registerName("imageView");
				if ([retainedSelf respondsToSelector:sIV]) {
					id hObj = ((id (*)(id, SEL))objc_msgSend)(retainedSelf, sIV);
					if ([hObj isKindOfClass:[UIView class]]) {
						pui_apply_fallback_image(retainedSelf, (UIView *)hObj, prepared, scale);
					}
				}
			}
			[prepared release];
			[retainedTint release];
			[retainedSelf release];
		});
	});
}

static void
sb_pui_icon_try_hook(void)
{
	if (__atomic_load_n(&g_pui_icon_hooked, __ATOMIC_ACQUIRE) != 0) {
		return;
	}
	Class cls = objc_getClass("PUIStylePickerHomeScreenItemView");
	if (cls == Nil) {
		return;
	}
	Method mUpdate = class_getInstanceMethod(cls, sel_registerName("_updateWeatherIconView:withImage:"));
	if (mUpdate == NULL) {
		return;
	}
	int expected = 0;
	if (!__atomic_compare_exchange_n(&g_pui_icon_hooked, &expected, 1, false, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
		return;
	}
	orig_pui_update_weather_icon = (void (*)(id, SEL, id, id))method_setImplementation(
	    mUpdate, (IMP)hook_pui_update_weather_icon);
	Method mTint = class_getInstanceMethod(cls, sel_registerName("setTintColor:"));
	if (mTint != NULL) {
		orig_pui_set_tint_color = (void (*)(id, SEL, id))method_setImplementation(
		    mTint, (IMP)hook_pui_set_tint_color);
	}
	sb_dbg("hooked PUIStylePickerHomeScreenItemView update=%d tint=%d",
	    orig_pui_update_weather_icon != NULL ? 1 : 0,
	    orig_pui_set_tint_color != NULL ? 1 : 0);
}

static void
sb_pui_icon_on_image_added(const struct mach_header *mh, intptr_t vmaddr_slide)
{
	(void)mh;
	(void)vmaddr_slide;
	sb_pui_icon_try_hook();
}

static void
sb_pui_icon_start(void)
{
	if (sb_path_exists(RW_SB_HYPER_DISABLE_PUI_ICON)) {
		return;
	}
	sb_pui_icon_try_hook();
	_dyld_register_func_for_add_image(sb_pui_icon_on_image_added);
}

__attribute__((constructor))
static void
rw_sb_hyper_init(void)
{
	const char *prog = getprogname();
	if (prog == NULL || strcmp(prog, "SpringBoard") != 0) {
		return;
	}
	if (sb_path_exists(RW_SB_HYPER_DISABLE_ALL)) {
		return;
	}
	g_sb_debug = sb_path_exists(RW_SB_HYPER_DEBUG_FLAG);
	sb_lp_start();
	sb_bt_start();
	sb_wiggle_start_opt_in();
	sb_pui_icon_start();
}
