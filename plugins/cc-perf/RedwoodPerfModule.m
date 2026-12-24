/*
 * RedwoodPerfModule.m -- Native iOS 26.6.2 (23G90) Control Center Performance Mode module
 * for NX789J (SM8750 Oryon CPU DVFS + Adreno 830 GPU floor + optional fan boost).
 *
 * - Single tap: toggles Balanced (2.4 GHz) <-> last selected high-perf mode (default Gaming 4.1 GHz).
 * - Long press: expands native iOS 26 Liquid Glass menu with 4 modes:
 *     1. Balanced (2.4 GHz, GPU auto)
 *     2. Performance (3.07/3.53 GHz, GPU auto)
 *     3. Gaming (3.53/4.09 GHz, Prime bias=2, GPU >= 607 MHz)
 *     4. Turbo (3.53/4.09 GHz, Prime bias=2, GPU >= 734 MHz + Smart Auto Fan)
 * - Zero idle timer / zero dark-screen wakeups: 1 Hz telemetry poll runs ONLY while expanded.
 */
#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <dispatch/dispatch.h>
#import <errno.h>
#import <notify.h>
#import <spawn.h>
#import <stdbool.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <sys/sysctl.h>
#import <sys/wait.h>
#import <unistd.h>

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

typedef enum {
	RW_PERF_BALANCED = 0,
	RW_PERF_PERF     = 1,
	RW_PERF_GAMING   = 2,
	RW_PERF_TURBO    = 3,
} rw_perf_mode_t;

typedef struct {
	bool valid;
	int profile;
	int prime_bias;
	int gpu_cur_mhz;
	int gpu_min_mhz;
	int gpu_max_mhz;
	int soc_dc;
	int batt_dc;
	rw_perf_mode_t mode;
} rw_perf_telem_t;

static NSString *const kRWPerfPrefsPath = @"/var/mobile/Library/Preferences/com.redwood.ccperf.plist";
static const char *const kRWPerfNotify = "com.redwood.ccperf.stateChanged";
static const char *const kRWPerfCtlPath = "/var/jb/usr/libexec/rw-perfctl";

static bool
rw_perf_is_zh(void)
{
	NSString *lang = [[NSLocale preferredLanguages] firstObject];
	return lang != nil && [lang hasPrefix:@"zh"];
}

static UIImage *
rw_perf_symbol(NSString *primary, NSString *fallback, CGFloat pt, UIImageSymbolWeight w)
{
	UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:pt weight:w];
	UIImage *img = [UIImage systemImageNamed:primary withConfiguration:cfg];
	if (img == nil && fallback != nil) {
		img = [UIImage systemImageNamed:fallback withConfiguration:cfg];
	}
	if (img != nil) {
		img = [img imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
	}
	return img;
}

static bool
rw_perf_parse_kv_int(const char *s, const char *key, int *out)
{
	size_t klen = strlen(key);
	const char *p = s;
	while ((p = strstr(p, key)) != NULL) {
		if ((p == s || p[-1] == ' ' || p[-1] == '\t') && p[klen] == '=') {
			char *endp = NULL;
			long v = strtol(p + klen + 1, &endp, 10);
			if (endp != p + klen + 1) {
				*out = (int)v;
				return true;
			}
		}
		p += klen;
	}
	return false;
}

static rw_perf_mode_t
rw_perf_load_last_boost_mode(void)
{
	NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:kRWPerfPrefsPath];
	if ([dict isKindOfClass:[NSDictionary class]]) {
		id v = dict[@"lastBoostMode"];
		if ([v isKindOfClass:[NSNumber class]]) {
			int m = [v intValue];
			if (m >= RW_PERF_PERF && m <= RW_PERF_TURBO) {
				return (rw_perf_mode_t)m;
			}
		}
	}
	return RW_PERF_GAMING;
}

