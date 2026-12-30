/*
 * RedwoodFODHud.dylib -- SpringBoard optical FOD illumination HUD for NX789J Goodix GF95xx.
 *
 * Subscribes to Darwin notifications (zero idle polling):
 *   - "com.redwood.fp.hud": low byte state 0=Hidden, 1=Ready, 2=Pressed
 *   - "com.apple.springboard.hasBlankedScreen": immediately hides & cancels watchdog when 1
 *
 * Geometry (physical pixels on NX789J 1216 x 2688 OLED, scaled via scene bounds):
 *   - Center: (608, 2024) px
 *   - Solid #FFFFFF optical illumination circle: r = 112 px (224 px diameter)
 *   - Guide ring (Ready state): r = 94 px (188 px diameter)
 *
 * Hard anti-burn-in watchdog: solid white Pressed state auto-hides after 1.8 s.
 */
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <dispatch/dispatch.h>
#import <errno.h>
#import <fcntl.h>
#import <math.h>
#import <notify.h>
#import <objc/runtime.h>
#import <signal.h>
#import <stdarg.h>
#import <stdint.h>
#import <stdio.h>
#import <string.h>
#import <sys/stat.h>
#import <sys/sysctl.h>
#import <unistd.h>

#define RW_FOD_HUD_NOTIFY   "com.redwood.fp.hud"
#define RW_FOD_BLANK_NOTIFY "com.apple.springboard.hasBlankedScreen"
#define RW_FOD_LOG_PATH     "/private/var/logs/redwood_fod_hud.log"
#define RW_FOD_LOG_CAP      (32 * 1024)

#define RW_FOD_PANEL_W_PX   1216.0
#define RW_FOD_PANEL_H_PX   2688.0
#define RW_FOD_CX_PX        608.0
#define RW_FOD_CY_PX        2024.0
#define RW_FOD_ILLUM_D_PX   224.0 /* r = 112 px solid #FFFFFF optical circle */
#define RW_FOD_GUIDE_D_PX   188.0 /* r = 94 px hollow Ready ring */

#define RW_FOD_STATE_HIDDEN  0u
#define RW_FOD_STATE_READY   1u
#define RW_FOD_STATE_PRESSED 2u

static void
rw_fod_log(const char *fmt, ...)
{
	char buf[256];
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
	int flags = O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC;
	if (stat(RW_FOD_LOG_PATH, &st) == 0 && st.st_size > RW_FOD_LOG_CAP) {
		flags = O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC;
	}
	int fd = open(RW_FOD_LOG_PATH, flags, 0644);
	if (fd >= 0) {
		(void)write(fd, buf, (size_t)n);
		close(fd);
	}
}

@interface RWFODOverlayWindow : UIWindow
@end

@implementation RWFODOverlayWindow

+ (BOOL)_isSecure
{
	return YES;
}

- (BOOL)_shouldCreateContextAsSecure
{
	return YES;
}

- (BOOL)_ignoresHitTest
{
	return YES;
}

- (BOOL)canBecomeKeyWindow
{
	return NO;
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event
{
	(void)point;
	(void)event;
	return nil;
}

@end

@interface RWFODRootViewController : UIViewController
@end

@implementation RWFODRootViewController

- (BOOL)_canShowWhileLocked
{
	return YES;
}

- (BOOL)shouldAutorotate
{
	return NO;
}

@end

@interface RWFODHudManager : NSObject
@property (nonatomic, strong) RWFODOverlayWindow *window;
@property (nonatomic, strong) UIView *dimView;
@property (nonatomic, strong) UIView *guideRing;
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UIView *illumCircle;
@property (nonatomic, strong) dispatch_source_t watchdog;
@property (nonatomic, strong) dispatch_source_t refreshTimer;
@property (nonatomic, assign) int hudToken;
@property (nonatomic, assign) int blankToken;
@property (nonatomic, assign) BOOL screenBlanked;
@property (nonatomic, assign) uint32_t rawState;
@property (nonatomic, assign) uint32_t currentState;
@property (nonatomic, assign) int lastLockTarget;
@property (nonatomic, assign) NSInteger attachRetries;
@property (nonatomic, assign) BOOL pendingShowAfterAttach;
@end

@implementation RWFODHudManager

+ (instancetype)shared
{
	static RWFODHudManager *sMgr = nil;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		sMgr = [[RWFODHudManager alloc] init];
	});
	return sMgr;
}

