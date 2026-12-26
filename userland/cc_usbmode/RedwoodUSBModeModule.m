/*
 * RedwoodUSBModeModule.m -- Native iOS 26.6.2 (23G90) Control Center module
 * for one-tap NX789J Apple USB Device Mode (0x05AC:0x12A8) <-> Debug (0x1209:0x316E)
 * runtime switching.
 *
 * Architecture:
 *   - Principal class: RWUSBModeControlCenterModule <CCUIContentModule>
 *   - View controller: RWUSBModeModuleViewController : CCUIMenuModuleViewController
 *       * Single tap: toggles Apple USB <-> Debug asynchronously on _ioQueue.
 *       * Long press: native iOS 26 menu with Apple USB vs Debug Mode + live link/usbmuxd status.
 *       * Zero dark-screen wakeup / zero idle timer guarantee: NO timer when collapsed,
 *         dismissed, or screen-off; 1 Hz refresh timer exists ONLY while expanded.
 *       * Never persists Mode 1 across reboots so Mode 0 COM3/COM4 recovery stays automatic.
 */
#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <dispatch/dispatch.h>
#import <errno.h>
#import <fcntl.h>
#import <notify.h>
#import <spawn.h>
#import <stdarg.h>
#import <stdio.h>
#import <string.h>
#import <sys/stat.h>
#import <sys/sysctl.h>
#import <sys/wait.h>
#import <time.h>
#import <unistd.h>

#include "rw_usbmode_core.h"

/* ---- 23G90 ControlCenterUIKit private declarations ---- */

@class CCUIContentModuleContext;

@protocol CCUIContentModuleContentViewController <NSObject>
@property (readonly, nonatomic) double preferredExpandedContentHeight;
@optional
@property (nonatomic) long long gridSizeClass;
- (BOOL)shouldExpandModuleOnTouch:(UITouch *)touch;
- (BOOL)shouldBeginTransitionToExpandedContentModule;
- (void)willTransitionToExpandedContentMode:(BOOL)expanded;
- (void)didTransitionToExpandedContentMode:(BOOL)expanded;
- (void)controlCenterWillPresent;
- (void)controlCenterDidDismiss;
- (void)displayWillTurnOff;
@end

@protocol CCUIContentModule <NSObject>
@optional
@property (readonly, nonatomic) UIViewController<CCUIContentModuleContentViewController> *contentViewController;
@property (readonly, nonatomic) unsigned long long supportedGridSizeClasses;
@property (readonly, copy, nonatomic) NSString *moduleDescription;
@property (readonly, nonatomic) BOOL expandsGridSizeClassesForAccessibility;
- (UIViewController<CCUIContentModuleContentViewController> *)contentViewControllerForContext:(CCUIContentModuleContext *)context;
- (void)setContentModuleContext:(CCUIContentModuleContext *)context;
@end

@interface CCUIStatusUpdate : NSObject
+ (instancetype)statusUpdateWithMessage:(NSString *)message type:(unsigned long long)type;
@end

@interface CCUIContentModuleContext : NSObject
- (void)enqueueStatusUpdate:(CCUIStatusUpdate *)update;
- (void)dismissModule;
@end

@interface CCUIButtonModuleViewController : UIViewController <CCUIContentModuleContentViewController>
@property (copy, nonatomic) NSString *title;
@property (copy, nonatomic) NSString *valueText;
@property (copy, nonatomic) NSString *selectedValueText;
@property (retain, nonatomic) UIImage *glyphImage;
@property (retain, nonatomic) UIColor *glyphColor;
@property (retain, nonatomic) UIImage *selectedGlyphImage;
@property (retain, nonatomic) UIColor *selectedGlyphColor;
@property (nonatomic, getter=isSelected) BOOL selected;
@property (nonatomic, getter=isExpanded) BOOL expanded;
@property (nonatomic) long long gridSizeClass;
- (void)buttonTapped:(id)sender forEvent:(UIEvent *)event;
- (void)willTransitionToExpandedContentMode:(BOOL)expanded;
- (void)didTransitionToExpandedContentMode:(BOOL)expanded;
@end