static void
rw_perf_save_last_boost_mode(rw_perf_mode_t mode)
{
	if (mode < RW_PERF_PERF || mode > RW_PERF_TURBO) return;
	NSMutableDictionary *dict = [NSMutableDictionary dictionaryWithContentsOfFile:kRWPerfPrefsPath];
	if (![dict isKindOfClass:[NSMutableDictionary class]]) {
		dict = [NSMutableDictionary dictionary];
	}
	dict[@"lastBoostMode"] = @((int)mode);
	[dict writeToFile:kRWPerfPrefsPath atomically:YES];
}

static bool
rw_perf_read_telemetry(rw_perf_telem_t *out)
{
	if (out == NULL) return false;
	memset(out, 0, sizeof(*out));
	out->soc_dc = -9999;
	out->batt_dc = -9999;

	int prof = 0, pb = 1, gmin = 0;
	size_t ilen = sizeof(int);
	if (sysctlbyname("hw.nx789j_cpu_profile", &prof, &ilen, NULL, 0) != 0) {
		return false;
	}
	ilen = sizeof(int);
	(void)sysctlbyname("hw.nx789j_prime_bias", &pb, &ilen, NULL, 0);
	ilen = sizeof(int);
	(void)sysctlbyname("hw.nx789j_gpu_min_mhz", &gmin, &ilen, NULL, 0);

	char gbuf[512] = {0};
	size_t glen = sizeof(gbuf) - 1;
	if (sysctlbyname("hw.nx789j_gpu_stats", gbuf, &glen, NULL, 0) == 0) {
		gbuf[glen < sizeof(gbuf) ? glen : sizeof(gbuf) - 1] = '\0';
		(void)rw_perf_parse_kv_int(gbuf, "cur_mhz", &out->gpu_cur_mhz);
		(void)rw_perf_parse_kv_int(gbuf, "max_mhz", &out->gpu_max_mhz);
	}
	char fbuf[512] = {0};
	size_t flen = sizeof(fbuf) - 1;
	if (sysctlbyname("hw.nx789j_fan_stats", fbuf, &flen, NULL, 0) == 0) {
		fbuf[flen < sizeof(fbuf) ? flen : sizeof(fbuf) - 1] = '\0';
		(void)rw_perf_parse_kv_int(fbuf, "soc_dc", &out->soc_dc);
		(void)rw_perf_parse_kv_int(fbuf, "batt_dc", &out->batt_dc);
	}

	out->valid = true;
	out->profile = prof;
	out->prime_bias = pb;
	out->gpu_min_mhz = gmin;
	if (prof <= 0) {
		out->mode = RW_PERF_BALANCED;
	} else if (prof == 1) {
		out->mode = RW_PERF_PERF;
	} else {
		out->mode = (gmin >= 700) ? RW_PERF_TURBO : RW_PERF_GAMING;
	}
	return true;
}

static int
rw_perf_spawn_helper(rw_perf_mode_t mode)
{
	const char *arg = "balanced";
	if (mode == RW_PERF_PERF) arg = "perf";
	else if (mode == RW_PERF_GAMING) arg = "gaming";
	else if (mode == RW_PERF_TURBO) arg = "turbo";

	if (access(kRWPerfCtlPath, X_OK) != 0) {
		return ENOENT;
	}
	char *argv[] = { (char *)kRWPerfCtlPath, (char *)arg, NULL };
	char *envp[] = { (char *)"PATH=/usr/bin:/bin", NULL };
	pid_t pid = 0;
	int rc = posix_spawn(&pid, kRWPerfCtlPath, NULL, NULL, argv, envp);
	if (rc != 0) return rc;

	int status = 0;
	while (waitpid(pid, &status, 0) < 0) {
		if (errno != EINTR) return errno ? errno : EIO;
	}
	if (WIFEXITED(status) && WEXITSTATUS(status) == 0) {
		return 0;
	}
	return EIO;
}

