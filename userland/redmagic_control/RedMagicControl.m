/*
 * RedMagicControl.m -- v2 True iOS 26 Liquid Glass & RedMagic Esports Cockpit
 * («红魔控制台») for NX789J (RedMagic 10 Pro / SM8750).
 *
 * Linked with LC_BUILD_VERSION minos=26.0 sdk=26.0 so iOS 26 UIKit natively renders:
 *   - Floating Liquid Glass pill UITabBar (zero legacy appearance overrides)
 *   - Compact Liquid Glass UINavigationBar + nav pill items
 *   - Native Liquid Glass UISwitch / UISlider / UISegmentedControl / UIColorPicker
 *   - Dynamic runtime UIGlassEffect cards & pills (graceful fallback if unavailable)
 *
 * ZERO PrivateFrameworks dependencies (public UIKit/Foundation/CoreFoundation/
 * QuartzCore/CoreGraphics/libobjc/libSystem.B only).
 * ZERO background timers / zero idle wakeups (1.5 s foreground-only polling).
 */
#import <CoreFoundation/CoreFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <dispatch/dispatch.h>
#import <errno.h>
#import <fcntl.h>
#import <math.h>
#import <notify.h>
#import <objc/message.h>
#import <spawn.h>
#import <stdbool.h>
#import <stdint.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <sys/sysctl.h>
#import <sys/wait.h>
#import <unistd.h>

#include "rw_control_core.h"
#include "rw_gamespace_core.h"

static NSString *const kRMCDataUpdated = @"com.nx789j.redmagiccontrol.dataUpdated";
static const char *const kRMCGameCtlPaths[] = {
	"/var/jb/usr/libexec/rw-gamectl",
	"/var/jb/usr/bin/rw-gamectl",
};

static const double kRMCMaxFanRPM = 23000.0;
static const double kRMCPi = 3.14159265358979323846;

/* ---- Color & Asset Helpers -------------------------------------------------------------------- */

static UIColor *
rmc_bg_obsidian(void)
{
	return [UIColor colorWithRed:0.027 green:0.035 blue:0.059 alpha:1.0]; /* #07090F */
}

static UIColor *
rmc_crimson(void)
{
	return [UIColor colorWithRed:0.96 green:0.13 blue:0.24 alpha:1.0]; /* #F5213D */
}

static UIColor *
rmc_cyan(void)
{
	return [UIColor colorWithRed:0.00 green:0.84 blue:0.99 alpha:1.0]; /* #00D6FD */
}

static UIColor *
rmc_emerald(void)
{
	return [UIColor colorWithRed:0.11 green:0.91 blue:0.54 alpha:1.0]; /* #1CE88A */
}

static UIColor *
rmc_cobalt(void)
{
	return [UIColor colorWithRed:0.18 green:0.55 blue:1.00 alpha:1.0]; /* #2D8CFF */
}

static UIColor *
rmc_magma(void)
{
	return [UIColor colorWithRed:1.00 green:0.48 blue:0.09 alpha:1.0]; /* #FF7A18 */
}

static UIColor *
rmc_color_from_rgb24(uint32_t rgb)
{
	CGFloat r = (CGFloat)((rgb >> 16) & 0xFFu) / 255.0;
	CGFloat g = (CGFloat)((rgb >> 8) & 0xFFu) / 255.0;
	CGFloat b = (CGFloat)(rgb & 0xFFu) / 255.0;
	return [UIColor colorWithRed:r green:g blue:b alpha:1.0];
}

static uint32_t
rmc_rgb24_from_color(UIColor *color)
{
	CGFloat r = 0, g = 0, b = 0, a = 0;
	if (color == nil || ![color getRed:&r green:&g blue:&b alpha:&a]) {
		return RW_RGB_DEFAULT_COLOR;
	}
	int ri = rw_ctrl_clamp_int((int)(r * 255.0 + 0.5), 0, 255);
	int gi = rw_ctrl_clamp_int((int)(g * 255.0 + 0.5), 0, 255);
	int bi = rw_ctrl_clamp_int((int)(b * 255.0 + 0.5), 0, 255);
	return ((uint32_t)ri << 16) | ((uint32_t)gi << 8) | (uint32_t)bi;
}

static UIColor *
rmc_scene_color(rw_perf_mode_t mode)
{
	switch (mode) {
	case RW_PERF_ECO:      return rmc_emerald();
	case RW_PERF_BALANCED: return rmc_cobalt();
	case RW_PERF_RISE:     return rmc_magma();
	case RW_PERF_DIABLO:   return rmc_crimson();
	}
	return rmc_cobalt();
}

static NSString *
rmc_scene_title(rw_perf_mode_t mode)
{
	switch (mode) {
	case RW_PERF_ECO:      return @"省电";
	case RW_PERF_BALANCED: return @"均衡";
	case RW_PERF_RISE:     return @"觉醒";
	case RW_PERF_DIABLO:   return @"破坏神";
	}
	return @"均衡";
}

static NSString *
rmc_scene_spec(rw_perf_mode_t mode)
{
	switch (mode) {
	case RW_PERF_ECO:      return @"节能续航 · 动态静音";
	case RW_PERF_BALANCED: return @"日常默认 · 满血瞬时 / 游戏控温";
	case RW_PERF_RISE:     return @"高帧响应 · 满血日常 / 游戏控温";
	case RW_PERF_DIABLO:   return @"满血 4.32G · GPU≥734";
	}
	return @"日常默认";
}

static NSString *
rmc_scene_asset(rw_perf_mode_t mode)
{
	switch (mode) {
	case RW_PERF_ECO:      return @"rmc_mode_balanced";
	case RW_PERF_BALANCED: return @"rmc_mode_perf";
	case RW_PERF_RISE:     return @"rmc_mode_gaming";
	case RW_PERF_DIABLO:   return @"rmc_mode_diablo";
	}
	return @"rmc_mode_perf";
}

static NSString *
rmc_fan_policy_title(rw_fan_policy_t pol)
{
	switch (pol) {
	case RW_FAN_POLICY_OFF:    return @"关闭";
	case RW_FAN_POLICY_QUIET:  return @"静音温控";
	case RW_FAN_POLICY_AUTO:   return @"智能温控";
	case RW_FAN_POLICY_MANUAL: return @"手动定速";
	}
	return @"关闭";
}

static NSString *
rmc_fan_policy_tag(rw_fan_policy_t pol)
{
	switch (pol) {
	case RW_FAN_POLICY_OFF:    return @"待机停转";
	case RW_FAN_POLICY_QUIET:  return @"低噪曲线";
	case RW_FAN_POLICY_AUTO:   return @"温感调速";
	case RW_FAN_POLICY_MANUAL: return @"35–100%";
	}
	return @"待机";
}

static NSString *
rmc_rgb_mode_title(int mode)
{
	switch (mode) {
	case 0: return @"关闭";
	case 1: return @"常亮";
	case 2: return @"呼吸";
	case 3: return @"幻彩";
	case 4: return @"电竞流光";
	case 5: return @"赛博霓虹";
	default: return @"关闭";
	}
}

static UIColor *
rmc_rgb_mode_accent(int mode, uint32_t userColor)
{
	switch (mode) {
	case 0: return [UIColor colorWithWhite:0.55 alpha:1.0];
	case 1: return rmc_color_from_rgb24(userColor);
	case 2: return rmc_color_from_rgb24(userColor);
	case 3: return [UIColor colorWithRed:0.95 green:0.52 blue:0.98 alpha:1.0];
	case 4: return rmc_crimson();
	case 5: return rmc_cyan();
	default: return [UIColor colorWithWhite:0.55 alpha:1.0];
	}
}

static UIImage *
rmc_load_asset(NSString *baseName)
{
	UIImage *img = [UIImage imageNamed:baseName];
	if (img != nil) {
		return img;
	}
	NSString *p3 = [[NSBundle mainBundle] pathForResource:[baseName stringByAppendingString:@"@3x"] ofType:@"png"];
	if (p3 != nil) {
		return [UIImage imageWithContentsOfFile:p3];
	}
	return nil;
}

static UIImage *
rmc_symbol(NSString *primary, NSString *fallback, CGFloat pt, UIImageSymbolWeight w)
{
	UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:pt weight:w];
	UIImage *img = [UIImage systemImageNamed:primary withConfiguration:cfg];
	if (img == nil && fallback != nil) {
		img = [UIImage systemImageNamed:fallback withConfiguration:cfg];
	}
	return [img imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

static UIColor *
rmc_temp_color(int dc)
{
	if (dc <= -2000) return [UIColor colorWithWhite:0.65 alpha:1.0];
	if (dc >= 750)   return rmc_crimson();
	if (dc >= 550)   return rmc_magma();
	if (dc >= 420)   return [UIColor colorWithRed:0.98 green:0.82 blue:0.25 alpha:1.0];
	return rmc_emerald();
}

static bool
rmc_read_sysctl_str(const char *name, char *buf, size_t sz)
{
	size_t len = sz - 1;
	if (sysctlbyname(name, buf, &len, NULL, 0) != 0) {
		buf[0] = '\0';
		return false;
	}
	buf[len < sz ? len : sz - 1] = '\0';
	return true;
}

static void
rmc_haptic(UIImpactFeedbackStyle style)
{
	UIImpactFeedbackGenerator *gen = [[UIImpactFeedbackGenerator alloc] initWithStyle:style];
	[gen impactOccurred];
}

/* ---- Native iOS 26 Liquid Glass Helpers (0 PrivateFrameworks) ------------------------------- */

static void
rmc_apply_corner_config(UIView *v, CGFloat radius, BOOL capsule)
{
	if (v == nil) return;
	Class cfgCls = NSClassFromString(@"UICornerConfiguration");
	SEL setCfgSel = NSSelectorFromString(@"setCornerConfiguration:");
	if (cfgCls != Nil && [v respondsToSelector:setCfgSel]) {
		id cfg = nil;
		if (capsule) {
			SEL capSel = NSSelectorFromString(@"capsuleConfiguration");
			if ([cfgCls respondsToSelector:capSel]) {
				cfg = ((id (*)(id, SEL))objc_msgSend)(cfgCls, capSel);
			}
		} else {
			Class radCls = NSClassFromString(@"UICornerRadius");
			SEL cfgRadSel = NSSelectorFromString(@"configurationWithRadius:");
			if (radCls != Nil && [cfgCls respondsToSelector:cfgRadSel]) {
				id radObj = nil;
				SEL fixedRadSel = NSSelectorFromString(@"fixedRadius:");
				SEL fixedSel = NSSelectorFromString(@"fixed:");
				if ([radCls respondsToSelector:fixedRadSel]) {
					radObj = ((id (*)(id, SEL, CGFloat))objc_msgSend)(radCls, fixedRadSel, radius);
				} else if ([radCls respondsToSelector:fixedSel]) {
					radObj = ((id (*)(id, SEL, CGFloat))objc_msgSend)(radCls, fixedSel, radius);
				}
				if (radObj != nil) {
					cfg = ((id (*)(id, SEL, id))objc_msgSend)(cfgCls, cfgRadSel, radObj);
				}
			}
		}
		if (cfg != nil) {
			((void (*)(id, SEL, id))objc_msgSend)(v, setCfgSel, cfg);
			/* Keep clipsToBounds NO so iOS 26 Liquid Glass optical edge refraction renders intact */
			v.clipsToBounds = NO;
			return;
		}
	}
	v.layer.cornerRadius = radius;
	v.layer.cornerCurve = kCACornerCurveContinuous;
	v.clipsToBounds = YES;
}

static UIVisualEffect *
rmc_make_glass_effect(NSInteger style, BOOL interactive, UIColor *tint)
{
	Class glassCls = NSClassFromString(@"UIGlassEffect");
	SEL factorySel = NSSelectorFromString(@"effectWithStyle:");
	if (glassCls != Nil && [glassCls respondsToSelector:factorySel]) {
		typedef id (*RMCGlassFactoryFn)(id, SEL, NSInteger);
		RMCGlassFactoryFn fn = (RMCGlassFactoryFn)objc_msgSend;
		id eff = fn(glassCls, factorySel, style);
		if ([eff isKindOfClass:[UIVisualEffect class]]) {
			SEL setIntSel = NSSelectorFromString(@"setInteractive:");
			if (interactive && [eff respondsToSelector:setIntSel]) {
				typedef void (*RMCSetBoolFn)(id, SEL, BOOL);
				((RMCSetBoolFn)objc_msgSend)(eff, setIntSel, YES);
			}
			SEL setTintSel = NSSelectorFromString(@"setTintColor:");
			if (tint != nil && [eff respondsToSelector:setTintSel]) {
				typedef void (*RMCSetObjFn)(id, SEL, id);
				((RMCSetObjFn)objc_msgSend)(eff, setTintSel, tint);
			}
			return (UIVisualEffect *)eff;
		}
	}
	return [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark];
}

static UIVisualEffectView *
rmc_make_liquid_glass_view(NSInteger style, BOOL interactive, UIColor *tint, CGFloat cornerRadius, BOOL capsule)
{
	UIVisualEffectView *ev = [[UIVisualEffectView alloc] initWithEffect:rmc_make_glass_effect(style, interactive, tint)];
	ev.translatesAutoresizingMaskIntoConstraints = NO;
	ev.userInteractionEnabled = NO;
	ev.backgroundColor = [UIColor clearColor];
	ev.alpha = 1.0;
	rmc_apply_corner_config(ev, cornerRadius, capsule);
	return ev;
}

static void
rmc_update_glass_button(UIButton *btn, NSString *title, UIImage *image, CGFloat fontSize,
                        BOOL prominent, UIColor *fgColor, UIColor *tintColor,
                        CGFloat cornerRadius, BOOL capsule, UIControlContentHorizontalAlignment hAlign)
{
	Class cfgCls = NSClassFromString(@"UIButtonConfiguration");
	SEL setCfgSel = NSSelectorFromString(@"setConfiguration:");
	SEL factorySel = NSSelectorFromString(prominent ? @"prominentGlassButtonConfiguration" : @"glassButtonConfiguration");
	if (cfgCls == Nil || ![cfgCls respondsToSelector:factorySel] || ![btn respondsToSelector:setCfgSel]) {
		factorySel = NSSelectorFromString(@"tintedButtonConfiguration");
	}
	if (cfgCls != Nil && [cfgCls respondsToSelector:factorySel] && [btn respondsToSelector:setCfgSel]) {
		id cfg = ((id (*)(id, SEL))objc_msgSend)(cfgCls, factorySel);
		if (cfg != nil) {
			if (title != nil) {
				NSAttributedString *attr = [[NSAttributedString alloc] initWithString:title
				                                                           attributes:@{
					NSFontAttributeName: [UIFont systemFontOfSize:fontSize weight:UIFontWeightBold],
					NSForegroundColorAttributeName: fgColor ?: [UIColor whiteColor],
				}];
				SEL setAttrSel = NSSelectorFromString(@"setAttributedTitle:");
				if ([cfg respondsToSelector:setAttrSel]) {
					((void (*)(id, SEL, id))objc_msgSend)(cfg, setAttrSel, attr);
				}
			}
			if (image != nil) {
				SEL setImgSel = NSSelectorFromString(@"setImage:");
				if ([cfg respondsToSelector:setImgSel]) {
					((void (*)(id, SEL, id))objc_msgSend)(cfg, setImgSel, image);
				}
			}
			SEL setFgSel = NSSelectorFromString(@"setBaseForegroundColor:");
			if (fgColor != nil && [cfg respondsToSelector:setFgSel]) {
				((void (*)(id, SEL, id))objc_msgSend)(cfg, setFgSel, fgColor);
			}
			SEL setBgSel = NSSelectorFromString(@"setBaseBackgroundColor:");
			if ([cfg respondsToSelector:setBgSel]) {
				UIColor *bg = (tintColor != nil) ? [tintColor colorWithAlphaComponent:prominent ? 0.36 : 0.24] : nil;
				((void (*)(id, SEL, id))objc_msgSend)(cfg, setBgSel, bg);
			}
			SEL setInsSel = NSSelectorFromString(@"setContentInsets:");
			if ([cfg respondsToSelector:setInsSel]) {
				NSDirectionalEdgeInsets ins = (title != nil)
				    ? NSDirectionalEdgeInsetsMake(7, 12, 7, 12)
				    : NSDirectionalEdgeInsetsMake(0, 0, 0, 0);
				((void (*)(id, SEL, NSDirectionalEdgeInsets))objc_msgSend)(cfg, setInsSel, ins);
			}
			((void (*)(id, SEL, id))objc_msgSend)(btn, setCfgSel, cfg);
			btn.contentHorizontalAlignment = hAlign;
			rmc_apply_corner_config(btn, cornerRadius, capsule);
			return;
		}
	}
	if (title != nil) [btn setTitle:title forState:UIControlStateNormal];
	if (image != nil) [btn setImage:image forState:UIControlStateNormal];
	[btn setTitleColor:fgColor ?: [UIColor whiteColor] forState:UIControlStateNormal];
	btn.titleLabel.font = [UIFont systemFontOfSize:fontSize weight:UIFontWeightBold];
	btn.backgroundColor = (tintColor != nil) ? [tintColor colorWithAlphaComponent:0.26] : [UIColor colorWithWhite:1.0 alpha:0.10];
	btn.contentHorizontalAlignment = hAlign;
	rmc_apply_corner_config(btn, cornerRadius, capsule);
}

static UIButton *
rmc_make_glass_button(NSString *title, UIImage *image, CGFloat fontSize, BOOL prominent,
                      UIColor *fgColor, UIColor *tintColor, CGFloat cornerRadius, BOOL capsule,
                      UIControlContentHorizontalAlignment hAlign)
{
	UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
	btn.translatesAutoresizingMaskIntoConstraints = NO;
	rmc_update_glass_button(btn, title, image, fontSize, prominent, fgColor, tintColor, cornerRadius, capsule, hAlign);
	return btn;
}

/* True borderless iOS 26 Liquid Glass Card (alpha=1.0, clear bg, cornerConfiguration, subviews in contentView!) */
@interface RMCGlassCard : UIVisualEffectView
- (instancetype)initWithRadius:(CGFloat)radius tint:(UIColor *)tint;
@end

@implementation RMCGlassCard
- (instancetype)initWithRadius:(CGFloat)radius tint:(UIColor *)tint
{
	self = [super initWithEffect:rmc_make_glass_effect(0, NO, tint)];
	if (self) {
		self.translatesAutoresizingMaskIntoConstraints = NO;
		self.backgroundColor = [UIColor clearColor];
		self.alpha = 1.0;
		rmc_apply_corner_config(self, radius, NO);
	}
	return self;
}
@end

static RMCGlassCard *
rmc_make_cockpit_card(CGFloat radius, UIColor *tintColor)
{
	return [[RMCGlassCard alloc] initWithRadius:radius tint:tintColor];
}

/* Living 3-orb radial atmospheric backdrop so Liquid Glass refracts shifting depth across the full screen */
@interface RMCAmbientBackdropView : UIView
- (void)updatePrimary:(UIColor *)c1 secondary:(UIColor *)c2 tertiary:(UIColor *)c3;
@end

@implementation RMCAmbientBackdropView {
	CAGradientLayer *_orbHero;
	CAGradientLayer *_orbCool;
	CAGradientLayer *_orbLow;
}

- (CAGradientLayer *)_makeOrb
{
	CAGradientLayer *g = [CAGradientLayer layer];
	g.type = kCAGradientLayerRadial;
	g.startPoint = CGPointMake(0.5, 0.5);
	g.endPoint = CGPointMake(1.0, 1.0);
	g.locations = @[@0.0, @0.46, @1.0];
	[self.layer addSublayer:g];
	return g;
}

- (instancetype)initWithPrimary:(UIColor *)c1 secondary:(UIColor *)c2 tertiary:(UIColor *)c3
{
	self = [super initWithFrame:CGRectZero];
	if (self) {
		self.translatesAutoresizingMaskIntoConstraints = NO;
		self.userInteractionEnabled = NO;
		self.backgroundColor = [UIColor colorWithRed:0.016 green:0.024 blue:0.043 alpha:1.0]; /* #04060B */
		_orbHero = [self _makeOrb];
		_orbCool = [self _makeOrb];
		_orbLow  = [self _makeOrb];
		[self updatePrimary:c1 secondary:c2 tertiary:c3];
	}
	return self;
}

- (void)layoutSubviews
{
	[super layoutSubviews];
	CGFloat w = self.bounds.size.width;
	CGFloat h = self.bounds.size.height;
	if (w < 10 || h < 10) return;

	[CATransaction begin];
	[CATransaction setDisableActions:YES];
	CGFloat d1 = MAX(w, h) * 0.62;
	_orbHero.frame = CGRectMake(w * 0.28, -d1 * 0.22, d1, d1);
	CGFloat d2 = MAX(w, h) * 0.60;
	_orbCool.frame = CGRectMake(-d2 * 0.44, h * 0.28, d2, d2);
	CGFloat d3 = MAX(w, h) * 0.58;
	_orbLow.frame = CGRectMake(w * 0.22, h * 0.56, d3, d3);
	[CATransaction commit];
}

- (void)updatePrimary:(UIColor *)c1 secondary:(UIColor *)c2 tertiary:(UIColor *)c3
{
	[CATransaction begin];
	[CATransaction setAnimationDuration:0.40];
	_orbHero.colors = @[
		(id)[c1 colorWithAlphaComponent:0.48].CGColor,
		(id)[c1 colorWithAlphaComponent:0.17].CGColor,
		(id)[c1 colorWithAlphaComponent:0.0].CGColor,
	];
	_orbCool.colors = @[
		(id)[c2 colorWithAlphaComponent:0.34].CGColor,
		(id)[c2 colorWithAlphaComponent:0.11].CGColor,
		(id)[c2 colorWithAlphaComponent:0.0].CGColor,
	];
	_orbLow.colors = @[
		(id)[c3 colorWithAlphaComponent:0.32].CGColor,
		(id)[c3 colorWithAlphaComponent:0.10].CGColor,
		(id)[c3 colorWithAlphaComponent:0.0].CGColor,
	];
	[CATransaction commit];
}

@end

static RMCAmbientBackdropView *
rmc_attach_ambient_bg(UIView *hostView, UIColor *c1, UIColor *c2, UIColor *c3)
{
	RMCAmbientBackdropView *bg = [[RMCAmbientBackdropView alloc] initWithPrimary:c1 secondary:c2 tertiary:c3];
	[hostView insertSubview:bg atIndex:0];
	[NSLayoutConstraint activateConstraints:@[
		[bg.topAnchor constraintEqualToAnchor:hostView.topAnchor],
		[bg.bottomAnchor constraintEqualToAnchor:hostView.bottomAnchor],
		[bg.leadingAnchor constraintEqualToAnchor:hostView.leadingAnchor],
		[bg.trailingAnchor constraintEqualToAnchor:hostView.trailingAnchor],
	]];
	return bg;
}

static void
rmc_setup_nav_bar_badge(UIViewController *vc, NSString *navTitle, NSString *badgeText)
{
	vc.navigationItem.title = navTitle;
	vc.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeAlways;
	UIBarButtonItem *item = [[UIBarButtonItem alloc] initWithTitle:badgeText
	                                                         style:UIBarButtonItemStylePlain
	                                                        target:vc
	                                                        action:@selector(_navBadgeRefresh)];
	NSDictionary *attrs = @{
		NSFontAttributeName: [UIFont monospacedSystemFontOfSize:11.0 weight:UIFontWeightBold],
		NSForegroundColorAttributeName: [UIColor colorWithWhite:0.95 alpha:1.0],
	};
	[item setTitleTextAttributes:attrs forState:UIControlStateNormal];
	[item setTitleTextAttributes:attrs forState:UIControlStateHighlighted];
	item.tintColor = [UIColor colorWithWhite:0.95 alpha:1.0];
	vc.navigationItem.rightBarButtonItem = item;
}

static UILabel *
rmc_section_eyebrow(NSString *text)
{
	UILabel *l = [[UILabel alloc] init];
	l.translatesAutoresizingMaskIntoConstraints = NO;
	l.text = text;
	l.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightBold];
	l.textColor = [UIColor colorWithWhite:0.62 alpha:1.0];
	return l;
}

/* ---- Shared Data Store (Zero background timers!) ---------------------------------------------- */

@interface RMCDataStore : NSObject
@property (nonatomic, readonly) rw_control_cfg_t cfg;
@property (nonatomic, readonly) rw_control_telem_t telem;
@property (nonatomic, readonly) rw_gs_cfg_t gsCfg;
@property (nonatomic, readonly) rw_gs_active_t gsActive;
+ (instancetype)shared;
- (void)startForegroundPolling;
- (void)stopForegroundPolling;
- (void)refreshNow;
- (void)runArgs:(NSArray<NSString *> *)args optimisticCfg:(rw_control_cfg_t)opt;
- (void)runGameSpaceArgs:(NSArray<NSString *> *)args optimisticGs:(rw_gs_cfg_t)optGs;
@end

@implementation RMCDataStore {
	dispatch_queue_t _ioQueue;
	dispatch_source_t _pollTimer;
	int _notifyTokens[5];
	rw_control_cfg_t _cfg;
	rw_control_telem_t _telem;
	rw_gs_cfg_t _gsCfg;
	rw_gs_active_t _gsActive;
	uint64_t _cmdSeq;
	BOOL _polling;
}