- (instancetype)init
{
	self = [super init];
	if (self) {
		_hudToken = NOTIFY_TOKEN_INVALID;
		_blankToken = NOTIFY_TOKEN_INVALID;
		_lastLockTarget = -1;
	}
	return self;
}

- (void)cancelWatchdog
{
	if (_watchdog != nil) {
		dispatch_source_cancel(_watchdog);
		_watchdog = nil;
	}
}

- (void)armPressedWatchdog
{
	[self cancelWatchdog];
	dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
	if (!t) {
		return;
	}
	__weak RWFODHudManager *weakSelf = self;
	dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1800ULL * NSEC_PER_MSEC)),
	    DISPATCH_TIME_FOREVER, (int64_t)(25ULL * NSEC_PER_MSEC));
	dispatch_source_set_event_handler(t, ^{
		RWFODHudManager *strong = weakSelf;
		if (strong != nil && strong.currentState == RW_FOD_STATE_PRESSED) {
			rw_fod_log("[fod-hud] watchdog timeout -> hide\n");
			[strong applyVisualState:RW_FOD_STATE_HIDDEN];
		}
	});
	_watchdog = t;
	dispatch_resume(t);
}

- (void)setRefreshTimerActive:(BOOL)active
{
	if (!active) {
		if (_refreshTimer != nil) {
			dispatch_source_cancel(_refreshTimer);
			_refreshTimer = nil;
		}
		return;
	}
	if (_refreshTimer != nil) {
		return;
	}
	dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
	if (!t) {
		return;
	}
	__weak RWFODHudManager *weakSelf = self;
	dispatch_source_set_timer(t,
	    dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2000ULL * NSEC_PER_MSEC)),
	    (int64_t)(2000ULL * NSEC_PER_MSEC),
	    (int64_t)(250ULL * NSEC_PER_MSEC));
	dispatch_source_set_event_handler(t, ^{
		[weakSelf syncFromNotify];
	});
	_refreshTimer = t;
	dispatch_resume(t);
}

- (void)queryLockScreenLocked:(BOOL *)outLocked showing:(BOOL *)outShowing keypad:(BOOL *)outKeypad
{
	BOOL locked = NO;
	BOOL showing = NO;
	BOOL keypad = NO;
	Class cls = objc_getClass("SBLockScreenManager");
	SEL sharedSel = sel_registerName("sharedInstance");
	SEL lockedSel = sel_registerName("isUILocked");
	SEL showingSel = sel_registerName("isLockScreenVisible");
	SEL keypadSel = sel_registerName("isPasscodeEntryVisible");
	if (cls != Nil && class_getClassMethod(cls, sharedSel) != NULL) {
		id (*sharedFn)(id, SEL) = (id (*)(id, SEL))class_getMethodImplementation(object_getClass((id)cls), sharedSel);
		id mgr = (sharedFn != NULL) ? sharedFn((id)cls, sharedSel) : nil;
		if (mgr != nil &&
		    class_getInstanceMethod(cls, lockedSel) != NULL &&
		    class_getInstanceMethod(cls, showingSel) != NULL &&
		    class_getInstanceMethod(cls, keypadSel) != NULL) {
			BOOL (*lockedFn)(id, SEL) = (BOOL (*)(id, SEL))class_getMethodImplementation(cls, lockedSel);
			BOOL (*showingFn)(id, SEL) = (BOOL (*)(id, SEL))class_getMethodImplementation(cls, showingSel);
			BOOL (*keypadFn)(id, SEL) = (BOOL (*)(id, SEL))class_getMethodImplementation(cls, keypadSel);
			if (lockedFn != NULL) locked = lockedFn(mgr, lockedSel);
			if (showingFn != NULL) showing = showingFn(mgr, showingSel);
			if (keypadFn != NULL) keypad = keypadFn(mgr, keypadSel);
		}
	}
	if (outLocked) *outLocked = locked;
	if (outShowing) *outShowing = showing;
	if (outKeypad) *outKeypad = keypad;
}