@interface RWPerfModuleViewController : CCUIMenuModuleViewController {
	dispatch_queue_t _workQueue;
	dispatch_source_t _expandedPollTimer;
	rw_perf_telem_t _telem;
	rw_perf_mode_t _lastMenuMode;
	BOOL _menuBuilt;
	BOOL _menuZh;
	BOOL _expandedActive;
	int _notifyToken;
	uint64_t _reqSeq;
}
@end

@implementation RWPerfModuleViewController

- (void)_rwCommonInit
{
	_workQueue = dispatch_queue_create("com.redwood.ccperf.work", DISPATCH_QUEUE_SERIAL);
	_expandedPollTimer = nil;
	memset(&_telem, 0, sizeof(_telem));
	_lastMenuMode = RW_PERF_BALANCED;
	_menuBuilt = NO;
	_menuZh = NO;
	_expandedActive = NO;
	_notifyToken = -1;
	_reqSeq = 0;
}

- (instancetype)initWithNibName:(NSString *)nibNameOrNil bundle:(NSBundle *)nibBundleOrNil
{
	self = [super initWithNibName:nibNameOrNil bundle:nibBundleOrNil];
	if (self) [self _rwCommonInit];
	return self;
}

- (instancetype)initWithContentModuleContext:(CCUIContentModuleContext *)context
{
	self = [super initWithContentModuleContext:context];
	if (self) [self _rwCommonInit];
	return self;
}

- (void)dealloc
{
	[self _stopExpandedPollTimer];
	if (_notifyToken >= 0) {
		notify_cancel(_notifyToken);
		_notifyToken = -1;
	}
}

- (BOOL)_canShowWhileLocked { return YES; }
- (BOOL)shouldBeginTransitionToExpandedContentModule { return YES; }
- (BOOL)shouldExpandModuleOnTouch:(UITouch *)touch { (void)touch; return NO; }

- (void)viewDidLoad
{
	[super viewDidLoad];
	BOOL zh = rw_perf_is_zh();
	self.title = zh ? @"性能模式" : @"Performance";
	self.valueText = zh ? @"均衡 2.4G" : @"Balanced";
	self.selectedValueText = zh ? @"游戏 4.1G" : @"Gaming";
	self.subtitle = zh ? @"正在读取 CPU/GPU 状态…" : @"Reading CPU/GPU telemetry…";

	self.glyphImage = rw_perf_symbol(@"gauge.with.dots.needle.33percent", @"speedometer", 24.0, UIImageSymbolWeightMedium);
	self.selectedGlyphImage = rw_perf_symbol(@"gauge.with.dots.needle.67percent", @"flame.fill", 24.0, UIImageSymbolWeightMedium);
	self.selectedGlyphColor = [UIColor systemOrangeColor];

	self.useTrailingCheckmarkLayout = YES;
	self.indentation = 0;
	self.minimumMenuItems = 4;
	self.visibleMenuItems = 4.0;

	[self _rebuildMenuItems];
	[self _registerNotifyIfNeeded];
	[self _refreshAsync];
}

- (void)viewWillAppear:(BOOL)animated { [super viewWillAppear:animated]; [self _refreshAsync]; }
- (void)viewWillDisappear:(BOOL)animated { [super viewWillDisappear:animated]; [self _stopExpandedPollTimer]; }
- (void)controlCenterWillPresent { [self _refreshAsync]; }
- (void)controlCenterDidDismiss { _expandedActive = NO; [self _stopExpandedPollTimer]; }
- (void)displayWillTurnOff { _expandedActive = NO; [self _stopExpandedPollTimer]; }

- (void)willTransitionToExpandedContentMode:(BOOL)expanded
{
	[super willTransitionToExpandedContentMode:expanded];
	_expandedActive = expanded;
	if (expanded) {
		[self _refreshAsync];
		[self _startExpandedPollTimer];
	} else {
		[self _stopExpandedPollTimer];
	}
}

- (UIImage *)leadingImageForMenuItem:(CCUIMenuModuleItem *)item { return item.image; }