@interface CCUIMenuModuleItem : NSObject
@property (copy, nonatomic) NSString *identifier;
@property (copy, nonatomic) NSString *title;
@property (copy, nonatomic) NSString *subtitle;
@property (readonly, copy, nonatomic) UIImage *image;
@property (nonatomic, getter=isSelected) BOOL selected;
- (instancetype)initWithTitle:(NSString *)title
                   identifier:(NSString *)identifier
                        image:(UIImage *)image
                      handler:(BOOL (^)(void))handler;
@end

@interface CCUIMenuModuleViewController : CCUIButtonModuleViewController
@property (copy, nonatomic) NSString *subtitle;
@property (nonatomic) unsigned long long minimumMenuItems;
@property (nonatomic) double visibleMenuItems;
@property (nonatomic) unsigned long long indentation;
@property (nonatomic) BOOL useTrailingCheckmarkLayout;
@property (weak, nonatomic) CCUIContentModuleContext *contentModuleContext;
- (instancetype)initWithContentModuleContext:(CCUIContentModuleContext *)context;
- (void)setMenuItems:(NSArray<CCUIMenuModuleItem *> *)items;
- (UIImage *)leadingImageForMenuItem:(CCUIMenuModuleItem *)item;
- (double)preferredExpandedContentHeight;
@end

/* ---- Constants & Helpers ---- */

static const char *const kRWUSBModeStateNotify = "com.redwood.ccusbmode.stateChanged";
static const char *const kRWUSBModeLogPath = "/private/var/tmp/rw_usbmode.log";
static const char *const kRWUSBCtlHelperPaths[] = {
	"/var/jb/usr/libexec/rw-usbctl",
	"/redwood/bin/rw-usbctl",
};

static const char *const kRWUSBModeDebugFlag = "/private/var/hakios/.cc_usbmode_debug";
static bool g_rw_usbmode_debug = false;

static void rw_usbmode_log(const char *fmt, ...) __attribute__((format(printf, 1, 2)));