- (void)refreshLockTargetWithLocked:(BOOL)locked showing:(BOOL)showing keypad:(BOOL)keypad
{
	int visible = (_rawState != RW_FOD_STATE_HIDDEN && !_screenBlanked && locked && showing && !keypad) ? 1 : 0;
	if (!visible && _lastLockTarget == 0) {
		return;
	}
	int rc = sysctlbyname("kern.nx789j_fp_lock_target", NULL, NULL, &visible, sizeof(visible));
	if (rc != 0 || _lastLockTarget != visible) {
		rw_fod_log("[fod-hud] lock_target=%d rc=%d errno=%d\n", visible, rc, rc ? errno : 0);
	}
	_lastLockTarget = (rc == 0) ? visible : -1;
}

/* Proven scene-selection scoring from RedwoodDisplayAlign.m (avoids SystemAperture/Continuity/Ambient). */
- (UIWindowScene *)_findActiveScene:(const char **)outCls score:(int *)outScore
{
	UIApplication *app = [UIApplication sharedApplication];
	if (!app) {
		if (outCls) *outCls = "no-app";
		if (outScore) *outScore = -1;
		return nil;
	}
	UIScreen *mainScreen = [UIScreen mainScreen];
	UIWindowScene *best = nil;
	int bestScore = -1;
	const char *bestCls = "none";
	UIWindowScene *fallback = nil;
	for (UIScene *sc in app.connectedScenes) {
		if (![sc isKindOfClass:[UIWindowScene class]]) continue;
		UIWindowScene *ws = (UIWindowScene *)sc;
		if (fallback == nil || ws.screen == mainScreen) {
			fallback = ws;
		}
		if (ws.screen != mainScreen) continue;
		const char *scCls = class_getName([ws class]);
		const char *delCls = (ws.delegate != nil) ? class_getName([ws.delegate class]) : "";
		if ((scCls != NULL && (strstr(scCls, "SystemAperture") != NULL ||
		                       strstr(scCls, "Continuity") != NULL ||
		                       strstr(scCls, "Ambient") != NULL)) ||
		    (delCls != NULL && (strstr(delCls, "SystemAperture") != NULL ||
		                        strstr(delCls, "Continuity") != NULL ||
		                        strstr(delCls, "Ambient") != NULL))) {
			continue;
		}
		int score = 0;
		if (ws.activationState == UISceneActivationStateForegroundActive) score += 10;
		if (scCls != NULL && strcmp(scCls, "SBWindowScene") == 0) score += 20;
		bool hasMainWin = false;
		for (UIWindow *win in ws.windows) {
			const char *wCls = class_getName([win class]);
			if (wCls != NULL && (strstr(wCls, "SBHomeScreenWindow") != NULL ||
			                     strstr(wCls, "SBMainScreenActiveInterfaceOrientationWindow") != NULL ||
			                     strstr(wCls, "SBRootWindow") != NULL)) {
				hasMainWin = true;
				break;
			}
		}
		if (hasMainWin) score += 100;
		if (score > bestScore) {
			best = ws;
			bestScore = score;
			bestCls = (scCls != NULL) ? scCls : "?";
		}
	}
	UIWindowScene *chosen = best ?: fallback;
	if (chosen != nil && best == nil) {
		bestCls = class_getName([chosen class]) ?: "?";
	}
	if (outCls) *outCls = bestCls;
	if (outScore) *outScore = bestScore;
	return chosen;
}

- (void)scheduleRetryAttach:(NSTimeInterval)delay
{
	__weak RWFODHudManager *weakSelf = self;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
	    dispatch_get_main_queue(), ^{
		RWFODHudManager *strong = weakSelf;
		if (strong == nil || strong.window != nil) return;
		if ([strong ensureWindow] && strong.pendingShowAfterAttach && strong.currentState != RW_FOD_STATE_HIDDEN) {
			strong.pendingShowAfterAttach = NO;
			[strong applyVisualState:strong.currentState];
		}
	});
}