- (void)_registerNotifyIfNeeded
{
	if (_notifyToken >= 0) return;
	__weak typeof(self) weakSelf = self;
	int tok = -1;
	if (notify_register_dispatch(kRWPerfNotify, &tok, dispatch_get_main_queue(), ^(int t) {
		(void)t;
		[weakSelf _refreshAsync];
	}) == NOTIFY_STATUS_OK) {
		_notifyToken = tok;
	}
}

- (void)_startExpandedPollTimer
{
	if (_expandedPollTimer != nil) return;
	dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _workQueue);
	if (timer == nil) return;
	dispatch_source_set_timer(timer,
	    dispatch_time(DISPATCH_TIME_NOW, 1LL * NSEC_PER_SEC),
	    1LL * NSEC_PER_SEC,
	    200LL * NSEC_PER_MSEC);
	__weak typeof(self) weakSelf = self;
	dispatch_source_set_event_handler(timer, ^{
		rw_perf_telem_t t;
		if (!rw_perf_read_telemetry(&t)) return;
		dispatch_async(dispatch_get_main_queue(), ^{
			__strong typeof(weakSelf) s = weakSelf;
			if (s && s->_expandedActive) {
				[s _applyTelemetry:t];
			}
		});
	});
	_expandedPollTimer = timer;
	dispatch_resume(timer);
}

- (void)_stopExpandedPollTimer
{
	if (_expandedPollTimer != nil) {
		dispatch_source_cancel(_expandedPollTimer);
		_expandedPollTimer = nil;
	}
}

- (void)_refreshAsync
{
	__weak typeof(self) weakSelf = self;
	dispatch_async(_workQueue, ^{
		rw_perf_telem_t t;
		if (!rw_perf_read_telemetry(&t)) return;
		dispatch_async(dispatch_get_main_queue(), ^{
			[weakSelf _applyTelemetry:t];
		});
	});
}

- (NSString *)_bannerForMode:(rw_perf_mode_t)mode zh:(BOOL)zh
{
	switch (mode) {
	case RW_PERF_BALANCED: return zh ? @"性能模式：均衡 2.4G" : @"Perf: Balanced 2.4G";
	case RW_PERF_PERF:     return zh ? @"性能模式：性能 3.5G" : @"Perf: High 3.5G";
	case RW_PERF_GAMING:   return zh ? @"性能模式：游戏 4.1G" : @"Perf: Gaming 4.1G";
	case RW_PERF_TURBO:    return zh ? @"性能模式：狂暴满血" : @"Perf: Turbo Max";
	}
	return zh ? @"性能模式" : @"Performance";
}

- (void)_selectMode:(rw_perf_mode_t)mode showBanner:(BOOL)showBanner
{
	uint64_t seq = ++_reqSeq;
	BOOL zh = rw_perf_is_zh();
	if (mode >= RW_PERF_PERF) {
		rw_perf_save_last_boost_mode(mode);
	}
	__weak typeof(self) weakSelf = self;
	dispatch_async(_workQueue, ^{
		int rc = rw_perf_spawn_helper(mode);
		rw_perf_telem_t t;
		bool ok = rw_perf_read_telemetry(&t);
		if (rc == 0) {
			notify_post(kRWPerfNotify);
		}
		dispatch_async(dispatch_get_main_queue(), ^{
			__strong typeof(weakSelf) s = weakSelf;
			if (!s) return;
			if (ok) [s _applyTelemetry:t];
			if (showBanner && seq == s->_reqSeq && s.contentModuleContext != nil) {
				NSString *msg = (rc == 0)
				    ? [s _bannerForMode:mode zh:zh]
				    : (zh ? @"性能模式切换失败" : @"Performance switch failed");
				CCUIStatusUpdate *u = [CCUIStatusUpdate statusUpdateWithMessage:msg type:0];
				if (u != nil) [s.contentModuleContext enqueueStatusUpdate:u];
			}
		});
	});
}

