/*
 * RedwoodRGBModule.m -- Native iOS 26.6.2 (23G90) Control Center module for NX789J
 * (RedMagic 10 Pro) chassis RGB LED (AW22127 @ i2c3/0x6a, nx789j_rgb.c).
 *
 * ZERO persistent timers, ZERO background wakeups.
 * Single tap: toggles Off <-> last active mode (default Gaming).
 * Long press: expands native Liquid Glass menu with 6 presets.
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
#import <sys/sysctl.h>
#import <sys/wait.h>
#import <unistd.h>

#include "rw_rgb_core.h"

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

static NSString *const kRWRGBPrefsPath = @"/var/mobile/Library/Preferences/com.redwood.ccrgb.plist";
static const char *const kRWRGBStateNotify = "com.redwood.ccrgb.stateChanged";
static const char *const kRWRGBCtlPaths[] = {
	"/var/jb/usr/libexec/rw-rgbctl",
	"/var/jb/usr/bin/rw-rgb",
};

static bool
rw_rgb_is_zh(void)
{
	NSString *lang = [[NSLocale preferredLanguages] firstObject];
	return lang != nil && [lang hasPrefix:@"zh"];
}

static UIImage *
rw_rgb_symbol(NSString *primary, NSString *fallback, CGFloat pointSize, UIImageSymbolWeight weight)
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

static rw_rgb_mode_t
rw_rgb_load_last_on_mode(void)
{
	NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:kRWRGBPrefsPath];
	if ([dict isKindOfClass:[NSDictionary class]]) {
		id val = dict[@"lastOnMode"];
		if ([val isKindOfClass:[NSNumber class]]) {
			rw_rgb_mode_t m = (rw_rgb_mode_t)[val intValue];
			if (rw_rgb_is_valid_on_mode(m)) {
				return m;
			}
		}
	}
	return RW_RGB_MODE_GAMING;
}

static void
rw_rgb_save_last_on_mode(rw_rgb_mode_t mode)
{
	if (!rw_rgb_is_valid_on_mode(mode)) {
		return;
	}
	NSMutableDictionary *dict = [NSMutableDictionary dictionaryWithContentsOfFile:kRWRGBPrefsPath];
	if (![dict isKindOfClass:[NSMutableDictionary class]]) {
		dict = [NSMutableDictionary dictionary];
	}
	dict[@"lastOnMode"] = @((int)mode);
	[dict writeToFile:kRWRGBPrefsPath atomically:YES];
}

static bool
rw_rgb_read_telemetry(rw_rgb_telemetry_t *out)
{
	char raw[320];
	size_t len = sizeof(raw) - 1;

	if (out == NULL) {
		return false;
	}
	if (sysctlbyname("hw.nx789j_rgb_stats", raw, &len, NULL, 0) != 0) {
		memset(out, 0, sizeof(*out));
		return false;
	}
	raw[len < sizeof(raw) ? len : sizeof(raw) - 1] = '\0';
	return rw_rgb_parse_stats(raw, out);
}

static int
rw_rgb_spawn_helper(rw_rgb_mode_t mode)
{
	const char *cli = rw_rgb_mode_cli_name(mode);
	const char *helper = NULL;
	pid_t pid = -1;
	int status = 0;

	if (cli == NULL) {
		return EINVAL;
	}
	for (size_t i = 0; i < sizeof(kRWRGBCtlPaths) / sizeof(kRWRGBCtlPaths[0]); i++) {
		if (access(kRWRGBCtlPaths[i], X_OK) == 0) {
			helper = kRWRGBCtlPaths[i];
			break;
		}
	}
	if (helper == NULL) {
		return ENOENT;
	}
	char *const argv_exec[] = { (char *)helper, (char *)cli, NULL };
	char *const envp_exec[] = { NULL };
	int rc = posix_spawn(&pid, helper, NULL, NULL, argv_exec, envp_exec);
	if (rc != 0) {
		return rc;
	}
	while (waitpid(pid, &status, 0) < 0) {
		if (errno != EINTR) {
			return errno;
		}
	}
	return (WIFEXITED(status) && WEXITSTATUS(status) == 0) ? 0 : EIO;
}

static int
rw_rgb_apply_mode_blocking(rw_rgb_mode_t mode)
{
	int m = (int)mode;
	if (sysctlbyname("hw.nx789j_rgb_mode", NULL, NULL, &m, sizeof(m)) == 0) {
		return 0;
	}
	int err = errno != 0 ? errno : EIO;
	if (err == EPERM || err == EACCES) {
		return rw_rgb_spawn_helper(mode);
	}
	return err;
}

@interface RWRGBModuleViewController : CCUIMenuModuleViewController {
	dispatch_queue_t _ioQueue;
	rw_rgb_telemetry_t _telemetry;
	rw_rgb_mode_t _lastOnMode;
	rw_rgb_mode_t _lastMenuMode;
	BOOL _menuBuilt;
	BOOL _menuZh;
	int _stateNotifyToken;
	uint64_t _requestSeq;
}
@end

@implementation RWRGBModuleViewController

- (void)_rwCommonInit
{
	if (_ioQueue != NULL) {
		return;
	}
	_ioQueue = dispatch_queue_create("com.redwood.ccrgb.io", DISPATCH_QUEUE_SERIAL);
	memset(&_telemetry, 0, sizeof(_telemetry));
	_lastOnMode = rw_rgb_load_last_on_mode();
	_lastMenuMode = RW_RGB_MODE_OFF;
	_menuBuilt = NO;
	_menuZh = NO;
	_stateNotifyToken = -1;
	_requestSeq = 0;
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
	if (_stateNotifyToken >= 0) {
		notify_cancel(_stateNotifyToken);
		_stateNotifyToken = -1;
	}
}

- (BOOL)_canShowWhileLocked { return YES; }
- (BOOL)shouldBeginTransitionToExpandedContentModule { return YES; }
- (BOOL)shouldExpandModuleOnTouch:(UITouch *)touch { (void)touch; return NO; }

- (double)preferredExpandedContentHeight
{
	return 380.0;
}

- (void)viewDidLoad
{
	[super viewDidLoad];
	BOOL zh = rw_rgb_is_zh();
	self.title = zh ? @"氛围灯效" : @"RGB Lighting";
	self.valueText = zh ? @"关闭" : @"Off";
	self.selectedValueText = zh ? @"电竞流光" : @"Gaming";
	self.subtitle = zh ? @"AW22127 三区独立灯效" : @"AW22127 3-Zone Chassis RGB";
	self.glyphImage = rw_rgb_symbol(@"sparkles", @"lightbulb", 24.0, UIImageSymbolWeightMedium);
	self.selectedGlyphImage = rw_rgb_symbol(@"sparkles", @"lightbulb.fill", 24.0, UIImageSymbolWeightMedium);
	self.selectedGlyphColor = [UIColor systemPinkColor];
	self.useTrailingCheckmarkLayout = YES;
	self.indentation = 0;
	self.minimumMenuItems = 6;
	self.visibleMenuItems = 6.0;

	[self _rebuildMenuItems];
	[self _registerNotify];
	[self _refreshAsyncWithDelayMs:0];
}

- (void)viewWillAppear:(BOOL)animated
{
	[super viewWillAppear:animated];
	[self _refreshAsyncWithDelayMs:0];
}

- (void)controlCenterWillPresent
{
	[self _refreshAsyncWithDelayMs:0];
}

- (UIImage *)leadingImageForMenuItem:(CCUIMenuModuleItem *)item
{
	return item.image;
}

- (void)buttonTapped:(id)sender forEvent:(UIEvent *)event
{
	(void)sender;
	(void)event;
	rw_rgb_mode_t cur = (rw_rgb_mode_t)_telemetry.mode;
	rw_rgb_mode_t next = (cur == RW_RGB_MODE_OFF) ? _lastOnMode : RW_RGB_MODE_OFF;
	[self _selectMode:next postStatusBanner:YES];
}

- (void)_registerNotify
{
	if (_stateNotifyToken >= 0) {
		return;
	}
	__weak typeof(self) weakSelf = self;
	int tok = -1;
	if (notify_register_dispatch(kRWRGBStateNotify, &tok, dispatch_get_main_queue(), ^(int token) {
		(void)token;
		__strong typeof(self) strongSelf = weakSelf;
		if (strongSelf && strongSelf.viewIfLoaded.window != nil) {
			[strongSelf _refreshAsyncWithDelayMs:0];
		}
	}) == NOTIFY_STATUS_OK) {
		_stateNotifyToken = tok;
	}
}

- (void)_refreshAsyncWithDelayMs:(int64_t)delayMs
{
	__weak typeof(self) weakSelf = self;
	dispatch_block_t work = ^{
		rw_rgb_telemetry_t snap;
		bool ok = rw_rgb_read_telemetry(&snap);
		dispatch_async(dispatch_get_main_queue(), ^{
			__strong typeof(self) strongSelf = weakSelf;
			if (strongSelf && ok) {
				[strongSelf _applySnapshot:&snap];
			}
		});
	};
	if (delayMs > 0) {
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delayMs * NSEC_PER_MSEC), _ioQueue, work);
	} else {
		dispatch_async(_ioQueue, work);
	}
}

- (UIColor *)_accentForMode:(rw_rgb_mode_t)mode
{
	switch (mode) {
	case RW_RGB_MODE_GAMING:  return [UIColor systemRedColor];
	case RW_RGB_MODE_RAINBOW: return [UIColor systemPurpleColor];
	case RW_RGB_MODE_CYBER:   return [UIColor systemCyanColor];
	case RW_RGB_MODE_BREATHE: return [UIColor systemOrangeColor];
	case RW_RGB_MODE_SOLID:   return [UIColor systemPinkColor];
	case RW_RGB_MODE_OFF:
	default:                  return [UIColor systemPinkColor];
	}
}

- (void)_selectMode:(rw_rgb_mode_t)mode postStatusBanner:(BOOL)postBanner
{
	BOOL zh = rw_rgb_is_zh();
	if (rw_rgb_is_valid_on_mode(mode)) {
		_lastOnMode = mode;
		rw_rgb_save_last_on_mode(mode);
	}

	rw_rgb_telemetry_t opt = _telemetry;
	opt.valid = true;
	opt.ready = true;
	opt.mode = (int)mode;
	opt.active = (mode != RW_RGB_MODE_OFF);
	[self _applySnapshot:&opt];

	if (postBanner && self.contentModuleContext != nil) {
		NSString *label = [NSString stringWithUTF8String:rw_rgb_mode_label(mode, zh)];
		NSString *msg = zh
		    ? [NSString stringWithFormat:@"氛围灯效：%@", label]
		    : [NSString stringWithFormat:@"RGB Lighting: %@", label];
		CCUIStatusUpdate *u = [CCUIStatusUpdate statusUpdateWithMessage:msg type:0];
		if (u != nil) {
			[self.contentModuleContext enqueueStatusUpdate:u];
		}
	}

	uint64_t seq = ++_requestSeq;
	__weak typeof(self) weakSelf = self;
	dispatch_async(_ioQueue, ^{
		int err = rw_rgb_apply_mode_blocking(mode);
		if (err == 0) {
			notify_post(kRWRGBStateNotify);
		}
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_MSEC), _ioQueue, ^{
			rw_rgb_telemetry_t snap;
			bool ok = rw_rgb_read_telemetry(&snap);
			dispatch_async(dispatch_get_main_queue(), ^{
				__strong typeof(self) strongSelf = weakSelf;
				if (!strongSelf || strongSelf->_requestSeq != seq) {
					return;
				}
				if (ok) {
					[strongSelf _applySnapshot:&snap];
				}
			});
		});
	});
}

- (void)_applySnapshot:(const rw_rgb_telemetry_t *)snap
{
	if (snap == NULL) {
		return;
	}
	_telemetry = *snap;
	BOOL zh = rw_rgb_is_zh();
	rw_rgb_mode_t mode = (rw_rgb_mode_t)_telemetry.mode;
	BOOL on = (mode != RW_RGB_MODE_OFF) && !_telemetry.broken;
	NSString *label = [NSString stringWithUTF8String:rw_rgb_mode_label(mode, zh)];

	self.selectedGlyphColor = [self _accentForMode:mode];
	if (on) {
		self.selectedValueText = label;
	} else {
		self.valueText = label;
	}
	self.selected = on;
	if (_telemetry.broken) {
		self.subtitle = zh ? @"硬件异常（已安全复位）" : @"Hardware Fault (Reset)";
	} else if (_telemetry.dark_pause && on) {
		self.subtitle = zh ? @"熄屏自动休眠 · 亮屏恢复" : @"Paused while screen off";
	} else {
		self.subtitle = zh
		    ? [NSString stringWithFormat:@"AW22127 · 亮度 %d/255 · 错误 %u", _telemetry.bright, _telemetry.errs]
		    : [NSString stringWithFormat:@"AW22127 · Bright %d/255 · Err %u", _telemetry.bright, _telemetry.errs];
	}

	if (!_menuBuilt || _lastMenuMode != mode || _menuZh != zh) {
		self.title = zh ? @"氛围灯效" : @"RGB Lighting";
		[self _rebuildMenuItems];
	}
}

- (CCUIMenuModuleItem *)_itemForMode:(rw_rgb_mode_t)mode
                               ident:(NSString *)ident
                               title:(NSString *)title
                            subtitle:(NSString *)subtitle
                              symbol:(NSString *)symbol
                            selected:(BOOL)selected
{
	__weak typeof(self) weakSelf = self;
	UIImage *img = rw_rgb_symbol(symbol, @"circle.fill", 18.0, UIImageSymbolWeightMedium);
	CCUIMenuModuleItem *item = [[CCUIMenuModuleItem alloc]
	    initWithTitle:title
	       identifier:ident
	            image:img
	          handler:^BOOL {
		          __strong typeof(self) strongSelf = weakSelf;
		          if (strongSelf != nil) {
			          [strongSelf _selectMode:mode postStatusBanner:NO];
		          }
		          return NO;
	          }];
	item.subtitle = subtitle;
	item.selected = selected;
	return item;
}

- (void)_rebuildMenuItems
{
	BOOL zh = rw_rgb_is_zh();
	rw_rgb_mode_t cur = (rw_rgb_mode_t)_telemetry.mode;
	_menuBuilt = YES;
	_menuZh = zh;
	_lastMenuMode = cur;

	NSArray<CCUIMenuModuleItem *> *items = @[
		[self _itemForMode:RW_RGB_MODE_OFF ident:@"off"
		             title:zh ? @"关闭" : @"Off"
		          subtitle:zh ? @"芯片进入低功耗待机" : @"Low-power standby"
		            symbol:@"power" selected:(cur == RW_RGB_MODE_OFF)],
		[self _itemForMode:RW_RGB_MODE_GAMING ident:@"gaming"
		             title:zh ? @"电竞流光" : @"Gaming"
		          subtitle:zh ? @"风扇四色 · Logo 呼吸 · 肩键红蓝" : @"4-color fan · Red logo · R/B triggers"
		            symbol:@"gamecontroller.fill" selected:(cur == RW_RGB_MODE_GAMING)],
		[self _itemForMode:RW_RGB_MODE_RAINBOW ident:@"rainbow"
		             title:zh ? @"幻彩彩虹" : @"Rainbow"
		          subtitle:zh ? @"三区四色轮转（MCU 自治）" : @"3-zone rotating spectrum"
		            symbol:@"rainbow" selected:(cur == RW_RGB_MODE_RAINBOW)],
		[self _itemForMode:RW_RGB_MODE_CYBER ident:@"cyber"
		             title:zh ? @"赛博霓虹" : @"Cyber"
		          subtitle:zh ? @"青粉双色呼吸律动" : @"Cyan & magenta breathing"
		            symbol:@"waveform.path.ecg" selected:(cur == RW_RGB_MODE_CYBER)],
		[self _itemForMode:RW_RGB_MODE_BREATHE ident:@"breathe"
		             title:zh ? @"红魔呼吸" : @"Breathe"
		          subtitle:zh ? @"三区同步渐变呼吸" : @"Synchronized breathing glow"
		            symbol:@"aqi.medium" selected:(cur == RW_RGB_MODE_BREATHE)],
		[self _itemForMode:RW_RGB_MODE_SOLID ident:@"solid"
		             title:zh ? @"常亮光效" : @"Solid"
		          subtitle:zh ? @"三区恒定纯色照明" : @"Steady single-color glow"
		            symbol:@"sun.max.fill" selected:(cur == RW_RGB_MODE_SOLID)],
	];
	[self setMenuItems:items];
}

@end

@interface RWRGBControlCenterModule : NSObject <CCUIContentModule> {
	CCUIContentModuleContext *_context;
}
@end

@implementation RWRGBControlCenterModule

- (void)setContentModuleContext:(CCUIContentModuleContext *)context
{
	_context = context;
}

- (unsigned long long)supportedGridSizeClasses
{
	return 0x15ULL; /* 1x1 | 2x1 | 2x2 */
}

- (BOOL)expandsGridSizeClassesForAccessibility
{
	return YES;
}

- (NSString *)moduleDescription
{
	return rw_rgb_is_zh() ? @"控制红魔三区 RGB 氛围灯" : @"Controls RedMagic 3-zone RGB LEDs";
}

- (UIViewController<CCUIContentModuleContentViewController> *)contentViewControllerForContext:(CCUIContentModuleContext *)context
{
	CCUIContentModuleContext *ctx = context ?: _context;
	return [[RWRGBModuleViewController alloc] initWithContentModuleContext:ctx];
}

- (UIViewController<CCUIContentModuleContentViewController> *)contentViewController
{
	return [self contentViewControllerForContext:_context];
}

@end