static void
rw_usbmode_log(const char *fmt, ...)
{
	if (!g_rw_usbmode_debug) {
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

__attribute__((constructor))
static void
rw_usbmode_module_ctor(void)
{
	g_rw_usbmode_debug = (access(kRWUSBModeDebugFlag, F_OK) == 0);
	rw_usbmode_log("[cc-usbmode] module loaded (pid=%d uid=%u)\n",
	    (int)getpid(), (unsigned)getuid());
}

static bool
rw_usbmode_is_zh(void)
{
	NSString *lang = [[NSLocale preferredLanguages] firstObject];
	return lang != nil && [lang hasPrefix:@"zh"];
}

static UIImage *
rw_usbmode_symbol(NSString *primary, NSString *fallback, CGFloat pointSize, UIImageSymbolWeight weight)
{
	UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:pointSize weight:weight];
	UIImage *img = [UIImage systemImageNamed:primary withConfiguration:cfg];
	if (img == nil && fallback != nil) {
		img = [UIImage systemImageNamed:fallback withConfiguration:cfg];
	}
	if (img != nil) {
		img = [img imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
	}
	return img;
}

static void
rw_usbmode_fill_apple_ncm(rw_usbmode_telemetry_t *out)
{
	if (out == NULL || out->apple_ncm >= 0) {
		return;
	}
	int ncm = -1;
	size_t nlen = sizeof(ncm);
	if (sysctlbyname(RW_USBMODE_SYSCTL_APPLE_NCM, &ncm, &nlen, NULL, 0) == 0) {
		out->apple_ncm = ncm;
	}
}

static bool
rw_usbmode_read_telemetry(rw_usbmode_telemetry_t *out)
{
	char raw[256];
	size_t len = sizeof(raw) - 1u;
	int err_stats = 0;
	int err_mode = 0;

	if (out == NULL) {
		return false;
	}
	errno = 0;
	if (sysctlbyname(RW_USBMODE_SYSCTL_MUX_STATS, raw, &len, NULL, 0) == 0) {
		raw[len < sizeof(raw) ? len : sizeof(raw) - 1u] = '\0';
		if (rw_usbmode_parse_stats(raw, out)) {
			rw_usbmode_fill_apple_ncm(out);
			return true;
		}
	} else {
		err_stats = errno;
	}

	int mode = 0;
	size_t mlen = sizeof(mode);
	errno = 0;
	if (sysctlbyname(RW_USBMODE_SYSCTL_MODE, &mode, &mlen, NULL, 0) == 0) {
		memset(out, 0, sizeof(*out));
		out->valid = true;
		out->mode = (mode != 0) ? 1u : 0u;
		out->apple_mode = (mode != 0);
		out->owner_pid = -1;
		out->apple_ncm = -1;
		rw_usbmode_fill_apple_ncm(out);
		return true;
	} else {
		err_mode = errno;
	}

	static volatile int g_logged_read_err = 0;
	if (__atomic_exchange_n(&g_logged_read_err, 1, __ATOMIC_ACQ_REL) == 0) {
		rw_usbmode_log("[cc-usbmode] telemetry read failed (mux_stats_err=%d usb_mode_err=%d)\n",
		    err_stats, err_mode);
	}

	memset(out, 0, sizeof(*out));
	out->owner_pid = -1;
	out->apple_ncm = -1;
	return false;
}

static int
rw_usbmode_spawn_helper(BOOL apple)
{
	const char *cli = apple ? "apple" : "debug";
	const char *helper = NULL;
	pid_t pid = -1;
	int status = 0;

	for (size_t i = 0; i < sizeof(kRWUSBCtlHelperPaths) / sizeof(kRWUSBCtlHelperPaths[0]); i++) {
		if (access(kRWUSBCtlHelperPaths[i], X_OK) == 0) {
			helper = kRWUSBCtlHelperPaths[i];
			break;
		}
	}
	if (helper == NULL) {
		rw_usbmode_log("[cc-usbmode] rw-usbctl helper missing/non-executable\n");
		return ENOENT;
	}

	char *const argv_exec[] = { (char *)helper, (char *)cli, NULL };
	char *const envp_exec[] = { NULL };
	int rc = posix_spawn(&pid, helper, NULL, NULL, argv_exec, envp_exec);
	if (rc != 0) {
		rw_usbmode_log("[cc-usbmode] rw-usbctl posix_spawn(%s %s) rc=%d (%s)\n",
		    helper, cli, rc, strerror(rc));
		return rc;
	}
	while (waitpid(pid, &status, 0) < 0) {
		if (errno != EINTR) {
			int werr = errno != 0 ? errno : EIO;
			rw_usbmode_log("[cc-usbmode] rw-usbctl waitpid(pid=%d) errno=%d (%s)\n",
			    (int)pid, werr, strerror(werr));
			return werr;
		}
	}
	if (WIFEXITED(status)) {
		int code = WEXITSTATUS(status);
		rw_usbmode_log("[cc-usbmode] rw-usbctl(%s) pid=%d waitpid=0 exited=%d\n",
		    cli, (int)pid, code);
		return (code == 0) ? 0 : EIO;
	}
	if (WIFSIGNALED(status)) {
		rw_usbmode_log("[cc-usbmode] rw-usbctl(%s) pid=%d signaled=%d\n",
		    cli, (int)pid, WTERMSIG(status));
		return EIO;
	}
	rw_usbmode_log("[cc-usbmode] rw-usbctl(%s) pid=%d raw_status=0x%x\n",
	    cli, (int)pid, status);
	return EIO;
}

static int
rw_usbmode_sysctl_set_logged(const char *name, int val, void *ctx)
{
	(void)ctx;
	errno = 0;
	int rc = sysctlbyname(name, NULL, NULL, &val, sizeof(val));
	if (rc == 0) {
		rw_usbmode_log("[cc-usbmode] sysctlbyname(%s=%d) rc=0\n", name, val);
		return 0;
	}
	int err = (errno != 0) ? errno : EIO;
	rw_usbmode_log("[cc-usbmode] sysctlbyname(%s=%d) rc=%d errno=%d (%s)\n",
	    name, val, rc, err, strerror(err));
	return err;
}

static int
rw_usbmode_apply_blocking(BOOL apple)
{
	bool apple_mode = (apple != NO);
	bool ncm_disabled = (access(RW_USBMODE_NCM_DISABLE_PATH, F_OK) == 0);
	if (apple_mode && ncm_disabled) {
		rw_usbmode_log("[cc-usbmode] %s present -> keeping apple_ncm=0\n",
		    RW_USBMODE_NCM_DISABLE_PATH);
	}

	const char *failed_sysctl = NULL;
	int err = rw_usbmode_execute_apply_plan(
	    apple_mode, ncm_disabled, rw_usbmode_sysctl_set_logged, NULL, &failed_sysctl);
	if (err == 0) {
		return 0;
	}
	if (rw_usbmode_is_perm_errno(err)) {
		rw_usbmode_log("[cc-usbmode] sysctl(%s) EPERM/EACCES -> spawning rw-usbctl %s\n",
		    failed_sysctl != NULL ? failed_sysctl : "?",
		    apple_mode ? "apple" : "debug");
		int helper_err = rw_usbmode_spawn_helper(apple);
		if (helper_err == 0) {
			return 0;
		}
		rw_usbmode_log("[cc-usbmode] direct sysctl(%s) EPERM/EACCES and rw-usbctl failed (err=%d)\n",
		    failed_sysctl != NULL ? failed_sysctl : "?", helper_err);
		return helper_err;
	}
	return err;
}

/* ---- RWUSBModeModuleViewController ---- */

@interface RWUSBModeModuleViewController : CCUIMenuModuleViewController {
	dispatch_queue_t _ioQueue;
	dispatch_source_t _pollTimer;
	rw_usbmode_telemetry_t _telemetry;
	BOOL _menuBuilt;
	BOOL _menuApple;
	BOOL _menuZh;
	BOOL _expandedActive;
	int _stateNotifyToken;
	uint64_t _requestSeq;
	uint64_t _latestApplySeq;
	uint32_t _consecutiveReadFailures;
	BOOL _loggedInitialTelemetry;
}
@end

@implementation RWUSBModeModuleViewController

- (void)_rwCommonInit
{
	if (_ioQueue != NULL) {
		return;
	}
	_ioQueue = dispatch_queue_create("com.redwood.ccusbmode.io", DISPATCH_QUEUE_SERIAL);
	_pollTimer = NULL;
	memset(&_telemetry, 0, sizeof(_telemetry));
	_telemetry.owner_pid = -1;
	_telemetry.apple_ncm = -1;
	_menuBuilt = NO;
	_menuApple = NO;
	_menuZh = NO;
	_expandedActive = NO;
	_stateNotifyToken = -1;
	_requestSeq = 0;
	_latestApplySeq = 0;
	_consecutiveReadFailures = 0;
	_loggedInitialTelemetry = NO;
}

- (instancetype)initWithNibName:(NSString *)nibNameOrNil bundle:(NSBundle *)nibBundleOrNil
{
	self = [super initWithNibName:nibNameOrNil bundle:nibBundleOrNil];
	if (self) {
		[self _rwCommonInit];
	}
	return self;
}

- (instancetype)initWithContentModuleContext:(CCUIContentModuleContext *)context
{
	self = [super initWithContentModuleContext:context];
	if (self) {
		[self _rwCommonInit];
	}
	return self;
}

- (void)dealloc
{
	[self _stopExpandedPollTimer];
	if (_stateNotifyToken >= 0) {
		notify_cancel(_stateNotifyToken);
		_stateNotifyToken = -1;
	}
}

- (BOOL)_canShowWhileLocked
{
	return YES;
}

- (BOOL)shouldBeginTransitionToExpandedContentModule
{
	return YES;
}

- (BOOL)shouldExpandModuleOnTouch:(UITouch *)touch
{
	(void)touch;
	/* Single tap toggles Apple USB <-> Debug directly; long press opens menu. */
	return NO;
}

- (void)viewDidLoad
{
	[super viewDidLoad];

	BOOL zh = rw_usbmode_is_zh();
	rw_usbmode_log("[cc-usbmode] viewDidLoad vc=%p ctx=%p zh=%d\n",
	    (__bridge void *)self, (__bridge void *)self.contentModuleContext, zh ? 1 : 0);
	self.title = zh ? @"USB 模式" : @"USB Mode";
	self.valueText = zh ? @"调试模式" : @"Debug Mode";
	self.selectedValueText = @"Apple USB";
	self.subtitle = zh ? @"正在读取 USB 状态…" : @"Reading USB state…";

	self.glyphImage = rw_usbmode_symbol(@"cable.connector", @"link", 24.0, UIImageSymbolWeightMedium);
	self.selectedGlyphImage = rw_usbmode_symbol(@"cable.connector", @"link", 24.0, UIImageSymbolWeightMedium);
	self.selectedGlyphColor = [UIColor systemBlueColor];

	self.useTrailingCheckmarkLayout = YES;
	self.indentation = 0;
	self.minimumMenuItems = 2;
	self.visibleMenuItems = 2.5;

	[self _rebuildMenuItems];
	[self _registerStateNotifyIfNeeded];
	[self _refreshTelemetryAsyncWithDelayMs:0];
}

- (void)viewWillAppear:(BOOL)animated
{
	[super viewWillAppear:animated];
	[self _refreshTelemetryAsyncWithDelayMs:0];
}

- (void)viewWillDisappear:(BOOL)animated
{
	[super viewWillDisappear:animated];
	[self _stopExpandedPollTimer];
}

- (void)controlCenterWillPresent
{
	[self _refreshTelemetryAsyncWithDelayMs:0];
}

- (void)controlCenterDidDismiss
{
	_expandedActive = NO;
	[self _stopExpandedPollTimer];
}

- (void)displayWillTurnOff
{
	_expandedActive = NO;
	[self _stopExpandedPollTimer];
}

- (void)willTransitionToExpandedContentMode:(BOOL)expanded
{
	[super willTransitionToExpandedContentMode:expanded];
	_expandedActive = expanded;
	if (expanded) {
		[self _refreshTelemetryAsyncWithDelayMs:0];
		[self _startExpandedPollTimer];
	} else {
		[self _stopExpandedPollTimer];
	}
}

- (UIImage *)leadingImageForMenuItem:(CCUIMenuModuleItem *)item
{
	return item.image;
}

- (void)buttonTapped:(id)sender forEvent:(UIEvent *)event
{
	(void)sender;
	(void)event;

	BOOL targetApple = _telemetry.valid ? !_telemetry.apple_mode : YES;
	rw_usbmode_log("[cc-usbmode] buttonTapped:forEvent: valid=%d apple_mode=%d -> target=%d ctx=%p\n",
	    _telemetry.valid ? 1 : 0, _telemetry.apple_mode ? 1 : 0,
	    targetApple ? 1 : 0, (__bridge void *)self.contentModuleContext);
	[self _selectAppleMode:targetApple postStatusBanner:YES];
}

- (void)_registerStateNotifyIfNeeded
{
	if (_stateNotifyToken >= 0) {
		return;
	}
	__weak typeof(self) weakSelf = self;
	int tok = -1;
	uint32_t rc = notify_register_dispatch(
	    kRWUSBModeStateNotify,
	    &tok,
	    dispatch_get_main_queue(),
	    ^(int token) {
		    (void)token;
		    __strong typeof(self) strongSelf = weakSelf;
		    if (!strongSelf) {
			    return;
		    }
		    if (strongSelf.viewIfLoaded.window != nil) {
			    [strongSelf _refreshTelemetryAsyncWithDelayMs:0];
		    }
	    });
	if (rc == NOTIFY_STATUS_OK) {
		_stateNotifyToken = tok;
	}
}

- (void)_startExpandedPollTimer
{
	if (_pollTimer != NULL) {
		return;
	}
	dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _ioQueue);
	if (timer == NULL) {
		return;
	}
	dispatch_source_set_timer(
	    timer,
	    dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1000LL * NSEC_PER_MSEC)),
	    (uint64_t)(1000ULL * NSEC_PER_MSEC),
	    (uint64_t)(100ULL * NSEC_PER_MSEC));

	__weak typeof(self) weakSelf = self;
	dispatch_source_set_event_handler(timer, ^{
		rw_usbmode_telemetry_t snap;
		bool ok = rw_usbmode_read_telemetry(&snap);
		dispatch_async(dispatch_get_main_queue(), ^{
			__strong typeof(self) strongSelf = weakSelf;
			if (!strongSelf || !strongSelf->_expandedActive) {
				return;
			}
			if (ok) {
				strongSelf->_consecutiveReadFailures = 0;
				[strongSelf _applyTelemetrySnapshot:&snap];
			} else {
				[strongSelf _handleTelemetryReadFailure];
			}
		});
	});
	_pollTimer = timer;
	dispatch_resume(timer);
}