- (void)buttonTapped:(id)sender forEvent:(UIEvent *)event
{
	(void)sender;
	(void)event;
	rw_perf_mode_t next = (_telem.valid && _telem.mode != RW_PERF_BALANCED)
	    ? RW_PERF_BALANCED
	    : rw_perf_load_last_boost_mode();
	[self _selectMode:next showBanner:YES];
}

- (void)_applyTelemetry:(rw_perf_telem_t)t
{
	_telem = t;
	BOOL zh = rw_perf_is_zh();
	self.title = zh ? @"性能模式" : @"Performance";
	self.selected = (t.mode != RW_PERF_BALANCED);

	switch (t.mode) {
	case RW_PERF_BALANCED:
		self.valueText = zh ? @"均衡 2.4G" : @"Balanced";
		self.selectedGlyphColor = [UIColor systemBlueColor];
		self.selectedGlyphImage = rw_perf_symbol(@"gauge.with.dots.needle.33percent", @"speedometer", 24.0, UIImageSymbolWeightMedium);
		break;
	case RW_PERF_PERF:
		self.selectedValueText = zh ? @"性能 3.5G" : @"High 3.5G";
		self.selectedGlyphColor = [UIColor systemBlueColor];
		self.selectedGlyphImage = rw_perf_symbol(@"gauge.with.dots.needle.67percent", @"speedometer", 24.0, UIImageSymbolWeightMedium);
		break;
	case RW_PERF_GAMING:
		self.selectedValueText = zh ? @"游戏 4.1G" : @"Gaming 4.1G";
		self.selectedGlyphColor = [UIColor systemOrangeColor];
		self.selectedGlyphImage = rw_perf_symbol(@"gauge.with.dots.needle.100percent", @"bolt.fill", 24.0, UIImageSymbolWeightMedium);
		break;
	case RW_PERF_TURBO:
		self.selectedValueText = zh ? @"狂暴满血" : @"Turbo Max";
		self.selectedGlyphColor = [UIColor systemRedColor];
		self.selectedGlyphImage = rw_perf_symbol(@"flame.fill", @"bolt.fill", 24.0, UIImageSymbolWeightMedium);
		break;
	}

	NSString *cpuStr = (t.profile == 0) ? @"2.4G" : (t.profile == 1 ? @"3.5G" : @"4.1G");
	NSMutableString *sub = [NSMutableString stringWithFormat:@"CPU %@ · GPU %dMHz", cpuStr, t.gpu_cur_mhz];
	if (t.gpu_min_mhz > 0) {
		[sub appendFormat:@"(≥%d)", t.gpu_min_mhz];
	}
	if (t.soc_dc > -2000 && t.batt_dc > -2000) {
		[sub appendFormat:@" · %.1f°C/%.1f°C", t.soc_dc / 10.0, t.batt_dc / 10.0];
	}
	self.subtitle = sub;

	if (!_menuBuilt || _lastMenuMode != t.mode || _menuZh != zh) {
		[self _rebuildMenuItems];
	}
}

- (CCUIMenuModuleItem *)_makeItemWithId:(NSString *)ident
                                  title:(NSString *)title
                               subtitle:(NSString *)subtitle
                             symbolName:(NSString *)sym
                               fallback:(NSString *)fb
                               selected:(BOOL)sel
                                   mode:(rw_perf_mode_t)mode
{
	__weak typeof(self) weakSelf = self;
	UIImage *img = rw_perf_symbol(sym, fb, 18.0, UIImageSymbolWeightMedium);
	CCUIMenuModuleItem *item = [[CCUIMenuModuleItem alloc] initWithTitle:title
	                                                          identifier:ident
	                                                               image:img
	                                                             handler:^BOOL {
		                                                             [weakSelf _selectMode:mode showBanner:YES];
		                                                             return YES;
	                                                             }];
	item.subtitle = subtitle;
	item.selected = sel;
	return item;
}