- (BOOL)ensureWindow
{
	if (_window != nil) {
		return YES;
	}
	const char *sceneCls = "none";
	int score = -1;
	UIWindowScene *scene = [self _findActiveScene:&sceneCls score:&score];
	if (scene == nil && _attachRetries < 25) {
		_attachRetries++;
		[self scheduleRetryAttach:0.5];
		return NO;
	}
	CGRect bounds = (scene != nil) ? scene.coordinateSpace.bounds : UIScreen.mainScreen.bounds;
	if (bounds.size.width < 100.0 || bounds.size.height < 100.0) {
		if (_attachRetries < 25) {
			_attachRetries++;
			[self scheduleRetryAttach:0.5];
			return NO;
		}
		bounds = CGRectMake(0.0, 0.0, 405.33, 896.0);
	}

	if (scene != nil) {
		_window = [[RWFODOverlayWindow alloc] initWithWindowScene:scene];
	} else {
		_window = [[RWFODOverlayWindow alloc] initWithFrame:bounds];
	}
	_window.frame = bounds;
	_window.windowLevel = 1000005.0; /* above RedwoodDisplayAlign (1000002), fpsmeter (1000000), Settings, CoverSheet */
	_window.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
	_window.backgroundColor = [UIColor clearColor];
	_window.opaque = NO;
	_window.userInteractionEnabled = NO;
	_window.clipsToBounds = NO;
	_window.hidden = YES;

	RWFODRootViewController *vc = [[RWFODRootViewController alloc] init];
	vc.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
	vc.view.backgroundColor = [UIColor clearColor];
	vc.view.opaque = NO;
	vc.view.userInteractionEnabled = NO;
	_window.rootViewController = vc;

	CGFloat ptPerPx = bounds.size.width / RW_FOD_PANEL_W_PX;
	CGPoint centerPt = CGPointMake(
	    bounds.size.width * (RW_FOD_CX_PX / RW_FOD_PANEL_W_PX),
	    bounds.size.height * (RW_FOD_CY_PX / RW_FOD_PANEL_H_PX));
	CGFloat guideD = RW_FOD_GUIDE_D_PX * ptPerPx;
	CGFloat illumD = RW_FOD_ILLUM_D_PX * ptPerPx;

	/* Strictly behind _guideRing and _illumCircle: global-HBM dim compensation layer. */
	_dimView = [[UIView alloc] initWithFrame:vc.view.bounds];
	_dimView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
	_dimView.backgroundColor = [UIColor blackColor];
	_dimView.alpha = 0.0;
	_dimView.userInteractionEnabled = NO;
	_dimView.hidden = YES;
	[vc.view addSubview:_dimView];

	_guideRing = [[UIView alloc] initWithFrame:CGRectMake(0, 0, guideD, guideD)];
	_guideRing.center = centerPt;
	_guideRing.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.35];
	_guideRing.layer.cornerRadius = guideD * 0.5;
	_guideRing.layer.borderWidth = 1.5;
	_guideRing.layer.borderColor = [UIColor colorWithRed:0.65 green:0.92 blue:1.0 alpha:0.75].CGColor;
	_guideRing.userInteractionEnabled = NO;
	_guideRing.hidden = YES;

	UIImageSymbolConfiguration *symCfg = [UIImageSymbolConfiguration configurationWithPointSize:guideD * 0.50
	    weight:UIImageSymbolWeightLight];
	UIImage *sym = [UIImage systemImageNamed:@"touchid" withConfiguration:symCfg];
	_iconView = [[UIImageView alloc] initWithImage:sym];
	_iconView.tintColor = [UIColor colorWithRed:0.85 green:0.96 blue:1.0 alpha:0.80];
	_iconView.contentMode = UIViewContentModeScaleAspectFit;
	_iconView.frame = CGRectInset(_guideRing.bounds, guideD * 0.16, guideD * 0.16);
	[_guideRing addSubview:_iconView];
	[vc.view addSubview:_guideRing];

	_illumCircle = [[UIView alloc] initWithFrame:CGRectMake(0, 0, illumD, illumD)];
	_illumCircle.center = centerPt;
	_illumCircle.backgroundColor = [UIColor colorWithWhite:1.0 alpha:1.0];
	_illumCircle.opaque = YES;
	_illumCircle.layer.cornerRadius = illumD * 0.5;
	_illumCircle.userInteractionEnabled = NO;
	_illumCircle.hidden = YES;
	[vc.view addSubview:_illumCircle];

	rw_fod_log("[fod-hud] attached scene=%s score=%d bounds=%.2fx%.2f center=(%.2f,%.2f) guideD=%.2f illumD=%.2f lvl=%.0f\n",
	    sceneCls, score, bounds.size.width, bounds.size.height, centerPt.x, centerPt.y,
	    guideD, illumD, _window.windowLevel);
	return YES;
}