- (void)_stopExpandedPollTimer
{
	if (_pollTimer != NULL) {
		dispatch_source_cancel(_pollTimer);
		_pollTimer = NULL;
	}
}

- (void)_handleTelemetryReadFailure
{
	_consecutiveReadFailures++;
	if (_consecutiveReadFailures >= 2u) {
		BOOL zh = rw_usbmode_is_zh();
		_telemetry.valid = false;
		self.subtitle = zh ? @"USB 状态不可用" : @"USB state unavailable";
	}
}

- (void)_refreshTelemetryAsyncWithDelayMs:(int64_t)delayMs
{
	__weak typeof(self) weakSelf = self;
	dispatch_block_t work = ^{
		rw_usbmode_telemetry_t snap;
		bool ok = rw_usbmode_read_telemetry(&snap);
		dispatch_async(dispatch_get_main_queue(), ^{
			__strong typeof(self) strongSelf = weakSelf;
			if (!strongSelf) {
				return;
			}
			if (!strongSelf->_loggedInitialTelemetry) {
				strongSelf->_loggedInitialTelemetry = YES;
				rw_usbmode_log("[cc-usbmode] initial telemetry ok=%d valid=%d mode=%u apple=%d ncm=%d open=%d host=%d gen=%u owner=%d\n",
				    ok ? 1 : 0, snap.valid ? 1 : 0, snap.mode, snap.apple_mode ? 1 : 0,
				    snap.apple_ncm, snap.open_count, snap.host_notified, snap.generation, snap.owner_pid);
			}
			if (ok) {
				strongSelf->_consecutiveReadFailures = 0;
				[strongSelf _applyTelemetrySnapshot:&snap];
			} else {
				[strongSelf _handleTelemetryReadFailure];
			}
		});
	};
	if (delayMs > 0) {
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delayMs * NSEC_PER_MSEC), _ioQueue, work);
	} else {
		dispatch_async(_ioQueue, work);
	}
}