+ (instancetype)shared
{
	static RMCDataStore *inst = nil;
	static dispatch_once_t onceToken;
	dispatch_once(&onceToken, ^{
		inst = [[RMCDataStore alloc] init];
	});
	return inst;
}

- (instancetype)init
{
	self = [super init];
	if (self) {
		_ioQueue = dispatch_queue_create("com.nx789j.redmagiccontrol.io", DISPATCH_QUEUE_SERIAL);
		rw_control_cfg_defaults(&_cfg);
		rw_gs_cfg_defaults(&_gsCfg);
		memset(&_gsActive, 0, sizeof(_gsActive));
		memset(&_telem, 0, sizeof(_telem));
		_telem.soc_dc = -2730;
		_telem.batt_dc = -2730;
		_telem.fan_batt_dc = -2730;
		_telem.fan_soc_dc = -2730;
		_telem.fan_batt_soc = -1;
		for (int i = 0; i < 5; i++) {
			_notifyTokens[i] = -1;
		}
		[self _registerNotifications];
		[self refreshNow];
	}
	return self;
}

- (void)dealloc
{
	[self stopForegroundPolling];
	for (int i = 0; i < 5; i++) {
		if (_notifyTokens[i] >= 0) {
			notify_cancel(_notifyTokens[i]);
			_notifyTokens[i] = -1;
		}
	}
}

- (rw_control_cfg_t)cfg { return _cfg; }
- (rw_control_telem_t)telem { return _telem; }
- (rw_gs_cfg_t)gsCfg { return _gsCfg; }
- (rw_gs_active_t)gsActive { return _gsActive; }

- (void)_registerNotifications
{
	static const char *const kNames[5] = {
		RW_NOTIFY_PERF,
		RW_NOTIFY_FAN,
		RW_NOTIFY_RGB,
		RW_NOTIFY_GAMECTL,
		RW_NOTIFY_GAMESPACE,
	};
	__weak typeof(self) weakSelf = self;
	for (int i = 0; i < 5; i++) {
		int tok = -1;
		if (notify_register_dispatch(kNames[i], &tok, dispatch_get_main_queue(), ^(int token) {
			(void)token;
			__strong typeof(self) ss = weakSelf;
			if (ss && ss->_polling) {
				[ss refreshNow];
			}
		}) == NOTIFY_STATUS_OK) {
			_notifyTokens[i] = tok;
		}
	}
}

- (void)startForegroundPolling
{
	if (_polling) {
		[self refreshNow];
		return;
	}
	_polling = YES;
	[self refreshNow];
	__weak typeof(self) weakSelf = self;
	_pollTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
	dispatch_source_set_timer(_pollTimer,
	    dispatch_time(DISPATCH_TIME_NOW, 1500LL * NSEC_PER_MSEC),
	    1500LL * NSEC_PER_MSEC,
	    250LL * NSEC_PER_MSEC);
	dispatch_source_set_event_handler(_pollTimer, ^{
		__strong typeof(self) ss = weakSelf;
		if (ss) {
			[ss refreshNow];
		}
	});
	dispatch_resume(_pollTimer);
}

- (void)stopForegroundPolling
{
	_polling = NO;
	if (_pollTimer != nil) {
		dispatch_source_cancel(_pollTimer);
		_pollTimer = nil;
	}
}

- (void)refreshNow
{
	uint64_t expectedSeq = _cmdSeq;
	__weak typeof(self) weakSelf = self;
	dispatch_async(_ioQueue, ^{
		rw_control_cfg_t loadedCfg;
		rw_gs_cfg_t loadedGs;
		rw_gs_active_t loadedAct;
		rw_control_telem_t snap;
		char buf[1024];
		char gsBuf[8192];

		rw_control_cfg_defaults(&loadedCfg);
		int fd = open(RW_CONTROL_CONF_PATH, O_RDONLY);
		if (fd >= 0) {
			ssize_t n = read(fd, buf, sizeof(buf) - 1);
			close(fd);
			if (n > 0) {
				buf[n] = '\0';
				(void)rw_control_cfg_parse(buf, &loadedCfg);
			}
		}

		rw_gs_cfg_defaults(&loadedGs);
		int gsFd = open(RW_GAMESPACE_CONF_PATH, O_RDONLY);
		if (gsFd >= 0) {
			ssize_t n = read(gsFd, gsBuf, sizeof(gsBuf) - 1);
			close(gsFd);
			if (n > 0) {
				gsBuf[n] = '\0';
				if (!rw_gs_cfg_parse(gsBuf, &loadedGs)) {
					rw_gs_cfg_defaults(&loadedGs);
				}
			} else {
				rw_gs_cfg_empty(&loadedGs);
			}
		} else if (errno != ENOENT) {
			rw_gs_cfg_empty(&loadedGs);
		}

		memset(&loadedAct, 0, sizeof(loadedAct));
		int actFd = open(RW_GAMESPACE_ACTIVE_PATH, O_RDONLY);
		if (actFd >= 0) {
			ssize_t n = read(actFd, buf, sizeof(buf) - 1);
			close(actFd);
			if (n > 0) {
				buf[n] = '\0';
				(void)rw_gs_active_parse(buf, &loadedAct);
			}
		}

		memset(&snap, 0, sizeof(snap));
		snap.soc_dc = -2730;
		snap.batt_dc = -2730;
		snap.fan_batt_dc = -2730;
		snap.fan_soc_dc = -2730;
		snap.fan_batt_soc = -1;

		if (rmc_read_sysctl_str("hw.nx789j_cpu_stats", buf, sizeof(buf))) {
			(void)rw_control_parse_cpu_stats(buf, &snap);
		}
		if (rmc_read_sysctl_str("hw.nx789j_gpu_stats", buf, sizeof(buf))) {
			(void)rw_control_parse_gpu_stats(buf, &snap);
		}
		if (rmc_read_sysctl_str("hw.nx789j_fan_stats", buf, sizeof(buf))) {
			(void)rw_control_parse_fan_stats(buf, &snap);
		}
		if (rmc_read_sysctl_str("hw.nx789j_rgb_stats", buf, sizeof(buf))) {
			(void)rw_control_parse_rgb_stats(buf, &snap);
		}

		dispatch_async(dispatch_get_main_queue(), ^{
			__strong typeof(self) ss = weakSelf;
			if (!ss) return;
			ss->_telem = snap;
			ss->_gsActive = loadedAct;
			if (ss->_cmdSeq == expectedSeq) {
				ss->_cfg = loadedCfg;
				ss->_gsCfg = loadedGs;
			}
			[[NSNotificationCenter defaultCenter] postNotificationName:kRMCDataUpdated object:ss];
		});
	});
}

- (int)_spawnCtlBlocking:(NSArray<NSString *> *)args
{
	const char *helper = NULL;
	for (size_t i = 0; i < sizeof(kRMCGameCtlPaths) / sizeof(kRMCGameCtlPaths[0]); i++) {
		if (access(kRMCGameCtlPaths[i], X_OK) == 0) {
			helper = kRMCGameCtlPaths[i];
			break;
		}
	}
	if (helper == NULL) return ENOENT;

	NSUInteger count = args.count;
	if (count > 14) return EINVAL;
	char *argv_exec[16];
	argv_exec[0] = (char *)helper;
	for (NSUInteger i = 0; i < count; i++) {
		argv_exec[i + 1] = (char *)[args[i] UTF8String];
	}
	argv_exec[count + 1] = NULL;
	char *const envp_exec[] = { (char *)"PATH=/var/jb/usr/bin:/usr/bin:/bin", NULL };

	pid_t pid = -1;
	int rc = posix_spawn(&pid, helper, NULL, NULL, argv_exec, envp_exec);
	if (rc != 0) return rc;
	int status = 0;
	while (waitpid(pid, &status, 0) < 0) {
		if (errno != EINTR) return errno;
	}
	return (WIFEXITED(status) && WEXITSTATUS(status) == 0) ? 0 : EIO;
}

- (void)runArgs:(NSArray<NSString *> *)args optimisticCfg:(rw_control_cfg_t)opt
{
	rw_control_cfg_clamp(&opt);
	_cfg = opt;
	uint64_t seq = ++_cmdSeq;
	[[NSNotificationCenter defaultCenter] postNotificationName:kRMCDataUpdated object:self];

	__weak typeof(self) weakSelf = self;
	dispatch_async(_ioQueue, ^{
		__strong typeof(self) ss = weakSelf;
		if (!ss) return;
		(void)[ss _spawnCtlBlocking:args];
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 160LL * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
			__strong typeof(self) ss2 = weakSelf;
			if (ss2 && ss2->_cmdSeq == seq) {
				[ss2 refreshNow];
			}
		});
	});
}

- (void)runGameSpaceArgs:(NSArray<NSString *> *)args optimisticGs:(rw_gs_cfg_t)optGs
{
	_gsCfg = optGs;
	uint64_t seq = ++_cmdSeq;
	[[NSNotificationCenter defaultCenter] postNotificationName:kRMCDataUpdated object:self];

	__weak typeof(self) weakSelf = self;
	dispatch_async(_ioQueue, ^{
		__strong typeof(self) ss = weakSelf;
		if (!ss) return;
		(void)[ss _spawnCtlBlocking:args];
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 160LL * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
			__strong typeof(self) ss2 = weakSelf;
			if (ss2 && ss2->_cmdSeq == seq) {
				[ss2 refreshNow];
			}
		});
	});
}

@end

/* ---- Custom 240-deg Esports Arc Gauge (Tab 1 CPU / GPU) --------------------------------------- */

@interface RMCArcGaugeView : UIView
- (instancetype)initWithTitle:(NSString *)title unit:(NSString *)unit accent:(UIColor *)accent;
- (void)updateValueText:(NSString *)valText
               progress:(CGFloat)progress
            floorMarker:(CGFloat)floorFrac
                subText:(NSString *)subText
               subColor:(UIColor *)subColor
                 accent:(UIColor *)accent;
@end

@implementation RMCArcGaugeView {
	CAShapeLayer *_ticksLayer;
	CAShapeLayer *_trackLayer;
	CAGradientLayer *_arcGrad;
	CAShapeLayer *_arcMask;
	CAShapeLayer *_floorTickLayer;
	UILabel *_titleLabel;
	UILabel *_valueLabel;
	UILabel *_unitLabel;
	UIVisualEffectView *_subPill;
	UILabel *_subLabel;
	CGFloat _lastW;
	CGFloat _lastH;
	CGFloat _floorFrac;
}