- (CGFloat)computeDimAlphaForDBV:(uint32_t *)outDbv
{
	int dbvVal = 0;
	size_t sz = sizeof(dbvVal);
	if (sysctlbyname("hw.nx789j_bl_dbv", &dbvVal, &sz, NULL, 0) != 0 || dbvVal <= 0) {
		dbvVal = (int)([UIScreen mainScreen].brightness * 3515.0 + 0.5);
	}
	if (dbvVal < 0) dbvVal = 0;
	if (dbvVal > 4064) dbvVal = 4064;
	if (outDbv != NULL) {
		*outDbv = (uint32_t)dbvVal;
	}
	if (dbvVal >= 4064) {
		return 0.0;
	}
	static const struct { double dbv; double lux; } kCurve[] = {
		{    0.0,   0.0 },
		{   50.0,   4.0 },
		{  500.0,   8.0 },
		{ 1200.0,  27.0 },
		{ 1710.0,  52.0 },
		{ 2200.0,  82.0 },
		{ 3515.0, 225.0 },
		{ 4064.0, 520.0 },
	};
	double curLux = 520.0;
	const size_t n = sizeof(kCurve) / sizeof(kCurve[0]);
	for (size_t i = 1; i < n; i++) {
		if ((double)dbvVal <= kCurve[i].dbv) {
			double t = ((double)dbvVal - kCurve[i - 1].dbv) / (kCurve[i].dbv - kCurve[i - 1].dbv);
			curLux = kCurve[i - 1].lux + t * (kCurve[i].lux - kCurve[i - 1].lux);
			break;
		}
	}
	double ratio = curLux / 520.0;
	if (ratio < 0.001) ratio = 0.001;
	if (ratio > 1.0) ratio = 1.0;
	double alpha = 1.0 - pow(ratio, 1.0 / 2.2);
	if (alpha < 0.0) alpha = 0.0;
	if (alpha > 0.92) alpha = 0.92;
	return (CGFloat)alpha;
}