- (void)_selectAppleMode:(BOOL)apple postStatusBanner:(BOOL)postBanner
{
	BOOL zh = rw_usbmode_is_zh();

	/* Immediate optimistic UI feedback (<16 ms); 100 ms DWC3 switch runs on _ioQueue. */
	rw_usbmode_telemetry_t optimistic = _telemetry;
	optimistic.valid = true;
	optimistic.mode = apple ? 1u : 0u;
	optimistic.apple_mode = apple;
	optimistic.host_notified = 0;
	[self _applyTelemetrySnapshot:&optimistic];

	if (postBanner && self.contentModuleContext != nil) {
		NSString *msg = apple
		    ? (zh ? @"正在切换 Apple USB…" : @"Switching to Apple USB…")
		    : (zh ? @"正在切换调试模式…" : @"Switching to Debug USB…");
		CCUIStatusUpdate *update = [CCUIStatusUpdate statusUpdateWithMessage:msg type:0];
		if (update != nil) {
			[self.contentModuleContext enqueueStatusUpdate:update];
		}
	}

	uint64_t seq = ++_requestSeq;
	rw_usbmode_log("[cc-usbmode] _selectAppleMode apple=%d postBanner=%d seq=%llu\n",
	    apple ? 1 : 0, postBanner ? 1 : 0, (unsigned long long)seq);
	__atomic_store_n(&_latestApplySeq, seq, __ATOMIC_RELEASE);
	__weak typeof(self) weakSelf = self;
	dispatch_async(_ioQueue, ^{
		__strong typeof(self) gateSelf = weakSelf;
		if (gateSelf != nil &&
		    __atomic_load_n(&gateSelf->_latestApplySeq, __ATOMIC_ACQUIRE) != seq) {
			rw_usbmode_log("[cc-usbmode] _selectAppleMode coalesced seq=%llu\n",
			    (unsigned long long)seq);
			return;
		}
		int err = rw_usbmode_apply_blocking(apple);
		rw_usbmode_log("[cc-usbmode] _selectAppleMode apply_blocking(apple=%d) seq=%llu err=%d\n",
		    apple ? 1 : 0, (unsigned long long)seq, err);
		if (err == 0) {
			notify_post(kRWUSBModeStateNotify);
		}
		/* Allow DWC3 100 ms switch + re-enumeration settle before readback. */
		int64_t delayMs = (err == 0) ? 220 : 0;
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delayMs * NSEC_PER_MSEC), _ioQueue, ^{
			rw_usbmode_telemetry_t snap;
			bool ok = rw_usbmode_read_telemetry(&snap);
			rw_usbmode_log("[cc-usbmode] post-apply readback seq=%llu ok=%d valid=%d mode=%u apple=%d ncm=%d en=%d act=%d open=%d host=%d gen=%u owner=%d\n",
			    (unsigned long long)seq, ok ? 1 : 0, snap.valid ? 1 : 0, snap.mode,
			    snap.apple_mode ? 1 : 0, snap.apple_ncm, snap.enabled ? 1 : 0, snap.active ? 1 : 0,
			    snap.open_count, snap.host_notified, snap.generation, snap.owner_pid);
			dispatch_async(dispatch_get_main_queue(), ^{
				__strong typeof(self) strongSelf = weakSelf;
				if (!strongSelf || strongSelf->_requestSeq != seq) {
					return;
				}
				if (ok) {
					strongSelf->_consecutiveReadFailures = 0;
					[strongSelf _applyTelemetrySnapshot:&snap];
				} else {
					[strongSelf _handleTelemetryReadFailure];
				}
				if (strongSelf.contentModuleContext != nil) {
					NSString *msg = nil;
					if (err != 0) {
						msg = zh ? @"USB 模式切换失败" : @"USB Mode Switch Failed";
					} else if (postBanner) {
						if (apple && ok && snap.open_count <= 0) {
							msg = zh ? @"Apple USB 已开 (usbmuxd 未运行)" : @"Apple USB On (usbmuxd stopped)";
						} else if (apple) {
							msg = zh ? @"Apple USB 已开启 (05AC:12A8)" : @"Apple USB On (05AC:12A8)";
						} else {
							msg = zh ? @"调试模式已开启 (COM3/COM4)" : @"Debug USB On (COM3/COM4)";
						}
					}
					if (msg != nil) {
						CCUIStatusUpdate *u = [CCUIStatusUpdate statusUpdateWithMessage:msg type:0];
						if (u != nil) {
							[strongSelf.contentModuleContext enqueueStatusUpdate:u];
						}
					}
				}
			});
		});
	});
}