- (instancetype)initWithTitle:(NSString *)title unit:(NSString *)unit accent:(UIColor *)accent
{
	self = [super initWithFrame:CGRectZero];
	if (self) {
		self.translatesAutoresizingMaskIntoConstraints = NO;
		_floorFrac = -1.0;

		_ticksLayer = [CAShapeLayer layer];
		_ticksLayer.fillColor = [UIColor clearColor].CGColor;
		_ticksLayer.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.20].CGColor;
		_ticksLayer.lineWidth = 1.25;
		[self.layer addSublayer:_ticksLayer];

		_trackLayer = [CAShapeLayer layer];
		_trackLayer.fillColor = [UIColor clearColor].CGColor;
		_trackLayer.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.10].CGColor;
		_trackLayer.lineWidth = 8.0;
		_trackLayer.lineCap = kCALineCapRound;
		[self.layer addSublayer:_trackLayer];

		_arcMask = [CAShapeLayer layer];
		_arcMask.fillColor = [UIColor clearColor].CGColor;
		_arcMask.strokeColor = [UIColor whiteColor].CGColor;
		_arcMask.lineWidth = 8.0;
		_arcMask.lineCap = kCALineCapRound;
		_arcMask.strokeStart = 0.0;
		_arcMask.strokeEnd = 0.0;

		_arcGrad = [CAGradientLayer layer];
		_arcGrad.startPoint = CGPointMake(0.0, 1.0);
		_arcGrad.endPoint = CGPointMake(1.0, 0.0);
		_arcGrad.colors = @[
			(id)[accent colorWithAlphaComponent:0.70].CGColor,
			(id)accent.CGColor,
			(id)[UIColor whiteColor].CGColor,
		];
		_arcGrad.locations = @[@0.0, @0.78, @1.0];
		_arcGrad.mask = _arcMask;
		[self.layer addSublayer:_arcGrad];

		_floorTickLayer = [CAShapeLayer layer];
		_floorTickLayer.fillColor = [UIColor clearColor].CGColor;
		_floorTickLayer.strokeColor = [UIColor whiteColor].CGColor;
		_floorTickLayer.lineWidth = 2.6;
		_floorTickLayer.lineCap = kCALineCapRound;
		_floorTickLayer.hidden = YES;
		[self.layer addSublayer:_floorTickLayer];

		_titleLabel = [[UILabel alloc] init];
		_titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
		_titleLabel.text = title;
		_titleLabel.font = [UIFont monospacedSystemFontOfSize:10.0 weight:UIFontWeightBold];
		_titleLabel.textColor = [UIColor colorWithWhite:0.58 alpha:1.0];
		_titleLabel.textAlignment = NSTextAlignmentCenter;
		[self addSubview:_titleLabel];

		_valueLabel = [[UILabel alloc] init];
		_valueLabel.translatesAutoresizingMaskIntoConstraints = NO;
		_valueLabel.text = @"--";
		_valueLabel.font = [UIFont monospacedDigitSystemFontOfSize:26.0 weight:UIFontWeightBold];
		_valueLabel.textColor = [UIColor whiteColor];
		_valueLabel.textAlignment = NSTextAlignmentCenter;
		_valueLabel.adjustsFontSizeToFitWidth = YES;
		_valueLabel.minimumScaleFactor = 0.72;
		[self addSubview:_valueLabel];

		_unitLabel = [[UILabel alloc] init];
		_unitLabel.translatesAutoresizingMaskIntoConstraints = NO;
		_unitLabel.text = unit;
		_unitLabel.font = [UIFont monospacedSystemFontOfSize:10.5 weight:UIFontWeightSemibold];
		_unitLabel.textColor = [UIColor colorWithWhite:0.65 alpha:1.0];
		_unitLabel.textAlignment = NSTextAlignmentCenter;
		[self addSubview:_unitLabel];

		_subPill = rmc_make_liquid_glass_view(1, NO, [accent colorWithAlphaComponent:0.24], 9.0, YES);
		[self addSubview:_subPill];

		_subLabel = [[UILabel alloc] init];
		_subLabel.translatesAutoresizingMaskIntoConstraints = NO;
		_subLabel.text = @"--";
		_subLabel.font = [UIFont monospacedDigitSystemFontOfSize:10.5 weight:UIFontWeightBold];
		_subLabel.textColor = accent;
		_subLabel.textAlignment = NSTextAlignmentCenter;
		[_subPill.contentView addSubview:_subLabel];

		[NSLayoutConstraint activateConstraints:@[
			[_titleLabel.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
			[_titleLabel.centerYAnchor constraintEqualToAnchor:self.centerYAnchor constant:-28],

			[_valueLabel.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
			[_valueLabel.centerYAnchor constraintEqualToAnchor:self.centerYAnchor constant:-4],
			[_valueLabel.widthAnchor constraintLessThanOrEqualToAnchor:self.widthAnchor multiplier:0.68],

			[_unitLabel.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
			[_unitLabel.topAnchor constraintEqualToAnchor:_valueLabel.bottomAnchor constant:-2],

			[_subPill.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
			[_subPill.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-4],
			[_subLabel.leadingAnchor constraintEqualToAnchor:_subPill.contentView.leadingAnchor constant:10],
			[_subLabel.trailingAnchor constraintEqualToAnchor:_subPill.contentView.trailingAnchor constant:-10],
			[_subLabel.topAnchor constraintEqualToAnchor:_subPill.contentView.topAnchor constant:3],
			[_subLabel.bottomAnchor constraintEqualToAnchor:_subPill.contentView.bottomAnchor constant:-3],
		]];
	}
	return self;
}

- (void)_rebuildPathsIfNeeded
{
	CGFloat w = self.bounds.size.width;
	CGFloat h = self.bounds.size.height;
	if (w < 40 || h < 40 || (fabs(w - _lastW) < 0.5 && fabs(h - _lastH) < 0.5)) {
		return;
	}
	_lastW = w;
	_lastH = h;

	CGPoint center = CGPointMake(w * 0.5, h * 0.50);
	CGFloat r = MIN(w, h) * 0.43;
	CGFloat startAng = (CGFloat)(150.0 * kRMCPi / 180.0);
	CGFloat endAng = (CGFloat)(390.0 * kRMCPi / 180.0);

	UIBezierPath *arc = [UIBezierPath bezierPathWithArcCenter:center radius:r startAngle:startAng endAngle:endAng clockwise:YES];
	_trackLayer.path = arc.CGPath;
	_arcMask.path = arc.CGPath;
	_arcGrad.frame = self.bounds;

	UIBezierPath *ticks = [UIBezierPath bezierPath];
	for (int i = 0; i <= 20; i++) {
		double frac = (double)i / 20.0;
		double ang = startAng + (endAng - startAng) * frac;
		CGFloat len = (i % 5 == 0) ? 7.0 : 3.5;
		CGFloat rOut = r + 10.0;
		CGFloat rIn = rOut - len;
		[ticks moveToPoint:CGPointMake(center.x + cos(ang) * rIn, center.y + sin(ang) * rIn)];
		[ticks addLineToPoint:CGPointMake(center.x + cos(ang) * rOut, center.y + sin(ang) * rOut)];
	}
	_ticksLayer.path = ticks.CGPath;
	[self _updateFloorMarkerPath];
}

- (void)_updateFloorMarkerPath
{
	if (_floorFrac < 0.0 || _floorFrac > 1.0 || _lastW < 40) {
		_floorTickLayer.hidden = YES;
		return;
	}
	CGPoint center = CGPointMake(_lastW * 0.5, _lastH * 0.50);
	CGFloat r = MIN(_lastW, _lastH) * 0.43;
	double startAng = 150.0 * kRMCPi / 180.0;
	double endAng = 390.0 * kRMCPi / 180.0;
	double ang = startAng + (endAng - startAng) * (double)_floorFrac;
	UIBezierPath *p = [UIBezierPath bezierPath];
	[p moveToPoint:CGPointMake(center.x + cos(ang) * (r - 9.0), center.y + sin(ang) * (r - 9.0))];
	[p addLineToPoint:CGPointMake(center.x + cos(ang) * (r + 9.0), center.y + sin(ang) * (r + 9.0))];
	_floorTickLayer.path = p.CGPath;
	_floorTickLayer.hidden = NO;
}

- (void)layoutSubviews
{
	[super layoutSubviews];
	[self _rebuildPathsIfNeeded];
}

- (void)updateValueText:(NSString *)valText
               progress:(CGFloat)progress
            floorMarker:(CGFloat)floorFrac
                subText:(NSString *)subText
               subColor:(UIColor *)subColor
                 accent:(UIColor *)accent
{
	_valueLabel.text = valText;
	_subLabel.text = subText;
	_subLabel.textColor = subColor;
	_subPill.effect = rmc_make_glass_effect(1, NO, [subColor colorWithAlphaComponent:0.24]);

	CGFloat clamped = progress < 0.0 ? 0.0 : (progress > 1.0 ? 1.0 : progress);
	_floorFrac = floorFrac;
	[self _updateFloorMarkerPath];

	[CATransaction begin];
	[CATransaction setAnimationDuration:0.35];
	_arcGrad.colors = @[
		(id)[accent colorWithAlphaComponent:0.72].CGColor,
		(id)accent.CGColor,
		(id)[UIColor colorWithWhite:1.0 alpha:0.95].CGColor,
	];
	_arcMask.strokeEnd = clamped;
	[CATransaction commit];
}

@end

/* ---- Custom 270-deg Turbine RPM Tachometer (Tab 2) -------------------------------------------- */

@interface RMCTurbineTachView : UIView
- (void)updateRPM:(uint32_t)rpm duty:(int)duty statusText:(NSString *)statusText accent:(UIColor *)accent active:(BOOL)active;
- (void)setAnimationsAllowed:(BOOL)allowed;
@end

@implementation RMCTurbineTachView {
	CAShapeLayer *_ticksLayer;
	CAShapeLayer *_redlineTicksLayer;
	CAShapeLayer *_trackLayer;
	CAGradientLayer *_arcGrad;
	CAShapeLayer *_arcMask;
	UIView *_rotorGlow;
	UIImageView *_rotorImg;
	UILabel *_rpmLabel;
	UILabel *_unitLabel;
	UIVisualEffectView *_statusPill;
	UILabel *_statusLabel;
	CGFloat _lastW;
	CGFloat _lastH;
	uint32_t _lastRPM;
	BOOL _lastActive;
	BOOL _allowed;
}

- (instancetype)initWithFrame:(CGRect)frame
{
	self = [super initWithFrame:frame];
	if (self) {
		self.translatesAutoresizingMaskIntoConstraints = NO;
		_allowed = YES;

		_ticksLayer = [CAShapeLayer layer];
		_ticksLayer.fillColor = [UIColor clearColor].CGColor;
		_ticksLayer.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.24].CGColor;
		_ticksLayer.lineWidth = 1.4;
		[self.layer addSublayer:_ticksLayer];

		_redlineTicksLayer = [CAShapeLayer layer];
		_redlineTicksLayer.fillColor = [UIColor clearColor].CGColor;
		_redlineTicksLayer.strokeColor = [rmc_crimson() colorWithAlphaComponent:0.80].CGColor;
		_redlineTicksLayer.lineWidth = 2.0;
		[self.layer addSublayer:_redlineTicksLayer];

		_trackLayer = [CAShapeLayer layer];
		_trackLayer.fillColor = [UIColor clearColor].CGColor;
		_trackLayer.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.09].CGColor;
		_trackLayer.lineWidth = 11.0;
		_trackLayer.lineCap = kCALineCapRound;
		[self.layer addSublayer:_trackLayer];

		_arcMask = [CAShapeLayer layer];
		_arcMask.fillColor = [UIColor clearColor].CGColor;
		_arcMask.strokeColor = [UIColor whiteColor].CGColor;
		_arcMask.lineWidth = 11.0;
		_arcMask.lineCap = kCALineCapRound;
		_arcMask.strokeStart = 0.0;
		_arcMask.strokeEnd = 0.0;

		_arcGrad = [CAGradientLayer layer];
		_arcGrad.startPoint = CGPointMake(0.0, 1.0);
		_arcGrad.endPoint = CGPointMake(1.0, 0.0);
		_arcGrad.colors = @[
			(id)rmc_cyan().CGColor,
			(id)rmc_cobalt().CGColor,
			(id)rmc_crimson().CGColor,
		];
		_arcGrad.locations = @[@0.0, @0.55, @1.0];
		_arcGrad.mask = _arcMask;
		[self.layer addSublayer:_arcGrad];

		_rotorGlow = [[UIView alloc] init];
		_rotorGlow.translatesAutoresizingMaskIntoConstraints = NO;
		_rotorGlow.backgroundColor = [rmc_cyan() colorWithAlphaComponent:0.12];
		_rotorGlow.layer.cornerRadius = 64.0;
		[self addSubview:_rotorGlow];

		_rotorImg = [[UIImageView alloc] initWithImage:rmc_load_asset(@"rmc_turbine_rotor")];
		_rotorImg.translatesAutoresizingMaskIntoConstraints = NO;
		_rotorImg.contentMode = UIViewContentModeScaleAspectFit;
		_rotorImg.layer.shadowColor = rmc_cyan().CGColor;
		_rotorImg.layer.shadowRadius = 10.0;
		_rotorImg.layer.shadowOpacity = 0.0;
		_rotorImg.layer.shadowOffset = CGSizeZero;
		[self addSubview:_rotorImg];

		_rpmLabel = [[UILabel alloc] init];
		_rpmLabel.translatesAutoresizingMaskIntoConstraints = NO;
		_rpmLabel.text = @"0";
		_rpmLabel.font = [UIFont monospacedDigitSystemFontOfSize:34.0 weight:UIFontWeightBold];
		_rpmLabel.textColor = [UIColor whiteColor];
		_rpmLabel.textAlignment = NSTextAlignmentCenter;
		[self addSubview:_rpmLabel];

		_unitLabel = [[UILabel alloc] init];
		_unitLabel.translatesAutoresizingMaskIntoConstraints = NO;
		_unitLabel.text = @"RPM";
		_unitLabel.font = [UIFont monospacedSystemFontOfSize:11.0 weight:UIFontWeightBold];
		_unitLabel.textColor = [UIColor colorWithWhite:0.62 alpha:1.0];
		_unitLabel.textAlignment = NSTextAlignmentCenter;
		[self addSubview:_unitLabel];

		_statusPill = rmc_make_liquid_glass_view(1, NO, [UIColor colorWithWhite:1.0 alpha:0.12], 11.0, YES);
		[self addSubview:_statusPill];

		_statusLabel = [[UILabel alloc] init];
		_statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
		_statusLabel.text = @"已停转";
		_statusLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightBold];
		_statusLabel.textColor = [UIColor colorWithWhite:0.78 alpha:1.0];
		[_statusPill.contentView addSubview:_statusLabel];

		[NSLayoutConstraint activateConstraints:@[
			[_rotorGlow.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
			[_rotorGlow.centerYAnchor constraintEqualToAnchor:self.centerYAnchor constant:-18],
			[_rotorGlow.widthAnchor constraintEqualToConstant:124],
			[_rotorGlow.heightAnchor constraintEqualToConstant:124],

			[_rotorImg.centerXAnchor constraintEqualToAnchor:_rotorGlow.centerXAnchor],
			[_rotorImg.centerYAnchor constraintEqualToAnchor:_rotorGlow.centerYAnchor],
			[_rotorImg.widthAnchor constraintEqualToConstant:114],
			[_rotorImg.heightAnchor constraintEqualToConstant:114],

			[_rpmLabel.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
			[_rpmLabel.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-28],

			[_unitLabel.leadingAnchor constraintEqualToAnchor:_rpmLabel.trailingAnchor constant:4],
			[_unitLabel.lastBaselineAnchor constraintEqualToAnchor:_rpmLabel.lastBaselineAnchor],

			[_statusPill.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
			[_statusPill.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-1],
			[_statusLabel.leadingAnchor constraintEqualToAnchor:_statusPill.contentView.leadingAnchor constant:12],
			[_statusLabel.trailingAnchor constraintEqualToAnchor:_statusPill.contentView.trailingAnchor constant:-12],
			[_statusLabel.topAnchor constraintEqualToAnchor:_statusPill.contentView.topAnchor constant:3.5],
			[_statusLabel.bottomAnchor constraintEqualToAnchor:_statusPill.contentView.bottomAnchor constant:-3.5],
		]];
	}
	return self;
}

- (void)layoutSubviews
{
	[super layoutSubviews];
	CGFloat w = self.bounds.size.width;
	CGFloat h = self.bounds.size.height;
	if (w < 80 || h < 80 || (fabs(w - _lastW) < 0.5 && fabs(h - _lastH) < 0.5)) {
		return;
	}
	_lastW = w;
	_lastH = h;

	CGPoint c = CGPointMake(w * 0.5, h * 0.445);
	CGFloat r = MIN(w, h) * 0.425;
	double startAng = 135.0 * kRMCPi / 180.0;
	double endAng = 405.0 * kRMCPi / 180.0;

	UIBezierPath *arc = [UIBezierPath bezierPathWithArcCenter:c radius:r startAngle:startAng endAngle:endAng clockwise:YES];
	_trackLayer.path = arc.CGPath;
	_arcMask.path = arc.CGPath;
	_arcGrad.frame = self.bounds;

	UIBezierPath *normalTicks = [UIBezierPath bezierPath];
	UIBezierPath *redTicks = [UIBezierPath bezierPath];
	for (int i = 0; i <= 23; i++) {
		double frac = (double)i / 23.0;
		double ang = startAng + (endAng - startAng) * frac;
		CGFloat len = (i % 5 == 0) ? 9.0 : 4.5;
		CGFloat rOut = r + 14.0;
		CGFloat rIn = rOut - len;
		UIBezierPath *dst = (i >= 18) ? redTicks : normalTicks;
		[dst moveToPoint:CGPointMake(c.x + cos(ang) * rIn, c.y + sin(ang) * rIn)];
		[dst addLineToPoint:CGPointMake(c.x + cos(ang) * rOut, c.y + sin(ang) * rOut)];
	}
	_ticksLayer.path = normalTicks.CGPath;
	_redlineTicksLayer.path = redTicks.CGPath;
}

- (void)_syncSpinAnimation
{
	if (!_allowed || (!_lastActive && _lastRPM < 300)) {
		[_rotorImg.layer removeAnimationForKey:@"rmc.spin"];
		return;
	}
	double frac = (double)_lastRPM / kRMCMaxFanRPM;
	if (frac < 0.08) frac = 0.08;
	if (frac > 1.0) frac = 1.0;
	double dur = 0.85 - 0.69 * frac; /* 0.85 s at low -> 0.16 s at 23k RPM */

	CAAnimation *cur = [_rotorImg.layer animationForKey:@"rmc.spin"];
	if (cur != nil && fabs(cur.duration - dur) < 0.06) {
		return;
	}
	[_rotorImg.layer removeAnimationForKey:@"rmc.spin"];
	CABasicAnimation *spin = [CABasicAnimation animationWithKeyPath:@"transform.rotation.z"];
	spin.fromValue = @(0.0);
	spin.toValue = @(2.0 * kRMCPi);
	spin.duration = dur;
	spin.repeatCount = HUGE_VALF;
	spin.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];
	spin.removedOnCompletion = NO;
	[_rotorImg.layer addAnimation:spin forKey:@"rmc.spin"];
}

- (void)setAnimationsAllowed:(BOOL)allowed
{
	_allowed = allowed;
	[self _syncSpinAnimation];
}

- (void)updateRPM:(uint32_t)rpm duty:(int)duty statusText:(NSString *)statusText accent:(UIColor *)accent active:(BOOL)active
{
	_lastRPM = rpm;
	_lastActive = active;

	NSNumberFormatter *nf = [[NSNumberFormatter alloc] init];
	nf.numberStyle = NSNumberFormatterDecimalStyle;
	_rpmLabel.text = [nf stringFromNumber:@(rpm)] ?: [NSString stringWithFormat:@"%u", rpm];
	_statusLabel.text = statusText;
	_statusLabel.textColor = accent;
	_statusPill.effect = rmc_make_glass_effect(1, NO, [accent colorWithAlphaComponent:0.24]);

	double arcFrac = (rpm > 0) ? ((double)rpm / kRMCMaxFanRPM) : ((double)duty / 100.0 * 0.15);
	if (arcFrac > 1.0) arcFrac = 1.0;

	[CATransaction begin];
	[CATransaction setAnimationDuration:0.35];
	_arcMask.strokeEnd = (CGFloat)arcFrac;
	_rotorGlow.backgroundColor = [accent colorWithAlphaComponent:active ? 0.26 : 0.08];
	_rotorImg.layer.shadowColor = accent.CGColor;
	_rotorImg.layer.shadowOpacity = active ? 0.55f : 0.0f;
	[CATransaction commit];

	[self _syncSpinAnimation];
}

@end

/* ---- Interactive RedMagic 10 Pro Rear-Chassis RGB Stage (Tab 3) ------------------------------- */

@interface RMCRGBChassisView : UIView
@property (nonatomic, copy) void (^onZoneTapped)(int zoneBit);
- (void)updateRGBMode:(int)mode color:(uint32_t)colorHex bright:(int)bright zones:(int)zones;
- (void)setAnimationsAllowed:(BOOL)allowed;
@end

@implementation RMCRGBChassisView {
	UIImageView *_chassisImg;
	UIView *_backGlow;
	CAShapeLayer *_trigTopLayer;
	CAShapeLayer *_trigBotLayer;
	CAShapeLayer *_fanRingLayer;
	CAGradientLayer *_fanRainbowGrad;
	CAShapeLayer *_fanRainbowMask;
	CAShapeLayer *_logoSlashLayer;
	CAShapeLayer *_logoBarLayer;
	UIButton *_tapTrigTop;
	UIButton *_tapTrigBot;
	UIButton *_tapFan;
	UIButton *_tapLogo;
	CGFloat _lastW;
	CGFloat _lastH;
	int _mode;
	uint32_t _color;
	int _bright;
	int _zones;
	BOOL _allowed;
}

- (instancetype)initWithFrame:(CGRect)frame
{
	self = [super initWithFrame:frame];
	if (self) {
		self.translatesAutoresizingMaskIntoConstraints = NO;
		_allowed = YES;

		_backGlow = [[UIView alloc] init];
		_backGlow.translatesAutoresizingMaskIntoConstraints = NO;
		_backGlow.layer.cornerRadius = 28.0;
		_backGlow.backgroundColor = [UIColor clearColor];
		[self addSubview:_backGlow];

		_chassisImg = [[UIImageView alloc] initWithImage:rmc_load_asset(@"rmc_chassis_back")];
		_chassisImg.translatesAutoresizingMaskIntoConstraints = NO;
		_chassisImg.contentMode = UIViewContentModeScaleAspectFit;
		_chassisImg.userInteractionEnabled = NO;
		[self addSubview:_chassisImg];

		_trigTopLayer = [CAShapeLayer layer];
		_trigBotLayer = [CAShapeLayer layer];
		_fanRingLayer = [CAShapeLayer layer];
		_fanRainbowMask = [CAShapeLayer layer];
		_fanRainbowGrad = [CAGradientLayer layer];
		_logoSlashLayer = [CAShapeLayer layer];
		_logoBarLayer = [CAShapeLayer layer];

		for (CAShapeLayer *l in @[_trigTopLayer, _trigBotLayer, _fanRingLayer, _logoSlashLayer, _logoBarLayer]) {
			l.fillColor = [UIColor clearColor].CGColor;
			l.lineCap = kCALineCapRound;
			l.shadowOffset = CGSizeZero;
			[self.layer addSublayer:l];
		}
		_fanRainbowMask.fillColor = [UIColor clearColor].CGColor;
		_fanRainbowMask.strokeColor = [UIColor whiteColor].CGColor;
		_fanRainbowMask.lineWidth = 3.2;

		_fanRainbowGrad.type = kCAGradientLayerConic;
		_fanRainbowGrad.startPoint = CGPointMake(0.5, 0.5);
		_fanRainbowGrad.endPoint = CGPointMake(0.5, 0.0);
		_fanRainbowGrad.colors = @[
			(id)rmc_crimson().CGColor,
			(id)rmc_magma().CGColor,
			(id)[UIColor yellowColor].CGColor,
			(id)rmc_emerald().CGColor,
			(id)rmc_cyan().CGColor,
			(id)[UIColor colorWithRed:0.66 green:0.22 blue:1.0 alpha:1.0].CGColor,
			(id)rmc_crimson().CGColor,
		];
		_fanRainbowGrad.mask = _fanRainbowMask;
		_fanRainbowGrad.opacity = 0.0;
		[self.layer addSublayer:_fanRainbowGrad];

		_tapTrigTop = [self _makeHitBtn:1];
		_tapTrigBot = [self _makeHitBtn:1];
		_tapFan = [self _makeHitBtn:2];
		_tapLogo = [self _makeHitBtn:4];

		[NSLayoutConstraint activateConstraints:@[
			[_chassisImg.topAnchor constraintEqualToAnchor:self.topAnchor],
			[_chassisImg.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
			[_chassisImg.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
			[_chassisImg.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],

			[_backGlow.topAnchor constraintEqualToAnchor:self.topAnchor constant:16],
			[_backGlow.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-16],
			[_backGlow.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:12],
			[_backGlow.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-12],
		]];
	}
	return self;
}

- (UIButton *)_makeHitBtn:(int)zoneBit
{
	UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
	b.backgroundColor = [UIColor clearColor];
	b.tag = zoneBit;
	[b addTarget:self action:@selector(_zoneHit:) forControlEvents:UIControlEventTouchUpInside];
	[self addSubview:b];
	return b;
}

- (void)_zoneHit:(UIButton *)sender
{
	if (self.onZoneTapped != nil) {
		self.onZoneTapped((int)sender.tag);
	}
}

- (CGRect)_imageContentRect
{
	UIImage *img = _chassisImg.image;
	CGSize vs = self.bounds.size;
	if (!img || img.size.width <= 0 || img.size.height <= 0 || vs.width <= 0 || vs.height <= 0) {
		return self.bounds;
	}
	CGFloat aspect = img.size.width / img.size.height;
	CGFloat viewAspect = vs.width / vs.height;
	if (viewAspect > aspect) {
		CGFloat iw = vs.height * aspect;
		return CGRectMake((vs.width - iw) * 0.5, 0, iw, vs.height);
	}
	CGFloat ih = vs.width / aspect;
	return CGRectMake(0, (vs.height - ih) * 0.5, vs.width, ih);
}

- (void)layoutSubviews
{
	[super layoutSubviews];
	CGFloat w = self.bounds.size.width;
	CGFloat h = self.bounds.size.height;
	if (w < 40 || h < 60 || (fabs(w - _lastW) < 0.5 && fabs(h - _lastH) < 0.5)) {
		return;
	}
	_lastW = w;
	_lastH = h;

	CGRect ir = [self _imageContentRect];
	CGFloat ox = ir.origin.x, oy = ir.origin.y, iw = ir.size.width, ih = ir.size.height;

	/* Zone 1: Right-rail shoulder triggers (aligned to grey chamfer strips on rmc_chassis_back@3x.png) */
	UIBezierPath *tt = [UIBezierPath bezierPath];
	[tt moveToPoint:CGPointMake(ox + iw * 0.910, oy + ih * 0.222)];
	[tt addLineToPoint:CGPointMake(ox + iw * 0.910, oy + ih * 0.319)];
	_trigTopLayer.path = tt.CGPath;
	_trigTopLayer.lineWidth = 3.6;

	UIBezierPath *tb = [UIBezierPath bezierPath];
	[tb moveToPoint:CGPointMake(ox + iw * 0.910, oy + ih * 0.715)];
	[tb addLineToPoint:CGPointMake(ox + iw * 0.910, oy + ih * 0.766)];
	_trigBotLayer.path = tb.CGPath;
	_trigBotLayer.lineWidth = 3.6;

	/* Zone 2: Upper-left circular cooling fan aperture (center 0.245, 0.429) */
	CGPoint fc = CGPointMake(ox + iw * 0.245, oy + ih * 0.429);
	CGFloat fr = MIN(iw * 0.088, ih * 0.043);
	UIBezierPath *fp = [UIBezierPath bezierPathWithArcCenter:fc radius:fr startAngle:0 endAngle:(CGFloat)(2.0 * kRMCPi) clockwise:YES];
	_fanRingLayer.path = fp.CGPath;
	_fanRingLayer.lineWidth = 3.4;

	CGFloat gradDim = fr * 2.0 + 16.0;
	_fanRainbowGrad.frame = CGRectMake(fc.x - gradDim * 0.5, fc.y - gradDim * 0.5, gradDim, gradDim);
	UIBezierPath *mp = [UIBezierPath bezierPathWithArcCenter:CGPointMake(gradDim * 0.5, gradDim * 0.5)
	                                                  radius:fr
	                                              startAngle:0
	                                                endAngle:(CGFloat)(2.0 * kRMCPi)
	                                               clockwise:YES];
	_fanRainbowMask.path = mp.CGPath;

	/* Zone 3: Lower-right diagonal accent slash + vertical logo bar */
	UIBezierPath *ls = [UIBezierPath bezierPath];
	[ls moveToPoint:CGPointMake(ox + iw * 0.742, oy + ih * 0.673)];
	[ls addLineToPoint:CGPointMake(ox + iw * 0.836, oy + ih * 0.618)];
	_logoSlashLayer.path = ls.CGPath;
	_logoSlashLayer.lineWidth = 2.8;

	UIBezierPath *lb = [UIBezierPath bezierPath];
	[lb moveToPoint:CGPointMake(ox + iw * 0.824, oy + ih * 0.668)];
	[lb addLineToPoint:CGPointMake(ox + iw * 0.824, oy + ih * 0.898)];
	_logoBarLayer.path = lb.CGPath;
	_logoBarLayer.lineWidth = 3.0;

	/* Generous invisible tap targets over each hardware zone */
	_tapTrigTop.frame = CGRectMake(ox + iw * 0.78, oy + ih * 0.19, iw * 0.22, ih * 0.17);
	_tapTrigBot.frame = CGRectMake(ox + iw * 0.85, oy + ih * 0.68, iw * 0.15, ih * 0.14);
	_tapFan.frame = CGRectMake(fc.x - 28, fc.y - 28, 56, 56);
	_tapLogo.frame = CGRectMake(ox + iw * 0.68, oy + ih * 0.60, iw * 0.19, ih * 0.32);

	[self _applyVisuals];
}

- (void)_clearAnimations
{
	for (CALayer *l in @[_trigTopLayer, _trigBotLayer, _fanRingLayer, _fanRainbowGrad, _logoSlashLayer, _logoBarLayer]) {
		[l removeAnimationForKey:@"rmc.pulse"];
		[l removeAnimationForKey:@"rmc.rot"];
	}
}

- (void)_applyVisuals
{
	[self _clearAnimations];

	BOOL on = (_mode != 0 && _bright > 0 && _zones != 0);
	CGFloat intensity = on ? (0.38 + 0.62 * ((CGFloat)_bright / 255.0)) : 0.0;
	UIColor *cPrimary = rmc_color_from_rgb24(_color);
	UIColor *cFan = cPrimary;
	UIColor *cTrig = cPrimary;
	UIColor *cLogo = cPrimary;

	if (_mode == 4) { /* 电竞流光: crimson + cyan split */
		cTrig = rmc_crimson();
		cFan = rmc_cyan();
		cLogo = rmc_crimson();
	} else if (_mode == 5) { /* 赛博霓虹: violet + cyan split */
		cTrig = rmc_cyan();
		cFan = [UIColor colorWithRed:0.72 green:0.20 blue:1.00 alpha:1.0];
		cLogo = rmc_cyan();
	} else if (_mode == 3) { /* 幻彩 */
		cTrig = rmc_magma();
		cLogo = rmc_cyan();
	}

	BOOL zTrig = on && ((_zones & 1) != 0);
	BOOL zFan  = on && ((_zones & 2) != 0);
	BOOL zLogo = on && ((_zones & 4) != 0);

	[CATransaction begin];
	[CATransaction setDisableActions:YES];

	for (CAShapeLayer *l in @[_trigTopLayer, _trigBotLayer]) {
		l.strokeColor = zTrig ? cTrig.CGColor : [UIColor clearColor].CGColor;
		l.shadowColor = cTrig.CGColor;
		l.shadowRadius = zTrig ? 9.0 : 0.0;
		l.shadowOpacity = zTrig ? (float)(0.95 * intensity) : 0.0f;
		l.opacity = zTrig ? (float)intensity : 0.0f;
	}

	if (zFan && _mode == 3) {
		_fanRingLayer.opacity = 0.0f;
		_fanRainbowGrad.opacity = (float)intensity;
		_fanRainbowGrad.shadowColor = rmc_cyan().CGColor;
		_fanRainbowGrad.shadowRadius = 9.0;
		_fanRainbowGrad.shadowOpacity = (float)(0.75 * intensity);
	} else {
		_fanRainbowGrad.opacity = 0.0f;
		_fanRingLayer.strokeColor = zFan ? cFan.CGColor : [UIColor clearColor].CGColor;
		_fanRingLayer.shadowColor = cFan.CGColor;
		_fanRingLayer.shadowRadius = zFan ? 11.0 : 0.0;
		_fanRingLayer.shadowOpacity = zFan ? (float)(0.95 * intensity) : 0.0f;
		_fanRingLayer.opacity = zFan ? (float)intensity : 0.0f;
	}

	for (CAShapeLayer *l in @[_logoSlashLayer, _logoBarLayer]) {
		l.strokeColor = zLogo ? cLogo.CGColor : [UIColor clearColor].CGColor;
		l.shadowColor = cLogo.CGColor;
		l.shadowRadius = zLogo ? 9.0 : 0.0;
		l.shadowOpacity = zLogo ? (float)(0.95 * intensity) : 0.0f;
		l.opacity = zLogo ? (float)intensity : 0.0f;
	}

	_backGlow.backgroundColor = on ? [cFan colorWithAlphaComponent:0.14 * intensity] : [UIColor clearColor];
	_backGlow.layer.shadowColor = cFan.CGColor;
	_backGlow.layer.shadowRadius = on ? 22.0 : 0.0;
	_backGlow.layer.shadowOpacity = on ? (float)(0.35 * intensity) : 0.0f;
	_backGlow.layer.shadowOffset = CGSizeZero;

	[CATransaction commit];

	if (!_allowed || !on) return;

	if (_mode == 2 || _mode == 4 || _mode == 5) {
		double dur = (_mode == 2) ? 1.8 : (_mode == 4 ? 0.95 : 1.3);
		CABasicAnimation *pulse = [CABasicAnimation animationWithKeyPath:@"opacity"];
		pulse.fromValue = @(intensity);
		pulse.toValue = @(intensity * 0.42);
		pulse.duration = dur;
		pulse.autoreverses = YES;
		pulse.repeatCount = HUGE_VALF;
		pulse.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
		pulse.removedOnCompletion = NO;
		if (zTrig) {
			[_trigTopLayer addAnimation:pulse forKey:@"rmc.pulse"];
			[_trigBotLayer addAnimation:pulse forKey:@"rmc.pulse"];
		}
		if (zFan) {
			[_fanRingLayer addAnimation:pulse forKey:@"rmc.pulse"];
		}
		if (zLogo) {
			[_logoSlashLayer addAnimation:pulse forKey:@"rmc.pulse"];
			[_logoBarLayer addAnimation:pulse forKey:@"rmc.pulse"];
		}
	} else if (_mode == 3 && zFan) {
		CABasicAnimation *rot = [CABasicAnimation animationWithKeyPath:@"transform.rotation.z"];
		rot.fromValue = @(0.0);
		rot.toValue = @(2.0 * kRMCPi);
		rot.duration = 2.4;
		rot.repeatCount = HUGE_VALF;
		rot.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionLinear];
		rot.removedOnCompletion = NO;
		[_fanRainbowGrad addAnimation:rot forKey:@"rmc.rot"];
	}
}

- (void)setAnimationsAllowed:(BOOL)allowed
{
	_allowed = allowed;
	[self _applyVisuals];
}

- (void)updateRGBMode:(int)mode color:(uint32_t)colorHex bright:(int)bright zones:(int)zones
{
	_mode = mode;
	_color = colorHex;
	_bright = bright;
	_zones = zones;
	[self _applyVisuals];
}

@end

/* ---- Tactile Esports Mode Card (Tab 1) -------------------------------------------------------- */

@interface RMCModeCard : UIControl
- (instancetype)initWithMode:(rw_perf_mode_t)mode;
- (void)setModeSelected:(BOOL)selected;
@end

@implementation RMCModeCard {
	rw_perf_mode_t _mode;
	UIColor *_accent;
	UIImageView *_emblemView;
	UIView *_emblemGlow;
	UIView *_activeDot;
	UILabel *_titleLabel;
	UILabel *_specLabel;
	UIVisualEffectView *_glassBg;
	BOOL _selectedState;
}

- (instancetype)initWithMode:(rw_perf_mode_t)mode
{
	self = [super initWithFrame:CGRectZero];
	if (self) {
		_mode = mode;
		_accent = rmc_scene_color(mode);
		self.translatesAutoresizingMaskIntoConstraints = NO;
		self.backgroundColor = [UIColor clearColor];
		self.clipsToBounds = NO;

		_glassBg = rmc_make_liquid_glass_view(0, YES, nil, 22.0, NO);
		[self addSubview:_glassBg];

		UIView *cv = _glassBg.contentView;

		_emblemGlow = [[UIView alloc] init];
		_emblemGlow.translatesAutoresizingMaskIntoConstraints = NO;
		_emblemGlow.userInteractionEnabled = NO;
		_emblemGlow.layer.cornerRadius = 26.0;
		_emblemGlow.backgroundColor = [_accent colorWithAlphaComponent:0.14];
		[cv addSubview:_emblemGlow];

		_emblemView = [[UIImageView alloc] initWithImage:rmc_load_asset(rmc_scene_asset(mode))];
		_emblemView.translatesAutoresizingMaskIntoConstraints = NO;
		_emblemView.userInteractionEnabled = NO;
		_emblemView.contentMode = UIViewContentModeScaleAspectFit;
		[cv addSubview:_emblemView];

		_activeDot = [[UIView alloc] init];
		_activeDot.translatesAutoresizingMaskIntoConstraints = NO;
		_activeDot.userInteractionEnabled = NO;
		_activeDot.layer.cornerRadius = 4.5;
		_activeDot.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.20];
		[cv addSubview:_activeDot];

		_titleLabel = [[UILabel alloc] init];
		_titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
		_titleLabel.userInteractionEnabled = NO;
		_titleLabel.text = rmc_scene_title(mode);
		_titleLabel.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightBold];
		_titleLabel.textColor = [UIColor whiteColor];
		[cv addSubview:_titleLabel];

		_specLabel = [[UILabel alloc] init];
		_specLabel.translatesAutoresizingMaskIntoConstraints = NO;
		_specLabel.userInteractionEnabled = NO;
		_specLabel.text = rmc_scene_spec(mode);
		_specLabel.font = [UIFont monospacedDigitSystemFontOfSize:10.5 weight:UIFontWeightMedium];
		_specLabel.textColor = [UIColor colorWithWhite:0.72 alpha:1.0];
		_specLabel.adjustsFontSizeToFitWidth = YES;
		_specLabel.minimumScaleFactor = 0.80;
		[cv addSubview:_specLabel];

		[NSLayoutConstraint activateConstraints:@[
			[self.heightAnchor constraintEqualToConstant:118],

			[_glassBg.topAnchor constraintEqualToAnchor:self.topAnchor],
			[_glassBg.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
			[_glassBg.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
			[_glassBg.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],

			[_emblemGlow.leadingAnchor constraintEqualToAnchor:cv.leadingAnchor constant:12],
			[_emblemGlow.topAnchor constraintEqualToAnchor:cv.topAnchor constant:11],
			[_emblemGlow.widthAnchor constraintEqualToConstant:52],
			[_emblemGlow.heightAnchor constraintEqualToConstant:52],

			[_emblemView.centerXAnchor constraintEqualToAnchor:_emblemGlow.centerXAnchor],
			[_emblemView.centerYAnchor constraintEqualToAnchor:_emblemGlow.centerYAnchor],
			[_emblemView.widthAnchor constraintEqualToConstant:48],
			[_emblemView.heightAnchor constraintEqualToConstant:48],

			[_activeDot.topAnchor constraintEqualToAnchor:cv.topAnchor constant:16],
			[_activeDot.trailingAnchor constraintEqualToAnchor:cv.trailingAnchor constant:-15],
			[_activeDot.widthAnchor constraintEqualToConstant:9],
			[_activeDot.heightAnchor constraintEqualToConstant:9],

			[_titleLabel.leadingAnchor constraintEqualToAnchor:cv.leadingAnchor constant:14],
			[_titleLabel.trailingAnchor constraintEqualToAnchor:cv.trailingAnchor constant:-12],
			[_titleLabel.topAnchor constraintEqualToAnchor:_emblemGlow.bottomAnchor constant:10],

			[_specLabel.leadingAnchor constraintEqualToAnchor:cv.leadingAnchor constant:14],
			[_specLabel.trailingAnchor constraintEqualToAnchor:cv.trailingAnchor constant:-12],
			[_specLabel.topAnchor constraintEqualToAnchor:_titleLabel.bottomAnchor constant:2],
		]];
	}
	return self;
}

- (void)setHighlighted:(BOOL)highlighted
{
	[super setHighlighted:highlighted];
	[UIView animateWithDuration:0.12 animations:^{
		self.transform = highlighted ? CGAffineTransformMakeScale(0.965, 0.965) : CGAffineTransformIdentity;
	}];
}

- (void)setModeSelected:(BOOL)selected
{
	if (_selectedState == selected && _glassBg.effect != nil) {
		return;
	}
	_selectedState = selected;
	[UIView animateWithDuration:0.25 animations:^{
		self->_glassBg.effect = rmc_make_glass_effect(0, YES, selected ? [self->_accent colorWithAlphaComponent:0.34] : nil);
		self->_activeDot.backgroundColor = selected ? self->_accent : [UIColor colorWithWhite:1.0 alpha:0.22];
		self->_emblemGlow.backgroundColor = [self->_accent colorWithAlphaComponent:selected ? 0.34 : 0.14];
		self->_specLabel.textColor = selected ? [UIColor colorWithWhite:0.96 alpha:1.0] : [UIColor colorWithWhite:0.70 alpha:1.0];
	}];
	_activeDot.layer.shadowColor = selected ? _accent.CGColor : [UIColor clearColor].CGColor;
	_activeDot.layer.shadowRadius = selected ? 7.0 : 0.0;
	_activeDot.layer.shadowOpacity = selected ? 0.95f : 0.0f;
	_activeDot.layer.shadowOffset = CGSizeZero;
}

@end

/* ---- Compact Selectable Liquid Glass Tile (Tab 2 Fan Policy & Tab 3 RGB Modes) ---------------- */

@interface RMCTileButton : UIControl
@property (nonatomic, readonly) UIView *accentBar;
@property (nonatomic, readonly) UILabel *titleLabel;
@property (nonatomic, readonly) UILabel *subLabel;
- (instancetype)initWithTitle:(NSString *)title sub:(NSString *)sub;
- (void)setTileSelected:(BOOL)selected accent:(UIColor *)accent;
@end

@implementation RMCTileButton {
	UIVisualEffectView *_glassBg;
	BOOL _hasInitState;
	BOOL _lastSelected;
	uint32_t _lastAccentRGBA;
}

- (instancetype)initWithTitle:(NSString *)title sub:(NSString *)sub
{
	self = [super initWithFrame:CGRectZero];
	if (self) {
		self.translatesAutoresizingMaskIntoConstraints = NO;
		self.backgroundColor = [UIColor clearColor];
		self.clipsToBounds = NO;

		_glassBg = rmc_make_liquid_glass_view(0, YES, nil, 18.0, NO);
		[self addSubview:_glassBg];
		UIView *cv = _glassBg.contentView;

		_accentBar = [[UIView alloc] init];
		_accentBar.translatesAutoresizingMaskIntoConstraints = NO;
		_accentBar.userInteractionEnabled = NO;
		_accentBar.layer.cornerRadius = 1.5;
		_accentBar.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.20];
		[cv addSubview:_accentBar];

		_titleLabel = [[UILabel alloc] init];
		_titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
		_titleLabel.userInteractionEnabled = NO;
		_titleLabel.text = title;
		_titleLabel.font = [UIFont systemFontOfSize:14.5 weight:UIFontWeightBold];
		_titleLabel.textColor = [UIColor whiteColor];
		_titleLabel.textAlignment = NSTextAlignmentCenter;
		[cv addSubview:_titleLabel];

		[NSLayoutConstraint activateConstraints:@[
			[_glassBg.topAnchor constraintEqualToAnchor:self.topAnchor],
			[_glassBg.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
			[_glassBg.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
			[_glassBg.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
		]];

		if (sub != nil) {
			_subLabel = [[UILabel alloc] init];
			_subLabel.translatesAutoresizingMaskIntoConstraints = NO;
			_subLabel.userInteractionEnabled = NO;
			_subLabel.text = sub;
			_subLabel.font = [UIFont monospacedDigitSystemFontOfSize:10.0 weight:UIFontWeightMedium];
			_subLabel.textColor = [UIColor colorWithWhite:0.68 alpha:1.0];
			_subLabel.textAlignment = NSTextAlignmentCenter;
			[cv addSubview:_subLabel];

			[NSLayoutConstraint activateConstraints:@[
				[self.heightAnchor constraintEqualToConstant:58],
				[_accentBar.topAnchor constraintEqualToAnchor:cv.topAnchor constant:8],
				[_accentBar.centerXAnchor constraintEqualToAnchor:cv.centerXAnchor],
				[_accentBar.widthAnchor constraintEqualToConstant:22],
				[_accentBar.heightAnchor constraintEqualToConstant:3],
				[_titleLabel.topAnchor constraintEqualToAnchor:_accentBar.bottomAnchor constant:6],
				[_titleLabel.leadingAnchor constraintEqualToAnchor:cv.leadingAnchor constant:6],
				[_titleLabel.trailingAnchor constraintEqualToAnchor:cv.trailingAnchor constant:-6],
				[_subLabel.topAnchor constraintEqualToAnchor:_titleLabel.bottomAnchor constant:1],
				[_subLabel.leadingAnchor constraintEqualToAnchor:cv.leadingAnchor constant:6],
				[_subLabel.trailingAnchor constraintEqualToAnchor:cv.trailingAnchor constant:-6],
			]];
		} else {
			[NSLayoutConstraint activateConstraints:@[
				[self.heightAnchor constraintEqualToConstant:48],
				[_accentBar.topAnchor constraintEqualToAnchor:cv.topAnchor constant:7],
				[_accentBar.centerXAnchor constraintEqualToAnchor:cv.centerXAnchor],
				[_accentBar.widthAnchor constraintEqualToConstant:20],
				[_accentBar.heightAnchor constraintEqualToConstant:3],
				[_titleLabel.topAnchor constraintEqualToAnchor:_accentBar.bottomAnchor constant:7],
				[_titleLabel.leadingAnchor constraintEqualToAnchor:cv.leadingAnchor constant:6],
				[_titleLabel.trailingAnchor constraintEqualToAnchor:cv.trailingAnchor constant:-6],
			]];
		}
	}
	return self;
}

- (void)setHighlighted:(BOOL)highlighted
{
	[super setHighlighted:highlighted];
	[UIView animateWithDuration:0.10 animations:^{
		self.transform = highlighted ? CGAffineTransformMakeScale(0.96, 0.96) : CGAffineTransformIdentity;
	}];
}

- (void)setTileSelected:(BOOL)selected accent:(UIColor *)accent
{
	uint32_t sig = rmc_rgb24_from_color(accent);
	if (!_hasInitState || _lastSelected != selected || (selected && _lastAccentRGBA != sig)) {
		_hasInitState = YES;
		_lastSelected = selected;
		_lastAccentRGBA = sig;
		_glassBg.effect = rmc_make_glass_effect(0, YES, selected ? [accent colorWithAlphaComponent:0.34] : nil);
	}
	_accentBar.backgroundColor = selected ? accent : [accent colorWithAlphaComponent:0.38];
	_accentBar.layer.shadowColor = selected ? accent.CGColor : [UIColor clearColor].CGColor;
	_accentBar.layer.shadowRadius = selected ? 6.0 : 0.0;
	_accentBar.layer.shadowOpacity = selected ? 0.90f : 0.0f;
	_accentBar.layer.shadowOffset = CGSizeZero;
	_titleLabel.textColor = selected ? [UIColor whiteColor] : [UIColor colorWithWhite:0.88 alpha:1.0];
	if (_subLabel != nil) {
		_subLabel.textColor = selected ? [UIColor colorWithWhite:0.96 alpha:1.0] : [UIColor colorWithWhite:0.65 alpha:1.0];
	}
}

@end

/* ---- Tab 1: 战控 (Performance Cockpit) -------------------------------------------------------- */

@interface RMCPerfViewController : UIViewController
@end

@implementation RMCPerfViewController {
	RMCAmbientBackdropView *_ambientView;
	UIScrollView *_scroll;
	RMCArcGaugeView *_cpuGauge;
	RMCArcGaugeView *_gpuGauge;
	UILabel *_stripRPMVal;
	UILabel *_stripBattVal;
	UILabel *_stripRGBVal;
	RMCModeCard *_modeCards[4];
	UISwitch *_optSwitches[5];
}

- (void)viewDidLoad
{
	[super viewDidLoad];
	self.extendedLayoutIncludesOpaqueBars = YES;
	rmc_setup_nav_bar_badge(self, @"红魔战控", @"SM8750");
	_ambientView = rmc_attach_ambient_bg(self.view, rmc_emerald(), rmc_cobalt(), [UIColor colorWithRed:0.00 green:0.62 blue:0.78 alpha:1.0]);

	_scroll = [[UIScrollView alloc] init];
	_scroll.translatesAutoresizingMaskIntoConstraints = NO;
	_scroll.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentAutomatic;
	_scroll.alwaysBounceVertical = YES;
	_scroll.showsVerticalScrollIndicator = NO;
	[self.view addSubview:_scroll];

	UIStackView *stack = [[UIStackView alloc] init];
	stack.translatesAutoresizingMaskIntoConstraints = NO;
	stack.axis = UILayoutConstraintAxisVertical;
	stack.spacing = 14.0;
	[_scroll addSubview:stack];

	[NSLayoutConstraint activateConstraints:@[
		[_scroll.topAnchor constraintEqualToAnchor:self.view.topAnchor],
		[_scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
		[_scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
		[_scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],

		[stack.topAnchor constraintEqualToAnchor:_scroll.contentLayoutGuide.topAnchor constant:8],
		[stack.bottomAnchor constraintEqualToAnchor:_scroll.contentLayoutGuide.bottomAnchor constant:-28],
		[stack.leadingAnchor constraintEqualToAnchor:_scroll.frameLayoutGuide.leadingAnchor constant:16],
		[stack.trailingAnchor constraintEqualToAnchor:_scroll.frameLayoutGuide.trailingAnchor constant:-16],
	]];

	/* 1. Dual Arc Telemetry Cluster (Pure Liquid Glass Card) */
	RMCGlassCard *heroCard = rmc_make_cockpit_card(26.0, nil);
	_cpuGauge = [[RMCArcGaugeView alloc] initWithTitle:@"CPU PRIME" unit:@"GHz" accent:rmc_emerald()];
	_gpuGauge = [[RMCArcGaugeView alloc] initWithTitle:@"ADRENO 830" unit:@"MHz" accent:rmc_cyan()];

	UIStackView *gaugeRow = [[UIStackView alloc] initWithArrangedSubviews:@[_cpuGauge, _gpuGauge]];
	gaugeRow.translatesAutoresizingMaskIntoConstraints = NO;
	gaugeRow.axis = UILayoutConstraintAxisHorizontal;
	gaugeRow.distribution = UIStackViewDistributionFillEqually;
	gaugeRow.spacing = 6.0;
	[heroCard.contentView addSubview:gaugeRow];

	UIView *sep = [[UIView alloc] init];
	sep.translatesAutoresizingMaskIntoConstraints = NO;
	sep.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
	[heroCard.contentView addSubview:sep];

	UIStackView *stripRow = [[UIStackView alloc] init];
	stripRow.translatesAutoresizingMaskIntoConstraints = NO;
	stripRow.axis = UILayoutConstraintAxisHorizontal;
	stripRow.distribution = UIStackViewDistributionFillEqually;
	[heroCard.contentView addSubview:stripRow];

	[stripRow addArrangedSubview:[self _makeStripItem:@"涡轮转速" outLabel:&_stripRPMVal]];
	[stripRow addArrangedSubview:[self _makeStripItem:@"电池温电" outLabel:&_stripBattVal]];
	[stripRow addArrangedSubview:[self _makeStripItem:@"矩阵灯效" outLabel:&_stripRGBVal]];

	[NSLayoutConstraint activateConstraints:@[
		[gaugeRow.topAnchor constraintEqualToAnchor:heroCard.contentView.topAnchor constant:14],
		[gaugeRow.leadingAnchor constraintEqualToAnchor:heroCard.contentView.leadingAnchor constant:10],
		[gaugeRow.trailingAnchor constraintEqualToAnchor:heroCard.contentView.trailingAnchor constant:-10],
		[gaugeRow.heightAnchor constraintEqualToConstant:156],

		[sep.topAnchor constraintEqualToAnchor:gaugeRow.bottomAnchor constant:10],
		[sep.leadingAnchor constraintEqualToAnchor:heroCard.contentView.leadingAnchor constant:18],
		[sep.trailingAnchor constraintEqualToAnchor:heroCard.contentView.trailingAnchor constant:-18],
		[sep.heightAnchor constraintEqualToConstant:0.6],

		[stripRow.topAnchor constraintEqualToAnchor:sep.bottomAnchor constant:10],
		[stripRow.leadingAnchor constraintEqualToAnchor:heroCard.contentView.leadingAnchor constant:8],
		[stripRow.trailingAnchor constraintEqualToAnchor:heroCard.contentView.trailingAnchor constant:-8],
		[stripRow.bottomAnchor constraintEqualToAnchor:heroCard.contentView.bottomAnchor constant:-12],
	]];
	[stack addArrangedSubview:heroCard];

	/* 2. 2x2 Esports Mode Cockpit Cards */
	[stack addArrangedSubview:rmc_section_eyebrow(@"性能模式")];

	for (int i = 0; i < 4; i++) {
		RMCModeCard *mc = [[RMCModeCard alloc] initWithMode:(rw_perf_mode_t)i];
		mc.tag = i;
		[mc addTarget:self action:@selector(_modeCardTap:) forControlEvents:UIControlEventTouchUpInside];
		_modeCards[i] = mc;
	}
	UIStackView *row0 = [[UIStackView alloc] initWithArrangedSubviews:@[_modeCards[0], _modeCards[1]]];
	row0.axis = UILayoutConstraintAxisHorizontal;
	row0.distribution = UIStackViewDistributionFillEqually;
	row0.spacing = 11.0;

	UIStackView *row1 = [[UIStackView alloc] initWithArrangedSubviews:@[_modeCards[2], _modeCards[3]]];
	row1.axis = UILayoutConstraintAxisHorizontal;
	row1.distribution = UIStackViewDistributionFillEqually;
	row1.spacing = 11.0;

	[stack addArrangedSubview:row0];
	[stack addArrangedSubview:row1];

	/* 3. Compact Linkage & Boot Persistence Card (Pure Liquid Glass + Native Green Switches) */
	[stack addArrangedSubview:rmc_section_eyebrow(@"智能联动与开机策略")];

	RMCGlassCard *optCard = rmc_make_cockpit_card(24.0, nil);
	UIStackView *optStack = [[UIStackView alloc] init];
	optStack.translatesAutoresizingMaskIntoConstraints = NO;
	optStack.axis = UILayoutConstraintAxisVertical;
	[optCard.contentView addSubview:optStack];

	static NSString *const kOptTitles[5] = {
		@"风扇随场景自动联动",
		@"灯效随场景自动联动",
		@"破坏神强制满转 100%",
		@"冷启动自动恢复配置",
		@"开机破坏神安全回落均衡",
	};
	for (int i = 0; i < 5; i++) {
		UIView *row = [[UIView alloc] init];
		row.translatesAutoresizingMaskIntoConstraints = NO;
		UILabel *lbl = [[UILabel alloc] init];
		lbl.translatesAutoresizingMaskIntoConstraints = NO;
		lbl.text = kOptTitles[i];
		lbl.font = [UIFont systemFontOfSize:14.5 weight:UIFontWeightMedium];
		lbl.textColor = [UIColor colorWithWhite:0.95 alpha:1.0];
		[row addSubview:lbl];

		UISwitch *sw = [[UISwitch alloc] init];
		sw.translatesAutoresizingMaskIntoConstraints = NO;
		sw.onTintColor = [UIColor systemGreenColor];
		sw.tag = i;
		[sw addTarget:self action:@selector(_optSwitchChanged:) forControlEvents:UIControlEventValueChanged];
		[row addSubview:sw];
		_optSwitches[i] = sw;

		[NSLayoutConstraint activateConstraints:@[
			[row.heightAnchor constraintEqualToConstant:48],
			[lbl.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:16],
			[lbl.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
			[lbl.trailingAnchor constraintLessThanOrEqualToAnchor:sw.leadingAnchor constant:-10],
			[sw.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-16],
			[sw.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
		]];
		[optStack addArrangedSubview:row];
		if (i < 4) {
			UIView *dv = [[UIView alloc] init];
			dv.translatesAutoresizingMaskIntoConstraints = NO;
			dv.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
			[dv.heightAnchor constraintEqualToConstant:0.6].active = YES;
			[optStack addArrangedSubview:dv];
		}
	}

	[NSLayoutConstraint activateConstraints:@[
		[optStack.topAnchor constraintEqualToAnchor:optCard.contentView.topAnchor constant:2],
		[optStack.bottomAnchor constraintEqualToAnchor:optCard.contentView.bottomAnchor constant:-2],
		[optStack.leadingAnchor constraintEqualToAnchor:optCard.contentView.leadingAnchor],
		[optStack.trailingAnchor constraintEqualToAnchor:optCard.contentView.trailingAnchor],
	]];
	[stack addArrangedSubview:optCard];

	[[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(_refreshUI) name:kRMCDataUpdated object:nil];
	[self _refreshUI];
}

- (UIView *)_makeStripItem:(NSString *)title outLabel:(UILabel *__strong *)outLabel
{
	UIView *box = [[UIView alloc] init];
	box.translatesAutoresizingMaskIntoConstraints = NO;
	UILabel *k = [[UILabel alloc] init];
	k.translatesAutoresizingMaskIntoConstraints = NO;
	k.text = title;
	k.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightMedium];
	k.textColor = [UIColor colorWithWhite:0.55 alpha:1.0];
	k.textAlignment = NSTextAlignmentCenter;

	UILabel *v = [[UILabel alloc] init];
	v.translatesAutoresizingMaskIntoConstraints = NO;
	v.text = @"--";
	v.font = [UIFont monospacedDigitSystemFontOfSize:13.5 weight:UIFontWeightBold];
	v.textColor = [UIColor whiteColor];
	v.textAlignment = NSTextAlignmentCenter;
	[box addSubview:k];
	[box addSubview:v];
	[NSLayoutConstraint activateConstraints:@[
		[k.topAnchor constraintEqualToAnchor:box.topAnchor],
		[k.centerXAnchor constraintEqualToAnchor:box.centerXAnchor],
		[v.topAnchor constraintEqualToAnchor:k.bottomAnchor constant:2],
		[v.centerXAnchor constraintEqualToAnchor:box.centerXAnchor],
		[v.bottomAnchor constraintEqualToAnchor:box.bottomAnchor],
	]];
	*outLabel = v;
	return box;
}

- (void)dealloc
{
	[[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)_refreshUI
{
	rw_control_cfg_t cfg = [RMCDataStore shared].cfg;
	rw_control_telem_t t = [RMCDataStore shared].telem;
	rw_perf_mode_t curMode = (rw_perf_mode_t)rw_ctrl_clamp_int(cfg.perf_mode, 0, 3);
	UIColor *accent = rmc_scene_color(curMode);
	UIColor *c2 = (curMode == RW_PERF_DIABLO) ? [UIColor colorWithRed:0.42 green:0.10 blue:0.68 alpha:1.0]
	            : (curMode == RW_PERF_RISE ? rmc_crimson() : rmc_cobalt());
	UIColor *c3 = (curMode == RW_PERF_ECO || curMode == RW_PERF_BALANCED) ? rmc_cyan() : accent;
	[_ambientView updatePrimary:accent secondary:c2 tertiary:c3];

	double pCur = (t.cpu_valid && t.prime_cur_khz > 0) ? ((double)t.prime_cur_khz / 1000000.0) : 0.0;
	double pMax = (t.cpu_valid && t.prime_max_khz > 0) ? ((double)t.prime_max_khz / 1000000.0) : 4.32;
	NSString *cpuText = (pCur > 0.0) ? [NSString stringWithFormat:@"%.2f", pCur] : @"--";
	NSString *socSub = (t.soc_dc > -2000) ? [NSString stringWithFormat:@"%.1f°C", (double)t.soc_dc / 10.0] : @"--°C";
	[_cpuGauge updateValueText:cpuText
	                  progress:(CGFloat)(pCur / (pMax > 0.5 ? pMax : 4.32))
	               floorMarker:-1.0
	                   subText:socSub
	                  subColor:rmc_temp_color(t.soc_dc)
	                    accent:accent];

	double gCur = t.gpu_valid ? (double)t.gpu_cur_mhz : 0.0;
	double gMax = (t.gpu_valid && t.gpu_max_mhz > 0) ? (double)t.gpu_max_mhz : 1100.0;
	CGFloat gFloor = (t.gpu_min_mhz > 0 && gMax > 0) ? (CGFloat)((double)t.gpu_min_mhz / gMax) : -1.0;
	NSString *gpuSub = (t.gpu_min_mhz > 0)
	    ? [NSString stringWithFormat:@"下限 %dM", t.gpu_min_mhz]
	    : @"动态";
	[_gpuGauge updateValueText:(t.gpu_valid ? [NSString stringWithFormat:@"%d", t.gpu_cur_mhz] : @"--")
	                  progress:(CGFloat)(gCur / gMax)
	               floorMarker:gFloor
	                   subText:gpuSub
	                  subColor:(t.gpu_min_mhz > 0 ? rmc_magma() : rmc_cyan())
	                    accent:(t.gpu_min_mhz >= 700 ? rmc_crimson() : rmc_cyan())];

	_stripRPMVal.text = t.fan_valid
	    ? (t.fan_rpm > 0 ? [NSString stringWithFormat:@"%u RPM", t.fan_rpm] : @"待机")
	    : @"--";
	_stripRPMVal.textColor = (t.fan_rpm > 0) ? rmc_cyan() : [UIColor colorWithWhite:0.78 alpha:1.0];

	int battDc = t.fan_valid ? t.fan_batt_dc : t.batt_dc;
	if (battDc > -2000 && t.fan_batt_soc >= 0) {
		_stripBattVal.text = [NSString stringWithFormat:@"%.0f° · %d%%", (double)battDc / 10.0, t.fan_batt_soc];
	} else if (battDc > -2000) {
		_stripBattVal.text = [NSString stringWithFormat:@"%.1f°C", (double)battDc / 10.0];
	} else {
		_stripBattVal.text = @"--";
	}
	_stripBattVal.textColor = rmc_temp_color(battDc);

	_stripRGBVal.text = t.rgb_valid ? rmc_rgb_mode_title(t.rgb_mode) : @"--";
	_stripRGBVal.textColor = (t.rgb_valid && t.rgb_mode > 0)
	    ? rmc_rgb_mode_accent(t.rgb_mode, t.rgb_color)
	    : [UIColor colorWithWhite:0.72 alpha:1.0];

	for (int i = 0; i < 4; i++) {
		[_modeCards[i] setModeSelected:(i == cfg.perf_mode)];
	}
	int vals[5] = { cfg.link_fan, cfg.link_rgb, cfg.diablo_fan_max, cfg.boot_restore, cfg.boot_safe_perf };
	for (int i = 0; i < 5; i++) {
		if (_optSwitches[i].on != (vals[i] != 0)) {
			[_optSwitches[i] setOn:(vals[i] != 0) animated:YES];
		}
	}
}

- (void)_modeCardTap:(RMCModeCard *)sender
{
	rw_perf_mode_t mode = (rw_perf_mode_t)rw_ctrl_clamp_int((int)sender.tag, 0, 3);
	rmc_haptic(UIImpactFeedbackStyleMedium);
	rw_control_cfg_t opt = [RMCDataStore shared].cfg;
	rw_control_apply_scene_preset(&opt, mode);
	const char *cliName = rw_control_scene_cli_name(mode);
	if (cliName != NULL) {
		[[RMCDataStore shared] runArgs:@[@"scene", [NSString stringWithUTF8String:cliName]] optimisticCfg:opt];
	}
}

- (void)_optSwitchChanged:(UISwitch *)sw
{
	static const char *const kKeys[5] = {
		"link_fan", "link_rgb", "diablo_fan_max", "boot_restore", "boot_safe_perf",
	};
	int idx = (int)sw.tag;
	if (idx < 0 || idx >= 5) return;
	rmc_haptic(UIImpactFeedbackStyleLight);
	rw_control_cfg_t opt = [RMCDataStore shared].cfg;
	int v = sw.on ? 1 : 0;
	switch (idx) {
	case 0: opt.link_fan = v; break;
	case 1: opt.link_rgb = v; break;
	case 2:
		opt.diablo_fan_max = v;
		if (opt.perf_mode == RW_PERF_DIABLO && opt.link_fan) {
			if (v) {
				opt.fan_policy = RW_FAN_POLICY_MANUAL;
				opt.fan_manual_duty = 100;
			} else {
				opt.fan_policy = RW_FAN_POLICY_AUTO;
			}
		}
		break;
	case 3: opt.boot_restore = v; break;
	case 4: opt.boot_safe_perf = v; break;
	}
	[[RMCDataStore shared] runArgs:@[@"opt", [NSString stringWithUTF8String:kKeys[idx]], v ? @"1" : @"0"] optimisticCfg:opt];
}

- (void)_navBadgeRefresh
{
	rmc_haptic(UIImpactFeedbackStyleLight);
	[[RMCDataStore shared] refreshNow];
}

@end

/* ---- Tab 2: 涡轮 (Cooling Fan Tachometer) ----------------------------------------------------- */

@interface RMCFanViewController : UIViewController
@end

@implementation RMCFanViewController {
	RMCAmbientBackdropView *_ambientView;
	UIScrollView *_scroll;
	RMCTurbineTachView *_tachView;
	UIProgressView *_socBar;
	UILabel *_socVal;
	UIProgressView *_battBar;
	UILabel *_battVal;
	UILabel *_runtimeLabel;
	RMCTileButton *_policyTiles[4];
	UILabel *_dutyBigLabel;
	UISlider *_dutySlider;
	BOOL _dragging;
	BOOL _visible;
}

- (void)viewDidLoad
{
	[super viewDidLoad];
	self.extendedLayoutIncludesOpaqueBars = YES;
	rmc_setup_nav_bar_badge(self, @"涡轮散热", @"23K MAX");
	_ambientView = rmc_attach_ambient_bg(self.view, rmc_cyan(), rmc_cobalt(), [UIColor colorWithRed:0.40 green:0.16 blue:0.88 alpha:1.0]);

	_scroll = [[UIScrollView alloc] init];
	_scroll.translatesAutoresizingMaskIntoConstraints = NO;
	_scroll.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentAutomatic;
	_scroll.alwaysBounceVertical = YES;
	_scroll.showsVerticalScrollIndicator = NO;
	[self.view addSubview:_scroll];

	UIStackView *stack = [[UIStackView alloc] init];
	stack.translatesAutoresizingMaskIntoConstraints = NO;
	stack.axis = UILayoutConstraintAxisVertical;
	stack.spacing = 12.0;
	[_scroll addSubview:stack];

	[NSLayoutConstraint activateConstraints:@[
		[_scroll.topAnchor constraintEqualToAnchor:self.view.topAnchor],
		[_scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
		[_scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
		[_scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],

		[stack.topAnchor constraintEqualToAnchor:_scroll.contentLayoutGuide.topAnchor constant:6],
		[stack.bottomAnchor constraintEqualToAnchor:_scroll.contentLayoutGuide.bottomAnchor constant:-28],
		[stack.leadingAnchor constraintEqualToAnchor:_scroll.frameLayoutGuide.leadingAnchor constant:16],
		[stack.trailingAnchor constraintEqualToAnchor:_scroll.frameLayoutGuide.trailingAnchor constant:-16],
	]];

	/* 1. Centerpiece 270-deg RPM Tachometer Card (Pure Liquid Glass) */
	RMCGlassCard *tachCard = rmc_make_cockpit_card(26.0, nil);
	_tachView = [[RMCTurbineTachView alloc] init];
	[tachCard.contentView addSubview:_tachView];
	[NSLayoutConstraint activateConstraints:@[
		[_tachView.topAnchor constraintEqualToAnchor:tachCard.contentView.topAnchor constant:6],
		[_tachView.bottomAnchor constraintEqualToAnchor:tachCard.contentView.bottomAnchor constant:-8],
		[_tachView.centerXAnchor constraintEqualToAnchor:tachCard.contentView.centerXAnchor],
		[_tachView.widthAnchor constraintEqualToConstant:250],
		[_tachView.heightAnchor constraintEqualToConstant:222],
	]];
	[stack addArrangedSubview:tachCard];

	/* 2. Dual Thermal Bars Card (Pure Liquid Glass) */
	RMCGlassCard *thermCard = rmc_make_cockpit_card(22.0, nil);
	UIStackView *tStack = [[UIStackView alloc] init];
	tStack.translatesAutoresizingMaskIntoConstraints = NO;
	tStack.axis = UILayoutConstraintAxisVertical;
	tStack.spacing = 8.0;
	[thermCard.contentView addSubview:tStack];

	[tStack addArrangedSubview:[self _makeThermalRow:@"SoC 核心温度" barOut:&_socBar valOut:&_socVal tint:rmc_magma()]];
	[tStack addArrangedSubview:[self _makeThermalRow:@"电池温度 / 电量" barOut:&_battBar valOut:&_battVal tint:rmc_emerald()]];

	_runtimeLabel = [[UILabel alloc] init];
	_runtimeLabel.font = [UIFont monospacedDigitSystemFontOfSize:11.0 weight:UIFontWeightMedium];
	_runtimeLabel.textColor = [UIColor colorWithWhite:0.65 alpha:1.0];
	_runtimeLabel.textAlignment = NSTextAlignmentRight;
	_runtimeLabel.text = @"本次运行 0 分";
	[tStack addArrangedSubview:_runtimeLabel];

	[NSLayoutConstraint activateConstraints:@[
		[tStack.topAnchor constraintEqualToAnchor:thermCard.contentView.topAnchor constant:12],
		[tStack.bottomAnchor constraintEqualToAnchor:thermCard.contentView.bottomAnchor constant:-10],
		[tStack.leadingAnchor constraintEqualToAnchor:thermCard.contentView.leadingAnchor constant:16],
		[tStack.trailingAnchor constraintEqualToAnchor:thermCard.contentView.trailingAnchor constant:-16],
	]];
	[stack addArrangedSubview:thermCard];

	/* 3. 2x2 Fan Policy Tiles (Interactive Liquid Glass) */
	[stack addArrangedSubview:rmc_section_eyebrow(@"温控策略")];
	for (int i = 0; i < 4; i++) {
		RMCTileButton *tb = [[RMCTileButton alloc] initWithTitle:rmc_fan_policy_title((rw_fan_policy_t)i)
		                                                     sub:rmc_fan_policy_tag((rw_fan_policy_t)i)];
		tb.tag = i;
		[tb addTarget:self action:@selector(_policyTap:) forControlEvents:UIControlEventTouchUpInside];
		_policyTiles[i] = tb;
	}
	UIStackView *pRow0 = [[UIStackView alloc] initWithArrangedSubviews:@[_policyTiles[0], _policyTiles[1]]];
	pRow0.axis = UILayoutConstraintAxisHorizontal;
	pRow0.distribution = UIStackViewDistributionFillEqually;
	pRow0.spacing = 10.0;
	UIStackView *pRow1 = [[UIStackView alloc] initWithArrangedSubviews:@[_policyTiles[2], _policyTiles[3]]];
	pRow1.axis = UILayoutConstraintAxisHorizontal;
	pRow1.distribution = UIStackViewDistributionFillEqually;
	pRow1.spacing = 10.0;
	[stack addArrangedSubview:pRow0];
	[stack addArrangedSubview:pRow1];

	/* 4. Manual Throttle Card (Pure Liquid Glass + Capsule Glass Presets) */
	[stack addArrangedSubview:rmc_section_eyebrow(@"手动定速油门")];
	RMCGlassCard *slCard = rmc_make_cockpit_card(24.0, nil);

	UILabel *slTag = [[UILabel alloc] init];
	slTag.translatesAutoresizingMaskIntoConstraints = NO;
	slTag.text = @"目标占空比";
	slTag.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
	slTag.textColor = [UIColor colorWithWhite:0.78 alpha:1.0];
	[slCard.contentView addSubview:slTag];

	_dutyBigLabel = [[UILabel alloc] init];
	_dutyBigLabel.translatesAutoresizingMaskIntoConstraints = NO;
	_dutyBigLabel.text = @"75%";
	_dutyBigLabel.font = [UIFont monospacedDigitSystemFontOfSize:22.0 weight:UIFontWeightBold];
	_dutyBigLabel.textColor = rmc_cyan();
	[slCard.contentView addSubview:_dutyBigLabel];

	_dutySlider = [[UISlider alloc] init];
	_dutySlider.translatesAutoresizingMaskIntoConstraints = NO;
	_dutySlider.minimumValue = (float)RW_FAN_DUTY_MIN_RUN;
	_dutySlider.maximumValue = (float)RW_FAN_DUTY_MAX;
	_dutySlider.minimumTrackTintColor = rmc_cyan();
	_dutySlider.maximumTrackTintColor = [UIColor colorWithWhite:1.0 alpha:0.18];
	[_dutySlider addTarget:self action:@selector(_dutyChanged:) forControlEvents:UIControlEventValueChanged];
	[_dutySlider addTarget:self action:@selector(_dutyCommit:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
	[slCard.contentView addSubview:_dutySlider];

	UIStackView *presetRow = [[UIStackView alloc] init];
	presetRow.translatesAutoresizingMaskIntoConstraints = NO;
	presetRow.axis = UILayoutConstraintAxisHorizontal;
	presetRow.distribution = UIStackViewDistributionFillEqually;
	presetRow.spacing = 8.0;
	static const int kPresets[3] = { 45, 75, 100 };
	static NSString *const kPresetLabels[3] = { @"45% 静音", @"75% 平衡", @"100% 满转" };
	for (int i = 0; i < 3; i++) {
		UIButton *b = rmc_make_glass_button(kPresetLabels[i], nil, 12.5, NO,
		    [UIColor whiteColor], (i == 2 ? rmc_crimson() : nil), 18.0, YES,
		    UIControlContentHorizontalAlignmentCenter);
		b.tag = kPresets[i];
		[b.heightAnchor constraintEqualToConstant:36].active = YES;
		[b addTarget:self action:@selector(_presetTap:) forControlEvents:UIControlEventTouchUpInside];
		[presetRow addArrangedSubview:b];
	}
	[slCard.contentView addSubview:presetRow];

	[NSLayoutConstraint activateConstraints:@[
		[slTag.topAnchor constraintEqualToAnchor:slCard.contentView.topAnchor constant:13],
		[slTag.leadingAnchor constraintEqualToAnchor:slCard.contentView.leadingAnchor constant:16],
		[_dutyBigLabel.centerYAnchor constraintEqualToAnchor:slTag.centerYAnchor],
		[_dutyBigLabel.trailingAnchor constraintEqualToAnchor:slCard.contentView.trailingAnchor constant:-16],

		[_dutySlider.topAnchor constraintEqualToAnchor:_dutyBigLabel.bottomAnchor constant:8],
		[_dutySlider.leadingAnchor constraintEqualToAnchor:slCard.contentView.leadingAnchor constant:16],
		[_dutySlider.trailingAnchor constraintEqualToAnchor:slCard.contentView.trailingAnchor constant:-16],

		[presetRow.topAnchor constraintEqualToAnchor:_dutySlider.bottomAnchor constant:11],
		[presetRow.leadingAnchor constraintEqualToAnchor:slCard.contentView.leadingAnchor constant:14],
		[presetRow.trailingAnchor constraintEqualToAnchor:slCard.contentView.trailingAnchor constant:-14],
		[presetRow.bottomAnchor constraintEqualToAnchor:slCard.contentView.bottomAnchor constant:-13],
	]];
	[stack addArrangedSubview:slCard];

	[[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(_refreshUI) name:kRMCDataUpdated object:nil];
	[[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(_appStateChanged) name:UIApplicationWillResignActiveNotification object:nil];
	[[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(_appStateChanged) name:UIApplicationDidBecomeActiveNotification object:nil];
	[self _refreshUI];
}

- (UIView *)_makeThermalRow:(NSString *)title barOut:(UIProgressView *__strong *)barOut valOut:(UILabel *__strong *)valOut tint:(UIColor *)tint
{
	UIView *box = [[UIView alloc] init];
	box.translatesAutoresizingMaskIntoConstraints = NO;
	UILabel *k = [[UILabel alloc] init];
	k.translatesAutoresizingMaskIntoConstraints = NO;
	k.text = title;
	k.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
	k.textColor = [UIColor colorWithWhite:0.78 alpha:1.0];
	UILabel *v = [[UILabel alloc] init];
	v.translatesAutoresizingMaskIntoConstraints = NO;
	v.text = @"--";
	v.font = [UIFont monospacedDigitSystemFontOfSize:13.0 weight:UIFontWeightBold];
	v.textColor = tint;
	UIProgressView *bar = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
	bar.translatesAutoresizingMaskIntoConstraints = NO;
	bar.progressTintColor = tint;
	bar.trackTintColor = [UIColor colorWithWhite:1.0 alpha:0.10];
	bar.layer.cornerRadius = 3.0;
	bar.clipsToBounds = YES;
	[box addSubview:k];
	[box addSubview:v];
	[box addSubview:bar];
	[NSLayoutConstraint activateConstraints:@[
		[k.topAnchor constraintEqualToAnchor:box.topAnchor],
		[k.leadingAnchor constraintEqualToAnchor:box.leadingAnchor],
		[v.centerYAnchor constraintEqualToAnchor:k.centerYAnchor],
		[v.trailingAnchor constraintEqualToAnchor:box.trailingAnchor],
		[bar.topAnchor constraintEqualToAnchor:k.bottomAnchor constant:6],
		[bar.leadingAnchor constraintEqualToAnchor:box.leadingAnchor],
		[bar.trailingAnchor constraintEqualToAnchor:box.trailingAnchor],
		[bar.heightAnchor constraintEqualToConstant:5.5],
		[bar.bottomAnchor constraintEqualToAnchor:box.bottomAnchor],
	]];
	*barOut = bar;
	*valOut = v;
	return box;
}

- (void)viewWillAppear:(BOOL)animated
{
	[super viewWillAppear:animated];
	_visible = YES;
	[self _appStateChanged];
	[self _refreshUI];
}

- (void)viewWillDisappear:(BOOL)animated
{
	[super viewWillDisappear:animated];
	_visible = NO;
	[_tachView setAnimationsAllowed:NO];
}

- (void)_appStateChanged
{
	BOOL active = ([UIApplication sharedApplication].applicationState == UIApplicationStateActive);
	[_tachView setAnimationsAllowed:(_visible && active)];
}

- (void)dealloc
{
	[[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)_refreshUI
{
	rw_control_cfg_t cfg = [RMCDataStore shared].cfg;
	rw_control_telem_t t = [RMCDataStore shared].telem;
	BOOL spinning = (t.fan_running || t.fan_rpm > 0);
	UIColor *accent = (t.fan_rpm >= 18000) ? rmc_crimson() : (spinning ? rmc_cyan() : [UIColor colorWithWhite:0.65 alpha:1.0]);
	[_ambientView updatePrimary:(spinning ? accent : rmc_cobalt())
	                  secondary:(spinning ? rmc_cobalt() : [UIColor colorWithRed:0.14 green:0.28 blue:0.56 alpha:1.0])
	                   tertiary:(t.fan_rpm >= 18000 ? rmc_crimson() : [UIColor colorWithRed:0.32 green:0.18 blue:0.78 alpha:1.0])];

	NSString *statusText = @"待机停转";
	if (!t.fan_valid || !t.fan_ready) statusText = @"风扇离线";
	else if (t.fan_broken || t.fan_stalled) statusText = @"硬件异常";
	else if (t.fan_dark_pause) statusText = @"息屏暂挂";
	else if (spinning) statusText = [NSString stringWithFormat:@"%@ · %d%%", rmc_fan_policy_title((rw_fan_policy_t)cfg.fan_policy), t.fan_duty];
	else if (cfg.fan_policy == RW_FAN_POLICY_QUIET || cfg.fan_policy == RW_FAN_POLICY_AUTO) statusText = @"温控待命";

	[_tachView updateRPM:t.fan_rpm duty:t.fan_duty statusText:statusText accent:accent active:spinning];

	int socDc = (t.fan_valid && t.fan_soc_dc > -2000) ? t.fan_soc_dc : t.soc_dc;
	int battDc = (t.fan_valid && t.fan_batt_dc > -2000) ? t.fan_batt_dc : t.batt_dc;
	if (socDc > -2000) {
		_socVal.text = [NSString stringWithFormat:@"%.1f°C", (double)socDc / 10.0];
		_socVal.textColor = rmc_temp_color(socDc);
		_socBar.progressTintColor = rmc_temp_color(socDc);
		_socBar.progress = (float)rw_ctrl_clamp_int(socDc - 200, 0, 700) / 700.0f;
	}
	if (battDc > -2000) {
		_battVal.text = (t.fan_batt_soc >= 0)
		    ? [NSString stringWithFormat:@"%.1f°C · %d%%", (double)battDc / 10.0, t.fan_batt_soc]
		    : [NSString stringWithFormat:@"%.1f°C", (double)battDc / 10.0];
		_battVal.textColor = rmc_temp_color(battDc);
		_battBar.progressTintColor = rmc_temp_color(battDc);
		_battBar.progress = (float)rw_ctrl_clamp_int(battDc - 150, 0, 380) / 380.0f;
	}
	_runtimeLabel.text = [NSString stringWithFormat:@"累计运行 %u 分 · %@", t.fan_spin_min, t.fan_chgr ? @"快充中" : @"电池供电"];

	for (int i = 0; i < 4; i++) {
		UIColor *c = (i == 0) ? [UIColor colorWithWhite:0.65 alpha:1.0] : (i == 3 ? rmc_crimson() : rmc_cyan());
		[_policyTiles[i] setTileSelected:(i == cfg.fan_policy) accent:c];
	}
	if (!_dragging) {
		_dutySlider.value = (float)rw_ctrl_clamp_int(cfg.fan_manual_duty, RW_FAN_DUTY_MIN_RUN, RW_FAN_DUTY_MAX);
		_dutyBigLabel.text = [NSString stringWithFormat:@"%d%%", cfg.fan_manual_duty];
	}
}

- (void)_policyTap:(RMCTileButton *)sender
{
	rw_fan_policy_t pol = (rw_fan_policy_t)rw_ctrl_clamp_int((int)sender.tag, 0, 3);
	rmc_haptic(UIImpactFeedbackStyleLight);
	rw_control_cfg_t opt = [RMCDataStore shared].cfg;
	opt.fan_policy = (int)pol;
	const char *pname = rw_control_fan_policy_cli_name(pol);
	if (pname == NULL) return;
	if (pol == RW_FAN_POLICY_MANUAL) {
		[[RMCDataStore shared] runArgs:@[@"fan", @"manual", [NSString stringWithFormat:@"%d", opt.fan_manual_duty]] optimisticCfg:opt];
	} else {
		[[RMCDataStore shared] runArgs:@[@"fan", [NSString stringWithUTF8String:pname]] optimisticCfg:opt];
	}
}

- (void)_dutyChanged:(UISlider *)sl
{
	_dragging = YES;
	int duty = rw_ctrl_clamp_int((int)(sl.value + 0.5f), RW_FAN_DUTY_MIN_RUN, RW_FAN_DUTY_MAX);
	_dutyBigLabel.text = [NSString stringWithFormat:@"%d%%", duty];
}

- (void)_dutyCommit:(UISlider *)sl
{
	_dragging = NO;
	int duty = rw_ctrl_clamp_int((int)(sl.value + 0.5f), RW_FAN_DUTY_MIN_RUN, RW_FAN_DUTY_MAX);
	rmc_haptic(UIImpactFeedbackStyleMedium);
	rw_control_cfg_t opt = [RMCDataStore shared].cfg;
	opt.fan_policy = RW_FAN_POLICY_MANUAL;
	opt.fan_manual_duty = duty;
	[[RMCDataStore shared] runArgs:@[@"fan", @"manual", [NSString stringWithFormat:@"%d", duty]] optimisticCfg:opt];
}

- (void)_presetTap:(UIButton *)btn
{
	int duty = rw_ctrl_clamp_int((int)btn.tag, RW_FAN_DUTY_MIN_RUN, RW_FAN_DUTY_MAX);
	rmc_haptic(UIImpactFeedbackStyleMedium);
	rw_control_cfg_t opt = [RMCDataStore shared].cfg;
	opt.fan_policy = RW_FAN_POLICY_MANUAL;
	opt.fan_manual_duty = duty;
	_dutySlider.value = (float)duty;
	_dutyBigLabel.text = [NSString stringWithFormat:@"%d%%", duty];
	[[RMCDataStore shared] runArgs:@[@"fan", @"manual", [NSString stringWithFormat:@"%d", duty]] optimisticCfg:opt];
}

- (void)_navBadgeRefresh
{
	rmc_haptic(UIImpactFeedbackStyleLight);
	[[RMCDataStore shared] refreshNow];
}

@end

/* ---- Tab 3: 光效 (RedMagic Chassis Matrix Studio) --------------------------------------------- */

@interface RMCRGBViewController : UIViewController <UIColorPickerViewControllerDelegate>
@end

static const uint32_t kRMCSwatches[7] = {
	0xF00020u, 0x00D6FDu, 0x1CE88Au, 0xB026FFu, 0xFF7A18u, 0x2D8CFFu, 0xFFFFFFu,
};

@implementation RMCRGBViewController {
	RMCAmbientBackdropView *_ambientView;
	UIScrollView *_scroll;
	RMCRGBChassisView *_chassisView;
	UILabel *_chipBadge;
	UIButton *_zonePills[3];
	UIButton *_masterBtn;
	RMCTileButton *_modeTiles[6];
	UIButton *_swatchBtns[7];
	UIView *_swatchDots[7];
	UILabel *_hexLabel;
	UILabel *_brightLabel;
	UISlider *_brightSlider;
	UISegmentedControl *_imaxSeg;
	BOOL _dragging;
	BOOL _visible;
	uint64_t _pickerLastMs;
}

- (void)viewDidLoad
{
	[super viewDidLoad];
	self.extendedLayoutIncludesOpaqueBars = YES;
	rmc_setup_nav_bar_badge(self, @"光效矩阵", @"AW22127");
	_ambientView = rmc_attach_ambient_bg(self.view, rmc_crimson(), rmc_cyan(), [UIColor colorWithRed:0.58 green:0.14 blue:0.86 alpha:1.0]);

	_scroll = [[UIScrollView alloc] init];
	_scroll.translatesAutoresizingMaskIntoConstraints = NO;
	_scroll.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentAutomatic;
	_scroll.alwaysBounceVertical = YES;
	_scroll.showsVerticalScrollIndicator = NO;
	[self.view addSubview:_scroll];

	UIStackView *stack = [[UIStackView alloc] init];
	stack.translatesAutoresizingMaskIntoConstraints = NO;
	stack.axis = UILayoutConstraintAxisVertical;
	stack.spacing = 14.0;
	[_scroll addSubview:stack];

	[NSLayoutConstraint activateConstraints:@[
		[_scroll.topAnchor constraintEqualToAnchor:self.view.topAnchor],
		[_scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
		[_scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
		[_scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],

		[stack.topAnchor constraintEqualToAnchor:_scroll.contentLayoutGuide.topAnchor constant:8],
		[stack.bottomAnchor constraintEqualToAnchor:_scroll.contentLayoutGuide.bottomAnchor constant:-28],
		[stack.leadingAnchor constraintEqualToAnchor:_scroll.frameLayoutGuide.leadingAnchor constant:16],
		[stack.trailingAnchor constraintEqualToAnchor:_scroll.frameLayoutGuide.trailingAnchor constant:-16],
	]];

	/* 1. Interactive RedMagic 10 Pro Rear-Chassis Stage (Pure Liquid Glass) */
	RMCGlassCard *stageCard = rmc_make_cockpit_card(26.0, nil);
	_chassisView = [[RMCRGBChassisView alloc] init];
	__weak typeof(self) weakSelf = self;
	_chassisView.onZoneTapped = ^(int zoneBit) {
		[weakSelf _toggleZoneBit:zoneBit];
	};
	[stageCard.contentView addSubview:_chassisView];

	UIStackView *sideCol = [[UIStackView alloc] init];
	sideCol.translatesAutoresizingMaskIntoConstraints = NO;
	sideCol.axis = UILayoutConstraintAxisVertical;
	sideCol.spacing = 10.0;
	[stageCard.contentView addSubview:sideCol];

	_chipBadge = [[UILabel alloc] init];
	_chipBadge.font = [UIFont monospacedSystemFontOfSize:11.0 weight:UIFontWeightBold];
	_chipBadge.textColor = rmc_emerald();
	_chipBadge.text = @"● 矩阵在线";
	[sideCol addArrangedSubview:_chipBadge];

	UILabel *tapHint = [[UILabel alloc] init];
	tapHint.text = @"点按机身光区或右侧开关";
	tapHint.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightMedium];
	tapHint.textColor = [UIColor colorWithWhite:0.65 alpha:1.0];
	tapHint.numberOfLines = 2;
	[sideCol addArrangedSubview:tapHint];

	static NSString *const kZTitles[3] = { @"电竞肩键", @"风扇灯环", @"红魔铭牌" };
	for (int i = 0; i < 3; i++) {
		UIButton *zp = rmc_make_glass_button(kZTitles[i], nil, 13.0, NO,
		    [UIColor whiteColor], nil, 19.0, YES,
		    UIControlContentHorizontalAlignmentLeft);
		zp.tag = (1 << i);
		[zp.heightAnchor constraintEqualToConstant:38].active = YES;
		[zp addTarget:self action:@selector(_zonePillTap:) forControlEvents:UIControlEventTouchUpInside];
		_zonePills[i] = zp;
		[sideCol addArrangedSubview:zp];
	}

	UIView *spacer = [[UIView alloc] init];
	[spacer setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisVertical];
	[sideCol addArrangedSubview:spacer];

	_masterBtn = rmc_make_glass_button(@"一键开启光效", nil, 13.0, YES,
	    [UIColor whiteColor], rmc_crimson(), 20.0, YES,
	    UIControlContentHorizontalAlignmentCenter);
	[_masterBtn.heightAnchor constraintEqualToConstant:40].active = YES;
	[_masterBtn addTarget:self action:@selector(_masterTap) forControlEvents:UIControlEventTouchUpInside];
	[sideCol addArrangedSubview:_masterBtn];

	[NSLayoutConstraint activateConstraints:@[
		[_chassisView.topAnchor constraintEqualToAnchor:stageCard.contentView.topAnchor constant:12],
		[_chassisView.bottomAnchor constraintEqualToAnchor:stageCard.contentView.bottomAnchor constant:-12],
		[_chassisView.leadingAnchor constraintEqualToAnchor:stageCard.contentView.leadingAnchor constant:14],
		[_chassisView.widthAnchor constraintEqualToConstant:134],
		[_chassisView.heightAnchor constraintEqualToConstant:280],

		[sideCol.leadingAnchor constraintEqualToAnchor:_chassisView.trailingAnchor constant:14],
		[sideCol.trailingAnchor constraintEqualToAnchor:stageCard.contentView.trailingAnchor constant:-16],
		[sideCol.topAnchor constraintEqualToAnchor:stageCard.contentView.topAnchor constant:20],
		[sideCol.bottomAnchor constraintEqualToAnchor:stageCard.contentView.bottomAnchor constant:-18],
	]];
	[stack addArrangedSubview:stageCard];

	/* 2. 2x3 Lighting Effect Grid (Interactive Liquid Glass) */
	[stack addArrangedSubview:rmc_section_eyebrow(@"动态光效")];
	for (int i = 0; i < 6; i++) {
		RMCTileButton *mt = [[RMCTileButton alloc] initWithTitle:rmc_rgb_mode_title(i) sub:nil];
		mt.tag = i;
		[mt addTarget:self action:@selector(_modeTap:) forControlEvents:UIControlEventTouchUpInside];
		_modeTiles[i] = mt;
	}
	UIStackView *mRow0 = [[UIStackView alloc] initWithArrangedSubviews:@[_modeTiles[0], _modeTiles[1], _modeTiles[2]]];
	mRow0.axis = UILayoutConstraintAxisHorizontal;
	mRow0.distribution = UIStackViewDistributionFillEqually;
	mRow0.spacing = 9.0;
	UIStackView *mRow1 = [[UIStackView alloc] initWithArrangedSubviews:@[_modeTiles[3], _modeTiles[4], _modeTiles[5]]];
	mRow1.axis = UILayoutConstraintAxisHorizontal;
	mRow1.distribution = UIStackViewDistributionFillEqually;
	mRow1.spacing = 9.0;
	[stack addArrangedSubview:mRow0];
	[stack addArrangedSubview:mRow1];

	/* 3. Color Swatches + Picker + Brightness + IMAX Card (Pure Liquid Glass) */
	[stack addArrangedSubview:rmc_section_eyebrow(@"色彩与功率")];
	RMCGlassCard *cpCard = rmc_make_cockpit_card(24.0, nil);
	UIStackView *cpStack = [[UIStackView alloc] init];
	cpStack.translatesAutoresizingMaskIntoConstraints = NO;
	cpStack.axis = UILayoutConstraintAxisVertical;
	cpStack.spacing = 14.0;
	[cpCard.contentView addSubview:cpStack];

	UIStackView *swRow = [[UIStackView alloc] init];
	swRow.axis = UILayoutConstraintAxisHorizontal;
	swRow.distribution = UIStackViewDistributionEqualSpacing;
	swRow.alignment = UIStackViewAlignmentCenter;
	for (int i = 0; i < 7; i++) {
		UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
		b.translatesAutoresizingMaskIntoConstraints = NO;
		b.tag = i;
		b.backgroundColor = rmc_color_from_rgb24(kRMCSwatches[i]);
		b.layer.cornerRadius = 15.0;
		[b.widthAnchor constraintEqualToConstant:30].active = YES;
		[b.heightAnchor constraintEqualToConstant:30].active = YES;
		[b addTarget:self action:@selector(_swatchTap:) forControlEvents:UIControlEventTouchUpInside];

		UIView *dot = [[UIView alloc] init];
		dot.translatesAutoresizingMaskIntoConstraints = NO;
		dot.userInteractionEnabled = NO;
		dot.layer.cornerRadius = 3.5;
		dot.backgroundColor = (kRMCSwatches[i] == 0xFFFFFFu)
		    ? [UIColor colorWithRed:0.06 green:0.08 blue:0.12 alpha:0.92]
		    : [UIColor whiteColor];
		dot.hidden = YES;
		[b addSubview:dot];
		[NSLayoutConstraint activateConstraints:@[
			[dot.centerXAnchor constraintEqualToAnchor:b.centerXAnchor],
			[dot.centerYAnchor constraintEqualToAnchor:b.centerYAnchor],
			[dot.widthAnchor constraintEqualToConstant:7.0],
			[dot.heightAnchor constraintEqualToConstant:7.0],
		]];
		_swatchDots[i] = dot;
		_swatchBtns[i] = b;
		[swRow addArrangedSubview:b];
	}
	UIButton *pickBtn = rmc_make_glass_button(nil,
	    rmc_symbol(@"paintpalette.fill", @"eyedropper", 15.0, UIImageSymbolWeightBold),
	    14.0, NO, [UIColor whiteColor], nil, 17.0, YES,
	    UIControlContentHorizontalAlignmentCenter);
	[pickBtn.widthAnchor constraintEqualToConstant:34].active = YES;
	[pickBtn.heightAnchor constraintEqualToConstant:34].active = YES;
	[pickBtn addTarget:self action:@selector(_openPicker) forControlEvents:UIControlEventTouchUpInside];
	[swRow addArrangedSubview:pickBtn];
	[cpStack addArrangedSubview:swRow];

	UIView *bRow = [[UIView alloc] init];
	bRow.translatesAutoresizingMaskIntoConstraints = NO;
	UILabel *bTag = [[UILabel alloc] init];
	bTag.translatesAutoresizingMaskIntoConstraints = NO;
	bTag.text = @"亮度";
	bTag.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
	bTag.textColor = [UIColor colorWithWhite:0.80 alpha:1.0];
	_hexLabel = [[UILabel alloc] init];
	_hexLabel.translatesAutoresizingMaskIntoConstraints = NO;
	_hexLabel.font = [UIFont monospacedSystemFontOfSize:12.0 weight:UIFontWeightBold];
	_hexLabel.textColor = [UIColor colorWithWhite:0.68 alpha:1.0];
	_brightLabel = [[UILabel alloc] init];
	_brightLabel.translatesAutoresizingMaskIntoConstraints = NO;
	_brightLabel.font = [UIFont monospacedDigitSystemFontOfSize:14.0 weight:UIFontWeightBold];
	_brightLabel.textColor = [UIColor whiteColor];
	_brightSlider = [[UISlider alloc] init];
	_brightSlider.translatesAutoresizingMaskIntoConstraints = NO;
	_brightSlider.minimumValue = 0.0f;
	_brightSlider.maximumValue = 255.0f;
	_brightSlider.minimumTrackTintColor = rmc_crimson();
	_brightSlider.maximumTrackTintColor = [UIColor colorWithWhite:1.0 alpha:0.18];
	[_brightSlider addTarget:self action:@selector(_brightChanged:) forControlEvents:UIControlEventValueChanged];
	[_brightSlider addTarget:self action:@selector(_brightCommit:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
	[bRow addSubview:bTag];
	[bRow addSubview:_hexLabel];
	[bRow addSubview:_brightLabel];
	[bRow addSubview:_brightSlider];
	[NSLayoutConstraint activateConstraints:@[
		[bTag.topAnchor constraintEqualToAnchor:bRow.topAnchor],
		[bTag.leadingAnchor constraintEqualToAnchor:bRow.leadingAnchor],
		[_hexLabel.centerYAnchor constraintEqualToAnchor:bTag.centerYAnchor],
		[_hexLabel.leadingAnchor constraintEqualToAnchor:bTag.trailingAnchor constant:10],
		[_brightLabel.centerYAnchor constraintEqualToAnchor:bTag.centerYAnchor],
		[_brightLabel.trailingAnchor constraintEqualToAnchor:bRow.trailingAnchor],
		[_brightSlider.topAnchor constraintEqualToAnchor:bTag.bottomAnchor constant:8],
		[_brightSlider.leadingAnchor constraintEqualToAnchor:bRow.leadingAnchor],
		[_brightSlider.trailingAnchor constraintEqualToAnchor:bRow.trailingAnchor],
		[_brightSlider.bottomAnchor constraintEqualToAnchor:bRow.bottomAnchor],
	]];
	[cpStack addArrangedSubview:bRow];

	_imaxSeg = [[UISegmentedControl alloc] initWithItems:@[@"节能 20mA", @"标准 40mA", @"高亮 55mA"]];
	[_imaxSeg addTarget:self action:@selector(_imaxChanged:) forControlEvents:UIControlEventValueChanged];
	[cpStack addArrangedSubview:_imaxSeg];

	[NSLayoutConstraint activateConstraints:@[
		[cpStack.topAnchor constraintEqualToAnchor:cpCard.contentView.topAnchor constant:16],
		[cpStack.bottomAnchor constraintEqualToAnchor:cpCard.contentView.bottomAnchor constant:-16],
		[cpStack.leadingAnchor constraintEqualToAnchor:cpCard.contentView.leadingAnchor constant:16],
		[cpStack.trailingAnchor constraintEqualToAnchor:cpCard.contentView.trailingAnchor constant:-16],
	]];
	[stack addArrangedSubview:cpCard];

	[[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(_refreshUI) name:kRMCDataUpdated object:nil];
	[[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(_appStateChanged) name:UIApplicationWillResignActiveNotification object:nil];
	[[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(_appStateChanged) name:UIApplicationDidBecomeActiveNotification object:nil];
	[self _refreshUI];
}

- (void)viewWillAppear:(BOOL)animated
{
	[super viewWillAppear:animated];
	_visible = YES;
	[self _appStateChanged];
	[self _refreshUI];
}

- (void)viewWillDisappear:(BOOL)animated
{
	[super viewWillDisappear:animated];
	_visible = NO;
	[_chassisView setAnimationsAllowed:NO];
}

- (void)_appStateChanged
{
	BOOL active = ([UIApplication sharedApplication].applicationState == UIApplicationStateActive);
	[_chassisView setAnimationsAllowed:(_visible && active)];
}

- (void)dealloc
{
	[[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)_commitRGB:(rw_control_cfg_t)opt
{
	rw_control_cfg_clamp(&opt);
	NSArray<NSString *> *args = @[
		@"rgb",
		[NSString stringWithFormat:@"%d", opt.rgb_mode],
		[NSString stringWithFormat:@"%06x", (unsigned)(opt.rgb_color & 0x00FFFFFFu)],
		[NSString stringWithFormat:@"%d", opt.rgb_bright],
		[NSString stringWithFormat:@"%d", opt.rgb_zones],
		[NSString stringWithFormat:@"%d", opt.rgb_imax],
	];
	[[RMCDataStore shared] runArgs:args optimisticCfg:opt];
}

- (void)_refreshUI
{
	rw_control_cfg_t cfg = [RMCDataStore shared].cfg;
	rw_control_telem_t t = [RMCDataStore shared].telem;
	BOOL on = (cfg.rgb_mode != 0 && cfg.rgb_bright > 0 && cfg.rgb_zones != 0);
	UIColor *accent = on ? rmc_rgb_mode_accent(cfg.rgb_mode, cfg.rgb_color) : rmc_crimson();
	[_ambientView updatePrimary:(on ? accent : [UIColor colorWithRed:0.42 green:0.12 blue:0.26 alpha:1.0])
	                  secondary:(cfg.rgb_mode == 4 ? rmc_cyan() : (cfg.rgb_mode == 5 ? [UIColor colorWithRed:0.66 green:0.18 blue:1.0 alpha:1.0] : rmc_cobalt()))
	                   tertiary:(on ? accent : [UIColor colorWithRed:0.30 green:0.12 blue:0.52 alpha:1.0])];
	[_chassisView updateRGBMode:cfg.rgb_mode color:cfg.rgb_color bright:cfg.rgb_bright zones:cfg.rgb_zones];

	if (!t.rgb_valid || !t.rgb_ready) {
		_chipBadge.text = @"● 控制器离线";
		_chipBadge.textColor = [UIColor colorWithWhite:0.55 alpha:1.0];
	} else if (t.rgb_broken || t.rgb_errs > 0) {
		_chipBadge.text = [NSString stringWithFormat:@"● 异常 (err=%u)", t.rgb_errs];
		_chipBadge.textColor = rmc_crimson();
	} else if (t.rgb_dark_pause) {
		_chipBadge.text = @"● 息屏省电";
		_chipBadge.textColor = rmc_magma();
	} else {
		_chipBadge.text = [NSString stringWithFormat:@"● 0x%02X 在线", t.rgb_chip];
		_chipBadge.textColor = rmc_emerald();
	}

	static NSString *const kZNames[3] = { @"电竞肩键", @"风扇灯环", @"红魔铭牌" };
	for (int i = 0; i < 3; i++) {
		BOOL active = ((cfg.rgb_zones & (1 << i)) != 0);
		NSString *prefix = active ? @"●  " : @"○  ";
		rmc_update_glass_button(_zonePills[i],
		    [prefix stringByAppendingString:kZNames[i]],
		    nil, 13.0, NO,
		    active ? [UIColor whiteColor] : [UIColor colorWithWhite:0.66 alpha:1.0],
		    active ? accent : nil,
		    19.0, YES, UIControlContentHorizontalAlignmentLeft);
	}

	rmc_update_glass_button(_masterBtn,
	    on ? @"关闭全部光效" : @"一键开启光效",
	    nil, 13.0, !on,
	    [UIColor whiteColor],
	    on ? nil : rmc_crimson(),
	    20.0, YES, UIControlContentHorizontalAlignmentCenter);

	for (int i = 0; i < 6; i++) {
		[_modeTiles[i] setTileSelected:(i == cfg.rgb_mode) accent:rmc_rgb_mode_accent(i, cfg.rgb_color)];
	}
	for (int i = 0; i < 7; i++) {
		BOOL match = ((cfg.rgb_color & 0x00FFFFFFu) == kRMCSwatches[i]);
		UIColor *swCol = rmc_color_from_rgb24(kRMCSwatches[i]);
		_swatchBtns[i].layer.shadowColor = match ? swCol.CGColor : [UIColor clearColor].CGColor;
		_swatchBtns[i].layer.shadowRadius = match ? 7.0 : 0.0;
		_swatchBtns[i].layer.shadowOpacity = match ? 0.85f : 0.0f;
		_swatchBtns[i].layer.shadowOffset = CGSizeZero;
		_swatchBtns[i].transform = match ? CGAffineTransformMakeScale(1.16, 1.16) : CGAffineTransformIdentity;
		_swatchDots[i].hidden = !match;
	}
	_hexLabel.text = [NSString stringWithFormat:@"#%06X", (unsigned)(cfg.rgb_color & 0x00FFFFFFu)];
	if (!_dragging) {
		_brightSlider.value = (float)cfg.rgb_bright;
		_brightLabel.text = [NSString stringWithFormat:@"%d%%", (cfg.rgb_bright * 100 + 127) / 255];
	}
	_brightSlider.minimumTrackTintColor = rmc_color_from_rgb24(cfg.rgb_color);

	NSInteger segIdx = (cfg.rgb_imax <= 5) ? 0 : ((cfg.rgb_imax >= 11) ? 2 : 1);
	if (_imaxSeg.selectedSegmentIndex != segIdx) {
		_imaxSeg.selectedSegmentIndex = segIdx;
	}
}

- (void)_toggleZoneBit:(int)bit
{
	rmc_haptic(UIImpactFeedbackStyleLight);
	rw_control_cfg_t opt = [RMCDataStore shared].cfg;
	opt.rgb_zones ^= bit;
	[self _commitRGB:opt];
}

- (void)_zonePillTap:(UIButton *)sender
{
	[self _toggleZoneBit:(int)sender.tag];
}

- (void)_masterTap
{
	rmc_haptic(UIImpactFeedbackStyleMedium);
	rw_control_cfg_t opt = [RMCDataStore shared].cfg;
	BOOL on = (opt.rgb_mode != 0 && opt.rgb_bright > 0 && opt.rgb_zones != 0);
	if (on) {
		opt.rgb_mode = 0;
	} else {
		opt.rgb_mode = 4; /* 电竞流光 */
		if (opt.rgb_bright < 180) opt.rgb_bright = 200;
		if (opt.rgb_zones == 0) opt.rgb_zones = RW_RGB_ZONE_ALL;
	}
	[self _commitRGB:opt];
}

- (void)_modeTap:(RMCTileButton *)sender
{
	rmc_haptic(UIImpactFeedbackStyleLight);
	rw_control_cfg_t opt = [RMCDataStore shared].cfg;
	opt.rgb_mode = rw_ctrl_clamp_int((int)sender.tag, 0, 5);
	if (opt.rgb_mode > 0 && opt.rgb_bright == 0) {
		opt.rgb_bright = RW_RGB_DEFAULT_BRIGHT;
	}
	[self _commitRGB:opt];
}

- (void)_swatchTap:(UIButton *)sender
{
	if (sender.tag < 0 || sender.tag >= 7) return;
	rmc_haptic(UIImpactFeedbackStyleLight);
	rw_control_cfg_t opt = [RMCDataStore shared].cfg;
	opt.rgb_color = kRMCSwatches[sender.tag];
	if (opt.rgb_mode == 0) opt.rgb_mode = 1;
	[self _commitRGB:opt];
}

- (void)_openPicker
{
	rw_control_cfg_t cfg = [RMCDataStore shared].cfg;
	UIColorPickerViewController *picker = [[UIColorPickerViewController alloc] init];
	picker.title = @"自定义色彩";
	picker.supportsAlpha = NO;
	picker.selectedColor = rmc_color_from_rgb24(cfg.rgb_color);
	picker.delegate = self;
	[self presentViewController:picker animated:YES completion:nil];
}

- (void)_brightChanged:(UISlider *)sl
{
	_dragging = YES;
	int b = rw_ctrl_clamp_int((int)(sl.value + 0.5f), 0, 255);
	_brightLabel.text = [NSString stringWithFormat:@"%d%%", (b * 100 + 127) / 255];
}

- (void)_brightCommit:(UISlider *)sl
{
	_dragging = NO;
	int b = rw_ctrl_clamp_int((int)(sl.value + 0.5f), 0, 255);
	rmc_haptic(UIImpactFeedbackStyleLight);
	rw_control_cfg_t opt = [RMCDataStore shared].cfg;
	opt.rgb_bright = b;
	[self _commitRGB:opt];
}

- (void)_imaxChanged:(UISegmentedControl *)seg
{
	static const int kImaxVals[3] = { 4, 9, 11 };
	if (seg.selectedSegmentIndex < 0 || seg.selectedSegmentIndex >= 3) return;
	rmc_haptic(UIImpactFeedbackStyleLight);
	rw_control_cfg_t opt = [RMCDataStore shared].cfg;
	opt.rgb_imax = kImaxVals[seg.selectedSegmentIndex];
	[self _commitRGB:opt];
}

- (void)colorPickerViewControllerDidSelectColor:(UIColorPickerViewController *)viewController
{
	uint64_t nowMs = (uint64_t)([[NSProcessInfo processInfo] systemUptime] * 1000.0);
	if (nowMs - _pickerLastMs < 220) {
		return;
	}
	_pickerLastMs = nowMs;
	rw_control_cfg_t opt = [RMCDataStore shared].cfg;
	opt.rgb_color = rmc_rgb24_from_color(viewController.selectedColor);
	if (opt.rgb_mode == 0) opt.rgb_mode = 1;
	[self _commitRGB:opt];
}

- (void)colorPickerViewControllerDidFinish:(UIColorPickerViewController *)viewController
{
	rw_control_cfg_t opt = [RMCDataStore shared].cfg;
	opt.rgb_color = rmc_rgb24_from_color(viewController.selectedColor);
	if (opt.rgb_mode == 0) opt.rgb_mode = 1;
	[self _commitRGB:opt];
}

- (void)_navBadgeRefresh
{
	rmc_haptic(UIImpactFeedbackStyleLight);
	[[RMCDataStore shared] refreshNow];
}

@end

/* ---- Tab 4: 游戏 (RedMagic Game Space v1, Liquid Glass, 0 PrivateFrameworks) ------------------ */

@interface RMCInstalledApp : NSObject
@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic, copy) NSString *displayName;
@property (nonatomic, strong) UIImage *icon;
@end

@implementation RMCInstalledApp
@end

static NSString *
rmc_gs_fs_title(int fsMode)
{
	return (fsMode > RW_GS_FS_OFF) ? @"禁灵动岛" : @"允许灵动岛";
}

static NSString *
rmc_gs_summary_line(const rw_gs_game_t *g)
{
	NSString *pStr = (g->perf_mode < 0) ? @"跟随日常" : rmc_scene_title((rw_perf_mode_t)g->perf_mode);
	NSString *fStr = (g->fan_policy < 0)
	    ? @"风扇跟随"
	    : (g->fan_policy == RW_FAN_POLICY_MANUAL
	        ? [NSString stringWithFormat:@"手动%d%%", g->fan_duty]
	        : rmc_fan_policy_title((rw_fan_policy_t)g->fan_policy));
	NSString *rStr = (g->rgb_mode < 0) ? @"灯效跟随" : rmc_rgb_mode_title(g->rgb_mode);
	NSString *fsStr = rmc_gs_fs_title(g->fs_mode);
	return [NSString stringWithFormat:@"%@ · %@ · %@ · %@", pStr, fStr, rStr, fsStr];
}

static UIImage *
rmc_load_bundle_icon(NSString *appPath, NSDictionary *info)
{
	if (appPath.length == 0 || ![info isKindOfClass:[NSDictionary class]]) return nil;
	NSMutableArray<NSString *> *cands = [NSMutableArray array];
	NSDictionary *icons = info[@"CFBundleIcons"];
	if ([icons isKindOfClass:[NSDictionary class]]) {
		NSDictionary *primary = icons[@"CFBundlePrimaryIcon"];
		if ([primary isKindOfClass:[NSDictionary class]]) {
			NSArray *files = primary[@"CFBundleIconFiles"];
			if ([files isKindOfClass:[NSArray class]]) {
				for (id f in [files reverseObjectEnumerator]) {
					if ([f isKindOfClass:[NSString class]]) [cands addObject:f];
				}
			}
		}
	}
	NSArray *legacy = info[@"CFBundleIconFiles"];
	if ([legacy isKindOfClass:[NSArray class]]) {
		for (id f in [legacy reverseObjectEnumerator]) {
			if ([f isKindOfClass:[NSString class]]) [cands addObject:f];
		}
	}
	NSFileManager *fm = [NSFileManager defaultManager];
	for (NSString *base in cands) {
		for (NSString *suffix in @[@"@3x.png", @"@2x.png", @".png", @""]) {
			NSString *full = [appPath stringByAppendingPathComponent:[base stringByAppendingString:suffix]];
			if ([fm fileExistsAtPath:full]) {
				UIImage *img = [UIImage imageWithContentsOfFile:full];
				if (img != nil) return img;
			}
		}
	}
	for (NSString *name in @[@"AppIcon60x60@3x.png", @"AppIcon60x60@2x.png", @"Icon@3x.png", @"Icon.png"]) {
		NSString *full = [appPath stringByAppendingPathComponent:name];
		if ([fm fileExistsAtPath:full]) {
			UIImage *img = [UIImage imageWithContentsOfFile:full];
			if (img != nil) return img;
		}
	}
	return nil;
}

static NSArray<RMCInstalledApp *> *
rmc_scan_installed_user_apps(void)
{
	NSMutableArray<RMCInstalledApp *> *out = [NSMutableArray array];
	NSMutableSet<NSString *> *seen = [NSMutableSet set];
	NSFileManager *fm = [NSFileManager defaultManager];
	NSString *root = @"/var/containers/Bundle/Application";
	NSArray<NSString *> *uuids = [fm contentsOfDirectoryAtPath:root error:nil];
	for (NSString *uuid in uuids) {
		NSString *uuidDir = [root stringByAppendingPathComponent:uuid];
		NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:uuidDir error:nil];
		for (NSString *item in items) {
			if (![item hasSuffix:@".app"]) continue;
			NSString *appPath = [uuidDir stringByAppendingPathComponent:item];
			NSString *plistPath = [appPath stringByAppendingPathComponent:@"Info.plist"];
			NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:plistPath];
			if (![info isKindOfClass:[NSDictionary class]]) continue;
			NSString *bid = info[@"CFBundleIdentifier"];
			if (![bid isKindOfClass:[NSString class]] || bid.length == 0) continue;
			if (!rw_gs_valid_bundle_id([bid UTF8String]) || [seen containsObject:bid]) continue;
			[seen addObject:bid];
			NSString *name = info[@"CFBundleDisplayName"];
			if (![name isKindOfClass:[NSString class]] || name.length == 0) {
				name = info[@"CFBundleName"];
			}
			if (![name isKindOfClass:[NSString class]] || name.length == 0) {
				name = [item stringByDeletingPathExtension];
			}
			RMCInstalledApp *app = [[RMCInstalledApp alloc] init];
			app.bundleID = bid;
			app.displayName = name;
			app.icon = rmc_load_bundle_icon(appPath, info);
			[out addObject:app];
		}
	}
	[out sortUsingComparator:^NSComparisonResult(RMCInstalledApp *a, RMCInstalledApp *b) {
		return [a.displayName localizedStandardCompare:b.displayName];
	}];
	return out;
}

static NSArray<NSString *> *
rmc_gs_set_args(const rw_gs_game_t *g)
{
	return @[
		@"gs-set",
		[NSString stringWithUTF8String:g->bundle_id],
		[NSString stringWithUTF8String:g->display_name],
		[NSString stringWithFormat:@"%d", g->enabled ? 1 : 0],
		[NSString stringWithFormat:@"%d", g->perf_mode],
		[NSString stringWithFormat:@"%d", g->fan_policy],
		[NSString stringWithFormat:@"%d", g->fan_duty],
		[NSString stringWithFormat:@"%d", g->rgb_mode],
		[NSString stringWithFormat:@"%d", g->fs_mode],
		[NSString stringWithFormat:@"%d", g->fs_margin_pt],
	];
}

/* ---- Single-game policy editor modal ---- */

@interface RMCGameEditViewController : UIViewController
@property (nonatomic, copy) void (^onSaved)(void);
- (instancetype)initWithGame:(rw_gs_game_t)game isExisting:(BOOL)existing;
@end

@implementation RMCGameEditViewController {
	rw_gs_game_t _game;
	BOOL _existing;
	UISwitch *_enableSw;
	UISegmentedControl *_perfSeg;
	UISegmentedControl *_fanSeg;
	UISlider *_dutySlider;
	UILabel *_dutyLabel;
	UIView *_dutyRow;
	UISegmentedControl *_rgbSeg;
	UISegmentedControl *_fsSeg;
}

- (instancetype)initWithGame:(rw_gs_game_t)game isExisting:(BOOL)existing
{
	self = [super init];
	if (self) {
		_game = game;
		rw_gs_game_clamp(&_game);
		_existing = existing;
	}
	return self;
}

- (UIView *)_makeLabeledBlock:(NSString *)title control:(UIView *)ctrl
{
	UIView *box = [[UIView alloc] init];
	box.translatesAutoresizingMaskIntoConstraints = NO;
	UILabel *lbl = [[UILabel alloc] init];
	lbl.translatesAutoresizingMaskIntoConstraints = NO;
	lbl.text = title;
	lbl.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightBold];
	lbl.textColor = [UIColor colorWithWhite:0.78 alpha:1.0];
	ctrl.translatesAutoresizingMaskIntoConstraints = NO;
	[box addSubview:lbl];
	[box addSubview:ctrl];
	[NSLayoutConstraint activateConstraints:@[
		[lbl.topAnchor constraintEqualToAnchor:box.topAnchor],
		[lbl.leadingAnchor constraintEqualToAnchor:box.leadingAnchor],
		[lbl.trailingAnchor constraintEqualToAnchor:box.trailingAnchor],
		[ctrl.topAnchor constraintEqualToAnchor:lbl.bottomAnchor constant:8],
		[ctrl.leadingAnchor constraintEqualToAnchor:box.leadingAnchor],
		[ctrl.trailingAnchor constraintEqualToAnchor:box.trailingAnchor],
		[ctrl.bottomAnchor constraintEqualToAnchor:box.bottomAnchor],
	]];
	return box;
}

- (void)viewDidLoad
{
	[super viewDidLoad];
	self.view.backgroundColor = rmc_bg_obsidian();
	self.title = [NSString stringWithUTF8String:_game.display_name];
	if (self.title.length == 0) {
		self.title = [NSString stringWithUTF8String:_game.bundle_id];
	}
	self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"取消"
	                                                                         style:UIBarButtonItemStylePlain
	                                                                        target:self
	                                                                        action:@selector(_cancelTap)];
	self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"保存"
	                                                                          style:UIBarButtonItemStyleDone
	                                                                         target:self
	                                                                         action:@selector(_saveTap)];
	rmc_attach_ambient_bg(self.view, rmc_crimson(), rmc_cobalt(), [UIColor colorWithRed:0.35 green:0.10 blue:0.55 alpha:1.0]);

	UIScrollView *scroll = [[UIScrollView alloc] init];
	scroll.translatesAutoresizingMaskIntoConstraints = NO;
	scroll.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentAutomatic;
	[self.view addSubview:scroll];

	UIStackView *stack = [[UIStackView alloc] init];
	stack.translatesAutoresizingMaskIntoConstraints = NO;
	stack.axis = UILayoutConstraintAxisVertical;
	stack.spacing = 14.0;
	[scroll addSubview:stack];

	[NSLayoutConstraint activateConstraints:@[
		[scroll.topAnchor constraintEqualToAnchor:self.view.topAnchor],
		[scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
		[scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
		[scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
		[stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:12],
		[stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-32],
		[stack.leadingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.leadingAnchor constant:16],
		[stack.trailingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.trailingAnchor constant:-16],
	]];

	/* Header card */
	RMCGlassCard *hdrCard = rmc_make_cockpit_card(22.0, nil);
	UILabel *bidLbl = [[UILabel alloc] init];
	bidLbl.translatesAutoresizingMaskIntoConstraints = NO;
	bidLbl.text = [NSString stringWithUTF8String:_game.bundle_id];
	bidLbl.font = [UIFont monospacedSystemFontOfSize:11.5 weight:UIFontWeightMedium];
	bidLbl.textColor = [UIColor colorWithWhite:0.65 alpha:1.0];
	UILabel *enLbl = [[UILabel alloc] init];
	enLbl.translatesAutoresizingMaskIntoConstraints = NO;
	enLbl.text = @"启用此游戏空间配置";
	enLbl.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
	enLbl.textColor = [UIColor whiteColor];
	_enableSw = [[UISwitch alloc] init];
	_enableSw.translatesAutoresizingMaskIntoConstraints = NO;
	_enableSw.onTintColor = [UIColor systemGreenColor];
	_enableSw.on = (_game.enabled != 0);
	[hdrCard.contentView addSubview:enLbl];
	[hdrCard.contentView addSubview:bidLbl];
	[hdrCard.contentView addSubview:_enableSw];
	[NSLayoutConstraint activateConstraints:@[
		[enLbl.topAnchor constraintEqualToAnchor:hdrCard.contentView.topAnchor constant:14],
		[enLbl.leadingAnchor constraintEqualToAnchor:hdrCard.contentView.leadingAnchor constant:16],
		[enLbl.trailingAnchor constraintLessThanOrEqualToAnchor:_enableSw.leadingAnchor constant:-10],
		[bidLbl.topAnchor constraintEqualToAnchor:enLbl.bottomAnchor constant:4],
		[bidLbl.leadingAnchor constraintEqualToAnchor:enLbl.leadingAnchor],
		[bidLbl.trailingAnchor constraintLessThanOrEqualToAnchor:_enableSw.leadingAnchor constant:-10],
		[bidLbl.bottomAnchor constraintEqualToAnchor:hdrCard.contentView.bottomAnchor constant:-14],
		[_enableSw.trailingAnchor constraintEqualToAnchor:hdrCard.contentView.trailingAnchor constant:-16],
		[_enableSw.centerYAnchor constraintEqualToAnchor:hdrCard.contentView.centerYAnchor],
	]];
	[stack addArrangedSubview:hdrCard];

	/* Hardware profile card */
	RMCGlassCard *hwCard = rmc_make_cockpit_card(22.0, nil);
	UIStackView *hwStack = [[UIStackView alloc] init];
	hwStack.translatesAutoresizingMaskIntoConstraints = NO;
	hwStack.axis = UILayoutConstraintAxisVertical;
	hwStack.spacing = 14.0;
	[hwCard.contentView addSubview:hwStack];
	[NSLayoutConstraint activateConstraints:@[
		[hwStack.topAnchor constraintEqualToAnchor:hwCard.contentView.topAnchor constant:16],
		[hwStack.bottomAnchor constraintEqualToAnchor:hwCard.contentView.bottomAnchor constant:-16],
		[hwStack.leadingAnchor constraintEqualToAnchor:hwCard.contentView.leadingAnchor constant:16],
		[hwStack.trailingAnchor constraintEqualToAnchor:hwCard.contentView.trailingAnchor constant:-16],
	]];

	_perfSeg = [[UISegmentedControl alloc] initWithItems:@[@"跟随", @"省电", @"均衡", @"觉醒", @"破坏神"]];
	_perfSeg.selectedSegmentIndex = rw_ctrl_clamp_int(_game.perf_mode + 1, 0, 4);
	[hwStack addArrangedSubview:[self _makeLabeledBlock:@"临时性能档（退出自动恢复日常）" control:_perfSeg]];

	_fanSeg = [[UISegmentedControl alloc] initWithItems:@[@"跟随", @"关闭", @"静音", @"智能", @"手动"]];
	_fanSeg.selectedSegmentIndex = rw_ctrl_clamp_int(_game.fan_policy + 1, 0, 4);
	[_fanSeg addTarget:self action:@selector(_fanChanged) forControlEvents:UIControlEventValueChanged];
	[hwStack addArrangedSubview:[self _makeLabeledBlock:@"涡轮风扇策略" control:_fanSeg]];

	_dutyRow = [[UIView alloc] init];
	_dutyRow.translatesAutoresizingMaskIntoConstraints = NO;
	UILabel *dutyTitle = [[UILabel alloc] init];
	dutyTitle.translatesAutoresizingMaskIntoConstraints = NO;
	dutyTitle.text = @"手动转速";
	dutyTitle.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
	dutyTitle.textColor = [UIColor colorWithWhite:0.78 alpha:1.0];
	_dutyLabel = [[UILabel alloc] init];
	_dutyLabel.translatesAutoresizingMaskIntoConstraints = NO;
	_dutyLabel.font = [UIFont monospacedDigitSystemFontOfSize:13.0 weight:UIFontWeightBold];
	_dutyLabel.textColor = rmc_cyan();
	_dutySlider = [[UISlider alloc] init];
	_dutySlider.translatesAutoresizingMaskIntoConstraints = NO;
	_dutySlider.minimumValue = RW_FAN_DUTY_MIN_RUN;
	_dutySlider.maximumValue = RW_FAN_DUTY_MAX;
	_dutySlider.value = (float)_game.fan_duty;
	_dutySlider.minimumTrackTintColor = rmc_cyan();
	[_dutySlider addTarget:self action:@selector(_dutySliderChanged) forControlEvents:UIControlEventValueChanged];
	[_dutyRow addSubview:dutyTitle];
	[_dutyRow addSubview:_dutyLabel];
	[_dutyRow addSubview:_dutySlider];
	[NSLayoutConstraint activateConstraints:@[
		[dutyTitle.topAnchor constraintEqualToAnchor:_dutyRow.topAnchor],
		[dutyTitle.leadingAnchor constraintEqualToAnchor:_dutyRow.leadingAnchor],
		[_dutyLabel.centerYAnchor constraintEqualToAnchor:dutyTitle.centerYAnchor],
		[_dutyLabel.trailingAnchor constraintEqualToAnchor:_dutyRow.trailingAnchor],
		[_dutySlider.topAnchor constraintEqualToAnchor:dutyTitle.bottomAnchor constant:6],
		[_dutySlider.leadingAnchor constraintEqualToAnchor:_dutyRow.leadingAnchor],
		[_dutySlider.trailingAnchor constraintEqualToAnchor:_dutyRow.trailingAnchor],
		[_dutySlider.bottomAnchor constraintEqualToAnchor:_dutyRow.bottomAnchor],
	]];
	[hwStack addArrangedSubview:_dutyRow];

	_rgbSeg = [[UISegmentedControl alloc] initWithItems:@[@"跟随", @"关", @"常亮", @"呼吸", @"幻彩", @"流光", @"霓虹"]];
	_rgbSeg.selectedSegmentIndex = rw_ctrl_clamp_int(_game.rgb_mode + 1, 0, 6);
	[hwStack addArrangedSubview:[self _makeLabeledBlock:@"矩阵灯效" control:_rgbSeg]];
	[stack addArrangedSubview:hwCard];

	/* Display safe-area card */
	RMCGlassCard *fsCard = rmc_make_cockpit_card(22.0, nil);
	UIStackView *fsStack = [[UIStackView alloc] init];
	fsStack.translatesAutoresizingMaskIntoConstraints = NO;
	fsStack.axis = UILayoutConstraintAxisVertical;
	fsStack.spacing = 12.0;
	[fsCard.contentView addSubview:fsStack];
	[NSLayoutConstraint activateConstraints:@[
		[fsStack.topAnchor constraintEqualToAnchor:fsCard.contentView.topAnchor constant:16],
		[fsStack.bottomAnchor constraintEqualToAnchor:fsCard.contentView.bottomAnchor constant:-16],
		[fsStack.leadingAnchor constraintEqualToAnchor:fsCard.contentView.leadingAnchor constant:16],
		[fsStack.trailingAnchor constraintEqualToAnchor:fsCard.contentView.trailingAnchor constant:-16],
	]];

	_fsSeg = [[UISegmentedControl alloc] initWithItems:@[@"允许灵动岛", @"禁灵动岛防误触"]];
	_fsSeg.selectedSegmentIndex = (_game.fs_mode > RW_GS_FS_OFF) ? 1 : 0;
	[fsStack addArrangedSubview:[self _makeLabeledBlock:@"游戏内灵动岛防误触" control:_fsSeg]];

	UILabel *hint = [[UILabel alloc] init];
	hint.translatesAutoresizingMaskIntoConstraints = NO;
	hint.text = @"提示：开启后将在游戏期间隐藏灵动岛并阻断误触，立即生效。";
	hint.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightRegular];
	hint.textColor = [UIColor colorWithWhite:0.58 alpha:1.0];
	hint.numberOfLines = 0;
	[fsStack addArrangedSubview:hint];
	[stack addArrangedSubview:fsCard];

	if (_existing) {
		UIButton *delBtn = rmc_make_glass_button(@"移出游戏空间",
		    rmc_symbol(@"trash", @"xmark.circle", 15.0, UIImageSymbolWeightSemibold),
		    14.5, NO, rmc_crimson(), rmc_crimson(), 20.0, YES, UIControlContentHorizontalAlignmentCenter);
		[delBtn.heightAnchor constraintEqualToConstant:46].active = YES;
		[delBtn addTarget:self action:@selector(_deleteTap) forControlEvents:UIControlEventTouchUpInside];
		[stack addArrangedSubview:delBtn];
	}

	[self _fanChanged];
	[self _dutySliderChanged];
}

- (void)_fanChanged
{
	_dutyRow.hidden = (_fanSeg.selectedSegmentIndex != 4);
}

- (void)_dutySliderChanged
{
	int v = rw_ctrl_clamp_int((int)(_dutySlider.value + 0.5f), RW_FAN_DUTY_MIN_RUN, RW_FAN_DUTY_MAX);
	_dutyLabel.text = [NSString stringWithFormat:@"%d%%", v];
}

- (void)_cancelTap
{
	[self dismissViewControllerAnimated:YES completion:nil];
}

- (void)_saveTap
{
	rmc_haptic(UIImpactFeedbackStyleMedium);
	_game.enabled = _enableSw.isOn ? 1 : 0;
	_game.perf_mode = (int)_perfSeg.selectedSegmentIndex - 1;
	_game.fan_policy = (int)_fanSeg.selectedSegmentIndex - 1;
	_game.fan_duty = rw_ctrl_clamp_int((int)(_dutySlider.value + 0.5f), RW_FAN_DUTY_MIN_RUN, RW_FAN_DUTY_MAX);
	_game.rgb_mode = (int)_rgbSeg.selectedSegmentIndex - 1;
	_game.fs_mode = (_fsSeg.selectedSegmentIndex == 1) ? RW_GS_FS_LANDSCAPE_KEEP_BOTTOM : RW_GS_FS_OFF;
	_game.fs_margin_pt = 0;
	rw_gs_game_clamp(&_game);

	rw_gs_cfg_t optGs = [RMCDataStore shared].gsCfg;
	(void)rw_gs_cfg_upsert(&optGs, &_game);
	[[RMCDataStore shared] runGameSpaceArgs:rmc_gs_set_args(&_game) optimisticGs:optGs];
	if (self.onSaved) self.onSaved();
	[self dismissViewControllerAnimated:YES completion:nil];
}

- (void)_deleteTap
{
	rmc_haptic(UIImpactFeedbackStyleMedium);
	NSString *bid = [NSString stringWithUTF8String:_game.bundle_id];
	rw_gs_cfg_t optGs = [RMCDataStore shared].gsCfg;
	(void)rw_gs_cfg_remove(&optGs, _game.bundle_id);
	[[RMCDataStore shared] runGameSpaceArgs:@[@"gs-del", bid] optimisticGs:optGs];
	if (self.onSaved) self.onSaved();
	[self dismissViewControllerAnimated:YES completion:nil];
}

@end

/* ---- Installed app picker modal ---- */

@interface RMCAppPickerViewController : UITableViewController <UISearchResultsUpdating>
@property (nonatomic, copy) void (^onPick)(rw_gs_game_t game);
@end

@implementation RMCAppPickerViewController {
	NSArray<RMCInstalledApp *> *_allApps;
	NSArray<RMCInstalledApp *> *_filtered;
	UISearchController *_search;
}

- (void)viewDidLoad
{
	[super viewDidLoad];
	self.title = @"添加游戏";
	self.view.backgroundColor = rmc_bg_obsidian();
	self.tableView.backgroundColor = rmc_bg_obsidian();
	self.tableView.separatorColor = [UIColor colorWithWhite:1.0 alpha:0.10];
	self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"取消"
	                                                                         style:UIBarButtonItemStylePlain
	                                                                        target:self
	                                                                        action:@selector(_cancelTap)];
	self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"手动输入"
	                                                                          style:UIBarButtonItemStylePlain
	                                                                         target:self
	                                                                         action:@selector(_manualTap)];
	_search = [[UISearchController alloc] initWithSearchResultsController:nil];
	_search.obscuresBackgroundDuringPresentation = NO;
	_search.searchResultsUpdater = self;
	_search.searchBar.placeholder = @"搜索应用名称或 Bundle ID";
	self.navigationItem.searchController = _search;
	self.definesPresentationContext = YES;

	_allApps = @[];
	_filtered = @[];
	__weak typeof(self) weakSelf = self;
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		NSArray<RMCInstalledApp *> *scanned = rmc_scan_installed_user_apps();
		dispatch_async(dispatch_get_main_queue(), ^{
			__strong typeof(self) ss = weakSelf;
			if (!ss) return;
			ss->_allApps = scanned;
			[ss _applyFilter:ss->_search.searchBar.text ?: @""];
		});
	});
}

- (void)_cancelTap
{
	[self dismissViewControllerAnimated:YES completion:nil];
}

- (void)_manualTap
{
	UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"手动添加 Bundle ID"
	                                                            message:@"输入应用或游戏的 Bundle Identifier（例如 com.tencent.smoba）"
	                                                     preferredStyle:UIAlertControllerStyleAlert];
	[ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
		tf.placeholder = @"com.example.game";
		tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
		tf.autocorrectionType = UITextAutocorrectionTypeNo;
	}];
	[ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
		tf.placeholder = @"显示名称（可选）";
	}];
	[ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
	__weak typeof(self) weakSelf = self;
	[ac addAction:[UIAlertAction actionWithTitle:@"添加" style:UIAlertActionStyleDefault handler:^(UIAlertAction *act) {
		(void)act;
		__strong typeof(self) ss = weakSelf;
		if (!ss) return;
		NSString *bid = [ac.textFields[0].text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
		NSString *name = [ac.textFields[1].text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
		if (bid.length == 0 || !rw_gs_valid_bundle_id([bid UTF8String])) {
			return;
		}
		if (name.length == 0) name = bid;
		rw_gs_game_t g;
		memset(&g, 0, sizeof(g));
		snprintf(g.bundle_id, sizeof(g.bundle_id), "%s", [bid UTF8String]);
		rw_gs_sanitize_name([name UTF8String], g.display_name, sizeof(g.display_name));
		g.enabled = 1;
		g.perf_mode = RW_PERF_RISE;
		g.fan_policy = RW_FAN_POLICY_AUTO;
		g.fan_duty = 75;
		g.rgb_mode = 4;
		g.fs_mode = RW_GS_FS_LANDSCAPE_KEEP_BOTTOM;
		g.fs_margin_pt = 0;
		[ss _finishWithGame:g];
	}]];
	[self presentViewController:ac animated:YES completion:nil];
}

- (void)_finishWithGame:(rw_gs_game_t)game
{
	rw_gs_cfg_t optGs = [RMCDataStore shared].gsCfg;
	(void)rw_gs_cfg_upsert(&optGs, &game);
	[[RMCDataStore shared] runGameSpaceArgs:rmc_gs_set_args(&game) optimisticGs:optGs];
	void (^cb)(rw_gs_game_t) = self.onPick;
	[self dismissViewControllerAnimated:YES completion:^{
		if (cb) cb(game);
	}];
}

- (void)_applyFilter:(NSString *)q
{
	if (q.length == 0) {
		_filtered = _allApps;
	} else {
		NSMutableArray<RMCInstalledApp *> *m = [NSMutableArray array];
		for (RMCInstalledApp *app in _allApps) {
			if ([app.displayName localizedCaseInsensitiveContainsString:q] ||
			    [app.bundleID localizedCaseInsensitiveContainsString:q]) {
				[m addObject:app];
			}
		}
		_filtered = m;
	}
	[self.tableView reloadData];
}

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController
{
	[self _applyFilter:searchController.searchBar.text ?: @""];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
	(void)tableView; (void)section;
	return (NSInteger)_filtered.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
	static NSString *const kID = @"RMCAppCell";
	UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:kID];
	if (cell == nil) {
		cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:kID];
		cell.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.04];
		cell.textLabel.textColor = [UIColor whiteColor];
		cell.textLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
		cell.detailTextLabel.textColor = [UIColor colorWithWhite:0.60 alpha:1.0];
		cell.detailTextLabel.font = [UIFont monospacedSystemFontOfSize:11.0 weight:UIFontWeightRegular];
	}
	RMCInstalledApp *app = _filtered[(NSUInteger)indexPath.row];
	cell.textLabel.text = app.displayName;
	cell.detailTextLabel.text = app.bundleID;
	cell.imageView.image = app.icon ?: rmc_symbol(@"app.fill", @"square.fill", 22.0, UIImageSymbolWeightRegular);
	cell.imageView.layer.cornerRadius = 8.0;
	cell.imageView.clipsToBounds = YES;
	rw_gs_cfg_t gs = [RMCDataStore shared].gsCfg;
	BOOL added = (rw_gs_cfg_find(&gs, [app.bundleID UTF8String]) >= 0);
	cell.accessoryType = added ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
	cell.tintColor = rmc_emerald();
	return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
	[tableView deselectRowAtIndexPath:indexPath animated:YES];
	rmc_haptic(UIImpactFeedbackStyleLight);
	RMCInstalledApp *app = _filtered[(NSUInteger)indexPath.row];
	rw_gs_cfg_t gs = [RMCDataStore shared].gsCfg;
	int idx = rw_gs_cfg_find(&gs, [app.bundleID UTF8String]);
	rw_gs_game_t g;
	if (idx >= 0) {
		g = gs.games[idx];
	} else {
		memset(&g, 0, sizeof(g));
		snprintf(g.bundle_id, sizeof(g.bundle_id), "%s", [app.bundleID UTF8String]);
		rw_gs_sanitize_name([app.displayName UTF8String], g.display_name, sizeof(g.display_name));
		g.enabled = 1;
		g.perf_mode = RW_PERF_RISE;
		g.fan_policy = RW_FAN_POLICY_AUTO;
		g.fan_duty = 75;
		g.rgb_mode = 4;
		g.fs_mode = RW_GS_FS_LANDSCAPE_KEEP_BOTTOM;
		g.fs_margin_pt = 0;
	}
	[self _finishWithGame:g];
}

@end

/* ---- Tab 4 main view controller ---- */

@interface RMCGameSpaceViewController : UIViewController
@end

@implementation RMCGameSpaceViewController {
	RMCAmbientBackdropView *_ambientView;
	UIScrollView *_scroll;
	UILabel *_heroStateLbl;
	UILabel *_heroDetailLbl;
	UIView *_heroDot;
	UIButton *_restoreBtn;
	UISwitch *_masterSw;
	UISwitch *_autoRestoreSw;
	UIStackView *_gamesStack;
	NSString *_renderedSig;
}

- (void)viewDidLoad
{
	[super viewDidLoad];
	self.extendedLayoutIncludesOpaqueBars = YES;
	rmc_setup_nav_bar_badge(self, @"游戏空间", @"SPACE");
	self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
	    initWithImage:rmc_symbol(@"plus", @"plus.circle", 17.0, UIImageSymbolWeightSemibold)
	            style:UIBarButtonItemStylePlain
	           target:self
	           action:@selector(_addGameTap)];
	self.navigationItem.leftBarButtonItem.tintColor = [UIColor whiteColor];

	_ambientView = rmc_attach_ambient_bg(self.view,
	    rmc_crimson(),
	    rmc_cobalt(),
	    [UIColor colorWithRed:0.35 green:0.12 blue:0.65 alpha:1.0]);

	_scroll = [[UIScrollView alloc] init];
	_scroll.translatesAutoresizingMaskIntoConstraints = NO;
	_scroll.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentAutomatic;
	_scroll.alwaysBounceVertical = YES;
	_scroll.showsVerticalScrollIndicator = NO;
	[self.view addSubview:_scroll];

	UIStackView *stack = [[UIStackView alloc] init];
	stack.translatesAutoresizingMaskIntoConstraints = NO;
	stack.axis = UILayoutConstraintAxisVertical;
	stack.spacing = 14.0;
	[_scroll addSubview:stack];

	[NSLayoutConstraint activateConstraints:@[
		[_scroll.topAnchor constraintEqualToAnchor:self.view.topAnchor],
		[_scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
		[_scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
		[_scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
		[stack.topAnchor constraintEqualToAnchor:_scroll.contentLayoutGuide.topAnchor constant:8],
		[stack.bottomAnchor constraintEqualToAnchor:_scroll.contentLayoutGuide.bottomAnchor constant:-28],
		[stack.leadingAnchor constraintEqualToAnchor:_scroll.frameLayoutGuide.leadingAnchor constant:16],
		[stack.trailingAnchor constraintEqualToAnchor:_scroll.frameLayoutGuide.trailingAnchor constant:-16],
	]];

	/* 1. Hero active-session status card */
	RMCGlassCard *heroCard = rmc_make_cockpit_card(26.0, nil);
	UIStackView *hStack = [[UIStackView alloc] init];
	hStack.translatesAutoresizingMaskIntoConstraints = NO;
	hStack.axis = UILayoutConstraintAxisVertical;
	hStack.spacing = 10.0;
	[heroCard.contentView addSubview:hStack];
	[NSLayoutConstraint activateConstraints:@[
		[hStack.topAnchor constraintEqualToAnchor:heroCard.contentView.topAnchor constant:18],
		[hStack.bottomAnchor constraintEqualToAnchor:heroCard.contentView.bottomAnchor constant:-16],
		[hStack.leadingAnchor constraintEqualToAnchor:heroCard.contentView.leadingAnchor constant:18],
		[hStack.trailingAnchor constraintEqualToAnchor:heroCard.contentView.trailingAnchor constant:-18],
	]];

	UIView *titleRow = [[UIView alloc] init];
	titleRow.translatesAutoresizingMaskIntoConstraints = NO;
	_heroDot = [[UIView alloc] init];
	_heroDot.translatesAutoresizingMaskIntoConstraints = NO;
	_heroDot.layer.cornerRadius = 5.0;
	_heroDot.backgroundColor = rmc_emerald();
	_heroStateLbl = [[UILabel alloc] init];
	_heroStateLbl.translatesAutoresizingMaskIntoConstraints = NO;
	_heroStateLbl.text = @"待命 · 跟随日常";
	_heroStateLbl.font = [UIFont systemFontOfSize:19.0 weight:UIFontWeightBold];
	_heroStateLbl.textColor = [UIColor whiteColor];
	[titleRow addSubview:_heroDot];
	[titleRow addSubview:_heroStateLbl];
	[NSLayoutConstraint activateConstraints:@[
		[_heroDot.leadingAnchor constraintEqualToAnchor:titleRow.leadingAnchor],
		[_heroDot.centerYAnchor constraintEqualToAnchor:_heroStateLbl.centerYAnchor],
		[_heroDot.widthAnchor constraintEqualToConstant:10],
		[_heroDot.heightAnchor constraintEqualToConstant:10],
		[_heroStateLbl.leadingAnchor constraintEqualToAnchor:_heroDot.trailingAnchor constant:10],
		[_heroStateLbl.trailingAnchor constraintEqualToAnchor:titleRow.trailingAnchor],
		[_heroStateLbl.topAnchor constraintEqualToAnchor:titleRow.topAnchor],
		[_heroStateLbl.bottomAnchor constraintEqualToAnchor:titleRow.bottomAnchor],
	]];
	[hStack addArrangedSubview:titleRow];

	_heroDetailLbl = [[UILabel alloc] init];
	_heroDetailLbl.translatesAutoresizingMaskIntoConstraints = NO;
	_heroDetailLbl.text = @"事件驱动匹配前台游戏，绝不轮询，不覆盖日常配置。";
	_heroDetailLbl.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
	_heroDetailLbl.textColor = [UIColor colorWithWhite:0.72 alpha:1.0];
	_heroDetailLbl.numberOfLines = 0;
	[hStack addArrangedSubview:_heroDetailLbl];

	_restoreBtn = rmc_make_glass_button(@"立即恢复日常",
	    rmc_symbol(@"arrow.uturn.backward", @"arrow.counterclockwise", 13.5, UIImageSymbolWeightBold),
	    13.5, YES, [UIColor whiteColor], rmc_cobalt(), 19.0, YES, UIControlContentHorizontalAlignmentCenter);
	[_restoreBtn.heightAnchor constraintEqualToConstant:40].active = YES;
	[_restoreBtn addTarget:self action:@selector(_restoreDailyTap) forControlEvents:UIControlEventTouchUpInside];
	_restoreBtn.hidden = YES;
	[hStack addArrangedSubview:_restoreBtn];
	[stack addArrangedSubview:heroCard];

	/* 2. Global switches */
	[stack addArrangedSubview:rmc_section_eyebrow(@"全局策略")];
	RMCGlassCard *optCard = rmc_make_cockpit_card(24.0, nil);
	UIStackView *optStack = [[UIStackView alloc] init];
	optStack.translatesAutoresizingMaskIntoConstraints = NO;
	optStack.axis = UILayoutConstraintAxisVertical;
	[optCard.contentView addSubview:optStack];
	[NSLayoutConstraint activateConstraints:@[
		[optStack.topAnchor constraintEqualToAnchor:optCard.contentView.topAnchor constant:4],
		[optStack.bottomAnchor constraintEqualToAnchor:optCard.contentView.bottomAnchor constant:-4],
		[optStack.leadingAnchor constraintEqualToAnchor:optCard.contentView.leadingAnchor],
		[optStack.trailingAnchor constraintEqualToAnchor:optCard.contentView.trailingAnchor],
	]];

	NSArray<NSString *> *titles = @[@"游戏空间总开关", @"切后台/锁屏自动恢复日常"];
	for (int i = 0; i < 2; i++) {
		UIView *row = [[UIView alloc] init];
		row.translatesAutoresizingMaskIntoConstraints = NO;
		UILabel *lbl = [[UILabel alloc] init];
		lbl.translatesAutoresizingMaskIntoConstraints = NO;
		lbl.text = titles[(NSUInteger)i];
		lbl.font = [UIFont systemFontOfSize:14.5 weight:UIFontWeightMedium];
		lbl.textColor = [UIColor colorWithWhite:0.95 alpha:1.0];
		UISwitch *sw = [[UISwitch alloc] init];
		sw.translatesAutoresizingMaskIntoConstraints = NO;
		sw.onTintColor = [UIColor systemGreenColor];
		sw.tag = i;
		[sw addTarget:self action:@selector(_optChanged:) forControlEvents:UIControlEventValueChanged];
		[row addSubview:lbl];
		[row addSubview:sw];
		[NSLayoutConstraint activateConstraints:@[
			[row.heightAnchor constraintEqualToConstant:48],
			[lbl.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:16],
			[lbl.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
			[lbl.trailingAnchor constraintLessThanOrEqualToAnchor:sw.leadingAnchor constant:-10],
			[sw.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-16],
			[sw.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
		]];
		if (i == 0) _masterSw = sw; else _autoRestoreSw = sw;
		[optStack addArrangedSubview:row];
		if (i == 0) {
			UIView *div = [[UIView alloc] init];
			div.translatesAutoresizingMaskIntoConstraints = NO;
			div.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
			[div.heightAnchor constraintEqualToConstant:0.6].active = YES;
			[optStack addArrangedSubview:div];
		}
	}
	[stack addArrangedSubview:optCard];

	/* 3. Managed game cards */
	[stack addArrangedSubview:rmc_section_eyebrow(@"已托管游戏（点击配置独立策略）")];
	_gamesStack = [[UIStackView alloc] init];
	_gamesStack.translatesAutoresizingMaskIntoConstraints = NO;
	_gamesStack.axis = UILayoutConstraintAxisVertical;
	_gamesStack.spacing = 10.0;
	[stack addArrangedSubview:_gamesStack];

	UIButton *addBtn = rmc_make_glass_button(@"+ 添加游戏",
	    nil, 15.0, YES, [UIColor whiteColor], rmc_crimson(), 22.0, YES, UIControlContentHorizontalAlignmentCenter);
	[addBtn.heightAnchor constraintEqualToConstant:48].active = YES;
	[addBtn addTarget:self action:@selector(_addGameTap) forControlEvents:UIControlEventTouchUpInside];
	[stack addArrangedSubview:addBtn];

	[[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(_refreshUI) name:kRMCDataUpdated object:nil];
	[self _refreshUI];
}

- (void)viewWillAppear:(BOOL)animated
{
	[super viewWillAppear:animated];
	[self _refreshUI];
}

- (void)dealloc
{
	[[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)_navBadgeRefresh
{
	rmc_haptic(UIImpactFeedbackStyleLight);
	[[RMCDataStore shared] refreshNow];
}

- (void)_restoreDailyTap
{
	rmc_haptic(UIImpactFeedbackStyleMedium);
	rw_gs_cfg_t gs = [RMCDataStore shared].gsCfg;
	[[RMCDataStore shared] runGameSpaceArgs:@[@"gs-exit"] optimisticGs:gs];
}

- (void)_optChanged:(UISwitch *)sender
{
	rmc_haptic(UIImpactFeedbackStyleLight);
	rw_gs_cfg_t optGs = [RMCDataStore shared].gsCfg;
	int val = sender.isOn ? 1 : 0;
	NSString *key = (sender.tag == 0) ? @"enabled" : @"auto_restore";
	if (sender.tag == 0) {
		optGs.enabled = val;
	} else {
		optGs.auto_restore = val;
	}
	[[RMCDataStore shared] runGameSpaceArgs:@[@"gs-opt", key, [NSString stringWithFormat:@"%d", val]] optimisticGs:optGs];
}

- (void)_addGameTap
{
	rmc_haptic(UIImpactFeedbackStyleLight);
	RMCAppPickerViewController *picker = [[RMCAppPickerViewController alloc] init];
	__weak typeof(self) weakSelf = self;
	picker.onPick = ^(rw_gs_game_t g) {
		__strong typeof(self) ss = weakSelf;
		if (!ss) return;
		[ss _presentEditorForGame:g existing:YES];
	};
	UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:picker];
	[self presentViewController:nav animated:YES completion:nil];
}

- (void)_presentEditorForGame:(rw_gs_game_t)game existing:(BOOL)existing
{
	RMCGameEditViewController *ed = [[RMCGameEditViewController alloc] initWithGame:game isExisting:existing];
	__weak typeof(self) weakSelf = self;
	ed.onSaved = ^{
		__strong typeof(self) ss = weakSelf;
		if (ss) {
			ss->_renderedSig = nil;
			[ss _refreshUI];
		}
	};
	UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:ed];
	[self presentViewController:nav animated:YES completion:nil];
}

- (void)_gameCardTap:(UIControl *)sender
{
	rw_gs_cfg_t gs = [RMCDataStore shared].gsCfg;
	NSInteger idx = sender.tag;
	if (idx < 0 || (size_t)idx >= gs.count) return;
	rmc_haptic(UIImpactFeedbackStyleLight);
	[self _presentEditorForGame:gs.games[(size_t)idx] existing:YES];
}

- (void)_gameToggle:(UISwitch *)sender
{
	rw_gs_cfg_t optGs = [RMCDataStore shared].gsCfg;
	NSInteger idx = sender.tag;
	if (idx < 0 || (size_t)idx >= optGs.count) return;
	rmc_haptic(UIImpactFeedbackStyleLight);
	optGs.games[(size_t)idx].enabled = sender.isOn ? 1 : 0;
	rw_gs_game_t g = optGs.games[(size_t)idx];
	[[RMCDataStore shared] runGameSpaceArgs:rmc_gs_set_args(&g) optimisticGs:optGs];
}

- (void)_rebuildGamesList:(const rw_gs_cfg_t *)gs active:(const rw_gs_active_t *)act
{
	for (UIView *sub in [_gamesStack.arrangedSubviews copy]) {
		[_gamesStack removeArrangedSubview:sub];
		[sub removeFromSuperview];
	}
	if (gs->count == 0) {
		RMCGlassCard *emptyCard = rmc_make_cockpit_card(20.0, nil);
		UILabel *lbl = [[UILabel alloc] init];
		lbl.translatesAutoresizingMaskIntoConstraints = NO;
		lbl.text = @"暂无托管游戏，点击下方「+ 添加游戏」开始配置。";
		lbl.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightMedium];
		lbl.textColor = [UIColor colorWithWhite:0.65 alpha:1.0];
		lbl.textAlignment = NSTextAlignmentCenter;
		lbl.numberOfLines = 0;
		[emptyCard.contentView addSubview:lbl];
		[NSLayoutConstraint activateConstraints:@[
			[lbl.topAnchor constraintEqualToAnchor:emptyCard.contentView.topAnchor constant:20],
			[lbl.bottomAnchor constraintEqualToAnchor:emptyCard.contentView.bottomAnchor constant:-20],
			[lbl.leadingAnchor constraintEqualToAnchor:emptyCard.contentView.leadingAnchor constant:16],
			[lbl.trailingAnchor constraintEqualToAnchor:emptyCard.contentView.trailingAnchor constant:-16],
		]];
		[_gamesStack addArrangedSubview:emptyCard];
		return;
	}

	size_t n = (gs->count <= RW_GS_MAX_GAMES) ? gs->count : RW_GS_MAX_GAMES;
	for (size_t i = 0; i < n; i++) {
		const rw_gs_game_t *g = &gs->games[i];
		BOOL isActive = (act->active && strcmp(act->bundle_id, g->bundle_id) == 0);
		RMCGlassCard *card = rmc_make_cockpit_card(22.0, isActive ? [rmc_crimson() colorWithAlphaComponent:0.28] : nil);

		UIControl *tapArea = [[UIControl alloc] init];
		tapArea.translatesAutoresizingMaskIntoConstraints = NO;
		tapArea.tag = (NSInteger)i;
		[tapArea addTarget:self action:@selector(_gameCardTap:) forControlEvents:UIControlEventTouchUpInside];
		[card.contentView addSubview:tapArea];

		UILabel *nameLbl = [[UILabel alloc] init];
		nameLbl.translatesAutoresizingMaskIntoConstraints = NO;
		nameLbl.userInteractionEnabled = NO;
		NSString *dn = [NSString stringWithUTF8String:g->display_name];
		if (dn.length == 0) dn = [NSString stringWithUTF8String:g->bundle_id];
		nameLbl.text = isActive ? [dn stringByAppendingString:@" · 运行中"] : dn;
		nameLbl.font = [UIFont systemFontOfSize:16.0 weight:UIFontWeightBold];
		nameLbl.textColor = isActive ? rmc_crimson() : [UIColor whiteColor];

		UILabel *sumLbl = [[UILabel alloc] init];
		sumLbl.translatesAutoresizingMaskIntoConstraints = NO;
		sumLbl.userInteractionEnabled = NO;
		sumLbl.text = rmc_gs_summary_line(g);
		sumLbl.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightMedium];
		sumLbl.textColor = [UIColor colorWithWhite:0.78 alpha:1.0];
		sumLbl.numberOfLines = 2;

		UILabel *bidLbl = [[UILabel alloc] init];
		bidLbl.translatesAutoresizingMaskIntoConstraints = NO;
		bidLbl.userInteractionEnabled = NO;
		bidLbl.text = [NSString stringWithUTF8String:g->bundle_id];
		bidLbl.font = [UIFont monospacedSystemFontOfSize:10.5 weight:UIFontWeightRegular];
		bidLbl.textColor = [UIColor colorWithWhite:0.54 alpha:1.0];

		UISwitch *sw = [[UISwitch alloc] init];
		sw.translatesAutoresizingMaskIntoConstraints = NO;
		sw.onTintColor = [UIColor systemGreenColor];
		sw.on = (g->enabled != 0);
		sw.tag = (NSInteger)i;
		[sw addTarget:self action:@selector(_gameToggle:) forControlEvents:UIControlEventValueChanged];

		[tapArea addSubview:nameLbl];
		[tapArea addSubview:sumLbl];
		[tapArea addSubview:bidLbl];
		[card.contentView addSubview:sw];

		[NSLayoutConstraint activateConstraints:@[
			[tapArea.topAnchor constraintEqualToAnchor:card.contentView.topAnchor],
			[tapArea.bottomAnchor constraintEqualToAnchor:card.contentView.bottomAnchor],
			[tapArea.leadingAnchor constraintEqualToAnchor:card.contentView.leadingAnchor],
			[tapArea.trailingAnchor constraintEqualToAnchor:sw.leadingAnchor constant:-8],

			[nameLbl.topAnchor constraintEqualToAnchor:tapArea.topAnchor constant:13],
			[nameLbl.leadingAnchor constraintEqualToAnchor:tapArea.leadingAnchor constant:16],
			[nameLbl.trailingAnchor constraintEqualToAnchor:tapArea.trailingAnchor constant:-6],

			[sumLbl.topAnchor constraintEqualToAnchor:nameLbl.bottomAnchor constant:4],
			[sumLbl.leadingAnchor constraintEqualToAnchor:nameLbl.leadingAnchor],
			[sumLbl.trailingAnchor constraintEqualToAnchor:nameLbl.trailingAnchor],

			[bidLbl.topAnchor constraintEqualToAnchor:sumLbl.bottomAnchor constant:3],
			[bidLbl.leadingAnchor constraintEqualToAnchor:nameLbl.leadingAnchor],
			[bidLbl.trailingAnchor constraintEqualToAnchor:nameLbl.trailingAnchor],
			[bidLbl.bottomAnchor constraintEqualToAnchor:tapArea.bottomAnchor constant:-12],

			[sw.trailingAnchor constraintEqualToAnchor:card.contentView.trailingAnchor constant:-14],
			[sw.centerYAnchor constraintEqualToAnchor:card.contentView.centerYAnchor],
		]];
		[_gamesStack addArrangedSubview:card];
	}
}

- (void)_refreshUI
{
	rw_gs_cfg_t gs = [RMCDataStore shared].gsCfg;
	rw_gs_active_t act = [RMCDataStore shared].gsActive;
	if (_masterSw.isOn != (gs.enabled != 0)) {
		_masterSw.on = (gs.enabled != 0);
	}
	if (_autoRestoreSw.isOn != (gs.auto_restore != 0)) {
		_autoRestoreSw.on = (gs.auto_restore != 0);
	}

	if (act.active && act.bundle_id[0] != '\0') {
		int idx = rw_gs_cfg_find(&gs, act.bundle_id);
		NSString *name = (idx >= 0 && gs.games[idx].display_name[0] != '\0')
		    ? [NSString stringWithUTF8String:gs.games[idx].display_name]
		    : [NSString stringWithUTF8String:act.bundle_id];
		_heroStateLbl.text = [NSString stringWithFormat:@"游戏中 · %@", name];
		_heroDetailLbl.text = [NSString stringWithFormat:@"临时档：%@ · %@ · %@ · %@",
		    rmc_scene_title((rw_perf_mode_t)act.perf_mode),
		    rmc_fan_policy_title((rw_fan_policy_t)act.fan_policy),
		    rmc_rgb_mode_title(act.rgb_mode),
		    rmc_gs_fs_title(act.fs_mode)];
		_heroDot.backgroundColor = rmc_crimson();
		_restoreBtn.hidden = NO;
		[_ambientView updatePrimary:rmc_crimson() secondary:rmc_magma() tertiary:rmc_cobalt()];
	} else {
		_heroStateLbl.text = gs.enabled ? @"待命 · 跟随日常" : @"游戏空间已暂停";
		_heroDetailLbl.text = [NSString stringWithFormat:@"已托管 %zu 款游戏 · 事件驱动自动切换，绝不覆盖日常配置。", gs.count];
		_heroDot.backgroundColor = gs.enabled ? rmc_emerald() : [UIColor colorWithWhite:0.55 alpha:1.0];
		_restoreBtn.hidden = YES;
		[_ambientView updatePrimary:rmc_cobalt() secondary:rmc_crimson() tertiary:[UIColor colorWithRed:0.35 green:0.12 blue:0.65 alpha:1.0]];
	}

	char buf[4096];
	char actBuf[512];
	(void)rw_gs_cfg_format(&gs, buf, sizeof(buf));
	(void)rw_gs_active_format(&act, actBuf, sizeof(actBuf));
	NSString *sig = [NSString stringWithFormat:@"%s|%s", buf, actBuf];
	if (![sig isEqualToString:_renderedSig]) {
		_renderedSig = sig;
		[self _rebuildGamesList:&gs active:&act];
	}
}

@end

/* ---- AppDelegate (Pure iOS 26 Liquid Glass UITabBarController) -------------------------------- */

@interface RMCAppDelegate : UIResponder <UIApplicationDelegate>
@property (strong, nonatomic) UIWindow *window;
@end

@implementation RMCAppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions
{
	(void)application;
	(void)launchOptions;

	self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
	self.window.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
	self.window.backgroundColor = rmc_bg_obsidian();
	self.window.tintColor = [UIColor whiteColor];

	RMCPerfViewController *perfVC = [[RMCPerfViewController alloc] init];
	UINavigationController *perfNav = [[UINavigationController alloc] initWithRootViewController:perfVC];
	perfNav.navigationBar.prefersLargeTitles = YES;
	perfNav.tabBarItem = [[UITabBarItem alloc] initWithTitle:@"战控"
	                                                   image:rmc_symbol(@"gauge.with.dots.needle.67percent", @"speedometer", 19.0, UIImageSymbolWeightMedium)
	                                           selectedImage:rmc_symbol(@"gauge.with.dots.needle.67percent", @"speedometer", 19.0, UIImageSymbolWeightSemibold)];

	RMCFanViewController *fanVC = [[RMCFanViewController alloc] init];
	UINavigationController *fanNav = [[UINavigationController alloc] initWithRootViewController:fanVC];
	fanNav.navigationBar.prefersLargeTitles = YES;
	fanNav.tabBarItem = [[UITabBarItem alloc] initWithTitle:@"涡轮"
	                                                  image:rmc_symbol(@"fanblades", @"wind", 19.0, UIImageSymbolWeightMedium)
	                                          selectedImage:rmc_symbol(@"fanblades.fill", @"wind", 19.0, UIImageSymbolWeightSemibold)];

	RMCRGBViewController *rgbVC = [[RMCRGBViewController alloc] init];
	UINavigationController *rgbNav = [[UINavigationController alloc] initWithRootViewController:rgbVC];
	rgbNav.navigationBar.prefersLargeTitles = YES;
	rgbNav.tabBarItem = [[UITabBarItem alloc] initWithTitle:@"光效"
	                                                  image:rmc_symbol(@"sparkles", @"lightbulb", 19.0, UIImageSymbolWeightMedium)
	                                          selectedImage:rmc_symbol(@"sparkles", @"lightbulb.fill", 19.0, UIImageSymbolWeightSemibold)];

	RMCGameSpaceViewController *gameVC = [[RMCGameSpaceViewController alloc] init];
	UINavigationController *gameNav = [[UINavigationController alloc] initWithRootViewController:gameVC];
	gameNav.navigationBar.prefersLargeTitles = YES;
	gameNav.tabBarItem = [[UITabBarItem alloc] initWithTitle:@"游戏"
	                                                   image:rmc_symbol(@"gamecontroller", @"play.circle", 19.0, UIImageSymbolWeightMedium)
	                                           selectedImage:rmc_symbol(@"gamecontroller.fill", @"play.circle.fill", 19.0, UIImageSymbolWeightSemibold)];

	/*
	 * CRITICAL for iOS 26 Liquid Glass: do NOT override UITabBarAppearance,
	 * barTintColor, or backgroundImage on UITabBar. Linked with sdk=26.0,
	 * UIKit automatically renders the floating Liquid Glass pill tab bar.
	 */
	UITabBarController *tabs = [[UITabBarController alloc] init];
	tabs.viewControllers = @[perfNav, fanNav, rgbNav, gameNav];
	self.window.rootViewController = tabs;
	[self.window makeKeyAndVisible];

	[[RMCDataStore shared] startForegroundPolling];
	return YES;
}

- (void)applicationDidBecomeActive:(UIApplication *)application
{
	(void)application;
	[[RMCDataStore shared] startForegroundPolling];
}

- (void)applicationWillResignActive:(UIApplication *)application
{
	(void)application;
	[[RMCDataStore shared] stopForegroundPolling];
}

@end

int
main(int argc, char *argv[])
{
	@autoreleasepool {
		return UIApplicationMain(argc, argv, nil, NSStringFromClass([RMCAppDelegate class]));
	}
}