- (void)applyVisualState:(uint32_t)state
{
	if (_screenBlanked) {
		state = RW_FOD_STATE_HIDDEN;
	}
	BOOL wasPressed = (_currentState == RW_FOD_STATE_PRESSED);
	BOOL changed = (state != _currentState);
	_currentState = state;

	if (state == RW_FOD_STATE_HIDDEN) {
		_pendingShowAfterAttach = NO;
		[self cancelWatchdog];
		if (_window != nil) {
			[CATransaction begin];
			[CATransaction setDisableActions:YES];
			_dimView.hidden = YES;
			_dimView.alpha = 0.0;
			_illumCircle.hidden = YES;
			_guideRing.hidden = YES;
			_window.hidden = YES;
			[CATransaction commit];
			if (wasPressed) {
				[CATransaction flush];
			}
		}
		if (changed) {
			rw_fod_log("[fod-hud] state=0 (hidden) blank=%d\n", _screenBlanked ? 1 : 0);
		}
		return;
	}

	if (![self ensureWindow]) {
		_pendingShowAfterAttach = YES;
		if (changed) {
			rw_fod_log("[fod-hud] state=%u deferred (no scene yet)\n", state);
		}
		return;
	}
	[CATransaction begin];
	[CATransaction setDisableActions:YES];
	if (state == RW_FOD_STATE_PRESSED) {
		uint32_t dbv = 0;
		CGFloat dimAlpha = [self computeDimAlphaForDBV:&dbv];
		_dimView.frame = _window.rootViewController.view.bounds;
		_dimView.alpha = dimAlpha;
		_dimView.hidden = (dimAlpha <= 0.01);
		_guideRing.hidden = YES;
		_illumCircle.hidden = NO;
		_window.hidden = NO;
		[CATransaction commit];
		[CATransaction flush];
		if (changed || _watchdog == nil) {
			[self armPressedWatchdog];
		}
		if (changed) {
			rw_fod_log("[fod-hud] state=2 (pressed white circle, dbv=%u dim=%.2f)\n", dbv, (double)dimAlpha);
		}
	} else {
		/* Ready */
		[self cancelWatchdog];
		_dimView.hidden = YES;
		_dimView.alpha = 0.0;
		_illumCircle.hidden = YES;
		_guideRing.hidden = NO;
		_window.hidden = NO;
		[CATransaction commit];
		if (wasPressed) {
			[CATransaction flush];
		}
		if (changed) {
			rw_fod_log("[fod-hud] state=1 (ready guide ring)\n");
		}
	}
}

- (void)syncFromNotify
{
	if (_hudToken == NOTIFY_TOKEN_INVALID) {
		return;
	}
	uint64_t val = 0;
	uint32_t st = RW_FOD_STATE_HIDDEN;
	if (notify_get_state(_hudToken, &val) == NOTIFY_STATUS_OK) {
		st = (uint32_t)(val & 0xffu);
		pid_t owner = (pid_t)(uint32_t)(val >> 32);
		if (st != RW_FOD_STATE_HIDDEN && owner > 1 && kill(owner, 0) != 0 && errno == ESRCH) {
			rw_fod_log("[fod-hud] owner pid=%d gone -> hide\n", (int)owner);
			st = RW_FOD_STATE_HIDDEN;
		}
		if (st > RW_FOD_STATE_PRESSED) {
			st = RW_FOD_STATE_READY;
		}
	}
	_rawState = st;
	[self setRefreshTimerActive:(st != RW_FOD_STATE_HIDDEN)];

	BOOL locked = NO, showing = NO, keypad = NO;
	[self queryLockScreenLocked:&locked showing:&showing keypad:&keypad];
	[self refreshLockTargetWithLocked:locked showing:showing keypad:keypad];

	uint32_t vis = (_screenBlanked || (locked && showing && keypad)) ? RW_FOD_STATE_HIDDEN : st;
	[self applyVisualState:vis];
}

- (void)start
{
	rw_fod_log("[fod-hud] start pid=%d\n", getpid());
	__weak RWFODHudManager *weakSelf = self;
	notify_register_dispatch(RW_FOD_HUD_NOTIFY, &_hudToken, dispatch_get_main_queue(), ^(int token) {
		(void)token;
		[weakSelf syncFromNotify];
	});
	notify_register_dispatch(RW_FOD_BLANK_NOTIFY, &_blankToken, dispatch_get_main_queue(), ^(int token) {
		uint64_t val = 0;
		if (notify_get_state(token, &val) == NOTIFY_STATUS_OK) {
			RWFODHudManager *strong = weakSelf;
			if (strong != nil) {
				strong.screenBlanked = (val != 0);
				[strong syncFromNotify];
			}
		}
	});
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2000ULL * NSEC_PER_MSEC)),
	    dispatch_get_main_queue(), ^{
		[weakSelf syncFromNotify];
	});
}

@end

__attribute__((constructor))
static void
rw_fod_hud_init(void)
{
	dispatch_async(dispatch_get_main_queue(), ^{
		[[RWFODHudManager shared] start];
	});
}