- (void)_applyTelemetrySnapshot:(const rw_usbmode_telemetry_t *)snap
{
	if (snap == NULL) {
		return;
	}
	_telemetry = *snap;

	BOOL zh = rw_usbmode_is_zh();
	BOOL active = _telemetry.valid && _telemetry.apple_mode;

	char compactBuf[96];
	char expandedBuf[160];
	rw_usbmode_format_compact_value(&_telemetry, zh ? true : false, compactBuf, sizeof(compactBuf));
	rw_usbmode_format_expanded_subtitle(&_telemetry, zh ? true : false, expandedBuf, sizeof(expandedBuf));

	NSString *compactText = [NSString stringWithUTF8String:compactBuf];
	NSString *expandedText = [NSString stringWithUTF8String:expandedBuf];

	self.selectedGlyphColor = (_telemetry.host_notified > 0)
	    ? [UIColor systemGreenColor]
	    : [UIColor systemBlueColor];
	if (active) {
		self.selectedValueText = compactText;
	} else {
		self.valueText = compactText;
	}
	self.selected = active;
	self.subtitle = expandedText;

	if (!_menuBuilt || _menuApple != active || _menuZh != zh) {
		self.title = zh ? @"USB 模式" : @"USB Mode";
		[self _rebuildMenuItems];
	}
}