- (void)_rebuildMenuItems
{
	BOOL zh = rw_perf_is_zh();
	rw_perf_mode_t cur = _telem.valid ? _telem.mode : RW_PERF_BALANCED;

	CCUIMenuModuleItem *bal = [self _makeItemWithId:@"rw.perf.balanced"
	                                          title:zh ? @"均衡省电" : @"Balanced"
	                                       subtitle:zh ? @"CPU 最高 2.4 GHz · GPU 自动调频" : @"CPU 2.4 GHz · GPU auto"
	                                     symbolName:@"leaf.fill"
	                                       fallback:@"speedometer"
	                                       selected:(cur == RW_PERF_BALANCED)
	                                           mode:RW_PERF_BALANCED];

	CCUIMenuModuleItem *perf = [self _makeItemWithId:@"rw.perf.perf"
	                                           title:zh ? @"性能模式" : @"Performance"
	                                        subtitle:zh ? @"CPU 3.07 / 3.53 GHz · GPU 自动调频" : @"CPU 3.07/3.53 GHz · GPU auto"
	                                      symbolName:@"gauge.with.dots.needle.67percent"
	                                        fallback:@"speedometer"
	                                        selected:(cur == RW_PERF_PERF)
	                                            mode:RW_PERF_PERF];

	CCUIMenuModuleItem *game = [self _makeItemWithId:@"rw.perf.gaming"
	                                           title:zh ? @"游戏模式" : @"Gaming"
	                                        subtitle:zh ? @"CPU 3.53 / 4.09 GHz · 超大核偏向 · GPU ≥ 607MHz" : @"CPU 4.09 GHz · Prime bias · GPU >= 607MHz"
	                                      symbolName:@"bolt.fill"
	                                        fallback:@"flame"
	                                        selected:(cur == RW_PERF_GAMING)
	                                            mode:RW_PERF_GAMING];

	CCUIMenuModuleItem *turbo = [self _makeItemWithId:@"rw.perf.turbo"
	                                            title:zh ? @"狂暴满血" : @"Turbo Max"
	                                         subtitle:zh ? @"CPU 4.09 GHz · GPU ≥ 734MHz · 自动开智能风扇" : @"CPU 4.09 GHz · GPU >= 734MHz · Auto Fan"
	                                       symbolName:@"flame.fill"
	                                         fallback:@"bolt.fill"
	                                         selected:(cur == RW_PERF_TURBO)
	                                             mode:RW_PERF_TURBO];

	[self setMenuItems:@[bal, perf, game, turbo]];
	_lastMenuMode = cur;
	_menuZh = zh;
	_menuBuilt = YES;
}

@end

@interface RWPerfControlCenterModule : NSObject <CCUIContentModule>
@property (nonatomic, strong) CCUIContentModuleContext *contentModuleContext;
@property (nonatomic, strong) RWPerfModuleViewController *fallbackViewController;
@end

@implementation RWPerfControlCenterModule

- (unsigned long long)supportedGridSizeClasses { return 0x15ULL; }
- (BOOL)expandsGridSizeClassesForAccessibility { return YES; }

- (NSString *)moduleDescription
{
	return rw_perf_is_zh()
	    ? @"切换红魔 10 Pro CPU 频率档位（2.4G/3.5G/4.1G）与 GPU 最低频"
	    : @"Switch NX789J CPU DVFS profile (2.4G/3.5G/4.1G) and GPU floor";
}

- (UIViewController<CCUIContentModuleContentViewController> *)contentViewControllerForContext:(CCUIContentModuleContext *)context
{
	CCUIContentModuleContext *ctx = context != nil ? context : self.contentModuleContext;
	RWPerfModuleViewController *vc = [[RWPerfModuleViewController alloc] initWithContentModuleContext:ctx];
	vc.contentModuleContext = ctx;
	return vc;
}

- (UIViewController<CCUIContentModuleContentViewController> *)contentViewController
{
	if (_fallbackViewController == nil) {
		_fallbackViewController = [[RWPerfModuleViewController alloc] initWithContentModuleContext:self.contentModuleContext];
		_fallbackViewController.contentModuleContext = self.contentModuleContext;
	}
	return _fallbackViewController;
}

@end