- (CCUIMenuModuleItem *)_makeItemWithId:(NSString *)ident
                                  title:(NSString *)title
                               subtitle:(NSString *)subtitle
                             symbolName:(NSString *)symbolName
                               fallback:(NSString *)fallback
                               selected:(BOOL)selected
                                  apple:(BOOL)apple
{
	__weak typeof(self) weakSelf = self;
	NSString *itemIdent = [ident copy];
	UIImage *img = rw_usbmode_symbol(symbolName, fallback, 18.0, UIImageSymbolWeightMedium);
	CCUIMenuModuleItem *item = [[CCUIMenuModuleItem alloc]
	    initWithTitle:title
	       identifier:ident
	            image:img
	          handler:^BOOL {
		          rw_usbmode_log("[cc-usbmode] menu item handler id=%s apple=%d\n",
		              [itemIdent UTF8String] ?: "?", apple ? 1 : 0);
		          __strong typeof(self) strongSelf = weakSelf;
		          if (strongSelf != nil) {
			          [strongSelf _selectAppleMode:apple postStatusBanner:NO];
		          }
		          return NO;
	          }];
	item.subtitle = subtitle;
	item.selected = selected;
	return item;
}

- (void)_rebuildMenuItems
{
	BOOL zh = rw_usbmode_is_zh();
	BOOL isApple = _telemetry.valid && _telemetry.apple_mode;

	CCUIMenuModuleItem *appleItem = [self _makeItemWithId:@"rw.usbmode.apple"
	                                                title:@"Apple USB (Mac)"
	                                             subtitle:zh
	                                                 ? @"05AC:12A8 · Finder / Sideloadly / 信任此电脑"
	                                                 : @"05AC:12A8 · Finder / Sideloadly / Trust Prompt"
	                                           symbolName:@"desktopcomputer"
	                                             fallback:@"laptopcomputer"
	                                             selected:isApple
	                                                apple:YES];

	CCUIMenuModuleItem *debugItem = [self _makeItemWithId:@"rw.usbmode.debug"
	                                                title:zh ? @"调试模式 (Debug)" : @"Debug USB Mode"
	                                             subtitle:zh
	                                                 ? @"1209:316E · COM3/COM4 / 重启默认安全模式"
	                                                 : @"1209:316E · COM3/COM4 / Safe Boot Default"
	                                           symbolName:@"wrench.and.screwdriver"
	                                             fallback:@"terminal"
	                                             selected:!isApple
	                                                apple:NO];

	[self setMenuItems:@[appleItem, debugItem]];
	_menuApple = isApple;
	_menuZh = zh;
	_menuBuilt = YES;
}

@end

/* ---- RWUSBModeControlCenterModule (NSPrincipalClass) ---- */

@interface RWUSBModeControlCenterModule : NSObject <CCUIContentModule>
@property (nonatomic, strong) CCUIContentModuleContext *contentModuleContext;
@property (nonatomic, strong) RWUSBModeModuleViewController *fallbackViewController;
@end

@implementation RWUSBModeControlCenterModule

- (instancetype)init
{
	self = [super init];
	if (self) {
		rw_usbmode_log("[cc-usbmode] RWUSBModeControlCenterModule init (%p)\n", (__bridge void *)self);
	}
	return self;
}

- (unsigned long long)supportedGridSizeClasses
{
	return 0x15ULL;
}

- (BOOL)expandsGridSizeClassesForAccessibility
{
	return YES;
}

- (NSString *)moduleDescription
{
	return rw_usbmode_is_zh()
	    ? @"一键切换 Apple USB（连接 Mac / 信任电脑 / Sideloadly）与 Debug 调试模式"
	    : @"One-tap toggle between Apple USB (Mac/Trust/Sideloadly) and Debug USB";
}

- (UIViewController<CCUIContentModuleContentViewController> *)contentViewControllerForContext:(CCUIContentModuleContext *)context
{
	CCUIContentModuleContext *ctx = context != nil ? context : self.contentModuleContext;
	RWUSBModeModuleViewController *vc = [[RWUSBModeModuleViewController alloc] initWithContentModuleContext:ctx];
	vc.contentModuleContext = ctx;
	rw_usbmode_log("[cc-usbmode] contentViewControllerForContext ctx=%p -> vc=%p\n",
	    (__bridge void *)ctx, (__bridge void *)vc);
	return vc;
}

- (UIViewController<CCUIContentModuleContentViewController> *)contentViewController
{
	if (_fallbackViewController == nil) {
		_fallbackViewController = [[RWUSBModeModuleViewController alloc] initWithContentModuleContext:self.contentModuleContext];
		_fallbackViewController.contentModuleContext = self.contentModuleContext;
		rw_usbmode_log("[cc-usbmode] contentViewController fallback created vc=%p ctx=%p\n",
		    (__bridge void *)_fallbackViewController, (__bridge void *)self.contentModuleContext);
	}
	return _fallbackViewController;
}

@end
