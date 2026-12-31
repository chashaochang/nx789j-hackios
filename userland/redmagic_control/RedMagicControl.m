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
#import <AVFoundation/AVFoundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreMedia/CoreMedia.h>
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
#import <sys/mman.h>
#import <sys/stat.h>
#import <sys/sysctl.h>
#import <sys/wait.h>
#import <unistd.h>

#include "rw_control_core.h"
#include "rw_gamespace_core.h"
#include "rw_callrec_ring.h"
#include "rw_callrec_core.h"

static NSString *const kRMCDataUpdated = @"com.nx789j.redmagiccontrol.dataUpdated";
static const char *const kRMCGameCtlPaths[] = {
	"/var/jb/usr/libexec/rw-gamectl",
	"/var/jb/usr/bin/rw-gamectl",
};
static const char *const kRMCCallRecCtlPath = "/var/jb/usr/bin/rw-callrecctl";

static const double kRMCMaxFanRPM = 23000.0;
static const double kRMCPi = 3.14159265358979323846;

/* ---- Color & Asset Helpers -------------------------------------------------------------------- */

static UIColor *
rmc_bg_obsidian(void)
{
	return [UIColor colorWithRed:0.020 green:0.024 blue:0.035 alpha:1.0]; /* #050609 */
}

static UIColor *
rmc_crimson(void)
{
	return [UIColor colorWithRed:0.875 green:0.118 blue:0.173 alpha:1.0]; /* #DF1E2C */
}

static UIColor *
rmc_silver(void)
{
	return [UIColor colorWithRed:0.863 green:0.886 blue:0.925 alpha:1.0]; /* #DCE2EC */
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
	if (dc >= 550)   return [UIColor colorWithRed:1.00 green:0.54 blue:0.17 alpha:1.0]; /* #FF8A2B */
	if (dc >= 420)   return [UIColor colorWithRed:0.91 green:0.87 blue:0.78 alpha:1.0]; /* #E8DEC8 warm ivory */
	return [UIColor colorWithRed:0.86 green:0.89 blue:0.93 alpha:1.0]; /* #DCE2ED brushed titanium */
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
	(void)tint;
	self = [super initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleDark]];
	if (self) {
		self.translatesAutoresizingMaskIntoConstraints = NO;
		self.backgroundColor = [UIColor colorWithRed:0.055 green:0.067 blue:0.098 alpha:0.80];
		self.alpha = 1.0;
		CGFloat r = MIN(radius, 16.0);
		self.layer.cornerRadius = r;
		self.layer.cornerCurve = kCACornerCurveContinuous;
		self.layer.masksToBounds = YES;
		self.layer.borderWidth = 0.6;
		self.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.10].CGColor;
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
	CAGradientLayer *_topAura;
	CAShapeLayer *_gridLine;
}

- (instancetype)initWithPrimary:(UIColor *)c1 secondary:(UIColor *)c2 tertiary:(UIColor *)c3
{
	self = [super initWithFrame:CGRectZero];
	if (self) {
		self.translatesAutoresizingMaskIntoConstraints = NO;
		self.userInteractionEnabled = NO;
		self.backgroundColor = rmc_bg_obsidian();

		_topAura = [CAGradientLayer layer];
		_topAura.type = kCAGradientLayerRadial;
		_topAura.startPoint = CGPointMake(0.5, 0.0);
		_topAura.endPoint = CGPointMake(1.0, 0.62);
		_topAura.locations = @[@0.0, @0.45, @1.0];
		[self.layer addSublayer:_topAura];

		_gridLine = [CAShapeLayer layer];
		_gridLine.fillColor = [UIColor clearColor].CGColor;
		_gridLine.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.025].CGColor;
		_gridLine.lineWidth = 0.6;
		[self.layer addSublayer:_gridLine];

		[self updatePrimary:c1 secondary:c2 tertiary:c3];
	}
	return self;
}

- (void)layoutSubviews
{
	[super layoutSubviews];
	CGFloat w = self.bounds.size.width, h = self.bounds.size.height;
	if (w < 10 || h < 10) return;
	[CATransaction begin];
	[CATransaction setDisableActions:YES];
	_topAura.frame = self.bounds;
	UIBezierPath *hp = [UIBezierPath bezierPath];
	[hp moveToPoint:CGPointMake(w * 0.12, 0.0)];
	[hp addLineToPoint:CGPointMake(w * 0.92, h * 0.34)];
	[hp moveToPoint:CGPointMake(0.0, h * 0.18)];
	[hp addLineToPoint:CGPointMake(w, h * 0.56)];
	_gridLine.frame = self.bounds;
	_gridLine.path = hp.CGPath;
	[CATransaction commit];
}

- (void)updatePrimary:(UIColor *)c1 secondary:(UIColor *)c2 tertiary:(UIColor *)c3
{
	(void)c2; (void)c3;
	/* Strictly restrained dark obsidian + crimson top wash (no purple/cyan/green blobs). */
	CGFloat r = 0, g = 0, b = 0, a = 0;
	BOOL hot = (c1 != nil && [c1 getRed:&r green:&g blue:&b alpha:&a] && r > 0.72 && g < 0.30);
	CGFloat peak = hot ? 0.20 : 0.13;
	[CATransaction begin];
	[CATransaction setDisableActions:YES];
	_topAura.colors = @[
		(id)[UIColor colorWithRed:0.76 green:0.08 blue:0.13 alpha:peak].CGColor,
		(id)[UIColor colorWithRed:0.35 green:0.04 blue:0.07 alpha:peak * 0.28].CGColor,
		(id)[UIColor clearColor].CGColor,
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
@property (nonatomic, readonly) rw_gs_dock_telem_t dockTelem;
+ (instancetype)shared;
- (void)startForegroundPolling;
- (void)stopForegroundPolling;
- (void)refreshNow;
- (void)runArgs:(NSArray<NSString *> *)args optimisticCfg:(rw_control_cfg_t)opt;
- (void)runGameSpaceArgs:(NSArray<NSString *> *)args optimisticGs:(rw_gs_cfg_t)optGs;
- (void)runDockArgs:(NSArray<NSString *> *)args optimisticDock:(rw_gs_dock_telem_t)optDock;
- (void)runRawCtlArgs:(NSArray<NSString *> *)args completion:(void (^)(int rc))completion;
- (void)launchGameWithBundleID:(NSString *)bundleID;
@end

@implementation RMCDataStore {
	dispatch_queue_t _ioQueue;
	dispatch_source_t _pollTimer;
	int _notifyTokens[5];
	rw_control_cfg_t _cfg;
	rw_control_telem_t _telem;
	rw_gs_cfg_t _gsCfg;
	rw_gs_active_t _gsActive;
	rw_gs_dock_telem_t _dockTelem;
	uint64_t _cmdSeq;
	uint64_t _dockSeq;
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
		rw_gs_dock_init(&_dockTelem);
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
- (rw_gs_dock_telem_t)dockTelem { return _dockTelem; }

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
	uint64_t expectedDockSeq = _dockSeq;
	__weak typeof(self) weakSelf = self;
	dispatch_async(_ioQueue, ^{
		rw_control_cfg_t loadedCfg;
		rw_gs_cfg_t loadedGs;
		rw_gs_active_t loadedAct;
		rw_control_telem_t snap;
		rw_gs_dock_telem_t dockSnap;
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

		rw_gs_dock_init(&dockSnap);
		if (rmc_read_sysctl_str("hw.nx789j_chg_ctrl_stats", buf, sizeof(buf))) {
			(void)rw_gs_parse_chg_stats(buf, &dockSnap);
		}
		if (rmc_read_sysctl_str("hw.nx789j_audio_w63_stats", buf, sizeof(buf))) {
			(void)rw_gs_parse_audio_w63_stats(buf, &dockSnap);
		}
		if (rmc_read_sysctl_str("hw.nx789j_disp_w65_stats", buf, sizeof(buf))) {
			(void)rw_gs_parse_disp_w65_stats(buf, &dockSnap);
		}
		if (rmc_read_sysctl_str("hw.nx789j_therm_w66_stats", buf, sizeof(buf))) {
			(void)rw_gs_parse_therm_w66_stats(buf, &dockSnap);
		}
		if (rmc_read_sysctl_str("hw.nx789j_game_pace_stats", buf, sizeof(buf))) {
			(void)rw_gs_parse_game_pace_w73_stats(buf, &dockSnap);
		}
		if (rmc_read_sysctl_str("hw.nx789j_triggers_stats", buf, sizeof(buf))) {
			(void)rw_gs_parse_triggers_stats(buf, &dockSnap);
		}

		dispatch_async(dispatch_get_main_queue(), ^{
			__strong typeof(self) ss = weakSelf;
			if (!ss) return;
			ss->_telem = snap;
			ss->_gsActive = loadedAct;
			if (ss->_dockSeq == expectedDockSeq) {
				ss->_dockTelem = dockSnap;
			}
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

- (void)runDockArgs:(NSArray<NSString *> *)args optimisticDock:(rw_gs_dock_telem_t)optDock
{
	_dockTelem = optDock;
	uint64_t seq = ++_dockSeq;
	[[NSNotificationCenter defaultCenter] postNotificationName:kRMCDataUpdated object:self];

	__weak typeof(self) weakSelf = self;
	dispatch_async(_ioQueue, ^{
		__strong typeof(self) ss = weakSelf;
		if (!ss) return;
		(void)[ss _spawnCtlBlocking:args];
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 200LL * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
			__strong typeof(self) ss2 = weakSelf;
			if (ss2 && ss2->_dockSeq == seq) {
				[ss2 refreshNow];
			}
		});
	});
}

- (void)runRawCtlArgs:(NSArray<NSString *> *)args completion:(void (^)(int rc))completion
{
	__weak typeof(self) weakSelf = self;
	dispatch_async(_ioQueue, ^{
		__strong typeof(self) ss = weakSelf;
		int rc = ss ? [ss _spawnCtlBlocking:args] : ENOENT;
		dispatch_async(dispatch_get_main_queue(), ^{
			if (completion) completion(rc);
			__strong typeof(self) ss2 = weakSelf;
			if (ss2) [ss2 refreshNow];
		});
	});
}

- (void)launchGameWithBundleID:(NSString *)bundleID
{
	if (bundleID.length == 0) return;
	NSString *bidCopy = [bundleID copy];
	__weak typeof(self) weakSelf = self;
	dispatch_async(_ioQueue, ^{
		__strong typeof(self) ss = weakSelf;
		if (ss) {
			(void)[ss _spawnCtlBlocking:@[@"gs-enter", bidCopy]];
		}
		dispatch_async(dispatch_get_main_queue(), ^{
			BOOL opened = NO;
			Class wsCls = NSClassFromString(@"LSApplicationWorkspace");
			SEL defSel = NSSelectorFromString(@"defaultWorkspace");
			SEL openSel = NSSelectorFromString(@"openApplicationWithBundleID:");
			if (wsCls != Nil && [wsCls respondsToSelector:defSel]) {
				id ws = ((id (*)(id, SEL))objc_msgSend)(wsCls, defSel);
				if (ws != nil && [ws respondsToSelector:openSel]) {
					opened = ((BOOL (*)(id, SEL, id))objc_msgSend)(ws, openSel, bidCopy);
				}
			}
			if (!opened) {
				dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
					const char *uiopenCands[] = { "/var/jb/usr/bin/uiopen", "/usr/bin/uiopen" };
					for (size_t i = 0; i < 2; i++) {
						if (access(uiopenCands[i], X_OK) == 0) {
							char *argv_exec[] = { (char *)uiopenCands[i], (char *)"--bundleid", (char *)[bidCopy UTF8String], NULL };
							char *const envp_exec[] = { (char *)"PATH=/var/jb/usr/bin:/usr/bin:/bin", NULL };
							pid_t pid = -1;
							if (posix_spawn(&pid, uiopenCands[i], NULL, NULL, argv_exec, envp_exec) == 0) {
								int status = 0;
								while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
								break;
							}
						}
					}
				});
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
			(id)rmc_silver().CGColor,
			(id)[UIColor colorWithRed:0.86 green:0.30 blue:0.34 alpha:1.0].CGColor,
			(id)rmc_crimson().CGColor,
		];
		_arcGrad.locations = @[@0.0, @0.60, @1.0];
		_arcGrad.mask = _arcMask;
		[self.layer addSublayer:_arcGrad];

		_rotorGlow = [[UIView alloc] init];
		_rotorGlow.translatesAutoresizingMaskIntoConstraints = NO;
		_rotorGlow.backgroundColor = [UIColor colorWithRed:0.875 green:0.118 blue:0.173 alpha:0.06];
		_rotorGlow.layer.cornerRadius = 64.0;
		[self addSubview:_rotorGlow];

		_rotorImg = [[UIImageView alloc] initWithImage:rmc_load_asset(@"rmc_turbine_rotor")];
		_rotorImg.translatesAutoresizingMaskIntoConstraints = NO;
		_rotorImg.contentMode = UIViewContentModeScaleAspectFit;
		_rotorImg.layer.shadowColor = rmc_crimson().CGColor;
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

		_glassBg = rmc_make_liquid_glass_view(0, YES, nil, 15.0, NO);
		_glassBg.layer.cornerRadius = 15.0;
		_glassBg.layer.cornerCurve = kCACornerCurveContinuous;
		_glassBg.layer.masksToBounds = YES;
		_glassBg.layer.borderWidth = 0.6;
		_glassBg.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.10].CGColor;
		_glassBg.backgroundColor = [UIColor colorWithRed:0.059 green:0.071 blue:0.102 alpha:0.82];
		[self addSubview:_glassBg];

		UIView *cv = _glassBg.contentView;

		_emblemGlow = [[UIView alloc] init];
		_emblemGlow.translatesAutoresizingMaskIntoConstraints = NO;
		_emblemGlow.hidden = YES;
		[cv addSubview:_emblemGlow];

		_emblemView = [[UIImageView alloc] initWithImage:rmc_load_asset(rmc_scene_asset(mode))];
		_emblemView.translatesAutoresizingMaskIntoConstraints = NO;
		_emblemView.userInteractionEnabled = NO;
		_emblemView.contentMode = UIViewContentModeScaleAspectFit;
		[cv addSubview:_emblemView];

		_activeDot = [[UIView alloc] init];
		_activeDot.translatesAutoresizingMaskIntoConstraints = NO;
		_activeDot.hidden = YES;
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
	[UIView animateWithDuration:0.20 animations:^{
		self->_glassBg.effect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleDark];
		self->_glassBg.backgroundColor = selected
		    ? [UIColor colorWithRed:0.635 green:0.071 blue:0.118 alpha:0.46]
		    : [UIColor colorWithRed:0.059 green:0.071 blue:0.102 alpha:0.82];
		self->_glassBg.layer.borderWidth = selected ? 1.0 : 0.6;
		self->_glassBg.layer.borderColor = (selected
		    ? [UIColor colorWithRed:0.94 green:0.26 blue:0.32 alpha:0.78]
		    : [UIColor colorWithWhite:1.0 alpha:0.10]).CGColor;
		self->_specLabel.textColor = selected ? [UIColor colorWithWhite:0.92 alpha:1.0] : [UIColor colorWithWhite:0.62 alpha:1.0];
	}];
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

		_glassBg = rmc_make_liquid_glass_view(0, YES, nil, 12.0, NO);
		_glassBg.layer.cornerRadius = 12.0;
		_glassBg.layer.cornerCurve = kCACornerCurveContinuous;
		_glassBg.layer.masksToBounds = YES;
		_glassBg.layer.borderWidth = 0.6;
		_glassBg.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.10].CGColor;
		_glassBg.backgroundColor = [UIColor colorWithRed:0.059 green:0.071 blue:0.102 alpha:0.80];
		[self addSubview:_glassBg];
		UIView *cv = _glassBg.contentView;

		_accentBar = [[UIView alloc] init];
		_accentBar.translatesAutoresizingMaskIntoConstraints = NO;
		_accentBar.hidden = YES;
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
				[self.heightAnchor constraintEqualToConstant:56],
				[_titleLabel.centerYAnchor constraintEqualToAnchor:cv.centerYAnchor constant:-8],
				[_titleLabel.leadingAnchor constraintEqualToAnchor:cv.leadingAnchor constant:6],
				[_titleLabel.trailingAnchor constraintEqualToAnchor:cv.trailingAnchor constant:-6],
				[_subLabel.topAnchor constraintEqualToAnchor:_titleLabel.bottomAnchor constant:2],
				[_subLabel.leadingAnchor constraintEqualToAnchor:cv.leadingAnchor constant:6],
				[_subLabel.trailingAnchor constraintEqualToAnchor:cv.trailingAnchor constant:-6],
			]];
		} else {
			[NSLayoutConstraint activateConstraints:@[
				[self.heightAnchor constraintEqualToConstant:44],
				[_titleLabel.centerYAnchor constraintEqualToAnchor:cv.centerYAnchor],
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
		_glassBg.effect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleDark];
		_glassBg.backgroundColor = selected
		    ? [UIColor colorWithRed:0.635 green:0.071 blue:0.118 alpha:0.46]
		    : [UIColor colorWithRed:0.059 green:0.071 blue:0.102 alpha:0.80];
		_glassBg.layer.borderWidth = selected ? 1.0 : 0.6;
		_glassBg.layer.borderColor = (selected
		    ? [UIColor colorWithRed:0.94 green:0.26 blue:0.32 alpha:0.78]
		    : [UIColor colorWithWhite:1.0 alpha:0.10]).CGColor;
	}
	_titleLabel.textColor = selected ? [UIColor whiteColor] : [UIColor colorWithRed:0.62 green:0.65 blue:0.71 alpha:1.0];
	if (_subLabel != nil) {
		_subLabel.textColor = selected ? [UIColor colorWithWhite:0.90 alpha:1.0] : [UIColor colorWithRed:0.45 green:0.49 blue:0.55 alpha:1.0];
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
	UISwitch *_gamePaceSwitch;
	UILabel *_gamePaceSubLabel;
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
	_cpuGauge = [[RMCArcGaugeView alloc] initWithTitle:@"CPU PRIME" unit:@"GHz" accent:rmc_silver()];
	_gpuGauge = [[RMCArcGaugeView alloc] initWithTitle:@"ADRENO 830" unit:@"MHz" accent:rmc_crimson()];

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

	/* Wave-73 Frame-Paced Thermal Control Row */
	{
		UIView *gpRow = [[UIView alloc] init];
		gpRow.translatesAutoresizingMaskIntoConstraints = NO;
		UILabel *gpTitle = [[UILabel alloc] init];
		gpTitle.translatesAutoresizingMaskIntoConstraints = NO;
		gpTitle.text = @"稳帧温控 (Wave-73)";
		gpTitle.font = [UIFont systemFontOfSize:14.5 weight:UIFontWeightMedium];
		gpTitle.textColor = [UIColor colorWithWhite:0.95 alpha:1.0];
		[gpRow addSubview:gpTitle];

		_gamePaceSubLabel = [[UILabel alloc] init];
		_gamePaceSubLabel.translatesAutoresizingMaskIntoConstraints = NO;
		_gamePaceSubLabel.text = @"已开启 · 动态追踪";
		_gamePaceSubLabel.font = [UIFont monospacedDigitSystemFontOfSize:11.5 weight:UIFontWeightRegular];
		_gamePaceSubLabel.textColor = [UIColor colorWithWhite:0.62 alpha:1.0];
		[gpRow addSubview:_gamePaceSubLabel];

		_gamePaceSwitch = [[UISwitch alloc] init];
		_gamePaceSwitch.translatesAutoresizingMaskIntoConstraints = NO;
		_gamePaceSwitch.onTintColor = rmc_crimson();
		_gamePaceSwitch.on = YES;
		[_gamePaceSwitch addTarget:self action:@selector(_gamePaceSwitchChanged:) forControlEvents:UIControlEventValueChanged];
		[gpRow addSubview:_gamePaceSwitch];

		[NSLayoutConstraint activateConstraints:@[
			[gpRow.heightAnchor constraintEqualToConstant:58],
			[gpTitle.leadingAnchor constraintEqualToAnchor:gpRow.leadingAnchor constant:16],
			[gpTitle.topAnchor constraintEqualToAnchor:gpRow.topAnchor constant:10],
			[gpTitle.trailingAnchor constraintLessThanOrEqualToAnchor:_gamePaceSwitch.leadingAnchor constant:-10],
			[_gamePaceSubLabel.leadingAnchor constraintEqualToAnchor:gpTitle.leadingAnchor],
			[_gamePaceSubLabel.topAnchor constraintEqualToAnchor:gpTitle.bottomAnchor constant:2],
			[_gamePaceSubLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_gamePaceSwitch.leadingAnchor constant:-10],
			[_gamePaceSwitch.trailingAnchor constraintEqualToAnchor:gpRow.trailingAnchor constant:-16],
			[_gamePaceSwitch.centerYAnchor constraintEqualToAnchor:gpRow.centerYAnchor],
		]];
		[optStack addArrangedSubview:gpRow];

		UIView *gpDv = [[UIView alloc] init];
		gpDv.translatesAutoresizingMaskIntoConstraints = NO;
		gpDv.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
		[gpDv.heightAnchor constraintEqualToConstant:0.6].active = YES;
		[optStack addArrangedSubview:gpDv];
	}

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
		sw.onTintColor = rmc_crimson();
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
	                    accent:(curMode == RW_PERF_DIABLO ? rmc_crimson() : rmc_silver())];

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
	                  subColor:(t.gpu_min_mhz > 0 ? rmc_crimson() : rmc_silver())
	                    accent:rmc_crimson()];

	_stripRPMVal.text = t.fan_valid
	    ? (t.fan_rpm > 0 ? [NSString stringWithFormat:@"%u RPM", t.fan_rpm] : @"待机")
	    : @"--";
	_stripRPMVal.textColor = (t.fan_rpm > 0) ? rmc_silver() : [UIColor colorWithWhite:0.62 alpha:1.0];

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
	rw_gs_dock_telem_t dt = [RMCDataStore shared].dockTelem;
	BOOL gpOn = (dt.game_pace_en != 0);
	if (_gamePaceSwitch.on != gpOn) {
		[_gamePaceSwitch setOn:gpOn animated:YES];
	}
	if (gpOn && dt.game_pace_band > 0) {
		_gamePaceSubLabel.text = [NSString stringWithFormat:@"已锁 %d FPS · GPU上限 %dM · DDR省电 %llu次",
		    dt.game_pace_band, dt.game_pace_cap_mhz, (unsigned long long)dt.game_pace_ddr_saved];
	} else if (gpOn) {
		_gamePaceSubLabel.text = [NSString stringWithFormat:@"已开启 · 动态追踪 · DDR省电 %llu次",
		    (unsigned long long)dt.game_pace_ddr_saved];
	} else {
		_gamePaceSubLabel.text = @"已关闭 · 传统温控曲线";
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

- (void)_gamePaceSwitchChanged:(UISwitch *)sw
{
	rmc_haptic(UIImpactFeedbackStyleLight);
	rw_gs_dock_telem_t d = [RMCDataStore shared].dockTelem;
	d.game_pace_en = sw.on ? 1 : 0;
	[[RMCDataStore shared] runDockArgs:@[@"game-pace", sw.on ? @"1" : @"0"] optimisticDock:d];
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

	[tStack addArrangedSubview:[self _makeThermalRow:@"SoC 核心温度" barOut:&_socBar valOut:&_socVal tint:rmc_crimson()]];
	[tStack addArrangedSubview:[self _makeThermalRow:@"电池温度 / 电量" barOut:&_battBar valOut:&_battVal tint:rmc_silver()]];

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
	_dutyBigLabel.textColor = rmc_silver();
	[slCard.contentView addSubview:_dutyBigLabel];

	_dutySlider = [[UISlider alloc] init];
	_dutySlider.translatesAutoresizingMaskIntoConstraints = NO;
	_dutySlider.minimumValue = (float)RW_FAN_DUTY_MIN_RUN;
	_dutySlider.maximumValue = (float)RW_FAN_DUTY_MAX;
	_dutySlider.minimumTrackTintColor = rmc_crimson();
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
	UIColor *accent = (t.fan_rpm >= 18000) ? rmc_crimson() : (spinning ? rmc_silver() : [UIColor colorWithWhite:0.55 alpha:1.0]);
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
		UIColor *c = (i == 0) ? [UIColor colorWithWhite:0.55 alpha:1.0] : rmc_crimson();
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
	RMCTileButton *_imaxTiles[3];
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
	_chipBadge.textColor = rmc_silver();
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

	static NSString *const kImaxTitles[3] = { @"节能 20mA", @"标准 40mA", @"高亮 55mA" };
	for (int i = 0; i < 3; i++) {
		RMCTileButton *it = [[RMCTileButton alloc] initWithTitle:kImaxTitles[i] sub:nil];
		it.tag = i;
		[it addTarget:self action:@selector(_imaxTileTap:) forControlEvents:UIControlEventTouchUpInside];
		_imaxTiles[i] = it;
	}
	UIStackView *imaxRow = [[UIStackView alloc] initWithArrangedSubviews:@[_imaxTiles[0], _imaxTiles[1], _imaxTiles[2]]];
	imaxRow.axis = UILayoutConstraintAxisHorizontal;
	imaxRow.distribution = UIStackViewDistributionFillEqually;
	imaxRow.spacing = 8.0;
	[cpStack addArrangedSubview:imaxRow];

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
		_chipBadge.textColor = rmc_silver();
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
	for (int i = 0; i < 3; i++) {
		[_imaxTiles[i] setTileSelected:(i == segIdx) accent:rmc_crimson()];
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

- (void)_imaxTileTap:(RMCTileButton *)sender
{
	static const int kImaxVals[3] = { 4, 9, 11 };
	if (sender.tag < 0 || sender.tag >= 3) return;
	rmc_haptic(UIImpactFeedbackStyleLight);
	rw_control_cfg_t opt = [RMCDataStore shared].cfg;
	opt.rgb_imax = kImaxVals[sender.tag];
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
rmc_gs_fs_short_title(int fsMode)
{
	switch (fsMode) {
	case RW_GS_FS_LANDSCAPE_KEEP_BOTTOM: return @"横屏全屏";
	case RW_GS_FS_FULL_ALL:              return @"沉浸全屏";
	default:                             return @"系统默认";
	}
}

static UIImage *rmc_load_bundle_icon(NSString *appPath, NSDictionary *info);
static NSArray<RMCInstalledApp *> *rmc_scan_installed_user_apps(void);

static UIImage *
rmc_try_runtime_app_icon(NSString *bundleID)
{
	if (bundleID.length == 0) return nil;
	Class proxyCls = NSClassFromString(@"LSApplicationProxy");
	SEL proxySel = NSSelectorFromString(@"applicationProxyForIdentifier:");
	if (proxyCls != Nil && [proxyCls respondsToSelector:proxySel]) {
		id proxy = ((id (*)(id, SEL, id))objc_msgSend)(proxyCls, proxySel, bundleID);
		if (proxy != nil) {
			SEL iconSel = NSSelectorFromString(@"iconDataForVariant:");
			if ([proxy respondsToSelector:iconSel]) {
				NSData *data = ((id (*)(id, SEL, int))objc_msgSend)(proxy, iconSel, 2);
				if ([data isKindOfClass:[NSData class]] && data.length > 0) {
					UIImage *img = [UIImage imageWithData:data];
					if (img != nil) return img;
				}
			}
			SEL urlSel = NSSelectorFromString(@"bundleURL");
			if ([proxy respondsToSelector:urlSel]) {
				NSURL *url = ((id (*)(id, SEL))objc_msgSend)(proxy, urlSel);
				if ([url isKindOfClass:[NSURL class]] && url.path.length > 0) {
					NSString *plist = [url.path stringByAppendingPathComponent:@"Info.plist"];
					NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:plist];
					if ([info isKindOfClass:[NSDictionary class]]) {
						return rmc_load_bundle_icon(url.path, info);
					}
				}
			}
		}
	}
	return nil;
}

static NSDictionary<NSString *, UIImage *> *
rmc_build_icon_cache(void)
{
	NSMutableDictionary<NSString *, UIImage *> *cache = [NSMutableDictionary dictionary];
	NSArray<RMCInstalledApp *> *apps = rmc_scan_installed_user_apps();
	for (RMCInstalledApp *app in apps) {
		if (app.bundleID.length > 0 && app.icon != nil) {
			cache[app.bundleID] = app.icon;
		}
	}
	return cache;
}

static UIImage *
rmc_make_monogram_icon(NSString *name, UIColor *accent)
{
	CGSize sz = CGSizeMake(120, 120);
	UIGraphicsBeginImageContextWithOptions(sz, NO, 0.0);
	CGContextRef ctx = UIGraphicsGetCurrentContext();
	UIBezierPath *bg = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, sz.width, sz.height) cornerRadius:28.0];
	[bg addClip];

	CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
	UIColor *c1 = [accent colorWithAlphaComponent:0.55];
	UIColor *c2 = [UIColor colorWithRed:0.06 green:0.07 blue:0.12 alpha:1.0];
	NSArray *cols = @[(__bridge id)c1.CGColor, (__bridge id)c2.CGColor];
	CGFloat locs[2] = {0.0, 1.0};
	CGGradientRef grad = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)cols, locs);
	CGContextDrawLinearGradient(ctx, grad, CGPointMake(0, 0), CGPointMake(sz.width, sz.height), 0);
	CGGradientRelease(grad);
	CGColorSpaceRelease(cs);

	[[UIColor colorWithWhite:1.0 alpha:0.22] setStroke];
	bg.lineWidth = 2.0;
	[bg stroke];

	NSString *ch = (name.length > 0) ? [[name substringToIndex:1] uppercaseString] : @"G";
	NSDictionary *attrs = @{
		NSFontAttributeName: [UIFont systemFontOfSize:52.0 weight:UIFontWeightBlack],
		NSForegroundColorAttributeName: [UIColor whiteColor],
	};
	CGSize ts = [ch sizeWithAttributes:attrs];
	[ch drawAtPoint:CGPointMake((sz.width - ts.width) * 0.5, (sz.height - ts.height) * 0.5) withAttributes:attrs];

	UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
	UIGraphicsEndImageContext();
	return img;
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
			UIImage *icon = rmc_load_bundle_icon(appPath, info);
			if (icon == nil) {
				icon = rmc_try_runtime_app_icon(bid);
			}
			app.icon = icon;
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

/* ---- Shared Official RedMagic 10 Pro Theme, Audio & Chamfered Glass Components ---- */

static inline UIColor *gs5_obsidian(void)      { return [UIColor colorWithRed:0.016 green:0.016 blue:0.024 alpha:1.0]; } /* #040406 */
static inline UIColor *gs5_crimson_hi(void)    { return [UIColor colorWithRed:0.729 green:0.086 blue:0.133 alpha:0.90]; } /* rgba(186,22,34,0.90) */
static inline UIColor *gs5_crimson_lo(void)    { return [UIColor colorWithRed:0.322 green:0.035 blue:0.063 alpha:0.94]; } /* rgba(82,9,16,0.94) */
static inline UIColor *gs5_crimson_rim(void)   { return [UIColor colorWithRed:0.949 green:0.290 blue:0.345 alpha:0.72]; } /* rgba(242,74,88,0.72) */
static inline UIColor *gs5_crimson_text(void)  { return [UIColor colorWithRed:0.898 green:0.176 blue:0.227 alpha:1.0]; }  /* #E52D3A */
static inline UIColor *gs5_text_hi(void)       { return [UIColor colorWithRed:0.957 green:0.965 blue:0.976 alpha:1.0]; }
static inline UIColor *gs5_text_mid(void)      { return [UIColor colorWithRed:0.620 green:0.651 blue:0.710 alpha:1.0]; }
static inline UIColor *gs5_text_dim(void)      { return [UIColor colorWithRed:0.494 green:0.525 blue:0.588 alpha:1.0]; }
static inline UIColor *gs5_hairline(void)      { return [UIColor colorWithWhite:1.0 alpha:0.12]; }

static void
rmc_play_ui_sfx(NSString *baseName, float volume)
{
	static AVAudioPlayer *sUiPlayer = nil;
	NSString *wavPath = [[NSBundle mainBundle] pathForResource:baseName ofType:@"wav"];
	if (wavPath == nil) return;
	NSURL *url = [NSURL fileURLWithPath:wavPath];
	NSError *err = nil;
	AVAudioSession *sess = [AVAudioSession sharedInstance];
	[sess setCategory:AVAudioSessionCategoryPlayback
	      withOptions:(AVAudioSessionCategoryOptionMixWithOthers | AVAudioSessionCategoryOptionDuckOthers)
	            error:&err];
	[sess setActive:YES error:&err];
	sUiPlayer = [[AVAudioPlayer alloc] initWithContentsOfURL:url error:&err];
	if (sUiPlayer != nil && err == nil) {
		sUiPlayer.volume = volume;
		[sUiPlayer prepareToPlay];
		[sUiPlayer play];
	}
}

/* Safely request interface orientation via UIWindowSceneGeometryPreferencesIOS */
static void
gs_request_orientation(UIViewController *vc, UIInterfaceOrientationMask mask)
{
	if (vc == nil) return;
	if ([vc respondsToSelector:@selector(setNeedsUpdateOfSupportedInterfaceOrientations)]) {
		[vc setNeedsUpdateOfSupportedInterfaceOrientations];
	}
	UIWindowScene *scene = vc.view.window.windowScene;
	if (scene == nil) {
		for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
			if ([s isKindOfClass:[UIWindowScene class]] && s.activationState == UISceneActivationStateForegroundActive) {
				scene = (UIWindowScene *)s;
				break;
			}
		}
	}
	if (scene == nil) return;
	Class prefCls = NSClassFromString(@"UIWindowSceneGeometryPreferencesIOS");
	SEL reqSel = NSSelectorFromString(@"requestGeometryUpdateWithPreferences:errorHandler:");
	SEL initSel = NSSelectorFromString(@"initWithInterfaceOrientations:");
	if (prefCls != Nil && [scene respondsToSelector:reqSel] && [prefCls instancesRespondToSelector:initSel]) {
		id prefs = ((id (*)(id, SEL, UIInterfaceOrientationMask))objc_msgSend)([prefCls alloc], initSel, mask);
		if (prefs != nil) {
			((void (*)(id, SEL, id, void (^)(NSError *)))objc_msgSend)(scene, reqSel, prefs, ^(NSError *err) {
				(void)err;
			});
		}
	}
}

static CGPathRef
gs5_chamfer_path(CGRect r, CGFloat tl, CGFloat tr, CGFloat br, CGFloat bl)
{
	CGFloat w = r.size.width, h = r.size.height;
	CGFloat maxC = MAX(0.0, MIN(w, h) * 0.50);
	tl = MIN(MAX(0.0, tl), maxC);
	tr = MIN(MAX(0.0, tr), maxC);
	br = MIN(MAX(0.0, br), maxC);
	bl = MIN(MAX(0.0, bl), maxC);
	CGFloat x0 = r.origin.x, y0 = r.origin.y;
	CGFloat x1 = x0 + w,     y1 = y0 + h;
	CGMutablePathRef path = CGPathCreateMutable();
	CGPathMoveToPoint(path, NULL, x0 + tl, y0);
	CGPathAddLineToPoint(path, NULL, x1 - tr, y0);
	if (tr > 0.0) CGPathAddLineToPoint(path, NULL, x1, y0 + tr);
	CGPathAddLineToPoint(path, NULL, x1, y1 - br);
	if (br > 0.0) CGPathAddLineToPoint(path, NULL, x1 - br, y1);
	CGPathAddLineToPoint(path, NULL, x0 + bl, y1);
	if (bl > 0.0) CGPathAddLineToPoint(path, NULL, x0, y1 - bl);
	CGPathAddLineToPoint(path, NULL, x0, y0 + tl);
	CGPathCloseSubpath(path);
	return path;
}

static CGPathRef
gs5_hexagon_path(CGRect r)
{
	CGFloat cx = CGRectGetMidX(r), cy = CGRectGetMidY(r);
	CGFloat rx = r.size.width * 0.48, ry = r.size.height * 0.48;
	CGMutablePathRef p = CGPathCreateMutable();
	for (int i = 0; i < 6; i++) {
		double ang = (M_PI / 3.0) * i - (M_PI / 6.0); /* flat-vertical sides, pointy top/bottom */
		CGFloat x = cx + (CGFloat)(cos(ang) * rx);
		CGFloat y = cy + (CGFloat)(sin(ang) * ry);
		if (i == 0) CGPathMoveToPoint(p, NULL, x, y);
		else CGPathAddLineToPoint(p, NULL, x, y);
	}
	CGPathCloseSubpath(p);
	return p;
}

/* ---- Smoked Dark Glass Chamfered Panel ---- */

@interface GS5SmokedPanel : UIView
@property (nonatomic, assign) CGFloat cutTL, cutTR, cutBR, cutBL;
@property (nonatomic, strong, readonly) UIView *body;
@end

@implementation GS5SmokedPanel {
	UIVisualEffectView *_blur;
	UIView *_tint;
	CAShapeLayer *_mask;
	CAShapeLayer *_rim;
}

- (instancetype)initWithFrame:(CGRect)frame
{
	self = [super initWithFrame:frame];
	if (self) {
		self.backgroundColor = [UIColor clearColor];
		_cutTL = 16.0; _cutTR = 4.0; _cutBR = 16.0; _cutBL = 4.0;

		_blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleDark]];
		[self addSubview:_blur];

		_tint = [[UIView alloc] init];
		_tint.backgroundColor = [UIColor colorWithRed:0.047 green:0.059 blue:0.086 alpha:0.56];
		[self addSubview:_tint];

		_body = [[UIView alloc] init];
		_body.backgroundColor = [UIColor clearColor];
		[self addSubview:_body];

		_mask = [CAShapeLayer layer];
		_rim = [CAShapeLayer layer];
		_rim.fillColor = [UIColor clearColor].CGColor;
		_rim.strokeColor = gs5_hairline().CGColor;
		_rim.lineWidth = 0.7;
		[self.layer addSublayer:_rim];
	}
	return self;
}

- (void)layoutSubviews
{
	[super layoutSubviews];
	CGRect b = self.bounds;
	if (b.size.width <= 1.0 || b.size.height <= 1.0) return;
	_blur.frame = b;
	_tint.frame = b;
	_body.frame = b;
	[CATransaction begin];
	[CATransaction setDisableActions:YES];
	CGPathRef p = gs5_chamfer_path(b, _cutTL, _cutTR, _cutBR, _cutBL);
	_mask.frame = b;
	_mask.path = p;
	self.layer.mask = _mask;
	_rim.frame = b;
	_rim.path = p;
	[self.layer addSublayer:_rim];
	CGPathRelease(p);
	[CATransaction commit];
}

@end

/* ---- Official Deep-Crimson / Smoked-Glass Chamfered Button ---- */

@interface GS5GlassButton : UIControl
@property (nonatomic, assign) BOOL active;
@property (nonatomic, assign) BOOL hexagon;
@property (nonatomic, assign) CGFloat cutTL, cutTR, cutBR, cutBL;
@property (nonatomic, strong, readonly) UILabel *titleLbl;
@property (nonatomic, strong, readonly) UIImageView *iconView;
- (void)setCutTL:(CGFloat)tl tr:(CGFloat)tr br:(CGFloat)br bl:(CGFloat)bl;
- (void)setTitle:(NSString *)title fontSize:(CGFloat)fs icon:(UIImage *)img;
@end

@implementation GS5GlassButton {
	CAGradientLayer *_grad;
	CAShapeLayer *_mask;
	CAShapeLayer *_rim;
}

- (instancetype)initWithFrame:(CGRect)frame
{
	self = [super initWithFrame:frame];
	if (self) {
		self.backgroundColor = [UIColor clearColor];
		_cutTL = 8.0; _cutTR = 3.0; _cutBR = 8.0; _cutBL = 3.0;
		_active = NO;
		_hexagon = NO;

		_grad = [CAGradientLayer layer];
		_grad.startPoint = CGPointMake(0.0, 0.0);
		_grad.endPoint = CGPointMake(1.0, 1.0);
		[self.layer addSublayer:_grad];

		_mask = [CAShapeLayer layer];
		_grad.mask = _mask;

		_rim = [CAShapeLayer layer];
		_rim.fillColor = [UIColor clearColor].CGColor;
		[self.layer addSublayer:_rim];

		_iconView = [[UIImageView alloc] init];
		_iconView.contentMode = UIViewContentModeScaleAspectFit;
		_iconView.userInteractionEnabled = NO;
		_iconView.hidden = YES;
		[self addSubview:_iconView];

		_titleLbl = [[UILabel alloc] init];
		_titleLbl.textAlignment = NSTextAlignmentCenter;
		_titleLbl.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
		_titleLbl.adjustsFontSizeToFitWidth = YES;
		_titleLbl.minimumScaleFactor = 0.78;
		_titleLbl.userInteractionEnabled = NO;
		[self addSubview:_titleLbl];

		[self _applyLook];
	}
	return self;
}

- (void)setCutTL:(CGFloat)tl tr:(CGFloat)tr br:(CGFloat)br bl:(CGFloat)bl
{
	_cutTL = tl; _cutTR = tr; _cutBR = br; _cutBL = bl;
	[self setNeedsLayout];
}

- (void)setTitle:(NSString *)title fontSize:(CGFloat)fs icon:(UIImage *)img
{
	_titleLbl.text = title ?: @"";
	_titleLbl.font = [UIFont systemFontOfSize:fs weight:(_active ? UIFontWeightBold : UIFontWeightMedium)];
	_iconView.image = img;
	_iconView.hidden = (img == nil);
	[self _applyLook];
	[self setNeedsLayout];
}

- (void)setActive:(BOOL)active
{
	_active = active;
	[self _applyLook];
}

- (void)_applyLook
{
	[CATransaction begin];
	[CATransaction setDisableActions:YES];
	if (_active) {
		_grad.colors = _hexagon
		    ? @[(__bridge id)[UIColor colorWithRed:0.588 green:0.071 blue:0.110 alpha:0.62].CGColor,
		        (__bridge id)[UIColor colorWithRed:0.280 green:0.030 blue:0.050 alpha:0.78].CGColor]
		    : @[(__bridge id)gs5_crimson_hi().CGColor,
		        (__bridge id)gs5_crimson_lo().CGColor];
		_rim.strokeColor = gs5_crimson_rim().CGColor;
		_rim.lineWidth = 1.0;
		_titleLbl.textColor = [UIColor whiteColor];
		_titleLbl.font = [UIFont systemFontOfSize:_titleLbl.font.pointSize weight:UIFontWeightBold];
		_iconView.tintColor = [UIColor whiteColor];
	} else {
		_grad.colors = @[
			(__bridge id)[UIColor colorWithRed:0.086 green:0.098 blue:0.133 alpha:0.68].CGColor,
			(__bridge id)[UIColor colorWithRed:0.047 green:0.055 blue:0.078 alpha:0.78].CGColor,
		];
		_rim.strokeColor = gs5_hairline().CGColor;
		_rim.lineWidth = 0.7;
		_titleLbl.textColor = gs5_text_mid();
		_titleLbl.font = [UIFont systemFontOfSize:_titleLbl.font.pointSize weight:UIFontWeightMedium];
		_iconView.tintColor = [UIColor colorWithRed:0.74 green:0.77 blue:0.82 alpha:1.0];
	}
	[CATransaction commit];
}

- (void)setHighlighted:(BOOL)highlighted
{
	[super setHighlighted:highlighted];
	[UIView animateWithDuration:0.08 delay:0 options:UIViewAnimationOptionBeginFromCurrentState animations:^{
		self.transform = highlighted ? CGAffineTransformMakeScale(0.95, 0.95) : CGAffineTransformIdentity;
		self.alpha = highlighted ? 0.85 : 1.0;
	} completion:nil];
}

- (void)layoutSubviews
{
	[super layoutSubviews];
	CGRect b = self.bounds;
	if (b.size.width <= 1.0 || b.size.height <= 1.0) return;

	[CATransaction begin];
	[CATransaction setDisableActions:YES];
	CGPathRef p = _hexagon ? gs5_hexagon_path(b) : gs5_chamfer_path(b, _cutTL, _cutTR, _cutBR, _cutBL);
	_grad.frame = b;
	_mask.frame = b;
	_mask.path = p;
	_rim.frame = b;
	_rim.path = p;
	CGPathRelease(p);
	[CATransaction commit];

	BOOL hasImg = !_iconView.hidden;
	BOOL hasTxt = (_titleLbl.text.length > 0);
	if (hasImg && !hasTxt) {
		CGFloat s = MIN(17.0, MIN(b.size.width, b.size.height) * 0.48);
		_iconView.frame = CGRectMake((b.size.width - s) * 0.5, (b.size.height - s) * 0.5, s, s);
		_titleLbl.frame = CGRectZero;
	} else if (hasImg && hasTxt) {
		CGSize ts = [_titleLbl.text sizeWithAttributes:@{NSFontAttributeName: _titleLbl.font}];
		CGFloat s = 14.0, gap = 6.0;
		CGFloat tot = s + gap + MIN(ts.width, b.size.width - 28.0);
		CGFloat sx = MAX(8.0, (b.size.width - tot) * 0.5);
		_iconView.frame = CGRectMake(sx, (b.size.height - s) * 0.5, s, s);
		_titleLbl.textAlignment = NSTextAlignmentLeft;
		_titleLbl.frame = CGRectMake(sx + s + gap, 0.0, MAX(12.0, b.size.width - (sx + s + gap) - 6.0), b.size.height);
	} else {
		_titleLbl.textAlignment = NSTextAlignmentCenter;
		_titleLbl.frame = CGRectInset(b, 6.0, 0.0);
	}
}

@end

/* ---- Single-game policy editor modal (Obsidian RedMagic Cockpit) ---- */

@interface RMCGameEditViewController : UIViewController
@property (nonatomic, copy) void (^onSaved)(void);
@property (nonatomic, assign) BOOL landscapeMode;
@property (nonatomic, strong) UIImage *appIcon;
- (instancetype)initWithGame:(rw_gs_game_t)game isExisting:(BOOL)existing;
@end

@implementation RMCGameEditViewController {
	rw_gs_game_t _game;
	BOOL _existing;
	UIView *_topBar;
	GS5GlassButton *_cancelBtn;
	UILabel *_navTitleLbl;
	GS5GlassButton *_saveBtn;

	UIScrollView *_scroll;
	UIView *_content;

	GS5SmokedPanel *_hdrCard;
	UIImageView *_iconImgView;
	UILabel *_hdrNameLbl;
	UILabel *_hdrSubLbl;
	UISwitch *_enableSw;

	GS5SmokedPanel *_hwCard;
	UILabel *_perfTitleLbl;
	NSArray<GS5GlassButton *> *_perfBtns;
	UILabel *_fanTitleLbl;
	NSArray<GS5GlassButton *> *_fanBtns;
	UIView *_dutyRow;
	UILabel *_dutyTitleLbl;
	UILabel *_dutyLabel;
	UISlider *_dutySlider;
	UILabel *_rgbTitleLbl;
	NSArray<GS5GlassButton *> *_rgbRow1Btns;
	NSArray<GS5GlassButton *> *_rgbRow2Btns;

	GS5SmokedPanel *_fsCard;
	UILabel *_fsTitleLbl;
	NSArray<GS5GlassButton *> *_fsBtns;
	UILabel *_fsHintLbl;
	GS5GlassButton *_delBtn;

	int _selPerf;
	int _selFan;
	int _selRgb;
	int _selFs;
}

- (instancetype)initWithGame:(rw_gs_game_t)game isExisting:(BOOL)existing
{
	self = [super init];
	if (self) {
		_game = game;
		rw_gs_game_clamp(&_game);
		_existing = existing;
		_selPerf = rw_ctrl_clamp_int(_game.perf_mode + 1, 0, 4);
		_selFan  = rw_ctrl_clamp_int(_game.fan_policy + 1, 0, 4);
		_selRgb  = rw_ctrl_clamp_int(_game.rgb_mode + 1, 0, 6);
		_selFs   = (_game.fs_mode > RW_GS_FS_OFF) ? 1 : 0;
		self.modalPresentationStyle = UIModalPresentationFullScreen;
		self.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
	}
	return self;
}

- (BOOL)prefersStatusBarHidden { return _landscapeMode; }
- (UIStatusBarStyle)preferredStatusBarStyle { return UIStatusBarStyleLightContent; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations
{
	return _landscapeMode ? UIInterfaceOrientationMaskLandscape : UIInterfaceOrientationMaskPortrait;
}

- (NSArray<GS5GlassButton *> *)_makeOpts:(NSArray<NSString *> *)items tagBase:(NSInteger)tagBase action:(SEL)sel parent:(UIView *)parent
{
	NSMutableArray<GS5GlassButton *> *arr = [NSMutableArray arrayWithCapacity:items.count];
	for (NSUInteger i = 0; i < items.count; i++) {
		GS5GlassButton *b = [[GS5GlassButton alloc] init];
		b.tag = tagBase + (NSInteger)i;
		[b setCutTL:7.0 tr:2.0 br:7.0 bl:2.0];
		[b setTitle:items[i] fontSize:12.0 icon:nil];
		[b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
		[parent addSubview:b];
		[arr addObject:b];
	}
	return arr;
}

- (UILabel *)_makeSectionLbl:(NSString *)text parent:(UIView *)parent
{
	UILabel *l = [[UILabel alloc] init];
	l.text = text;
	l.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold];
	l.textColor = gs5_text_mid();
	[parent addSubview:l];
	return l;
}

- (void)viewDidLoad
{
	[super viewDidLoad];
	self.view.backgroundColor = rmc_bg_obsidian();
	self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
	rmc_attach_ambient_bg(self.view, rmc_crimson(), rmc_crimson(), rmc_crimson());

	NSString *dn = [NSString stringWithUTF8String:_game.display_name];
	if (dn.length == 0) dn = @"游戏配置";

	/* Top Bar */
	_topBar = [[UIView alloc] init];
	[self.view addSubview:_topBar];

	_cancelBtn = [[GS5GlassButton alloc] init];
	[_cancelBtn setCutTL:8.0 tr:3.0 br:8.0 bl:3.0];
	[_cancelBtn setTitle:@"取消" fontSize:13.0 icon:nil];
	[_cancelBtn addTarget:self action:@selector(_cancelTap) forControlEvents:UIControlEventTouchUpInside];
	[_topBar addSubview:_cancelBtn];

	_navTitleLbl = [[UILabel alloc] init];
	_navTitleLbl.text = dn;
	_navTitleLbl.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightBold];
	_navTitleLbl.textColor = gs5_text_hi();
	_navTitleLbl.textAlignment = NSTextAlignmentCenter;
	_navTitleLbl.lineBreakMode = NSLineBreakByTruncatingTail;
	[_topBar addSubview:_navTitleLbl];

	_saveBtn = [[GS5GlassButton alloc] init];
	_saveBtn.active = YES;
	[_saveBtn setCutTL:8.0 tr:3.0 br:8.0 bl:3.0];
	[_saveBtn setTitle:@"保存" fontSize:13.0 icon:nil];
	[_saveBtn addTarget:self action:@selector(_saveTap) forControlEvents:UIControlEventTouchUpInside];
	[_topBar addSubview:_saveBtn];

	_scroll = [[UIScrollView alloc] init];
	_scroll.alwaysBounceVertical = YES;
	_scroll.showsVerticalScrollIndicator = NO;
	[self.view addSubview:_scroll];

	_content = [[UIView alloc] init];
	[_scroll addSubview:_content];

	/* Header Card */
	_hdrCard = [[GS5SmokedPanel alloc] init];
	_hdrCard.cutTL = 14.0; _hdrCard.cutTR = 4.0; _hdrCard.cutBR = 14.0; _hdrCard.cutBL = 4.0;
	[_content addSubview:_hdrCard];

	UIImage *initialIcon = _appIcon ?: rmc_make_monogram_icon(dn, [UIColor colorWithRed:0.20 green:0.22 blue:0.28 alpha:1.0]);
	_iconImgView = [[UIImageView alloc] initWithImage:initialIcon];
	_iconImgView.contentMode = UIViewContentModeScaleAspectFill;
	_iconImgView.layer.cornerRadius = 11.0;
	_iconImgView.layer.cornerCurve = kCACornerCurveContinuous;
	_iconImgView.clipsToBounds = YES;
	_iconImgView.layer.borderWidth = 0.6;
	_iconImgView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
	[_hdrCard.body addSubview:_iconImgView];

	_hdrNameLbl = [[UILabel alloc] init];
	_hdrNameLbl.text = dn;
	_hdrNameLbl.font = [UIFont systemFontOfSize:16.0 weight:UIFontWeightBold];
	_hdrNameLbl.textColor = [UIColor whiteColor];
	_hdrNameLbl.lineBreakMode = NSLineBreakByTruncatingTail;
	[_hdrCard.body addSubview:_hdrNameLbl];

	_hdrSubLbl = [[UILabel alloc] init];
	_hdrSubLbl.text = @"启用专属游戏空间配置";
	_hdrSubLbl.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightMedium];
	_hdrSubLbl.textColor = gs5_text_mid();
	[_hdrCard.body addSubview:_hdrSubLbl];

	_enableSw = [[UISwitch alloc] init];
	_enableSw.onTintColor = rmc_crimson();
	_enableSw.on = (_game.enabled != 0);
	[_hdrCard.body addSubview:_enableSw];

	/* Hardware Card */
	_hwCard = [[GS5SmokedPanel alloc] init];
	_hwCard.cutTL = 14.0; _hwCard.cutTR = 4.0; _hwCard.cutBR = 14.0; _hwCard.cutBL = 4.0;
	[_content addSubview:_hwCard];

	_perfTitleLbl = [self _makeSectionLbl:@"临时性能档（退出自动恢复日常）" parent:_hwCard.body];
	_perfBtns = [self _makeOpts:@[@"跟随", @"省电", @"均衡", @"觉醒", @"破坏神"] tagBase:0 action:@selector(_perfTap:) parent:_hwCard.body];

	_fanTitleLbl = [self _makeSectionLbl:@"涡轮风扇策略" parent:_hwCard.body];
	_fanBtns = [self _makeOpts:@[@"跟随", @"关闭", @"静音", @"智能", @"手动"] tagBase:0 action:@selector(_fanTap:) parent:_hwCard.body];

	_dutyRow = [[UIView alloc] init];
	[_hwCard.body addSubview:_dutyRow];
	_dutyTitleLbl = [[UILabel alloc] init];
	_dutyTitleLbl.text = @"手动转速";
	_dutyTitleLbl.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightMedium];
	_dutyTitleLbl.textColor = gs5_text_mid();
	[_dutyRow addSubview:_dutyTitleLbl];

	_dutyLabel = [[UILabel alloc] init];
	_dutyLabel.font = [UIFont monospacedDigitSystemFontOfSize:13.0 weight:UIFontWeightBold];
	_dutyLabel.textColor = rmc_silver();
	_dutyLabel.textAlignment = NSTextAlignmentRight;
	[_dutyRow addSubview:_dutyLabel];

	_dutySlider = [[UISlider alloc] init];
	_dutySlider.minimumValue = RW_FAN_DUTY_MIN_RUN;
	_dutySlider.maximumValue = RW_FAN_DUTY_MAX;
	_dutySlider.value = (float)_game.fan_duty;
	_dutySlider.minimumTrackTintColor = rmc_crimson();
	_dutySlider.maximumTrackTintColor = [UIColor colorWithWhite:1.0 alpha:0.16];
	[_dutySlider addTarget:self action:@selector(_dutySliderChanged) forControlEvents:UIControlEventValueChanged];
	[_dutyRow addSubview:_dutySlider];

	_rgbTitleLbl = [self _makeSectionLbl:@"矩阵灯效" parent:_hwCard.body];
	_rgbRow1Btns = [self _makeOpts:@[@"跟随", @"关", @"常亮", @"呼吸"] tagBase:0 action:@selector(_rgbTap:) parent:_hwCard.body];
	_rgbRow2Btns = [self _makeOpts:@[@"幻彩", @"流光", @"霓虹"] tagBase:4 action:@selector(_rgbTap:) parent:_hwCard.body];

	/* Display / Actions Card */
	_fsCard = [[GS5SmokedPanel alloc] init];
	_fsCard.cutTL = 4.0; _fsCard.cutTR = 14.0; _fsCard.cutBR = 4.0; _fsCard.cutBL = 14.0;
	[_content addSubview:_fsCard];

	_fsTitleLbl = [self _makeSectionLbl:@"游戏内灵动岛防误触" parent:_fsCard.body];
	_fsBtns = [self _makeOpts:@[@"允许灵动岛", @"禁灵动岛防误触"] tagBase:0 action:@selector(_fsTap:) parent:_fsCard.body];

	_fsHintLbl = [[UILabel alloc] init];
	_fsHintLbl.text = @"开启后将在游戏期间隐藏灵动岛并阻断误触，退出游戏后自动恢复日常配置。";
	_fsHintLbl.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightRegular];
	_fsHintLbl.textColor = gs5_text_dim();
	_fsHintLbl.numberOfLines = 0;
	[_fsCard.body addSubview:_fsHintLbl];

	if (_existing) {
		_delBtn = [[GS5GlassButton alloc] init];
		[_delBtn setCutTL:8.0 tr:3.0 br:8.0 bl:3.0];
		[_delBtn setTitle:@"移出游戏空间" fontSize:13.5 icon:rmc_symbol(@"trash", @"xmark.circle", 14.0, UIImageSymbolWeightSemibold)];
		_delBtn.titleLbl.textColor = gs5_crimson_text();
		_delBtn.iconView.tintColor = gs5_crimson_text();
		[_delBtn addTarget:self action:@selector(_deleteTap) forControlEvents:UIControlEventTouchUpInside];
		[_fsCard.body addSubview:_delBtn];
	}

	[self _syncSelectionVisuals];
	[self _dutySliderChanged];

	if (_appIcon == nil) {
		NSString *bid = [NSString stringWithUTF8String:_game.bundle_id];
		__weak typeof(self) weakSelf = self;
		dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
			UIImage *resolved = rmc_try_runtime_app_icon(bid);
			if (resolved == nil) return;
			dispatch_async(dispatch_get_main_queue(), ^{
				__strong typeof(self) ss = weakSelf;
				if (ss) ss->_iconImgView.image = resolved;
			});
		});
	}
}

- (void)_syncSelectionVisuals
{
	for (NSUInteger i = 0; i < _perfBtns.count; i++) _perfBtns[i].active = ((NSInteger)i == _selPerf);
	for (NSUInteger i = 0; i < _fanBtns.count; i++)  _fanBtns[i].active  = ((NSInteger)i == _selFan);
	for (GS5GlassButton *b in _rgbRow1Btns) b.active = (b.tag == _selRgb);
	for (GS5GlassButton *b in _rgbRow2Btns) b.active = (b.tag == _selRgb);
	for (NSUInteger i = 0; i < _fsBtns.count; i++)   _fsBtns[i].active   = ((NSInteger)i == _selFs);
	_dutyRow.hidden = (_selFan != 4);
	if (_delBtn != nil) {
		_delBtn.titleLbl.textColor = gs5_crimson_text();
		_delBtn.iconView.tintColor = gs5_crimson_text();
	}
	[self.view setNeedsLayout];
}

- (void)_layoutBtnRow:(NSArray<GS5GlassButton *> *)btns x:(CGFloat)x y:(CGFloat)y w:(CGFloat)w h:(CGFloat)h
{
	if (btns.count == 0) return;
	CGFloat gap = 6.0;
	CGFloat bw = (w - gap * (btns.count - 1)) / (CGFloat)btns.count;
	for (NSUInteger i = 0; i < btns.count; i++) {
		btns[i].frame = CGRectMake(x + i * (bw + gap), y, bw, h);
	}
}

- (void)viewDidLayoutSubviews
{
	[super viewDidLayoutSubviews];
	CGRect b = self.view.bounds;
	UIEdgeInsets sa = self.view.safeAreaInsets;
	CGFloat w = b.size.width, h = b.size.height;
	if (w < 10.0 || h < 10.0) return;

	CGFloat padX = MAX(18.0, MAX(sa.left, sa.right) + 4.0);
	CGFloat topY = MAX(6.0, sa.top + 4.0);
	CGFloat barH = 48.0;
	CGFloat availW = w - padX * 2.0;

	_topBar.frame = CGRectMake(padX, topY, availW, barH);
	_cancelBtn.frame = CGRectMake(0.0, (barH - 34.0) * 0.5, 68.0, 34.0);
	_saveBtn.frame = CGRectMake(availW - 68.0, (barH - 34.0) * 0.5, 68.0, 34.0);
	_navTitleLbl.frame = CGRectMake(78.0, 0.0, MAX(60.0, availW - 156.0), barH);

	CGFloat scrollTop = topY + barH + 6.0;
	_scroll.frame = CGRectMake(0.0, scrollTop, w, MAX(100.0, h - scrollTop));

	BOOL isWide = (availW >= 580.0);
	CGFloat y = isWide ? 4.0 : 8.0;

	/* Header card */
	CGFloat hdrH = isWide ? 60.0 : 74.0;
	CGFloat iconSz = isWide ? 42.0 : 48.0;
	_hdrCard.frame = CGRectMake(padX, y, availW, hdrH);
	_iconImgView.frame = CGRectMake(14.0, (hdrH - iconSz) * 0.5, iconSz, iconSz);
	CGSize swSz = _enableSw.intrinsicContentSize;
	_enableSw.frame = CGRectMake(availW - 16.0 - swSz.width, (hdrH - swSz.height) * 0.5, swSz.width, swSz.height);
	CGFloat nameX = 14.0 + iconSz + 12.0;
	CGFloat nameW = MAX(60.0, availW - nameX - swSz.width - 28.0);
	_hdrNameLbl.frame = CGRectMake(nameX, (hdrH * 0.5) - 18.0, nameW, 20.0);
	_hdrSubLbl.frame = CGRectMake(nameX, (hdrH * 0.5) + 2.0, nameW, 16.0);
	y += hdrH + (isWide ? 10.0 : 14.0);

	CGFloat hwCardX = padX;
	CGFloat hwCardW = isWide ? floor((availW - 14.0) * 0.57) : availW;
	CGFloat fsCardX = isWide ? (padX + hwCardW + 14.0) : padX;
	CGFloat fsCardW = isWide ? (availW - hwCardW - 14.0) : availW;

	/* Hardware Card contents */
	CGFloat cp = isWide ? 14.0 : 16.0;
	CGFloat btnH = isWide ? 30.0 : 34.0;
	CGFloat lblStep = isWide ? 18.0 : 22.0;
	CGFloat secGap = isWide ? 36.0 : 48.0;
	CGFloat inW = hwCardW - cp * 2.0;
	CGFloat hy = isWide ? 10.0 : 14.0;
	_perfTitleLbl.frame = CGRectMake(cp, hy, inW, 16.0); hy += lblStep;
	[self _layoutBtnRow:_perfBtns x:cp y:hy w:inW h:btnH]; hy += secGap;

	_fanTitleLbl.frame = CGRectMake(cp, hy, inW, 16.0); hy += lblStep;
	[self _layoutBtnRow:_fanBtns x:cp y:hy w:inW h:btnH]; hy += (isWide ? 34.0 : 42.0);

	if (!_dutyRow.hidden) {
		_dutyRow.frame = CGRectMake(cp, hy, inW, 48.0);
		_dutyTitleLbl.frame = CGRectMake(0.0, 2.0, 100.0, 16.0);
		_dutyLabel.frame = CGRectMake(inW - 70.0, 2.0, 70.0, 16.0);
		_dutySlider.frame = CGRectMake(0.0, 18.0, inW, 28.0);
		hy += 54.0;
	} else {
		_dutyRow.frame = CGRectZero;
		hy += (isWide ? 2.0 : 6.0);
	}

	_rgbTitleLbl.frame = CGRectMake(cp, hy, inW, 16.0); hy += lblStep;
	[self _layoutBtnRow:_rgbRow1Btns x:cp y:hy w:inW h:btnH]; hy += (btnH + 6.0);
	[self _layoutBtnRow:_rgbRow2Btns x:cp y:hy w:inW h:btnH]; hy += (btnH + (isWide ? 12.0 : 14.0));
	CGFloat hwCardH = hy;

	/* Display/Actions Card contents */
	CGFloat fInW = fsCardW - cp * 2.0;
	CGFloat fy = isWide ? 10.0 : 14.0;
	_fsTitleLbl.frame = CGRectMake(cp, fy, fInW, 16.0); fy += lblStep;
	[self _layoutBtnRow:_fsBtns x:cp y:fy w:fInW h:btnH]; fy += (btnH + 10.0);
	CGSize hs = [_fsHintLbl sizeThatFits:CGSizeMake(fInW, 200.0)];
	_fsHintLbl.frame = CGRectMake(cp, fy, fInW, ceil(hs.height)); fy += ceil(hs.height) + 14.0;
	CGFloat delH = isWide ? 38.0 : 44.0;
	if (_delBtn != nil) {
		CGFloat delY = isWide ? MAX(fy, hwCardH - delH - 12.0) : fy;
		_delBtn.frame = CGRectMake(cp, delY, fInW, delH);
		fy = delY + delH + (isWide ? 12.0 : 14.0);
	}
	CGFloat fsCardH = isWide ? MAX(hwCardH, fy) : fy;

	if (isWide) {
		_hwCard.frame = CGRectMake(hwCardX, y, hwCardW, fsCardH);
		_fsCard.frame = CGRectMake(fsCardX, y, fsCardW, fsCardH);
		y += fsCardH + MAX(22.0, sa.bottom + 14.0);
	} else {
		_hwCard.frame = CGRectMake(hwCardX, y, hwCardW, hwCardH);
		y += hwCardH + 14.0;
		_fsCard.frame = CGRectMake(fsCardX, y, fsCardW, fsCardH);
		y += fsCardH + MAX(26.0, sa.bottom + 16.0);
	}

	_content.frame = CGRectMake(0.0, 0.0, w, y);
	_scroll.contentSize = CGSizeMake(w, y);
}

- (void)_perfTap:(GS5GlassButton *)sender { rmc_haptic(UIImpactFeedbackStyleLight); rmc_play_ui_sfx(@"gs_click", 0.55f); _selPerf = (int)sender.tag; [self _syncSelectionVisuals]; }
- (void)_fanTap:(GS5GlassButton *)sender  { rmc_haptic(UIImpactFeedbackStyleLight); rmc_play_ui_sfx(@"gs_click", 0.55f); _selFan  = (int)sender.tag; [self _syncSelectionVisuals]; }
- (void)_rgbTap:(GS5GlassButton *)sender  { rmc_haptic(UIImpactFeedbackStyleLight); rmc_play_ui_sfx(@"gs_click", 0.55f); _selRgb  = (int)sender.tag; [self _syncSelectionVisuals]; }
- (void)_fsTap:(GS5GlassButton *)sender   { rmc_haptic(UIImpactFeedbackStyleLight); rmc_play_ui_sfx(@"gs_click", 0.55f); _selFs   = (int)sender.tag; [self _syncSelectionVisuals]; }

- (void)_dutySliderChanged
{
	int v = rw_ctrl_clamp_int((int)(_dutySlider.value + 0.5f), RW_FAN_DUTY_MIN_RUN, RW_FAN_DUTY_MAX);
	_dutyLabel.text = [NSString stringWithFormat:@"%d%%", v];
}

- (void)_cancelTap
{
	rmc_play_ui_sfx(@"gs_click", 0.45f);
	[self dismissViewControllerAnimated:YES completion:nil];
}

- (void)_saveTap
{
	rmc_haptic(UIImpactFeedbackStyleMedium);
	rmc_play_ui_sfx(@"gs_click", 0.65f);
	_game.enabled = _enableSw.isOn ? 1 : 0;
	_game.perf_mode = _selPerf - 1;
	_game.fan_policy = _selFan - 1;
	_game.fan_duty = rw_ctrl_clamp_int((int)(_dutySlider.value + 0.5f), RW_FAN_DUTY_MIN_RUN, RW_FAN_DUTY_MAX);
	_game.rgb_mode = _selRgb - 1;
	_game.fs_mode = (_selFs == 1) ? RW_GS_FS_LANDSCAPE_KEEP_BOTTOM : RW_GS_FS_OFF;
	_game.fs_margin_pt = 0;
	rw_gs_game_clamp(&_game);

	rw_gs_cfg_t optGs = [RMCDataStore shared].gsCfg;
	(void)rw_gs_cfg_upsert(&optGs, &_game);
	[[RMCDataStore shared] runGameSpaceArgs:rmc_gs_set_args(&_game) optimisticGs:optGs];
	void (^cb)(void) = self.onSaved;
	[self dismissViewControllerAnimated:YES completion:^{
		if (cb) cb();
	}];
}

- (void)_deleteTap
{
	rmc_haptic(UIImpactFeedbackStyleMedium);
	rmc_play_ui_sfx(@"gs_click", 0.55f);
	NSString *bid = [NSString stringWithUTF8String:_game.bundle_id];
	rw_gs_cfg_t optGs = [RMCDataStore shared].gsCfg;
	(void)rw_gs_cfg_remove(&optGs, _game.bundle_id);
	[[RMCDataStore shared] runGameSpaceArgs:@[@"gs-del", bid] optimisticGs:optGs];
	void (^cb)(void) = self.onSaved;
	[self dismissViewControllerAnimated:YES completion:^{
		if (cb) cb();
	}];
}

@end

/* ---- Flagship Obsidian RedMagic Game Manager / App Picker Modal ---- */

@interface RMCAppPickerCell : UICollectionViewCell
- (void)configureWithApp:(RMCInstalledApp *)app added:(BOOL)added;
- (void)flashToggle;
@end

@implementation RMCAppPickerCell {
	UIView *_card;
	UIImageView *_iconView;
	UILabel *_nameLbl;
	UILabel *_subLbl;
	UIView *_statusPill;
	UIImageView *_pillIcon;
	UILabel *_pillLbl;
	BOOL _added;
}

- (instancetype)initWithFrame:(CGRect)frame
{
	self = [super initWithFrame:frame];
	if (self) {
		self.backgroundColor = [UIColor clearColor];
		self.contentView.backgroundColor = [UIColor clearColor];

		_card = [[UIView alloc] init];
		_card.layer.cornerRadius = 14.0;
		_card.layer.cornerCurve = kCACornerCurveContinuous;
		_card.clipsToBounds = YES;
		[self.contentView addSubview:_card];

		_iconView = [[UIImageView alloc] init];
		_iconView.contentMode = UIViewContentModeScaleAspectFill;
		_iconView.layer.cornerRadius = 11.0;
		_iconView.layer.cornerCurve = kCACornerCurveContinuous;
		_iconView.clipsToBounds = YES;
		_iconView.layer.borderWidth = 0.6;
		_iconView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
		[_card addSubview:_iconView];

		_nameLbl = [[UILabel alloc] init];
		_nameLbl.font = [UIFont systemFontOfSize:14.5 weight:UIFontWeightSemibold];
		_nameLbl.textColor = gs5_text_hi();
		_nameLbl.lineBreakMode = NSLineBreakByTruncatingTail;
		[_card addSubview:_nameLbl];

		_subLbl = [[UILabel alloc] init];
		_subLbl.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightMedium];
		_subLbl.lineBreakMode = NSLineBreakByTruncatingTail;
		[_card addSubview:_subLbl];

		_statusPill = [[UIView alloc] init];
		_statusPill.layer.cornerRadius = 15.0;
		_statusPill.layer.cornerCurve = kCACornerCurveContinuous;
		_statusPill.layer.borderWidth = 0.7;
		[_card addSubview:_statusPill];

		_pillIcon = [[UIImageView alloc] init];
		_pillIcon.contentMode = UIViewContentModeScaleAspectFit;
		[_statusPill addSubview:_pillIcon];

		_pillLbl = [[UILabel alloc] init];
		_pillLbl.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
		_pillLbl.textAlignment = NSTextAlignmentCenter;
		[_statusPill addSubview:_pillLbl];
	}
	return self;
}

- (void)configureWithApp:(RMCInstalledApp *)app added:(BOOL)added
{
	_added = added;
	_nameLbl.text = app.displayName;
	_iconView.image = app.icon ?: rmc_make_monogram_icon(app.displayName, [UIColor colorWithRed:0.20 green:0.22 blue:0.28 alpha:1.0]);
	[self _applyState];
	[self setNeedsLayout];
}

- (void)_applyState
{
	if (_added) {
		_card.backgroundColor = [UIColor colorWithRed:0.580 green:0.063 blue:0.110 alpha:0.34];
		_card.layer.borderWidth = 1.1;
		_card.layer.borderColor = gs5_crimson_text().CGColor;
		_subLbl.text = @"已加入游戏空间";
		_subLbl.textColor = [UIColor colorWithRed:0.949 green:0.482 blue:0.522 alpha:1.0];
		_statusPill.backgroundColor = [UIColor colorWithRed:0.784 green:0.114 blue:0.169 alpha:0.36];
		_statusPill.layer.borderColor = gs5_crimson_rim().CGColor;
		_pillIcon.image = rmc_symbol(@"checkmark", @"checkmark", 10.5, UIImageSymbolWeightBold);
		_pillIcon.tintColor = [UIColor whiteColor];
		_pillLbl.text = @"已添加";
		_pillLbl.textColor = [UIColor whiteColor];
	} else {
		_card.backgroundColor = [UIColor colorWithRed:0.059 green:0.071 blue:0.102 alpha:0.88];
		_card.layer.borderWidth = 0.7;
		_card.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.11].CGColor;
		_subLbl.text = @"未添加";
		_subLbl.textColor = [UIColor colorWithRed:0.471 green:0.506 blue:0.573 alpha:1.0];
		_statusPill.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
		_statusPill.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.15].CGColor;
		_pillIcon.image = rmc_symbol(@"plus", @"plus", 10.5, UIImageSymbolWeightBold);
		_pillIcon.tintColor = gs5_text_mid();
		_pillLbl.text = @"添加";
		_pillLbl.textColor = gs5_text_hi();
	}
}

- (void)flashToggle
{
	[UIView animateWithDuration:0.09 animations:^{
		self->_card.transform = CGAffineTransformMakeScale(0.97, 0.97);
	} completion:^(BOOL finished) {
		(void)finished;
		[UIView animateWithDuration:0.18 delay:0 usingSpringWithDamping:0.75 initialSpringVelocity:0.4 options:0 animations:^{
			self->_card.transform = CGAffineTransformIdentity;
		} completion:nil];
	}];
}

- (void)layoutSubviews
{
	[super layoutSubviews];
	CGRect b = self.contentView.bounds;
	if (b.size.width < 60.0 || b.size.height < 40.0) return;
	_card.frame = b;

	CGFloat iconSz = 48.0;
	CGFloat iconX = 14.0;
	_iconView.frame = CGRectMake(iconX, (b.size.height - iconSz) * 0.5, iconSz, iconSz);

	CGFloat pillW = 68.0, pillH = 30.0;
	CGFloat pillX = b.size.width - 14.0 - pillW;
	_statusPill.frame = CGRectMake(pillX, (b.size.height - pillH) * 0.5, pillW, pillH);
	_pillIcon.frame = CGRectMake(9.0, (pillH - 11.0) * 0.5, 11.0, 11.0);
	_pillLbl.frame = CGRectMake(21.0, 0.0, pillW - 28.0, pillH);

	CGFloat textX = iconX + iconSz + 12.0;
	CGFloat textW = MAX(40.0, pillX - textX - 10.0);
	CGFloat midY = b.size.height * 0.5;
	_nameLbl.frame = CGRectMake(textX, midY - 19.0, textW, 20.0);
	_subLbl.frame = CGRectMake(textX, midY + 3.0, textW, 16.0);
}

@end

@interface RMCAppPickerViewController : UIViewController <UICollectionViewDataSource, UICollectionViewDelegateFlowLayout, UITextFieldDelegate>
@property (nonatomic, copy) void (^onChanged)(void);
@property (nonatomic, copy) void (^onEditGame)(rw_gs_game_t game);
@property (nonatomic, assign) BOOL landscapeMode;
@end

@implementation RMCAppPickerViewController {
	UIView *_topBar;
	GS5GlassButton *_backBtn;
	UILabel *_titleLbl;
	UIView *_countPill;
	UILabel *_countLbl;
	GS5GlassButton *_manualBtn;
	GS5GlassButton *_doneBtn;

	UIView *_controlsBar;
	UIView *_searchWrap;
	UIImageView *_searchIcon;
	UITextField *_searchField;
	NSArray<GS5GlassButton *> *_filterBtns;

	UICollectionView *_collectionView;
	UICollectionViewFlowLayout *_layout;
	UIActivityIndicatorView *_spinner;
	UILabel *_emptyLbl;

	NSArray<RMCInstalledApp *> *_allApps;
	NSArray<RMCInstalledApp *> *_filtered;
	NSInteger _filterMode; /* 0=全部, 1=已添加, 2=未添加 */
	BOOL _loaded;
}

- (instancetype)init
{
	self = [super init];
	if (self) {
		self.modalPresentationStyle = UIModalPresentationFullScreen;
		self.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
	}
	return self;
}

- (BOOL)prefersStatusBarHidden { return _landscapeMode; }
- (UIStatusBarStyle)preferredStatusBarStyle { return UIStatusBarStyleLightContent; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations
{
	return _landscapeMode ? UIInterfaceOrientationMaskLandscape : UIInterfaceOrientationMaskPortrait;
}

- (void)viewDidLoad
{
	[super viewDidLoad];
	self.view.backgroundColor = rmc_bg_obsidian();
	self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
	rmc_attach_ambient_bg(self.view, rmc_crimson(), rmc_crimson(), rmc_crimson());

	/* Top Bar */
	_topBar = [[UIView alloc] init];
	[self.view addSubview:_topBar];

	_backBtn = [[GS5GlassButton alloc] init];
	[_backBtn setCutTL:8.0 tr:3.0 br:8.0 bl:3.0];
	[_backBtn setTitle:@"‹ 返回" fontSize:12.5 icon:nil];
	[_backBtn addTarget:self action:@selector(_doneTap) forControlEvents:UIControlEventTouchUpInside];
	[_topBar addSubview:_backBtn];

	_titleLbl = [[UILabel alloc] init];
	_titleLbl.text = @"添加游戏";
	_titleLbl.font = [UIFont systemFontOfSize:18.0 weight:UIFontWeightBold];
	_titleLbl.textColor = [UIColor whiteColor];
	[_topBar addSubview:_titleLbl];

	_countPill = [[UIView alloc] init];
	_countPill.backgroundColor = [UIColor colorWithRed:0.729 green:0.086 blue:0.133 alpha:0.24];
	_countPill.layer.cornerRadius = 11.0;
	_countPill.layer.borderWidth = 0.6;
	_countPill.layer.borderColor = [UIColor colorWithRed:0.949 green:0.290 blue:0.345 alpha:0.50].CGColor;
	[_topBar addSubview:_countPill];

	_countLbl = [[UILabel alloc] init];
	_countLbl.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
	_countLbl.textColor = [UIColor colorWithRed:0.949 green:0.541 blue:0.573 alpha:1.0];
	_countLbl.textAlignment = NSTextAlignmentCenter;
	[_countPill addSubview:_countLbl];

	_manualBtn = [[GS5GlassButton alloc] init];
	[_manualBtn setCutTL:8.0 tr:3.0 br:8.0 bl:3.0];
	[_manualBtn setTitle:@"手动" fontSize:12.5 icon:nil];
	[_manualBtn addTarget:self action:@selector(_manualTap) forControlEvents:UIControlEventTouchUpInside];
	[_topBar addSubview:_manualBtn];

	_doneBtn = [[GS5GlassButton alloc] init];
	_doneBtn.active = YES;
	[_doneBtn setCutTL:8.0 tr:3.0 br:8.0 bl:3.0];
	[_doneBtn setTitle:@"完成" fontSize:12.5 icon:nil];
	[_doneBtn addTarget:self action:@selector(_doneTap) forControlEvents:UIControlEventTouchUpInside];
	[_topBar addSubview:_doneBtn];

	/* Search & Filter Bar */
	_controlsBar = [[UIView alloc] init];
	[self.view addSubview:_controlsBar];

	_searchWrap = [[UIView alloc] init];
	_searchWrap.backgroundColor = [UIColor colorWithRed:0.063 green:0.075 blue:0.106 alpha:0.88];
	_searchWrap.layer.cornerRadius = 10.0;
	_searchWrap.layer.cornerCurve = kCACornerCurveContinuous;
	_searchWrap.layer.borderWidth = 0.7;
	_searchWrap.layer.borderColor = gs5_hairline().CGColor;
	[_controlsBar addSubview:_searchWrap];

	_searchIcon = [[UIImageView alloc] initWithImage:rmc_symbol(@"magnifyingglass", @"magnifyingglass", 14.0, UIImageSymbolWeightMedium)];
	_searchIcon.tintColor = gs5_text_dim();
	_searchIcon.contentMode = UIViewContentModeScaleAspectFit;
	[_searchWrap addSubview:_searchIcon];

	_searchField = [[UITextField alloc] init];
	_searchField.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightRegular];
	_searchField.textColor = [UIColor whiteColor];
	_searchField.tintColor = gs5_crimson_text();
	_searchField.clearButtonMode = UITextFieldViewModeWhileEditing;
	_searchField.returnKeyType = UIReturnKeyDone;
	_searchField.autocorrectionType = UITextAutocorrectionTypeNo;
	_searchField.delegate = self;
	_searchField.attributedPlaceholder = [[NSAttributedString alloc] initWithString:@"搜索应用名称" attributes:@{
		NSForegroundColorAttributeName: gs5_text_dim(),
		NSFontAttributeName: [UIFont systemFontOfSize:13.5 weight:UIFontWeightRegular],
	}];
	[_searchField addTarget:self action:@selector(_searchChanged) forControlEvents:UIControlEventEditingChanged];
	[_searchWrap addSubview:_searchField];

	NSArray<NSString *> *fTitles = @[@"全部", @"已添加", @"未添加"];
	NSMutableArray<GS5GlassButton *> *fBtns = [NSMutableArray array];
	for (NSUInteger i = 0; i < fTitles.count; i++) {
		GS5GlassButton *fb = [[GS5GlassButton alloc] init];
		fb.tag = (NSInteger)i;
		[fb setCutTL:7.0 tr:2.0 br:7.0 bl:2.0];
		[fb setTitle:fTitles[i] fontSize:12.0 icon:nil];
		fb.active = (i == 0);
		[fb addTarget:self action:@selector(_filterTap:) forControlEvents:UIControlEventTouchUpInside];
		[_controlsBar addSubview:fb];
		[fBtns addObject:fb];
	}
	_filterBtns = fBtns;

	/* Spacious Card Grid */
	_layout = [[UICollectionViewFlowLayout alloc] init];
	_layout.scrollDirection = UICollectionViewScrollDirectionVertical;
	_layout.minimumInteritemSpacing = 12.0;
	_layout.minimumLineSpacing = 12.0;

	_collectionView = [[UICollectionView alloc] initWithFrame:CGRectZero collectionViewLayout:_layout];
	_collectionView.backgroundColor = [UIColor clearColor];
	_collectionView.alwaysBounceVertical = YES;
	_collectionView.showsVerticalScrollIndicator = YES;
	_collectionView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
	_collectionView.dataSource = self;
	_collectionView.delegate = self;
	[_collectionView registerClass:[RMCAppPickerCell class] forCellWithReuseIdentifier:@"RMCAppPickerCell"];
	[self.view addSubview:_collectionView];

	UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(_handleLongPress:)];
	lp.minimumPressDuration = 0.45;
	[_collectionView addGestureRecognizer:lp];

	_spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
	_spinner.color = gs5_text_mid();
	[_spinner startAnimating];
	[self.view addSubview:_spinner];

	_emptyLbl = [[UILabel alloc] init];
	_emptyLbl.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightMedium];
	_emptyLbl.textColor = gs5_text_dim();
	_emptyLbl.textAlignment = NSTextAlignmentCenter;
	_emptyLbl.hidden = YES;
	[self.view addSubview:_emptyLbl];

	_allApps = @[];
	_filtered = @[];
	[self _updateCountBadge];

	__weak typeof(self) weakSelf = self;
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		NSArray<RMCInstalledApp *> *scanned = rmc_scan_installed_user_apps();
		dispatch_async(dispatch_get_main_queue(), ^{
			__strong typeof(self) ss = weakSelf;
			if (!ss) return;
			ss->_loaded = YES;
			[ss->_spinner stopAnimating];
			ss->_allApps = scanned;
			[ss _applyFilter];
		});
	});
}

- (void)viewDidLayoutSubviews
{
	[super viewDidLayoutSubviews];
	CGRect b = self.view.bounds;
	UIEdgeInsets sa = self.view.safeAreaInsets;
	CGFloat w = b.size.width, h = b.size.height;
	if (w < 10.0 || h < 10.0) return;

	CGFloat padX = MAX(16.0, MAX(sa.left, sa.right) + 4.0);
	CGFloat topY = MAX(8.0, sa.top + 4.0);
	CGFloat availW = w - padX * 2.0;

	BOOL isWide = (availW >= 580.0);
	CGFloat barH = 48.0;
	_topBar.frame = CGRectMake(padX, topY, availW, barH);
	CGFloat backW = isWide ? 68.0 : 58.0;
	CGFloat doneW = isWide ? 68.0 : 56.0;
	CGFloat manW  = isWide ? 58.0 : 48.0;
	CGFloat btnGap = isWide ? 8.0 : 6.0;
	_backBtn.frame = CGRectMake(0.0, (barH - 34.0) * 0.5, backW, 34.0);
	_doneBtn.frame = CGRectMake(availW - doneW, (barH - 34.0) * 0.5, doneW, 34.0);
	_manualBtn.frame = CGRectMake(availW - doneW - btnGap - manW, (barH - 34.0) * 0.5, manW, 34.0);
	CGFloat titleX = backW + (isWide ? 12.0 : 8.0);
	CGFloat titleW = isWide ? 80.0 : 72.0;
	_titleLbl.font = [UIFont systemFontOfSize:(isWide ? 18.0 : 16.5) weight:UIFontWeightBold];
	_titleLbl.frame = CGRectMake(titleX, 0.0, titleW, barH);
	CGFloat pillX = titleX + titleW + (isWide ? 6.0 : 4.0);
	CGFloat maxPillW = _manualBtn.frame.origin.x - pillX - 8.0;
	if (maxPillW >= 58.0) {
		_countPill.hidden = NO;
		CGFloat pillW = MIN((isWide ? 88.0 : 76.0), maxPillW);
		_countLbl.font = [UIFont systemFontOfSize:(pillW < 76.0 ? 10.5 : 11.5) weight:UIFontWeightSemibold];
		_countPill.frame = CGRectMake(pillX, (barH - 22.0) * 0.5, pillW, 22.0);
		_countLbl.frame = _countPill.bounds;
	} else {
		_countPill.hidden = YES;
	}

	CGFloat ctrlTop = topY + barH + 10.0;
	CGFloat ctrlH = isWide ? 38.0 : 84.0;
	_controlsBar.frame = CGRectMake(padX, ctrlTop, availW, ctrlH);

	if (isWide) {
		CGFloat fTotalW = 228.0;
		CGFloat sW = MAX(180.0, availW - fTotalW - 14.0);
		_searchWrap.frame = CGRectMake(0.0, 0.0, sW, 38.0);
		CGFloat fw = (fTotalW - 16.0) / 3.0;
		for (NSUInteger i = 0; i < _filterBtns.count; i++) {
			_filterBtns[i].frame = CGRectMake(sW + 14.0 + i * (fw + 8.0), 2.0, fw, 34.0);
		}
	} else {
		_searchWrap.frame = CGRectMake(0.0, 0.0, availW, 38.0);
		CGFloat fw = (availW - 16.0) / 3.0;
		for (NSUInteger i = 0; i < _filterBtns.count; i++) {
			_filterBtns[i].frame = CGRectMake(i * (fw + 8.0), 48.0, fw, 34.0);
		}
	}
	_searchIcon.frame = CGRectMake(12.0, 11.0, 16.0, 16.0);
	_searchField.frame = CGRectMake(34.0, 0.0, MAX(40.0, _searchWrap.bounds.size.width - 42.0), 38.0);

	CGFloat listTop = ctrlTop + ctrlH + 8.0;
	_collectionView.frame = CGRectMake(0.0, listTop, w, MAX(80.0, h - listTop));
	_layout.sectionInset = UIEdgeInsetsMake(8.0, padX, MAX(24.0, sa.bottom + 14.0), padX);
	[_layout invalidateLayout];

	_spinner.center = _collectionView.center;
	_emptyLbl.frame = CGRectMake(padX, listTop + 60.0, availW, 36.0);
}

- (void)_updateCountBadge
{
	rw_gs_cfg_t gs = [RMCDataStore shared].gsCfg;
	_countLbl.text = [NSString stringWithFormat:@"已添加 %zu 款", gs.count];
}

- (void)_applyFilter
{
	NSString *q = [_searchField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
	rw_gs_cfg_t gs = [RMCDataStore shared].gsCfg;
	NSMutableArray<RMCInstalledApp *> *m = [NSMutableArray arrayWithCapacity:_allApps.count];
	for (RMCInstalledApp *app in _allApps) {
		BOOL added = (rw_gs_cfg_find(&gs, [app.bundleID UTF8String]) >= 0);
		if (_filterMode == 1 && !added) continue;
		if (_filterMode == 2 && added) continue;
		if (q.length > 0 &&
		    ![app.displayName localizedCaseInsensitiveContainsString:q] &&
		    ![app.bundleID localizedCaseInsensitiveContainsString:q]) {
			continue;
		}
		[m addObject:app];
	}
	_filtered = m;
	[self _updateCountBadge];
	[_collectionView reloadData];
	if (_loaded && _filtered.count == 0) {
		_emptyLbl.text = (_filterMode == 1) ? @"暂无已添加的游戏" : (q.length > 0 ? @"未找到匹配的应用" : @"暂无可添加的应用");
		_emptyLbl.hidden = NO;
	} else {
		_emptyLbl.hidden = YES;
	}
}

- (void)_searchChanged { [self _applyFilter]; }

- (BOOL)textFieldShouldReturn:(UITextField *)textField
{
	[textField resignFirstResponder];
	return YES;
}

- (void)_filterTap:(GS5GlassButton *)sender
{
	rmc_haptic(UIImpactFeedbackStyleLight);
	rmc_play_ui_sfx(@"gs_click", 0.50f);
	_filterMode = sender.tag;
	for (NSUInteger i = 0; i < _filterBtns.count; i++) {
		_filterBtns[i].active = ((NSInteger)i == _filterMode);
	}
	[self _applyFilter];
}

- (void)_doneTap
{
	rmc_play_ui_sfx(@"gs_click", 0.45f);
	void (^cb)(void) = self.onChanged;
	[self dismissViewControllerAnimated:YES completion:^{
		if (cb) cb();
	}];
}

- (void)_manualTap
{
	UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"手动添加应用"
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

		rw_gs_cfg_t optGs = [RMCDataStore shared].gsCfg;
		(void)rw_gs_cfg_upsert(&optGs, &g);
		[[RMCDataStore shared] runGameSpaceArgs:rmc_gs_set_args(&g) optimisticGs:optGs];
		rmc_play_ui_sfx(@"gs_click", 0.60f);
		[ss _applyFilter];
		if (ss.onChanged) ss.onChanged();
	}]];
	[self presentViewController:ac animated:YES completion:nil];
}

- (void)_handleLongPress:(UILongPressGestureRecognizer *)gr
{
	if (gr.state != UIGestureRecognizerStateBegan || self.onEditGame == nil) return;
	CGPoint pt = [gr locationInView:_collectionView];
	NSIndexPath *ip = [_collectionView indexPathForItemAtPoint:pt];
	if (ip == nil || (NSUInteger)ip.item >= _filtered.count) return;
	RMCInstalledApp *app = _filtered[(NSUInteger)ip.item];
	rw_gs_cfg_t gs = [RMCDataStore shared].gsCfg;
	int idx = rw_gs_cfg_find(&gs, [app.bundleID UTF8String]);
	if (idx < 0) return;
	rmc_haptic(UIImpactFeedbackStyleMedium);
	rw_gs_game_t g = gs.games[(size_t)idx];
	void (^editCb)(rw_gs_game_t) = self.onEditGame;
	[self dismissViewControllerAnimated:YES completion:^{
		if (editCb) editCb(g);
	}];
}

/* ---- UICollectionView DataSource & Delegate ---- */

- (NSInteger)collectionView:(UICollectionView *)collectionView numberOfItemsInSection:(NSInteger)section
{
	(void)collectionView; (void)section;
	return (NSInteger)_filtered.count;
}

- (UICollectionViewCell *)collectionView:(UICollectionView *)collectionView cellForItemAtIndexPath:(NSIndexPath *)indexPath
{
	RMCAppPickerCell *cell = [collectionView dequeueReusableCellWithReuseIdentifier:@"RMCAppPickerCell" forIndexPath:indexPath];
	RMCInstalledApp *app = _filtered[(NSUInteger)indexPath.item];
	rw_gs_cfg_t gs = [RMCDataStore shared].gsCfg;
	BOOL added = (rw_gs_cfg_find(&gs, [app.bundleID UTF8String]) >= 0);
	[cell configureWithApp:app added:added];
	return cell;
}

- (CGSize)collectionView:(UICollectionView *)collectionView layout:(UICollectionViewLayout *)collectionViewLayout sizeForItemAtIndexPath:(NSIndexPath *)indexPath
{
	(void)collectionViewLayout; (void)indexPath;
	UIEdgeInsets sa = self.view.safeAreaInsets;
	CGFloat padX = MAX(16.0, MAX(sa.left, sa.right) + 4.0);
	CGFloat availW = MAX(200.0, collectionView.bounds.size.width - padX * 2.0);
	if (availW >= 580.0) {
		CGFloat cw = floor((availW - 24.0) / 3.0);
		return CGSizeMake(cw, 78.0);
	}
	return CGSizeMake(availW, 76.0);
}

- (void)collectionView:(UICollectionView *)collectionView didSelectItemAtIndexPath:(NSIndexPath *)indexPath
{
	RMCInstalledApp *app = _filtered[(NSUInteger)indexPath.item];
	rmc_haptic(UIImpactFeedbackStyleLight);
	rmc_play_ui_sfx(@"gs_click", 0.55f);

	rw_gs_cfg_t optGs = [RMCDataStore shared].gsCfg;
	int idx = rw_gs_cfg_find(&optGs, [app.bundleID UTF8String]);
	BOOL nowAdded = NO;
	if (idx >= 0) {
		NSString *bid = [app.bundleID copy];
		(void)rw_gs_cfg_remove(&optGs, [bid UTF8String]);
		[[RMCDataStore shared] runGameSpaceArgs:@[@"gs-del", bid] optimisticGs:optGs];
		nowAdded = NO;
	} else {
		rw_gs_game_t g;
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
		(void)rw_gs_cfg_upsert(&optGs, &g);
		[[RMCDataStore shared] runGameSpaceArgs:rmc_gs_set_args(&g) optimisticGs:optGs];
		nowAdded = YES;
	}

	[self _updateCountBadge];
	if (_filterMode == 0) {
		RMCAppPickerCell *cell = (RMCAppPickerCell *)[collectionView cellForItemAtIndexPath:indexPath];
		if (cell != nil) {
			[cell configureWithApp:app added:nowAdded];
			[cell flashToggle];
		}
	} else {
		[self _applyFilter];
	}
	if (self.onChanged) self.onChanged();
}

@end

/* ---- Full-screen Official-Style RedMagic 10 Pro Game Space ("红魔游戏空间 / 能量魔方") ---- */

/* ---- Ultra-Sleek 3pt Precision Glowing Energy Rail ---- */

@interface GS5EnergyRail : UIView
- (instancetype)initWithLabel:(NSString *)label crimson:(BOOL)isCrimson;
- (void)setProgress:(CGFloat)frac readout:(NSString *)txt alert:(BOOL)alert;
@end

@implementation GS5EnergyRail {
	UILabel *_lbl;
	UILabel *_val;
	UIView *_track;
	UIView *_fill;
	BOOL _crimson;
	CGFloat _frac;
}

- (instancetype)initWithLabel:(NSString *)label crimson:(BOOL)isCrimson
{
	self = [super initWithFrame:CGRectZero];
	if (self) {
		_crimson = isCrimson;
		_frac = 0.0;

		_lbl = [[UILabel alloc] init];
		_lbl.text = label;
		_lbl.font = [UIFont monospacedSystemFontOfSize:10.5 weight:UIFontWeightSemibold];
		_lbl.textColor = gs5_text_dim();
		[self addSubview:_lbl];

		_val = [[UILabel alloc] init];
		_val.text = @"--";
		_val.font = [UIFont monospacedDigitSystemFontOfSize:11.0 weight:UIFontWeightSemibold];
		_val.textColor = gs5_text_hi();
		_val.textAlignment = NSTextAlignmentRight;
		[self addSubview:_val];

		_track = [[UIView alloc] init];
		_track.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
		_track.layer.cornerRadius = 1.5;
		[self addSubview:_track];

		_fill = [[UIView alloc] init];
		_fill.backgroundColor = isCrimson ? gs5_crimson_text() : [UIColor colorWithRed:0.86 green:0.89 blue:0.93 alpha:0.92];
		_fill.layer.cornerRadius = 1.5;
		[_track addSubview:_fill];
	}
	return self;
}

- (void)setProgress:(CGFloat)frac readout:(NSString *)txt alert:(BOOL)alert
{
	_frac = MAX(0.0, MIN(1.0, frac));
	_val.text = txt ?: @"--";
	_val.textColor = alert ? gs5_crimson_text() : gs5_text_hi();
	_fill.backgroundColor = (alert || _crimson) ? gs5_crimson_text() : [UIColor colorWithRed:0.86 green:0.89 blue:0.93 alpha:0.92];
	[self setNeedsLayout];
}

- (void)layoutSubviews
{
	[super layoutSubviews];
	CGRect b = self.bounds;
	if (b.size.width < 40.0) return;
	CGFloat lw = 42.0, vw = 62.0;
	_lbl.frame = CGRectMake(0.0, 0.0, lw, b.size.height);
	_val.frame = CGRectMake(b.size.width - vw, 0.0, vw, b.size.height);
	CGFloat tx = lw + 6.0;
	CGFloat tw = MAX(40.0, b.size.width - tx - vw - 8.0);
	_track.frame = CGRectMake(tx, (b.size.height - 3.0) * 0.5, tw, 3.0);
	_fill.frame = CGRectMake(0.0, 0.0, MAX(_frac > 0.02 ? 4.0 : 0.0, tw * _frac), 3.0);
}

@end

/* ---- Official Concentric Crimson Mecha Reactor Backdrop (Static, Zero Idle Burn) ---- */

@interface RMCMechaBackdropView : UIView
- (void)updateAccent:(UIColor *)accent;
@end

@implementation RMCMechaBackdropView {
	UIImageView *_bgImg;
	UIView *_dimView;
}

- (instancetype)initWithFrame:(CGRect)frame
{
	self = [super initWithFrame:frame];
	if (self) {
		self.userInteractionEnabled = NO;
		self.backgroundColor = gs5_obsidian();

		_bgImg = [[UIImageView alloc] initWithImage:rmc_load_asset(@"gs_lobby_reactor")];
		_bgImg.contentMode = UIViewContentModeScaleAspectFill;
		_bgImg.clipsToBounds = YES;
		[self addSubview:_bgImg];

		_dimView = [[UIView alloc] init];
		_dimView.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.06];
		[self addSubview:_dimView];
	}
	return self;
}

- (void)updateAccent:(UIColor *)accent
{
	(void)accent;
}

- (void)layoutSubviews
{
	[super layoutSubviews];
	_bgImg.frame = self.bounds;
	_dimView.frame = self.bounds;
}

@end

/* ---- Bottom-Center Iconic Trapezoidal 2-Tab Dock (Exact cgm_06.jpg Shape) ---- */

@interface GS5TrapezoidDock : UIView
@property (nonatomic, assign) NSInteger selectedTab;
@property (nonatomic, copy) void (^onSelectTab)(NSInteger tab);
@end

@implementation GS5TrapezoidDock {
	CAShapeLayer *_mask;
	CAShapeLayer *_rim;
	CAGradientLayer *_leftGrad;
	CAGradientLayer *_rightGrad;
	UIButton *_leftBtn;
	UIButton *_rightBtn;
}

- (instancetype)initWithFrame:(CGRect)frame
{
	self = [super initWithFrame:frame];
	if (self) {
		self.backgroundColor = [UIColor clearColor];
		_selectedTab = 0;

		_leftGrad = [CAGradientLayer layer];
		_leftGrad.startPoint = CGPointMake(0.0, 0.0);
		_leftGrad.endPoint = CGPointMake(1.0, 1.0);
		[self.layer addSublayer:_leftGrad];

		_rightGrad = [CAGradientLayer layer];
		_rightGrad.startPoint = CGPointMake(0.0, 0.0);
		_rightGrad.endPoint = CGPointMake(1.0, 1.0);
		[self.layer addSublayer:_rightGrad];

		_mask = [CAShapeLayer layer];
		_rim = [CAShapeLayer layer];
		_rim.fillColor = [UIColor clearColor].CGColor;
		_rim.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.20].CGColor;
		_rim.lineWidth = 0.8;
		[self.layer addSublayer:_rim];

		_leftBtn = [UIButton buttonWithType:UIButtonTypeCustom];
		_leftBtn.tag = 0;
		[_leftBtn setImage:rmc_symbol(@"house.fill", @"house", 14.0, UIImageSymbolWeightSemibold) forState:UIControlStateNormal];
		[_leftBtn setTitle:@"  游戏大厅" forState:UIControlStateNormal];
		_leftBtn.titleLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
		[_leftBtn addTarget:self action:@selector(_tap:) forControlEvents:UIControlEventTouchUpInside];
		[self addSubview:_leftBtn];

		_rightBtn = [UIButton buttonWithType:UIButtonTypeCustom];
		_rightBtn.tag = 1;
		[_rightBtn setImage:rmc_symbol(@"cube.fill", @"cube", 14.0, UIImageSymbolWeightSemibold) forState:UIControlStateNormal];
		[_rightBtn setTitle:@"  能量魔方" forState:UIControlStateNormal];
		_rightBtn.titleLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
		[_rightBtn addTarget:self action:@selector(_tap:) forControlEvents:UIControlEventTouchUpInside];
		[self addSubview:_rightBtn];

		[self _applyLook];
	}
	return self;
}

- (void)setSelectedTab:(NSInteger)selectedTab
{
	_selectedTab = selectedTab;
	[self _applyLook];
}

- (void)_tap:(UIButton *)sender
{
	if (sender.tag == _selectedTab) return;
	rmc_haptic(UIImpactFeedbackStyleLight);
	_selectedTab = sender.tag;
	[self _applyLook];
	if (_onSelectTab) _onSelectTab(_selectedTab);
}

- (void)_applyLook
{
	NSArray *activeCols = @[
		(__bridge id)[UIColor colorWithRed:0.784 green:0.114 blue:0.169 alpha:0.92].CGColor, /* #C81D2B */
		(__bridge id)[UIColor colorWithRed:0.369 green:0.043 blue:0.071 alpha:0.94].CGColor, /* #5E0B12 */
	];
	NSArray *idleCols = @[
		(__bridge id)[UIColor colorWithRed:0.086 green:0.098 blue:0.133 alpha:0.86].CGColor,
		(__bridge id)[UIColor colorWithRed:0.055 green:0.067 blue:0.094 alpha:0.90].CGColor,
	];
	[CATransaction begin];
	[CATransaction setDisableActions:YES];
	_leftGrad.colors  = (_selectedTab == 0) ? activeCols : idleCols;
	_rightGrad.colors = (_selectedTab == 1) ? activeCols : idleCols;
	[CATransaction commit];

	UIColor *lCol = (_selectedTab == 0) ? [UIColor whiteColor] : gs5_text_mid();
	UIColor *rCol = (_selectedTab == 1) ? [UIColor whiteColor] : gs5_text_mid();
	[_leftBtn setTitleColor:lCol forState:UIControlStateNormal];
	_leftBtn.tintColor = lCol;
	[_rightBtn setTitleColor:rCol forState:UIControlStateNormal];
	_rightBtn.tintColor = rCol;
}

- (void)layoutSubviews
{
	[super layoutSubviews];
	CGRect b = self.bounds;
	if (b.size.width < 40.0) return;
	CGFloat hw = b.size.width * 0.5;
	[CATransaction begin];
	[CATransaction setDisableActions:YES];
	_leftGrad.frame = CGRectMake(0.0, 0.0, hw, b.size.height);
	_rightGrad.frame = CGRectMake(hw, 0.0, hw, b.size.height);
	CGPathRef p = gs5_chamfer_path(b, 20.0, 20.0, 0.0, 0.0);
	_mask.frame = b;
	_mask.path = p;
	self.layer.mask = _mask;
	_rim.frame = b;
	_rim.path = p;
	[self.layer addSublayer:_rim];
	CGPathRelease(p);
	[CATransaction commit];
	_leftBtn.frame = CGRectMake(12.0, 0.0, hw - 12.0, b.size.height);
	_rightBtn.frame = CGRectMake(hw, 0.0, hw - 12.0, b.size.height);
}

@end

/* ---- Visual 520Hz Dual Shoulder-Trigger Mapper (AW96205) -------------------------------------- */

@interface RMCTriggerCanvasView : UIView
@property (nonatomic, assign) CGFloat leftU;
@property (nonatomic, assign) CGFloat leftV;
@property (nonatomic, assign) CGFloat rightU;
@property (nonatomic, assign) CGFloat rightV;
@property (nonatomic, copy) void (^onCoordsChanged)(CGFloat lu, CGFloat lv, CGFloat ru, CGFloat rv);
@end

@implementation RMCTriggerCanvasView {
	UIView *_leftKnob;
	UIView *_rightKnob;
	UILabel *_earLabel;
	UILabel *_usbLabel;
	UILabel *_lEdgeLbl;
	UILabel *_rEdgeLbl;
}

- (UIView *)_makeReticle:(NSString *)title color:(UIColor *)accent tag:(NSInteger)tag
{
	CGFloat sz = 54.0;
	UIView *v = [[UIView alloc] initWithFrame:CGRectMake(0, 0, sz, sz)];
	v.tag = tag;
	v.backgroundColor = [accent colorWithAlphaComponent:0.18];
	v.layer.cornerRadius = sz * 0.5;
	v.layer.borderWidth = 2.0;
	v.layer.borderColor = [accent colorWithAlphaComponent:0.95].CGColor;
	v.layer.shadowColor = accent.CGColor;
	v.layer.shadowRadius = 8.0;
	v.layer.shadowOpacity = 0.45f;
	v.layer.shadowOffset = CGSizeZero;

	UIView *hLine = [[UIView alloc] initWithFrame:CGRectMake(6.0, sz * 0.5 - 0.5, sz - 12.0, 1.0)];
	hLine.backgroundColor = [accent colorWithAlphaComponent:0.55];
	hLine.userInteractionEnabled = NO;
	[v addSubview:hLine];

	UIView *vLine = [[UIView alloc] initWithFrame:CGRectMake(sz * 0.5 - 0.5, 6.0, 1.0, sz - 12.0)];
	vLine.backgroundColor = [accent colorWithAlphaComponent:0.55];
	vLine.userInteractionEnabled = NO;
	[v addSubview:vLine];

	UILabel *lbl = [[UILabel alloc] initWithFrame:CGRectMake(sz * 0.5 - 12.0, sz * 0.5 - 12.0, 24.0, 24.0)];
	lbl.text = title;
	lbl.textAlignment = NSTextAlignmentCenter;
	lbl.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightBlack];
	lbl.textColor = [UIColor whiteColor];
	lbl.backgroundColor = [gs5_obsidian() colorWithAlphaComponent:0.86];
	lbl.layer.cornerRadius = 12.0;
	lbl.layer.masksToBounds = YES;
	lbl.layer.borderWidth = 1.0;
	lbl.layer.borderColor = [accent colorWithAlphaComponent:0.90].CGColor;
	lbl.userInteractionEnabled = NO;
	[v addSubview:lbl];

	UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(_handlePan:)];
	pan.maximumNumberOfTouches = 1;
	[v addGestureRecognizer:pan];
	return v;
}

- (instancetype)initWithFrame:(CGRect)frame
{
	self = [super initWithFrame:frame];
	if (self) {
		self.backgroundColor = [UIColor colorWithRed:0.045 green:0.050 blue:0.068 alpha:0.96];
		self.layer.cornerRadius = 18.0;
		self.layer.borderWidth = 1.2;
		self.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.20].CGColor;
		self.clipsToBounds = YES;

		UIColor *rAccent = [UIColor colorWithRed:0.12 green:0.74 blue:0.86 alpha:1.0];
		_leftKnob = [self _makeReticle:@"L" color:gs5_crimson_rim() tag:0];
		_rightKnob = [self _makeReticle:@"R" color:rAccent tag:1];
		[self addSubview:_leftKnob];
		[self addSubview:_rightKnob];

		_earLabel = [[UILabel alloc] init];
		_earLabel.text = @"听筒";
		_earLabel.font = [UIFont systemFontOfSize:9.5 weight:UIFontWeightMedium];
		_earLabel.textColor = gs5_text_dim();
		[self addSubview:_earLabel];

		_usbLabel = [[UILabel alloc] init];
		_usbLabel.text = @"USB-C";
		_usbLabel.font = [UIFont systemFontOfSize:9.5 weight:UIFontWeightMedium];
		_usbLabel.textColor = gs5_text_dim();
		_usbLabel.textAlignment = NSTextAlignmentRight;
		[self addSubview:_usbLabel];

		_lEdgeLbl = [[UILabel alloc] init];
		_lEdgeLbl.text = @"▲ L 肩键 (sar0)";
		_lEdgeLbl.font = [UIFont monospacedDigitSystemFontOfSize:10.0 weight:UIFontWeightSemibold];
		_lEdgeLbl.textColor = gs5_crimson_rim();
		[self addSubview:_lEdgeLbl];

		_rEdgeLbl = [[UILabel alloc] init];
		_rEdgeLbl.text = @"▲ R 肩键 (sar1)";
		_rEdgeLbl.font = [UIFont monospacedDigitSystemFontOfSize:10.0 weight:UIFontWeightSemibold];
		_rEdgeLbl.textColor = rAccent;
		_rEdgeLbl.textAlignment = NSTextAlignmentRight;
		[self addSubview:_rEdgeLbl];

		_leftU = 0.20; _leftV = 0.78;
		_rightU = 0.80; _rightV = 0.78;
	}
	return self;
}

- (void)drawRect:(CGRect)rect
{
	CGContextRef ctx = UIGraphicsGetCurrentContext();
	if (ctx == NULL) return;
	CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:1.0 alpha:0.06].CGColor);
	CGContextSetLineWidth(ctx, 0.75);
	for (int i = 1; i < 8; i++) {
		CGFloat x = rect.size.width * ((CGFloat)i / 8.0);
		CGContextMoveToPoint(ctx, x, 0.0);
		CGContextAddLineToPoint(ctx, x, rect.size.height);
	}
	for (int j = 1; j < 4; j++) {
		CGFloat y = rect.size.height * ((CGFloat)j / 4.0);
		CGContextMoveToPoint(ctx, 0.0, y);
		CGContextAddLineToPoint(ctx, rect.size.width, y);
	}
	CGContextStrokePath(ctx);

	CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:1.0 alpha:0.12].CGColor);
	CGFloat midX = rect.size.width * 0.5;
	CGFloat midY = rect.size.height * 0.5;
	CGContextMoveToPoint(ctx, midX - 10.0, midY);
	CGContextAddLineToPoint(ctx, midX + 10.0, midY);
	CGContextMoveToPoint(ctx, midX, midY - 10.0);
	CGContextAddLineToPoint(ctx, midX, midY + 10.0);
	CGContextStrokePath(ctx);
}

- (void)layoutSubviews
{
	[super layoutSubviews];
	CGFloat w = self.bounds.size.width;
	CGFloat h = self.bounds.size.height;
	if (w < 40.0 || h < 40.0) return;
	_lEdgeLbl.frame = CGRectMake(14.0, 6.0, 130.0, 14.0);
	_rEdgeLbl.frame = CGRectMake(w - 144.0, 6.0, 130.0, 14.0);
	_earLabel.frame = CGRectMake(10.0, h * 0.5 - 7.0, 44.0, 14.0);
	_usbLabel.frame = CGRectMake(w - 54.0, h * 0.5 - 7.0, 44.0, 14.0);
	_leftKnob.center = CGPointMake(_leftU * w, _leftV * h);
	_rightKnob.center = CGPointMake(_rightU * w, _rightV * h);
}

- (void)_handlePan:(UIPanGestureRecognizer *)pan
{
	CGFloat w = self.bounds.size.width;
	CGFloat h = self.bounds.size.height;
	if (w < 20.0 || h < 20.0) return;
	UIView *knob = pan.view;
	CGPoint pt = [pan locationInView:self];
	CGFloat u = MIN(MAX(pt.x / w, 0.04), 0.96);
	CGFloat v = MIN(MAX(pt.y / h, 0.08), 0.92);
	if (knob.tag == 0) {
		_leftU = u; _leftV = v;
	} else {
		_rightU = u; _rightV = v;
	}
	knob.center = CGPointMake(u * w, v * h);
	if (pan.state == UIGestureRecognizerStateBegan) {
		rmc_haptic(UIImpactFeedbackStyleLight);
	}
	if (self.onCoordsChanged) {
		self.onCoordsChanged(_leftU, _leftV, _rightU, _rightV);
	}
}

@end

@interface RMCTriggerMapperViewController : UIViewController
@property (nonatomic, assign) BOOL landscapeMode;
@property (nonatomic, copy) void (^onSaved)(void);
@end

@implementation RMCTriggerMapperViewController {
	UILabel *_titleLbl;
	UILabel *_statusLbl;
	UIButton *_cancelBtn;
	UIButton *_saveBtn;
	RMCTriggerCanvasView *_canvas;
	UILabel *_coordLbl;
	NSArray<GS5GlassButton *> *_presetBtns;
	GS5GlassButton *_enableBtn;
	GS5GlassButton *_aotBtn;
	uint32_t _lx, _ly, _rx, _ry;
	BOOL _en;
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations
{
	return self.landscapeMode ? UIInterfaceOrientationMaskLandscape : UIInterfaceOrientationMaskPortrait;
}

- (BOOL)prefersStatusBarHidden { return self.landscapeMode; }

- (void)viewDidLoad
{
	[super viewDidLoad];
	self.view.backgroundColor = gs5_obsidian();

	rw_gs_dock_telem_t d = [RMCDataStore shared].dockTelem;
	_lx = d.trig_valid ? d.trig_lx : RW_GS_TRIG_DEF_LX;
	_ly = d.trig_valid ? d.trig_ly : RW_GS_TRIG_DEF_LY;
	_rx = d.trig_valid ? d.trig_rx : RW_GS_TRIG_DEF_RX;
	_ry = d.trig_valid ? d.trig_ry : RW_GS_TRIG_DEF_RY;
	_en = (d.trig_en != 0);

	_titleLbl = [[UILabel alloc] init];
	_titleLbl.text = @"520Hz 双触控肩键映射";
	_titleLbl.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightBold];
	_titleLbl.textColor = gs5_text_hi();
	[self.view addSubview:_titleLbl];

	_statusLbl = [[UILabel alloc] init];
	_statusLbl.font = [UIFont monospacedDigitSystemFontOfSize:11.0 weight:UIFontWeightMedium];
	_statusLbl.textColor = gs5_text_mid();
	[self.view addSubview:_statusLbl];

	_cancelBtn = rmc_make_glass_button(@"取消", nil, 13.5, NO, gs5_text_mid(), nil, 16.0, NO, UIControlContentHorizontalAlignmentCenter);
	[_cancelBtn addTarget:self action:@selector(_cancelTap) forControlEvents:UIControlEventTouchUpInside];
	[self.view addSubview:_cancelBtn];

	_saveBtn = rmc_make_glass_button(@"保存映射", nil, 13.5, YES, [UIColor whiteColor], rmc_crimson(), 16.0, YES, UIControlContentHorizontalAlignmentCenter);
	[_saveBtn addTarget:self action:@selector(_saveTap) forControlEvents:UIControlEventTouchUpInside];
	[self.view addSubview:_saveBtn];

	_canvas = [[RMCTriggerCanvasView alloc] init];
	__weak typeof(self) weakSelf = self;
	_canvas.onCoordsChanged = ^(CGFloat lu, CGFloat lv, CGFloat ru, CGFloat rv) {
		__strong typeof(self) ss = weakSelf;
		if (!ss) return;
		rw_gs_trig_land_to_px((double)lu, (double)lv, &ss->_lx, &ss->_ly);
		rw_gs_trig_land_to_px((double)ru, (double)rv, &ss->_rx, &ss->_ry);
		[ss _updateLabels];
	};
	[self.view addSubview:_canvas];

	_coordLbl = [[UILabel alloc] init];
	_coordLbl.font = [UIFont monospacedDigitSystemFontOfSize:11.5 weight:UIFontWeightMedium];
	_coordLbl.textColor = gs5_text_mid();
	_coordLbl.textAlignment = NSTextAlignmentCenter;
	[self.view addSubview:_coordLbl];

	NSArray<NSString *> *pTitles = @[@"默认", @"FPS 射瞄", @"MOBA 技能"];
	NSMutableArray<GS5GlassButton *> *pb = [NSMutableArray array];
	for (NSUInteger i = 0; i < pTitles.count; i++) {
		GS5GlassButton *b = [[GS5GlassButton alloc] init];
		b.tag = (NSInteger)i;
		[b setCutTL:6.0 tr:2.0 br:6.0 bl:2.0];
		[b setTitle:pTitles[i] fontSize:11.5 icon:nil];
		[b addTarget:self action:@selector(_presetTap:) forControlEvents:UIControlEventTouchUpInside];
		[self.view addSubview:b];
		[pb addObject:b];
	}
	_presetBtns = pb;

	_enableBtn = [[GS5GlassButton alloc] init];
	[_enableBtn setCutTL:6.0 tr:2.0 br:6.0 bl:2.0];
	[_enableBtn addTarget:self action:@selector(_toggleEnableTap) forControlEvents:UIControlEventTouchUpInside];
	[self.view addSubview:_enableBtn];

	_aotBtn = [[GS5GlassButton alloc] init];
	[_aotBtn setCutTL:6.0 tr:2.0 br:6.0 bl:2.0];
	[_aotBtn setTitle:@"一键 AOT 校准" fontSize:11.5 icon:nil];
	[_aotBtn addTarget:self action:@selector(_aotTap) forControlEvents:UIControlEventTouchUpInside];
	[self.view addSubview:_aotBtn];

	[self _applyCoordsToCanvas];
	[self _updateLabels];
	[[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(_updateLabels) name:kRMCDataUpdated object:nil];
}

- (void)dealloc
{
	[[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)_applyCoordsToCanvas
{
	double lu = 0.2, lv = 0.78, ru = 0.8, rv = 0.78;
	rw_gs_trig_px_to_land(_lx, _ly, &lu, &lv);
	rw_gs_trig_px_to_land(_rx, _ry, &ru, &rv);
	_canvas.leftU = (CGFloat)lu;
	_canvas.leftV = (CGFloat)lv;
	_canvas.rightU = (CGFloat)ru;
	_canvas.rightV = (CGFloat)rv;
	[_canvas setNeedsLayout];
}

- (void)_updateLabels
{
	rw_gs_dock_telem_t d = [RMCDataStore shared].dockTelem;
	NSString *chipStr = d.trig_valid
	    ? [NSString stringWithFormat:@"AW96205  L%@  R%@  ·  %@",
	        d.trig_sar0_ok ? @"✓" : @"×",
	        d.trig_sar1_ok ? @"✓" : @"×",
	        (d.trig_mode == 1) ? @"520Hz 活跃" : @"休眠待命"]
	    : @"等待内核驱动响应";
	_statusLbl.text = chipStr;
	_coordLbl.text = [NSString stringWithFormat:@"L (%u, %u) diff=%d   ·   R (%u, %u) diff=%d   ·   拖动圆环映射游戏按键",
	    _lx, _ly, d.trig_l_diff, _rx, _ry, d.trig_r_diff];
	_en = d.trig_valid ? (d.trig_en != 0) : _en;
	[_enableBtn setTitle:(_en ? @"肩键: 已激活" : @"肩键: 休眠") fontSize:11.5 icon:nil];
	_enableBtn.active = _en;
}

- (void)viewDidLayoutSubviews
{
	[super viewDidLayoutSubviews];
	CGRect b = self.view.bounds;
	UIEdgeInsets sa = self.view.safeAreaInsets;
	CGFloat padX = MAX(18.0, MAX(sa.left, sa.right) + 8.0);
	CGFloat topY = MAX(12.0, sa.top + 6.0);
	CGFloat botY = MAX(14.0, sa.bottom + 8.0);
	CGFloat availW = b.size.width - padX * 2.0;

	_cancelBtn.frame = CGRectMake(padX, topY, 68.0, 34.0);
	_saveBtn.frame = CGRectMake(b.size.width - padX - 88.0, topY, 88.0, 34.0);
	_titleLbl.frame = CGRectMake(padX + 78.0, topY - 2.0, MAX(120.0, availW - 176.0), 21.0);
	_statusLbl.frame = CGRectMake(padX + 78.0, topY + 18.0, MAX(120.0, availW - 176.0), 15.0);

	CGFloat ctrlH = 34.0;
	CGFloat coordH = 18.0;
	CGFloat canvasTop = topY + 46.0;
	CGFloat canvasMaxH = MAX(100.0, b.size.height - canvasTop - botY - ctrlH - coordH - 22.0);
	CGFloat aspect = (CGFloat)RW_GS_TRIG_FB_H / (CGFloat)RW_GS_TRIG_FB_W;
	CGFloat cw = availW;
	CGFloat ch = cw / aspect;
	if (ch > canvasMaxH) {
		ch = canvasMaxH;
		cw = ch * aspect;
	}
	_canvas.frame = CGRectMake((b.size.width - cw) * 0.5, canvasTop + (canvasMaxH - ch) * 0.5, cw, ch);

	CGFloat coordY = CGRectGetMaxY(_canvas.frame) + 8.0;
	_coordLbl.frame = CGRectMake(padX, coordY, availW, coordH);

	CGFloat rowY = b.size.height - botY - ctrlH;
	CGFloat gap = 6.0;
	NSInteger count = 5;
	CGFloat bw = (availW - gap * (count - 1)) / (CGFloat)count;
	for (NSUInteger i = 0; i < _presetBtns.count; i++) {
		_presetBtns[i].frame = CGRectMake(padX + i * (bw + gap), rowY, bw, ctrlH);
	}
	_enableBtn.frame = CGRectMake(padX + 3 * (bw + gap), rowY, bw, ctrlH);
	_aotBtn.frame = CGRectMake(padX + 4 * (bw + gap), rowY, bw, ctrlH);
}

- (void)_presetTap:(GS5GlassButton *)sender
{
	rmc_haptic(UIImpactFeedbackStyleLight);
	rw_gs_trig_preset_coords((int)sender.tag, &_lx, &_ly, &_rx, &_ry);
	[self _applyCoordsToCanvas];
	[self _updateLabels];
}

- (void)_toggleEnableTap
{
	rmc_haptic(UIImpactFeedbackStyleMedium);
	_en = !_en;
	[_enableBtn setTitle:(_en ? @"肩键: 已激活" : @"肩键: 休眠") fontSize:11.5 icon:nil];
	_enableBtn.active = _en;
	[[RMCDataStore shared] runRawCtlArgs:@[@"triggers-enable", _en ? @"1" : @"0"] completion:^(int rc) {
		(void)rc;
		[[RMCDataStore shared] refreshNow];
	}];
}

- (void)_aotTap
{
	rmc_haptic(UIImpactFeedbackStyleMedium);
	[[RMCDataStore shared] runRawCtlArgs:@[@"triggers-aot"] completion:^(int rc) {
		(void)rc;
		[[RMCDataStore shared] refreshNow];
	}];
}

- (void)_cancelTap
{
	[self dismissViewControllerAnimated:YES completion:nil];
}

- (void)_saveTap
{
	rmc_haptic(UIImpactFeedbackStyleHeavy);
	NSString *mapStr = [NSString stringWithFormat:@"%u,%u,%u,%u", _lx, _ly, _rx, _ry];
	__weak typeof(self) weakSelf = self;
	[[RMCDataStore shared] runRawCtlArgs:@[@"triggers-map", mapStr] completion:^(int rc) {
		(void)rc;
		[[RMCDataStore shared] refreshNow];
		dispatch_async(dispatch_get_main_queue(), ^{
			__strong typeof(self) ss = weakSelf;
			if (!ss) return;
			if (ss.onSaved) ss.onSaved();
			[ss dismissViewControllerAnimated:YES completion:nil];
		});
	}];
}

@end

/* ---- Official RedMagic 10 Pro Game Space Lobby View Controller ---- */

@interface RMCGameSpaceLobbyViewController : UIViewController
@property (nonatomic, copy) void (^onDismiss)(void);
@property (nonatomic, assign) BOOL skipCeremony;
@property (nonatomic, assign) NSInteger initialTab;
@property (nonatomic, copy) NSString *initialModal;
@end

@implementation RMCGameSpaceLobbyViewController {
	RMCMechaBackdropView *_backdrop;

	/* Ultra-minimal transparent top bar */
	UIView *_topBar;
	UILabel *_wordmarkLbl;
	UILabel *_clockLbl;
	UIView *_battOuter;
	UIView *_battFill;
	UILabel *_battLbl;
	UILabel *_telemLbl;
	GS5GlassButton *_exitBtn;

	/* Tab 0: Game Lobby (exact cgm_06.jpg composition) */
	UIView *_lobbyLayer;
	UIScrollView *_gameListScroll;
	UIView *_gameListContent;
	NSMutableArray<UIControl *> *_gameRows;
	UIButton *_addGameBtn;

	UIView *_heroZone;
	GS5GlassButton *_heroEditIconBtn;
	GS5GlassButton *_heroCubeIconBtn;
	UILabel *_heroSpecLbl;
	UILabel *_heroTitleLbl;
	GS5GlassButton *_heroStartBtn;
	GS5GlassButton *_heroHexBtn;

	/* Tab 1: Energy Cube (smoked dark-glass wings) */
	UIView *_cubeLayer;
	GS5SmokedPanel *_cubeLeftPanel;
	UIImageView *_cubeModeImg;
	UILabel *_cubeModeLbl;
	UILabel *_cubeSubLbl;
	UIImageView *_cubeRotorImg;
	UILabel *_cubeRpmLbl;
	GS5EnergyRail *_cpuRail;
	GS5EnergyRail *_gpuRail;
	GS5EnergyRail *_tempRail;
	NSArray<GS5GlassButton *> *_cubeModeBtns;

	GS5SmokedPanel *_cubeRightPanel;
	UIScrollView *_cubeHwScroll;
	UIView *_cubeHwContent;
	NSMutableArray<UILabel *> *_hwRowLabels;
	NSArray<GS5GlassButton *> *_hwFanBtns;
	NSArray<GS5GlassButton *> *_hwHzBtns;
	NSArray<GS5GlassButton *> *_hwBypassBtns;
	NSArray<GS5GlassButton *> *_hwGamePaceBtns;
	NSArray<GS5GlassButton *> *_hwLowlatBtns;
	NSArray<GS5GlassButton *> *_hwHbmBtns;
	NSArray<GS5GlassButton *> *_hwLimitBtns;
	NSArray<GS5GlassButton *> *_hwSwitchBtns;
	NSArray<GS5GlassButton *> *_hwRgbBtns;
	NSArray<GS5GlassButton *> *_hwTriggerBtns;

	/* Bottom Trapezoid Dock + 3 Icon-Only Hex Quick Toggles */
	GS5TrapezoidDock *_trapDock;
	GS5GlassButton *_hexBypassBtn;
	GS5GlassButton *_hexRgbBtn;
	GS5GlassButton *_hexFanBtn;

	/* Sleek HUD Toast */
	GS5SmokedPanel *_toast;
	UILabel *_toastLbl;
	NSInteger _toastGen;

	NSInteger _activeTab;
	NSInteger _selectedGameIdx;
	NSDictionary<NSString *, UIImage *> *_iconCache;
	NSString *_listSig;
	AVAudioPlayer *_sfxPlayer;
	AVAudioPlayer *_uiSfxPlayer;
	NSInteger _sfxGen;
	AVPlayer *_introPlayer;
	AVPlayerLayer *_introLayer;
	UIView *_ceremonyOverlay;
	NSInteger _ceremonyGen;
	BOOL _ceremonyPlayed;
	BOOL _ceremonyPrepared;
	BOOL _hudRevealed;
	BOOL _initialModalShown;
	int _exitNotifyToken;
	BOOL _dismissing;
}

- (instancetype)init
{
	self = [super init];
	if (self) {
		_exitNotifyToken = -1;
		_activeTab = 0;
		_selectedGameIdx = 0;
		_gameRows = [NSMutableArray array];
		_hwRowLabels = [NSMutableArray array];
		self.modalPresentationStyle = UIModalPresentationFullScreen;
		self.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
	}
	return self;
}

- (BOOL)prefersStatusBarHidden { return YES; }
- (UIStatusBarStyle)preferredStatusBarStyle { return UIStatusBarStyleLightContent; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskLandscape; }
- (UIInterfaceOrientation)preferredInterfaceOrientationForPresentation { return UIInterfaceOrientationLandscapeRight; }

- (void)_showLobbyHudImmediate
{
	_hudRevealed = YES;
	_topBar.alpha = 1.0;          _topBar.transform = CGAffineTransformIdentity;
	_gameListScroll.alpha = 1.0;  _gameListScroll.transform = CGAffineTransformIdentity;
	_addGameBtn.alpha = 1.0;      _addGameBtn.transform = CGAffineTransformIdentity;
	_heroZone.alpha = 1.0;        _heroZone.transform = CGAffineTransformIdentity;
	_trapDock.alpha = 1.0;        _trapDock.transform = CGAffineTransformIdentity;
	_hexBypassBtn.alpha = 1.0;    _hexBypassBtn.transform = CGAffineTransformIdentity;
	_hexRgbBtn.alpha = 1.0;       _hexRgbBtn.transform = CGAffineTransformIdentity;
	_hexFanBtn.alpha = 1.0;       _hexFanBtn.transform = CGAffineTransformIdentity;
	_backdrop.transform = CGAffineTransformIdentity;
}

- (void)viewWillAppear:(BOOL)animated
{
	[super viewWillAppear:animated];
	gs_request_orientation(self, UIInterfaceOrientationMaskLandscapeRight);
	if (_skipCeremony) {
		if (!_ceremonyPrepared && self.isViewLoaded) {
			_ceremonyPrepared = YES;
			[self _showLobbyHudImmediate];
			if (_initialTab == 1) {
				[self _switchTab:1];
			}
		}
		return;
	}
	if (!_ceremonyPlayed && !_ceremonyPrepared && self.isViewLoaded) {
		_ceremonyPrepared = YES;
		_topBar.alpha = 0.0;
		_gameListScroll.alpha = 0.0;
		_addGameBtn.alpha = 0.0;
		_heroZone.alpha = 0.0;
		_trapDock.alpha = 0.0;
		_hexBypassBtn.alpha = 0.0;
		_hexRgbBtn.alpha = 0.0;
		_hexFanBtn.alpha = 0.0;
		_backdrop.transform = CGAffineTransformMakeScale(1.10, 1.10);
	}
}

- (void)viewDidAppear:(BOOL)animated
{
	[super viewDidAppear:animated];
	gs_request_orientation(self, UIInterfaceOrientationMaskLandscapeRight);
	if (_skipCeremony) {
		if (!_ceremonyPlayed) {
			_ceremonyPlayed = YES;
			[self _showLobbyHudImmediate];
		}
		if (!_initialModalShown && _initialModal.length > 0) {
			_initialModalShown = YES;
			NSString *modal = [_initialModal copy];
			dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(160 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
				if (self->_dismissing || self.presentedViewController != nil) return;
				if ([modal isEqualToString:@"add"]) [self _addGameTap];
				else if ([modal isEqualToString:@"edit"]) [self _editSelectedGameTap];
			});
		}
		return;
	}
	if (!_ceremonyPlayed) {
		_ceremonyPlayed = YES;
		/* Brief 20ms settle lets UIKit finish landscape bounds before video/shutter geometry */
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
			if (!self->_dismissing) {
				[self _playEntryCeremony];
			}
		});
	}
}

- (void)viewWillDisappear:(BOOL)animated
{
	[super viewWillDisappear:animated];
	if (_introPlayer != nil || _ceremonyOverlay != nil) {
		[self _teardownCeremonyOverlay];
	}
}

- (void)_playSfxNamed:(NSString *)baseName deactivateAfterMs:(int64_t)ms
{
	NSString *wavPath = [[NSBundle mainBundle] pathForResource:baseName ofType:@"wav"];
	if (wavPath == nil) return;
	NSURL *url = [NSURL fileURLWithPath:wavPath];
	NSError *err = nil;
	AVAudioSession *sess = [AVAudioSession sharedInstance];
	[sess setCategory:AVAudioSessionCategoryPlayback
	      withOptions:(AVAudioSessionCategoryOptionMixWithOthers | AVAudioSessionCategoryOptionDuckOthers)
	            error:&err];
	[sess setActive:YES error:&err];
	_sfxPlayer = [[AVAudioPlayer alloc] initWithContentsOfURL:url error:&err];
	if (_sfxPlayer != nil && err == nil) {
		_sfxPlayer.volume = 1.0f;
		[_sfxPlayer prepareToPlay];
		[_sfxPlayer play];
	}
	_sfxGen++;
	NSInteger myGen = _sfxGen;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, ms * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
		if (self->_sfxGen != myGen) return;
		[[AVAudioSession sharedInstance] setActive:NO
		                                withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
		                                      error:nil];
	});
}

- (void)_playUiSfxNamed:(NSString *)baseName volume:(float)vol
{
	NSString *wavPath = [[NSBundle mainBundle] pathForResource:baseName ofType:@"wav"];
	if (wavPath == nil) return;
	NSURL *url = [NSURL fileURLWithPath:wavPath];
	NSError *err = nil;
	AVAudioSession *sess = [AVAudioSession sharedInstance];
	[sess setCategory:AVAudioSessionCategoryPlayback
	      withOptions:(AVAudioSessionCategoryOptionMixWithOthers | AVAudioSessionCategoryOptionDuckOthers)
	            error:&err];
	[sess setActive:YES error:&err];
	_uiSfxPlayer = [[AVAudioPlayer alloc] initWithContentsOfURL:url error:&err];
	if (_uiSfxPlayer != nil && err == nil) {
		_uiSfxPlayer.volume = vol;
		[_uiSfxPlayer prepareToPlay];
		[_uiSfxPlayer play];
	}
}

- (void)_teardownCeremonyOverlay
{
	_ceremonyGen++;
	if (_introPlayer != nil) {
		[_introPlayer pause];
		_introPlayer = nil;
	}
	if (_introLayer != nil) {
		[_introLayer removeFromSuperlayer];
		_introLayer = nil;
	}
	if (_ceremonyOverlay != nil) {
		[_ceremonyOverlay removeFromSuperview];
		_ceremonyOverlay = nil;
	}
}

- (void)_revealHudAnimatedWithSheen:(BOOL)withSheen
{
	if (_hudRevealed) return;
	_hudRevealed = YES;
	[UIView animateWithDuration:0.50 delay:0.0 options:UIViewAnimationOptionCurveEaseOut animations:^{
		self->_backdrop.transform = CGAffineTransformIdentity;
	} completion:nil];

	_topBar.transform = CGAffineTransformMakeTranslation(0.0, -24.0);
	_gameListScroll.transform = CGAffineTransformMakeTranslation(-38.0, 0.0);
	_addGameBtn.transform = CGAffineTransformMakeTranslation(-38.0, 0.0);
	_heroZone.transform = CGAffineTransformMakeTranslation(42.0, 0.0);
	_trapDock.transform = CGAffineTransformMakeTranslation(0.0, 42.0);
	_hexBypassBtn.transform = CGAffineTransformMakeScale(0.70, 0.70);
	_hexRgbBtn.transform = CGAffineTransformMakeScale(0.70, 0.70);
	_hexFanBtn.transform = CGAffineTransformMakeScale(0.70, 0.70);

	[UIView animateWithDuration:0.36 delay:0.02 usingSpringWithDamping:0.86 initialSpringVelocity:0.3 options:UIViewAnimationOptionCurveEaseOut animations:^{
		self->_topBar.alpha = 1.0;
		self->_topBar.transform = CGAffineTransformIdentity;
	} completion:nil];
	[UIView animateWithDuration:0.40 delay:0.05 usingSpringWithDamping:0.84 initialSpringVelocity:0.3 options:UIViewAnimationOptionCurveEaseOut animations:^{
		self->_gameListScroll.alpha = 1.0;
		self->_gameListScroll.transform = CGAffineTransformIdentity;
		self->_addGameBtn.alpha = 1.0;
		self->_addGameBtn.transform = CGAffineTransformIdentity;
	} completion:nil];
	[UIView animateWithDuration:0.42 delay:0.07 usingSpringWithDamping:0.84 initialSpringVelocity:0.3 options:UIViewAnimationOptionCurveEaseOut animations:^{
		self->_heroZone.alpha = 1.0;
		self->_heroZone.transform = CGAffineTransformIdentity;
	} completion:nil];
	[UIView animateWithDuration:0.38 delay:0.12 usingSpringWithDamping:0.85 initialSpringVelocity:0.2 options:UIViewAnimationOptionCurveEaseOut animations:^{
		self->_trapDock.alpha = 1.0;
		self->_trapDock.transform = CGAffineTransformIdentity;
	} completion:nil];
	NSArray<UIView *> *hexes = @[_hexBypassBtn, _hexRgbBtn, _hexFanBtn];
	for (NSUInteger i = 0; i < hexes.count; i++) {
		UIView *hv = hexes[i];
		[UIView animateWithDuration:0.30 delay:(0.15 + i * 0.04) usingSpringWithDamping:0.78 initialSpringVelocity:0.4 options:UIViewAnimationOptionCurveEaseOut animations:^{
			hv.alpha = 1.0;
			hv.transform = CGAffineTransformIdentity;
		} completion:nil];
	}

	if (withSheen && _heroStartBtn.bounds.size.width > 20.0) {
		CAGradientLayer *sheen = [CAGradientLayer layer];
		sheen.frame = CGRectMake(-120.0, 0.0, 90.0, _heroStartBtn.bounds.size.height);
		sheen.startPoint = CGPointMake(0.0, 0.0);
		sheen.endPoint = CGPointMake(1.0, 0.45);
		sheen.colors = @[
			(__bridge id)[UIColor clearColor].CGColor,
			(__bridge id)[UIColor colorWithWhite:1.0 alpha:0.36].CGColor,
			(__bridge id)[UIColor clearColor].CGColor,
		];
		_heroStartBtn.clipsToBounds = YES;
		[_heroStartBtn.layer addSublayer:sheen];
		CABasicAnimation *sweep = [CABasicAnimation animationWithKeyPath:@"position.x"];
		sweep.fromValue = @(-60.0);
		sweep.toValue = @(_heroStartBtn.bounds.size.width + 80.0);
		sweep.duration = 0.36;
		sweep.beginTime = CACurrentMediaTime() + 0.22;
		sweep.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
		sweep.removedOnCompletion = YES;
		[sheen addAnimation:sweep forKey:@"glossSweep"];
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(700 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
			[sheen removeFromSuperlayer];
		});
	}
}

- (void)_skipCeremonyTap
{
	if (_ceremonyOverlay == nil) return;
	rmc_haptic(UIImpactFeedbackStyleLight);
	[self _teardownCeremonyOverlay];
	[self _showLobbyHudImmediate];
}

- (void)_runNativeShutterFallbackOnOverlay:(UIView *)overlay bounds:(CGRect)b myGen:(NSInteger)myGen
{
	if (_ceremonyGen != myGen || overlay == nil) return;
	CGFloat w = b.size.width, h = b.size.height;
	overlay.backgroundColor = [UIColor clearColor];

	UIView *flash = [[UIView alloc] initWithFrame:CGRectMake(w * 0.5 - 120.0, h * 0.5 - 120.0, 240.0, 240.0)];
	flash.backgroundColor = [gs5_crimson_text() colorWithAlphaComponent:0.48];
	flash.layer.cornerRadius = 120.0;
	flash.alpha = 0.0;
	[overlay addSubview:flash];

	CAShapeLayer *ring = [CAShapeLayer layer];
	CGFloat r0 = 20.0, rMax = MAX(w, h) * 0.72;
	CGPoint ctr = CGPointMake(w * 0.5, h * 0.5);
	UIBezierPath *startPath = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(ctr.x - r0, ctr.y - r0, r0 * 2.0, r0 * 2.0)];
	UIBezierPath *endPath = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(ctr.x - rMax, ctr.y - rMax, rMax * 2.0, rMax * 2.0)];
	ring.path = startPath.CGPath;
	ring.fillColor = [UIColor clearColor].CGColor;
	ring.strokeColor = [gs5_crimson_text() colorWithAlphaComponent:0.92].CGColor;
	ring.lineWidth = 4.0;
	ring.opacity = 0.0;
	[overlay.layer addSublayer:ring];

	CGFloat skew = MIN(w, h) * 0.24;
	CAShapeLayer *topDoor = [CAShapeLayer layer];
	UIBezierPath *tp = [UIBezierPath bezierPath];
	[tp moveToPoint:CGPointMake(-40.0, -40.0)];
	[tp addLineToPoint:CGPointMake(w + 40.0, -40.0)];
	[tp addLineToPoint:CGPointMake(w + 40.0, h * 0.5 - skew * 0.35)];
	[tp addLineToPoint:CGPointMake(-40.0, h * 0.5 + skew * 0.35)];
	[tp closePath];
	topDoor.path = tp.CGPath;
	topDoor.fillColor = [UIColor colorWithRed:0.031 green:0.035 blue:0.047 alpha:1.0].CGColor;
	topDoor.strokeColor = [gs5_crimson_text() colorWithAlphaComponent:0.95].CGColor;
	topDoor.lineWidth = 2.5;
	[overlay.layer addSublayer:topDoor];

	CAShapeLayer *botDoor = [CAShapeLayer layer];
	UIBezierPath *bp = [UIBezierPath bezierPath];
	[bp moveToPoint:CGPointMake(-40.0, h + 40.0)];
	[bp addLineToPoint:CGPointMake(w + 40.0, h + 40.0)];
	[bp addLineToPoint:CGPointMake(w + 40.0, h * 0.5 - skew * 0.35)];
	[bp addLineToPoint:CGPointMake(-40.0, h * 0.5 + skew * 0.35)];
	[bp closePath];
	botDoor.path = bp.CGPath;
	botDoor.fillColor = [UIColor colorWithRed:0.027 green:0.031 blue:0.043 alpha:1.0].CGColor;
	botDoor.strokeColor = [gs5_crimson_text() colorWithAlphaComponent:0.95].CGColor;
	botDoor.lineWidth = 2.5;
	[overlay.layer addSublayer:botDoor];

	UIView *mark = [[UIView alloc] initWithFrame:CGRectMake(0.0, h * 0.5 - 30.0, w, 60.0)];
	UILabel *m1 = [[UILabel alloc] initWithFrame:CGRectMake(0.0, 0.0, w, 30.0)];
	m1.textAlignment = NSTextAlignmentCenter;
	m1.attributedText = [[NSAttributedString alloc] initWithString:@"REDMAGIC" attributes:@{
		NSFontAttributeName: [UIFont systemFontOfSize:24.0 weight:UIFontWeightBold],
		NSForegroundColorAttributeName: [UIColor whiteColor],
		NSKernAttributeName: @(8.0),
	}];
	UILabel *m2 = [[UILabel alloc] initWithFrame:CGRectMake(0.0, 32.0, w, 18.0)];
	m2.textAlignment = NSTextAlignmentCenter;
	m2.attributedText = [[NSAttributedString alloc] initWithString:@"GAME SPACE" attributes:@{
		NSFontAttributeName: [UIFont monospacedSystemFontOfSize:10.5 weight:UIFontWeightSemibold],
		NSForegroundColorAttributeName: gs5_crimson_text(),
		NSKernAttributeName: @(5.0),
	}];
	[mark addSubview:m1];
	[mark addSubview:m2];
	[overlay addSubview:mark];

	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(80 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
		if (self->_ceremonyGen != myGen) return;
		CAMediaTimingFunction *ease = [CAMediaTimingFunction functionWithControlPoints:0.16f :1.0f :0.30f :1.0f];
		CABasicAnimation *tSlide = [CABasicAnimation animationWithKeyPath:@"transform.translation.y"];
		tSlide.fromValue = @(0.0); tSlide.toValue = @(-(h * 0.72));
		tSlide.duration = 0.44; tSlide.timingFunction = ease;
		tSlide.fillMode = kCAFillModeForwards; tSlide.removedOnCompletion = NO;
		[topDoor addAnimation:tSlide forKey:@"openTop"];

		CABasicAnimation *bSlide = [CABasicAnimation animationWithKeyPath:@"transform.translation.y"];
		bSlide.fromValue = @(0.0); bSlide.toValue = @(h * 0.72);
		bSlide.duration = 0.44; bSlide.timingFunction = ease;
		bSlide.fillMode = kCAFillModeForwards; bSlide.removedOnCompletion = NO;
		[botDoor addAnimation:bSlide forKey:@"openBot"];

		CABasicAnimation *rp = [CABasicAnimation animationWithKeyPath:@"path"];
		rp.fromValue = (__bridge id)startPath.CGPath; rp.toValue = (__bridge id)endPath.CGPath;
		rp.duration = 0.52; rp.timingFunction = ease;
		rp.fillMode = kCAFillModeForwards; rp.removedOnCompletion = NO;
		[ring addAnimation:rp forKey:@"ringExpand"];

		CABasicAnimation *ro = [CABasicAnimation animationWithKeyPath:@"opacity"];
		ro.fromValue = @(0.92); ro.toValue = @(0.0); ro.duration = 0.52;
		ro.fillMode = kCAFillModeForwards; ro.removedOnCompletion = NO;
		[ring addAnimation:ro forKey:@"ringFade"];

		flash.alpha = 0.85;
		[UIView animateWithDuration:0.38 delay:0.0 options:UIViewAnimationOptionCurveEaseOut animations:^{
			flash.alpha = 0.0;
			flash.transform = CGAffineTransformMakeScale(3.2, 3.2);
		} completion:nil];
		[UIView animateWithDuration:0.28 delay:0.04 options:UIViewAnimationOptionCurveEaseIn animations:^{
			mark.alpha = 0.0;
			mark.transform = CGAffineTransformMakeScale(1.16, 1.16);
		} completion:nil];
		[self _revealHudAnimatedWithSheen:YES];
	});

	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(820 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
		if (self->_ceremonyGen != myGen) return;
		[self _teardownCeremonyOverlay];
	});
}

- (void)_playEntryCeremony
{
	[self.view layoutIfNeeded];
	CGRect b = self.view.bounds;
	if (b.size.width < 10.0 || b.size.height < 10.0) {
		[self _showLobbyHudImmediate];
		return;
	}

	[self _teardownCeremonyOverlay];
	NSInteger myGen = _ceremonyGen;

	/* 0. Official RedMagic 10 Pro Startup Audio + Official res/WL.he Haptic Timing */
	[self _playSfxNamed:@"gs_enter_roar" deactivateAfterMs:3200];
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(50 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
		if (self->_ceremonyGen == myGen) rmc_haptic(UIImpactFeedbackStyleLight);
	});
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1750 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
		if (self->_ceremonyGen == myGen) rmc_haptic(UIImpactFeedbackStyleMedium);
	});
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1880 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
		if (self->_ceremonyGen == myGen) rmc_haptic(UIImpactFeedbackStyleHeavy);
	});

	/* 1. Full-screen Official Startup Video Overlay (tap anywhere to skip) */
	UIView *overlay = [[UIView alloc] initWithFrame:b];
	overlay.backgroundColor = [UIColor blackColor];
	overlay.clipsToBounds = YES;
	UITapGestureRecognizer *skipTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(_skipCeremonyTap)];
	[overlay addGestureRecognizer:skipTap];
	[self.view addSubview:overlay];
	_ceremonyOverlay = overlay;

	NSString *mp4Path = [[NSBundle mainBundle] pathForResource:@"gs_start_anim" ofType:@"mp4"];
	if (mp4Path == nil) {
		[self _runNativeShutterFallbackOnOverlay:overlay bounds:b myGen:myGen];
		return;
	}

	AVPlayerItem *item = [AVPlayerItem playerItemWithURL:[NSURL fileURLWithPath:mp4Path]];
	AVPlayer *player = [AVPlayer playerWithPlayerItem:item];
	player.muted = YES;
	player.actionAtItemEnd = AVPlayerActionAtItemEndPause;
	AVPlayerLayer *playerLayer = [AVPlayerLayer playerLayerWithPlayer:player];
	playerLayer.frame = overlay.bounds;
	playerLayer.videoGravity = AVLayerVideoGravityResizeAspectFill;
	[overlay.layer addSublayer:playerLayer];
	_introPlayer = player;
	_introLayer = playerLayer;
	[player play];

	/* 350ms Readiness Watchdog -> automatic native shutter fallback if decode fails */
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(350 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
		if (self->_ceremonyGen != myGen || self->_introPlayer == nil) return;
		BOOL ok = (self->_introPlayer.currentItem.status == AVPlayerItemStatusReadyToPlay &&
		           self->_introPlayer.rate > 0.0f);
		if (!ok) {
			[self->_introPlayer pause];
			self->_introPlayer = nil;
			[self->_introLayer removeFromSuperlayer];
			self->_introLayer = nil;
			[self _runNativeShutterFallbackOnOverlay:overlay bounds:overlay.bounds myGen:myGen];
		}
	});

	/* Smooth crossfade into Lobby HUD at t=2.25s, complete teardown at t=2.75s */
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2250 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
		if (self->_ceremonyGen != myGen || self->_ceremonyOverlay == nil) return;
		[self _revealHudAnimatedWithSheen:YES];
		[UIView animateWithDuration:0.42 delay:0.0 options:UIViewAnimationOptionCurveEaseOut animations:^{
			self->_ceremonyOverlay.alpha = 0.0;
		} completion:nil];
	});

	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2750 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
		if (self->_ceremonyGen != myGen) return;
		[self _teardownCeremonyOverlay];
	});
}

- (void)viewDidLoad
{
	[super viewDidLoad];
	self.view.backgroundColor = gs5_obsidian();
	self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;

	_backdrop = [[RMCMechaBackdropView alloc] initWithFrame:self.view.bounds];
	_backdrop.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
	[self.view addSubview:_backdrop];

	/* ---- 1. Transparent Minimal Top Bar ---- */
	_topBar = [[UIView alloc] init];
	_topBar.backgroundColor = [UIColor clearColor];
	[self.view addSubview:_topBar];

	_wordmarkLbl = [[UILabel alloc] init];
	NSMutableAttributedString *wm = [[NSMutableAttributedString alloc] initWithString:@"REDMAGIC" attributes:@{
		NSFontAttributeName: [UIFont systemFontOfSize:14.5 weight:UIFontWeightBold],
		NSForegroundColorAttributeName: gs5_text_hi(),
		NSKernAttributeName: @(3.2),
	}];
	_wordmarkLbl.attributedText = wm;
	[_topBar addSubview:_wordmarkLbl];

	_clockLbl = [[UILabel alloc] init];
	_clockLbl.text = @"--:--";
	_clockLbl.font = [UIFont monospacedDigitSystemFontOfSize:12.0 weight:UIFontWeightMedium];
	_clockLbl.textColor = [UIColor colorWithRed:0.761 green:0.784 blue:0.831 alpha:1.0];
	[_topBar addSubview:_clockLbl];

	_battOuter = [[UIView alloc] init];
	_battOuter.layer.borderWidth = 1.0;
	_battOuter.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.42].CGColor;
	_battOuter.layer.cornerRadius = 2.0;
	[_topBar addSubview:_battOuter];
	_battFill = [[UIView alloc] init];
	_battFill.backgroundColor = [UIColor colorWithRed:0.84 green:0.87 blue:0.92 alpha:0.88];
	_battFill.layer.cornerRadius = 1.0;
	[_battOuter addSubview:_battFill];

	_battLbl = [[UILabel alloc] init];
	_battLbl.text = @"--%";
	_battLbl.font = [UIFont monospacedDigitSystemFontOfSize:11.0 weight:UIFontWeightMedium];
	_battLbl.textColor = gs5_text_mid();
	[_topBar addSubview:_battLbl];

	_telemLbl = [[UILabel alloc] init];
	_telemLbl.text = @"--°C · 0 RPM";
	_telemLbl.font = [UIFont monospacedDigitSystemFontOfSize:11.0 weight:UIFontWeightRegular];
	_telemLbl.textColor = gs5_text_dim();
	[_topBar addSubview:_telemLbl];

	_exitBtn = [[GS5GlassButton alloc] init];
	[_exitBtn setCutTL:16.0 tr:16.0 br:16.0 bl:16.0];
	[_exitBtn setTitle:nil fontSize:12.0 icon:rmc_symbol(@"power", @"xmark", 14.0, UIImageSymbolWeightMedium)];
	[_exitBtn addTarget:self action:@selector(_exitTap) forControlEvents:UIControlEventTouchUpInside];
	[_topBar addSubview:_exitBtn];

	/* ---- 2. Tab 0: Game Lobby Layer ---- */
	_lobbyLayer = [[UIView alloc] init];
	_lobbyLayer.backgroundColor = [UIColor clearColor];
	[self.view addSubview:_lobbyLayer];

	_gameListScroll = [[UIScrollView alloc] init];
	_gameListScroll.showsVerticalScrollIndicator = NO;
	[_lobbyLayer addSubview:_gameListScroll];
	_gameListContent = [[UIView alloc] init];
	[_gameListScroll addSubview:_gameListContent];

	_addGameBtn = [UIButton buttonWithType:UIButtonTypeCustom];
	_addGameBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
	_addGameBtn.layer.cornerRadius = 10.0;
	_addGameBtn.layer.cornerCurve = kCACornerCurveContinuous;
	_addGameBtn.layer.borderWidth = 0.6;
	_addGameBtn.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
	[_addGameBtn setImage:rmc_symbol(@"plus", @"plus", 20.0, UIImageSymbolWeightSemibold) forState:UIControlStateNormal];
	_addGameBtn.tintColor = [UIColor colorWithRed:0.863 green:0.886 blue:0.925 alpha:1.0];
	[_addGameBtn addTarget:self action:@selector(_addGameTap) forControlEvents:UIControlEventTouchUpInside];
	[_lobbyLayer addSubview:_addGameBtn];

	/* Right Floating Hero Zone (ZERO outer card box!) */
	_heroZone = [[UIView alloc] init];
	_heroZone.backgroundColor = [UIColor clearColor];
	[_lobbyLayer addSubview:_heroZone];

	_heroEditIconBtn = [[GS5GlassButton alloc] init];
	[_heroEditIconBtn setCutTL:7.0 tr:3.0 br:7.0 bl:3.0];
	[_heroEditIconBtn setTitle:nil fontSize:12.0 icon:rmc_symbol(@"slider.horizontal.3", @"ellipsis", 14.5, UIImageSymbolWeightMedium)];
	[_heroEditIconBtn addTarget:self action:@selector(_editSelectedGameTap) forControlEvents:UIControlEventTouchUpInside];
	[_heroZone addSubview:_heroEditIconBtn];

	_heroCubeIconBtn = [[GS5GlassButton alloc] init];
	[_heroCubeIconBtn setCutTL:7.0 tr:3.0 br:7.0 bl:3.0];
	[_heroCubeIconBtn setTitle:nil fontSize:12.0 icon:rmc_symbol(@"cube", @"square.grid.2x2", 14.5, UIImageSymbolWeightMedium)];
	[_heroCubeIconBtn addTarget:self action:@selector(_jumpCubeTap) forControlEvents:UIControlEventTouchUpInside];
	[_heroZone addSubview:_heroCubeIconBtn];

	_heroSpecLbl = [[UILabel alloc] init];
	_heroSpecLbl.text = @"均衡 · 120Hz · 智能温控";
	_heroSpecLbl.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightMedium];
	_heroSpecLbl.textColor = [UIColor colorWithRed:0.60 green:0.63 blue:0.69 alpha:1.0];
	_heroSpecLbl.textAlignment = NSTextAlignmentRight;
	[_heroZone addSubview:_heroSpecLbl];

	_heroTitleLbl = [[UILabel alloc] init];
	_heroTitleLbl.text = @"添加游戏";
	_heroTitleLbl.font = [UIFont systemFontOfSize:34.0 weight:UIFontWeightBold];
	_heroTitleLbl.textColor = [UIColor whiteColor];
	_heroTitleLbl.textAlignment = NSTextAlignmentRight;
	_heroTitleLbl.adjustsFontSizeToFitWidth = YES;
	_heroTitleLbl.minimumScaleFactor = 0.62;
	_heroTitleLbl.layer.shadowColor = [UIColor blackColor].CGColor;
	_heroTitleLbl.layer.shadowOpacity = 0.65f;
	_heroTitleLbl.layer.shadowRadius = 8.0;
	_heroTitleLbl.layer.shadowOffset = CGSizeMake(0, 2);
	[_heroZone addSubview:_heroTitleLbl];

	_heroStartBtn = [[GS5GlassButton alloc] init];
	_heroStartBtn.active = YES;
	[_heroStartBtn setCutTL:10.0 tr:4.0 br:10.0 bl:4.0];
	[_heroStartBtn setTitle:@"»  开始游戏  «" fontSize:15.0 icon:nil];
	[_heroStartBtn addTarget:self action:@selector(_launchSelectedGameTap) forControlEvents:UIControlEventTouchUpInside];
	[_heroZone addSubview:_heroStartBtn];

	_heroHexBtn = [[GS5GlassButton alloc] init];
	_heroHexBtn.hexagon = YES;
	_heroHexBtn.active = YES;
	[_heroHexBtn setTitle:nil fontSize:12.0 icon:rmc_symbol(@"chevron.right", @"chevron.right", 14.0, UIImageSymbolWeightBold)];
	[_heroHexBtn addTarget:self action:@selector(_editSelectedGameTap) forControlEvents:UIControlEventTouchUpInside];
	[_heroZone addSubview:_heroHexBtn];

	/* ---- 3. Tab 1: Energy Cube Layer (Smoked Dark-Glass Panels) ---- */
	_cubeLayer = [[UIView alloc] init];
	_cubeLayer.backgroundColor = [UIColor clearColor];
	_cubeLayer.alpha = 0.0;
	_cubeLayer.hidden = YES;
	[self.view addSubview:_cubeLayer];

	[self _buildCubeLayer];

	/* ---- 4. Bottom-Center Trapezoid 2-Tab Dock + Bottom-Right 3 Hex Quick Toggles ---- */
	_trapDock = [[GS5TrapezoidDock alloc] init];
	__weak typeof(self) weakSelf = self;
	_trapDock.onSelectTab = ^(NSInteger tab) {
		__strong typeof(self) ss = weakSelf;
		if (ss) [ss _switchTab:tab];
	};
	[self.view addSubview:_trapDock];

	_hexBypassBtn = [[GS5GlassButton alloc] init];
	_hexBypassBtn.hexagon = YES;
	[_hexBypassBtn setTitle:nil fontSize:12.0 icon:rmc_symbol(@"bolt.shield.fill", @"bolt.fill", 15.0, UIImageSymbolWeightMedium)];
	[_hexBypassBtn addTarget:self action:@selector(_quickBypassTap) forControlEvents:UIControlEventTouchUpInside];
	[self.view addSubview:_hexBypassBtn];

	_hexRgbBtn = [[GS5GlassButton alloc] init];
	_hexRgbBtn.hexagon = YES;
	[_hexRgbBtn setTitle:nil fontSize:12.0 icon:rmc_symbol(@"light.max", @"sparkles", 15.0, UIImageSymbolWeightMedium)];
	[_hexRgbBtn addTarget:self action:@selector(_quickRgbTap) forControlEvents:UIControlEventTouchUpInside];
	[self.view addSubview:_hexRgbBtn];

	_hexFanBtn = [[GS5GlassButton alloc] init];
	_hexFanBtn.hexagon = YES;
	[_hexFanBtn setTitle:nil fontSize:12.0 icon:rmc_symbol(@"fanblades.fill", @"wind", 15.0, UIImageSymbolWeightMedium)];
	[_hexFanBtn addTarget:self action:@selector(_quickFanTap) forControlEvents:UIControlEventTouchUpInside];
	[self.view addSubview:_hexFanBtn];

	/* Toast */
	_toast = [[GS5SmokedPanel alloc] init];
	_toast.cutTL = 8.0; _toast.cutTR = 3.0; _toast.cutBR = 8.0; _toast.cutBL = 3.0;
	_toast.alpha = 0.0;
	_toast.hidden = YES;
	_toast.userInteractionEnabled = NO;
	_toastLbl = [[UILabel alloc] init];
	_toastLbl.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold];
	_toastLbl.textColor = [UIColor whiteColor];
	_toastLbl.textAlignment = NSTextAlignmentCenter;
	[_toast.body addSubview:_toastLbl];
	[self.view addSubview:_toast];

	/* Async icon cache */
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		NSDictionary<NSString *, UIImage *> *cache = rmc_build_icon_cache();
		dispatch_async(dispatch_get_main_queue(), ^{
			__strong typeof(self) ss = weakSelf;
			if (!ss) return;
			ss->_iconCache = cache;
			ss->_listSig = nil;
			[ss _refreshUI];
		});
	});

	[[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(_refreshUI) name:kRMCDataUpdated object:nil];
	notify_register_dispatch(RW_NOTIFY_GS_LOBBY_EXIT, &_exitNotifyToken, dispatch_get_main_queue(), ^(int token) {
		(void)token;
		__strong typeof(self) ss = weakSelf;
		if (ss && !ss->_dismissing) [ss _dismissOnly];
	});

	[[RMCDataStore shared] refreshNow];
	[self _refreshUI];
}

- (NSArray<GS5GlassButton *> *)_makeHwRow:(NSString *)title options:(NSArray<NSString *> *)opts action:(SEL)sel y:(CGFloat *)ioY width:(CGFloat)w
{
	UILabel *lbl = [[UILabel alloc] initWithFrame:CGRectMake(0.0, *ioY, w, 16.0)];
	lbl.text = title;
	lbl.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightMedium];
	lbl.textColor = gs5_text_mid();
	[_cubeHwContent addSubview:lbl];
	[_hwRowLabels addObject:lbl];

	CGFloat gap = 6.0;
	CGFloat bw = (w - gap * (opts.count - 1)) / (CGFloat)opts.count;
	NSMutableArray<GS5GlassButton *> *arr = [NSMutableArray arrayWithCapacity:opts.count];
	for (NSUInteger i = 0; i < opts.count; i++) {
		GS5GlassButton *b = [[GS5GlassButton alloc] initWithFrame:CGRectMake(i * (bw + gap), *ioY + 22.0, bw, 32.0)];
		b.tag = (NSInteger)i;
		[b setCutTL:6.0 tr:2.0 br:6.0 bl:2.0];
		[b setTitle:opts[i] fontSize:11.5 icon:nil];
		[b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
		[_cubeHwContent addSubview:b];
		[arr addObject:b];
	}
	*ioY += 62.0;
	return arr;
}

- (void)_buildCubeLayer
{
	_cubeLeftPanel = [[GS5SmokedPanel alloc] init];
	_cubeLeftPanel.cutTL = 16.0; _cubeLeftPanel.cutTR = 4.0; _cubeLeftPanel.cutBR = 16.0; _cubeLeftPanel.cutBL = 4.0;
	[_cubeLayer addSubview:_cubeLeftPanel];

	_cubeModeImg = [[UIImageView alloc] initWithImage:rmc_load_asset(@"rmc_mode_perf")];
	_cubeModeImg.contentMode = UIViewContentModeScaleAspectFit;
	[_cubeLeftPanel.body addSubview:_cubeModeImg];

	_cubeModeLbl = [[UILabel alloc] init];
	_cubeModeLbl.text = @"均衡模式";
	_cubeModeLbl.font = [UIFont systemFontOfSize:18.5 weight:UIFontWeightBold];
	_cubeModeLbl.textColor = gs5_text_hi();
	[_cubeLeftPanel.body addSubview:_cubeModeLbl];

	_cubeSubLbl = [[UILabel alloc] init];
	_cubeSubLbl.text = @"日常默认 · 平衡响应";
	_cubeSubLbl.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightRegular];
	_cubeSubLbl.textColor = gs5_text_dim();
	[_cubeLeftPanel.body addSubview:_cubeSubLbl];

	_cubeRotorImg = [[UIImageView alloc] initWithImage:rmc_load_asset(@"rmc_turbine_rotor")];
	_cubeRotorImg.contentMode = UIViewContentModeScaleAspectFit;
	[_cubeLeftPanel.body addSubview:_cubeRotorImg];

	_cubeRpmLbl = [[UILabel alloc] init];
	_cubeRpmLbl.text = @"0 RPM";
	_cubeRpmLbl.font = [UIFont monospacedDigitSystemFontOfSize:10.0 weight:UIFontWeightMedium];
	_cubeRpmLbl.textColor = gs5_text_mid();
	_cubeRpmLbl.textAlignment = NSTextAlignmentCenter;
	[_cubeLeftPanel.body addSubview:_cubeRpmLbl];

	_cpuRail = [[GS5EnergyRail alloc] initWithLabel:@"CPU" crimson:NO];
	_gpuRail = [[GS5EnergyRail alloc] initWithLabel:@"GPU" crimson:NO];
	_tempRail = [[GS5EnergyRail alloc] initWithLabel:@"TEMP" crimson:YES];
	[_cubeLeftPanel.body addSubview:_cpuRail];
	[_cubeLeftPanel.body addSubview:_gpuRail];
	[_cubeLeftPanel.body addSubview:_tempRail];

	NSArray<NSString *> *names = @[@"节能", @"均衡", @"觉醒", @"破坏神"];
	NSMutableArray<GS5GlassButton *> *mBtns = [NSMutableArray array];
	for (NSUInteger i = 0; i < names.count; i++) {
		GS5GlassButton *mb = [[GS5GlassButton alloc] init];
		mb.tag = (NSInteger)i;
		[mb setCutTL:7.0 tr:2.0 br:7.0 bl:2.0];
		[mb setTitle:names[i] fontSize:12.0 icon:nil];
		[mb addTarget:self action:@selector(_cubeModeTap:) forControlEvents:UIControlEventTouchUpInside];
		[_cubeLeftPanel.body addSubview:mb];
		[mBtns addObject:mb];
	}
	_cubeModeBtns = mBtns;

	_cubeRightPanel = [[GS5SmokedPanel alloc] init];
	_cubeRightPanel.cutTL = 4.0; _cubeRightPanel.cutTR = 16.0; _cubeRightPanel.cutBR = 4.0; _cubeRightPanel.cutBL = 16.0;
	[_cubeLayer addSubview:_cubeRightPanel];

	_cubeHwScroll = [[UIScrollView alloc] init];
	_cubeHwScroll.showsVerticalScrollIndicator = NO;
	[_cubeRightPanel.body addSubview:_cubeHwScroll];

	_cubeHwContent = [[UIView alloc] init];
	[_cubeHwScroll addSubview:_cubeHwContent];

	CGFloat w = 340.0, y = 0.0;
	_hwFanBtns    = [self _makeHwRow:@"涡轮风扇"     options:@[@"关", @"静音", @"智能", @"满速"]       action:@selector(_hwFanTap:)    y:&y width:w];
	_hwHzBtns     = [self _makeHwRow:@"屏幕刷新率"   options:@[@"60Hz", @"90Hz", @"120Hz"]             action:@selector(_hwHzTap:)     y:&y width:w];
	_hwBypassBtns   = [self _makeHwRow:@"充电分离"     options:@[@"关", @"手动", @"游戏自动"]            action:@selector(_hwBypassTap:)   y:&y width:w];
	_hwGamePaceBtns = [self _makeHwRow:@"稳帧温控"     options:@[@"关", @"开启"]                       action:@selector(_hwGamePaceTap:) y:&y width:w];
	_hwLowlatBtns = [self _makeHwRow:@"低延迟音频"   options:@[@"关", @"自动", @"常开"]                action:@selector(_hwLowlatTap:) y:&y width:w];
	_hwHbmBtns    = [self _makeHwRow:@"户外高亮"     options:@[@"关", @"开", @"自动"]                  action:@selector(_hwHbmTap:)    y:&y width:w];
	_hwLimitBtns  = [self _makeHwRow:@"充电上限"     options:@[@"不限", @"80%", @"90%"]                action:@selector(_hwLimitTap:)  y:&y width:w];
	_hwSwitchBtns = [self _makeHwRow:@"侧边物理红键" options:@[@"竞技空间", @"静音模式"]               action:@selector(_hwSwitchTap:) y:&y width:w];
	_hwRgbBtns    = [self _makeHwRow:@"机身光效"     options:@[@"关", @"红魔红", @"青", @"幻彩", @"流光"] action:@selector(_hwRgbTap:)  y:&y width:w];
	_hwTriggerBtns = [self _makeHwRow:@"520Hz 双肩键" options:@[@"休眠", @"开启", @"键位映射", @"校准"]   action:@selector(_hwTriggerTap:) y:&y width:w];
	_cubeHwContent.frame = CGRectMake(0.0, 0.0, w, y);
	_cubeHwScroll.contentSize = CGSizeMake(w, y);
}

- (void)_relayoutHwRowsForWidth:(CGFloat)w
{
	NSArray<NSArray<GS5GlassButton *> *> *groups = @[_hwFanBtns, _hwHzBtns, _hwBypassBtns, _hwGamePaceBtns, _hwLowlatBtns, _hwHbmBtns, _hwLimitBtns, _hwSwitchBtns, _hwRgbBtns, _hwTriggerBtns];
	CGFloat stride = 62.0;
	CGFloat gap = 6.0;
	for (NSUInteger g = 0; g < groups.count; g++) {
		CGFloat rowY = (CGFloat)g * stride;
		if (g < _hwRowLabels.count) {
			_hwRowLabels[g].frame = CGRectMake(0.0, rowY, w, 16.0);
		}
		NSArray<GS5GlassButton *> *grp = groups[g];
		CGFloat bw = (w - gap * (grp.count - 1)) / (CGFloat)grp.count;
		for (NSUInteger i = 0; i < grp.count; i++) {
			grp[i].frame = CGRectMake(i * (bw + gap), rowY + 22.0, bw, 32.0);
		}
	}
	CGFloat totalH = (CGFloat)groups.count * stride + 6.0;
	_cubeHwContent.frame = CGRectMake(0.0, 0.0, w, totalH);
	_cubeHwScroll.contentSize = CGSizeMake(w, totalH);
}

- (void)_switchTab:(NSInteger)tab
{
	_activeTab = tab;
	_trapDock.selectedTab = tab;
	UIView *show = (tab == 0) ? _lobbyLayer : _cubeLayer;
	UIView *hide = (tab == 0) ? _cubeLayer : _lobbyLayer;
	show.hidden = NO;
	[UIView animateWithDuration:0.20 animations:^{
		show.alpha = 1.0;
		hide.alpha = 0.0;
	} completion:^(BOOL finished) {
		(void)finished;
		hide.hidden = YES;
	}];
}

- (void)_showToast:(NSString *)msg
{
	_toastGen++;
	NSInteger myGen = _toastGen;
	_toastLbl.text = msg;
	_toast.hidden = NO;
	[UIView animateWithDuration:0.16 animations:^{
		self->_toast.alpha = 1.0;
	}];
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
		if (self->_toastGen != myGen) return;
		[UIView animateWithDuration:0.22 animations:^{
			self->_toast.alpha = 0.0;
		} completion:^(BOOL finished) {
			(void)finished;
			if (self->_toastGen == myGen) self->_toast.hidden = YES;
		}];
	});
}

- (void)viewDidLayoutSubviews
{
	[super viewDidLayoutSubviews];
	CGRect b = self.view.bounds;
	UIEdgeInsets sa = self.view.safeAreaInsets;
	CGFloat w = b.size.width, h = b.size.height;
	if (w < 10.0 || h < 10.0) return;

	CGFloat padX = MAX(22.0, MAX(sa.left, sa.right) + 6.0);
	CGFloat topY = MAX(6.0, sa.top + 4.0);
	CGFloat availW = w - padX * 2.0;

	/* 1. Transparent minimal top bar */
	CGFloat barH = 38.0;
	_topBar.frame = CGRectMake(padX, topY, availW, barH);
	_wordmarkLbl.frame = CGRectMake(0.0, 0.0, 128.0, barH);
	_clockLbl.frame = CGRectMake(132.0, 0.0, 44.0, barH);
	_battOuter.frame = CGRectMake(180.0, (barH - 10.0) * 0.5, 22.0, 10.0);
	_battLbl.frame = CGRectMake(208.0, 0.0, 38.0, barH);
	_telemLbl.frame = CGRectMake(252.0, 0.0, MAX(80.0, availW - 300.0), barH);
	_exitBtn.frame = CGRectMake(availW - 32.0, (barH - 32.0) * 0.5, 32.0, 32.0);

	CGFloat stageTop = topY + barH + 8.0;
	CGFloat dockH = 40.0;
	CGFloat dockW = MIN(320.0, availW * 0.44);
	_trapDock.frame = CGRectMake((w - dockW) * 0.5, h - dockH, dockW, dockH);

	CGFloat hexSz = 36.0, hexGap = 10.0;
	CGFloat hxBase = w - padX - (hexSz * 3.0 + hexGap * 2.0);
	CGFloat hy = h - MAX(6.0, sa.bottom) - hexSz;
	_hexBypassBtn.frame = CGRectMake(hxBase, hy, hexSz, hexSz);
	_hexRgbBtn.frame    = CGRectMake(hxBase + hexSz + hexGap, hy, hexSz, hexSz);
	_hexFanBtn.frame    = CGRectMake(hxBase + (hexSz + hexGap) * 2.0, hy, hexSz, hexSz);

	_toast.frame = CGRectMake(w - padX - 180.0, hy - 40.0, 180.0, 30.0);
	_toastLbl.frame = _toast.bounds;

	/* 2. Tab 0: Game Lobby */
	_lobbyLayer.frame = b;
	CGFloat listW = MIN(200.0, availW * 0.27);
	CGFloat listBottom = h - MAX(8.0, sa.bottom) - 54.0;
	_addGameBtn.frame = CGRectMake(padX, listBottom, 46.0, 46.0);
	_gameListScroll.frame = CGRectMake(padX, stageTop + 4.0, listW, MAX(60.0, listBottom - stageTop - 14.0));

	CGFloat heroW = MIN(290.0, availW * 0.36);
	CGFloat heroH = MAX(180.0, hy - stageTop - 16.0);
	_heroZone.frame = CGRectMake(w - padX - heroW, stageTop, heroW, heroH);
	_heroCubeIconBtn.frame = CGRectMake(heroW - 34.0, 6.0, 34.0, 34.0);
	_heroEditIconBtn.frame = CGRectMake(heroW - 76.0, 6.0, 34.0, 34.0);

	CGFloat launchY = heroH - 64.0;
	_heroHexBtn.frame   = CGRectMake(heroW - 44.0, launchY + 1.0, 44.0, 44.0);
	_heroStartBtn.frame = CGRectMake(heroW - 44.0 - 10.0 - 178.0, launchY, 178.0, 46.0);
	_heroTitleLbl.frame = CGRectMake(0.0, launchY - 52.0, heroW, 42.0);
	_heroSpecLbl.frame  = CGRectMake(0.0, launchY - 72.0, heroW, 18.0);

	/* 3. Tab 1: Energy Cube */
	_cubeLayer.frame = b;
	CGFloat cubeH = MAX(180.0, (h - dockH - 12.0) - stageTop - 6.0);
	CGFloat gap = 14.0;
	CGFloat leftW = floor((availW - gap) * 0.45);
	CGFloat rightW = availW - gap - leftW;
	_cubeLeftPanel.frame = CGRectMake(padX, stageTop + 4.0, leftW, cubeH);
	_cubeRightPanel.frame = CGRectMake(padX + leftW + gap, stageTop + 4.0, rightW, cubeH);

	CGFloat cp = 16.0;
	CGFloat imgSz = MIN(56.0, MAX(44.0, cubeH * 0.24));
	_cubeModeImg.frame = CGRectMake(cp, 14.0, imgSz, imgSz);
	CGFloat rotSz = 38.0;
	CGFloat rpmBoxW = 84.0;
	_cubeRpmLbl.frame = CGRectMake(leftW - cp - rpmBoxW, 14.0 + rotSz + 2.0, rpmBoxW, 14.0);
	_cubeRotorImg.frame = CGRectMake(_cubeRpmLbl.center.x - rotSz * 0.5, 14.0, rotSz, rotSz);
	_cubeModeLbl.frame = CGRectMake(cp + imgSz + 10.0, 20.0, MAX(60.0, leftW - cp * 2.0 - imgSz - rpmBoxW - 6.0), 22.0);
	_cubeSubLbl.frame = CGRectMake(cp + imgSz + 10.0, 44.0, MAX(60.0, leftW - cp * 2.0 - imgSz - rpmBoxW - 6.0), 14.0);

	CGFloat mBtnH = 36.0;
	CGFloat mBtnY = cubeH - 14.0 - mBtnH;
	CGFloat mGap = 6.0;
	CGFloat mW = (leftW - cp * 2.0 - mGap * 3.0) / 4.0;
	for (NSUInteger i = 0; i < _cubeModeBtns.count; i++) {
		_cubeModeBtns[i].frame = CGRectMake(cp + i * (mW + mGap), mBtnY, mW, mBtnH);
	}

	CGFloat rTop = 14.0 + imgSz + 14.0;
	CGFloat rArea = MAX(60.0, mBtnY - rTop - 12.0);
	CGFloat rh = rArea / 3.0;
	_cpuRail.frame  = CGRectMake(cp, rTop, leftW - cp * 2.0, rh);
	_gpuRail.frame  = CGRectMake(cp, rTop + rh, leftW - cp * 2.0, rh);
	_tempRail.frame = CGRectMake(cp, rTop + rh * 2.0, leftW - cp * 2.0, rh);

	_cubeHwScroll.frame = CGRectMake(cp, 14.0, rightW - cp * 2.0, MAX(80.0, cubeH - 28.0));
	[self _relayoutHwRowsForWidth:(rightW - cp * 2.0)];

	/* Sync list width */
	[self _rebuildGameListWithWidth:listW];
}

- (void)_rebuildGameListWithWidth:(CGFloat)listW
{
	rw_gs_cfg_t gs = [RMCDataStore shared].gsCfg;
	for (UIView *old in _gameRows) [old removeFromSuperview];
	[_gameRows removeAllObjects];

	size_t n = (gs.count <= RW_GS_MAX_GAMES) ? gs.count : RW_GS_MAX_GAMES;
	if (_selectedGameIdx >= (NSInteger)n) _selectedGameIdx = 0;

	CGFloat rowH = 62.0;
	CGFloat rowGap = 6.0;
	CGFloat y = 0.0;
	for (size_t i = 0; i < n; i++) {
		const rw_gs_game_t *g = &gs.games[i];
		BOOL sel = ((NSInteger)i == _selectedGameIdx);

		UIControl *row = [[UIControl alloc] initWithFrame:CGRectMake(0.0, y, listW, rowH)];
		row.tag = (NSInteger)i;
		row.layer.cornerRadius = 12.0;
		row.layer.cornerCurve = kCACornerCurveContinuous;
		row.clipsToBounds = YES;
		[row addTarget:self action:@selector(_selectGameRow:) forControlEvents:UIControlEventTouchUpInside];

		if (sel) {
			CAGradientLayer *wash = [CAGradientLayer layer];
			wash.frame = row.bounds;
			wash.startPoint = CGPointMake(0.0, 0.5);
			wash.endPoint = CGPointMake(1.0, 0.5);
			wash.colors = @[
				(__bridge id)[UIColor colorWithRed:0.898 green:0.114 blue:0.169 alpha:0.28].CGColor,
				(__bridge id)[UIColor colorWithRed:0.10 green:0.04 blue:0.05 alpha:0.18].CGColor,
			];
			[row.layer addSublayer:wash];
			row.layer.borderWidth = 0.8;
			row.layer.borderColor = [UIColor colorWithRed:0.949 green:0.290 blue:0.345 alpha:0.42].CGColor;

			UIView *bar = [[UIView alloc] initWithFrame:CGRectMake(0.0, 12.0, 2.5, rowH - 24.0)];
			bar.backgroundColor = gs5_crimson_text();
			bar.userInteractionEnabled = NO;
			[row addSubview:bar];
		} else {
			row.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.04];
			row.layer.borderWidth = 0.5;
			row.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.07].CGColor;
		}

		NSString *bid = [NSString stringWithUTF8String:g->bundle_id];
		NSString *dn = [NSString stringWithUTF8String:g->display_name];
		if (dn.length == 0) dn = bid;
		UIImage *icon = _iconCache[bid];
		if (icon == nil) icon = rmc_try_runtime_app_icon(bid);
		if (icon == nil) icon = rmc_make_monogram_icon(dn, [UIColor colorWithWhite:0.15 alpha:1.0]);

		UIImageView *iv = [[UIImageView alloc] initWithImage:icon];
		iv.frame = CGRectMake(8.0, 8.0, 46.0, 46.0);
		iv.contentMode = UIViewContentModeScaleAspectFill;
		iv.layer.cornerRadius = 11.0;
		iv.layer.cornerCurve = kCACornerCurveContinuous;
		iv.clipsToBounds = YES;
		iv.layer.borderWidth = 0.6;
		iv.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:(sel ? 0.28 : 0.14)].CGColor;
		iv.userInteractionEnabled = NO;
		[row addSubview:iv];

		UILabel *lbl = [[UILabel alloc] initWithFrame:CGRectMake(64.0, 0.0, MAX(40.0, listW - 72.0), rowH)];
		lbl.text = dn;
		lbl.font = [UIFont systemFontOfSize:14.0 weight:(sel ? UIFontWeightSemibold : UIFontWeightMedium)];
		lbl.textColor = sel ? [UIColor whiteColor] : [UIColor colorWithRed:0.620 green:0.651 blue:0.710 alpha:1.0];
		lbl.lineBreakMode = NSLineBreakByTruncatingTail;
		lbl.userInteractionEnabled = NO;
		[row addSubview:lbl];

		[_gameListContent addSubview:row];
		[_gameRows addObject:row];
		y += rowH + rowGap;
	}
	_gameListContent.frame = CGRectMake(0.0, 0.0, listW, MAX(0.0, y - rowGap));
	_gameListScroll.contentSize = CGSizeMake(listW, MAX(0.0, y - rowGap));
}

- (void)_refreshUI
{
	rw_control_cfg_t cfg = [RMCDataStore shared].cfg;
	rw_control_telem_t t = [RMCDataStore shared].telem;
	rw_gs_cfg_t gs = [RMCDataStore shared].gsCfg;
	rw_gs_active_t act = [RMCDataStore shared].gsActive;
	rw_gs_dock_telem_t d = [RMCDataStore shared].dockTelem;

	rw_perf_mode_t pm = (rw_perf_mode_t)rw_ctrl_clamp_int(cfg.perf_mode, 0, 3);
	int cpuKhz = MAX(t.prime_cur_khz, t.perf_cur_khz);
	CGFloat cpuGhz = (cpuKhz > 0) ? (cpuKhz / 1000000.0) : 0.0;
	CGFloat cpuMaxGhz = (t.prime_max_khz > 0) ? (t.prime_max_khz / 1000000.0) : 4.32;
	int gpuMhz = t.gpu_cur_mhz;
	int gpuMaxMhz = (t.gpu_max_mhz > 0) ? t.gpu_max_mhz : 1100;
	int socDc = (t.soc_dc > -2000) ? t.soc_dc : d.therm_soc_dc;
	int hz = (d.panel_hz > 0) ? d.panel_hz : 120;

	static NSDateFormatter *sFmt = nil;
	if (!sFmt) { sFmt = [[NSDateFormatter alloc] init]; sFmt.dateFormat = @"HH:mm"; }
	_clockLbl.text = [sFmt stringFromDate:[NSDate date]];

	int pct = (t.fan_batt_soc >= 0) ? t.fan_batt_soc : 0;
	_battFill.frame = CGRectMake(2.0, 2.0, MAX(1.0, 18.0 * (pct / 100.0)), 6.0);
	_battLbl.text = (t.fan_batt_soc >= 0) ? [NSString stringWithFormat:@"%d%%", pct] : @"--%";

	NSString *tempStr = (socDc > -2000) ? [NSString stringWithFormat:@"%d°C", (socDc + 5) / 10] : @"--°C";
	_telemLbl.text = [NSString stringWithFormat:@"%@  ·  %u RPM%@", tempStr, t.fan_rpm, d.bypass_active ? @"  ·  充电分离" : @""];
	_telemLbl.textColor = (socDc >= 750) ? gs5_crimson_text() : gs5_text_dim();

	/* Selected Hero Game */
	size_t n = (gs.count <= RW_GS_MAX_GAMES) ? gs.count : RW_GS_MAX_GAMES;
	if (n == 0) {
		_heroTitleLbl.text = @"添加游戏";
		_heroSpecLbl.text = @"点击左下角 + 接入游戏";
		[_heroStartBtn setTitle:@"»  添加游戏  «" fontSize:15.0 icon:nil];
		_heroEditIconBtn.hidden = YES;
		_heroHexBtn.hidden = YES;
	} else {
		if (_selectedGameIdx >= (NSInteger)n) _selectedGameIdx = 0;
		const rw_gs_game_t *g = &gs.games[(size_t)_selectedGameIdx];
		BOOL isAct = (act.active && strcmp(act.bundle_id, g->bundle_id) == 0);
		NSString *dn = [NSString stringWithUTF8String:g->display_name];
		if (dn.length == 0) dn = @"游戏";
		NSString *mStr = (g->perf_mode < 0) ? @"跟随日常" : rmc_scene_title((rw_perf_mode_t)g->perf_mode);
		NSString *fStr = (g->fan_policy < 0) ? @"风扇跟随" : (g->fan_policy == RW_FAN_POLICY_MANUAL ? [NSString stringWithFormat:@"风扇%d%%", g->fan_duty] : rmc_fan_policy_title((rw_fan_policy_t)g->fan_policy));
		_heroTitleLbl.text = dn;
		_heroSpecLbl.text = [NSString stringWithFormat:@"%@%@  ·  %dHz  ·  %@  ·  %@", isAct ? @"运行中 · " : @"", mStr, hz, fStr, rmc_gs_fs_short_title(g->fs_mode)];
		[_heroStartBtn setTitle:(isAct ? @"»  继续游戏  «" : @"»  开始游戏  «") fontSize:15.0 icon:nil];
		_heroEditIconBtn.hidden = NO;
		_heroHexBtn.hidden = NO;
	}

	/* Rebuild list only when changed */
	char buf[4096];
	(void)rw_gs_cfg_format(&gs, buf, sizeof(buf));
	NSString *sig = [NSString stringWithFormat:@"%s|%ld|%lu", buf, (long)_selectedGameIdx, (unsigned long)_iconCache.count];
	if (![sig isEqualToString:_listSig] && _gameListScroll.bounds.size.width > 20.0) {
		_listSig = sig;
		[self _rebuildGameListWithWidth:_gameListScroll.bounds.size.width];
	}

	/* Energy Cube Tab */
	_cubeModeImg.image = rmc_load_asset(rmc_scene_asset(pm));
	_cubeModeLbl.text = [NSString stringWithFormat:@"%@模式", rmc_scene_title(pm)];
	_cubeSubLbl.text = rmc_scene_spec(pm);
	_cubeRpmLbl.text = (t.fan_rpm > 0) ? [NSString stringWithFormat:@"%u RPM", t.fan_rpm] : @"待机";
	[_cpuRail setProgress:(cpuMaxGhz > 0.1 ? cpuGhz / cpuMaxGhz : 0.0) readout:(cpuKhz > 0 ? [NSString stringWithFormat:@"%.2f GHz", cpuGhz] : @"--") alert:NO];
	[_gpuRail setProgress:(gpuMaxMhz > 0 ? (CGFloat)gpuMhz / (CGFloat)gpuMaxMhz : 0.0) readout:(gpuMhz > 0 ? [NSString stringWithFormat:@"%d MHz", gpuMhz] : @"--") alert:NO];
	[_tempRail setProgress:(socDc > 200 ? (CGFloat)(socDc - 250) / 600.0 : 0.0) readout:tempStr alert:(socDc >= 720)];

	for (NSUInteger i = 0; i < _cubeModeBtns.count; i++) _cubeModeBtns[i].active = ((NSInteger)i == (NSInteger)pm);

	NSInteger fanIdx = (cfg.fan_policy == RW_FAN_POLICY_MANUAL && cfg.fan_manual_duty >= 90) ? 3 : rw_ctrl_clamp_int(cfg.fan_policy, 0, 2);
	NSInteger hzIdx = (d.panel_hz <= 60) ? 0 : (d.panel_hz <= 90 ? 1 : 2);
	NSInteger limIdx = (d.limit_soc == 80) ? 1 : (d.limit_soc == 90 ? 2 : 0);
	NSInteger swIdx = (gs.slider_mode == RW_SLIDER_MODE_GAMESPACE) ? 0 : 1;
	NSInteger rgbIdx = 0;
	if (cfg.rgb_mode == 1 && (cfg.rgb_color & 0x00FFFFu) > 0x008000u) rgbIdx = 2;
	else if (cfg.rgb_mode == 1) rgbIdx = 1;
	else if (cfg.rgb_mode == 3) rgbIdx = 3;
	else if (cfg.rgb_mode >= 4) rgbIdx = 4;

	for (NSUInteger i = 0; i < _hwFanBtns.count; i++)    _hwFanBtns[i].active    = ((NSInteger)i == fanIdx);
	for (NSUInteger i = 0; i < _hwHzBtns.count; i++)     _hwHzBtns[i].active     = ((NSInteger)i == hzIdx);
	for (NSUInteger i = 0; i < _hwBypassBtns.count; i++)   _hwBypassBtns[i].active   = ((NSInteger)i == rw_ctrl_clamp_int(d.bypass_mode, 0, 2));
	for (NSUInteger i = 0; i < _hwGamePaceBtns.count; i++) _hwGamePaceBtns[i].active = ((NSInteger)i == (d.game_pace_en ? 1 : 0));
	for (NSUInteger i = 0; i < _hwLowlatBtns.count; i++) _hwLowlatBtns[i].active = ((NSInteger)i == rw_ctrl_clamp_int(d.lowlat_mode, 0, 2));
	for (NSUInteger i = 0; i < _hwHbmBtns.count; i++)    _hwHbmBtns[i].active    = ((NSInteger)i == rw_ctrl_clamp_int(d.panel_hbm, 0, 2));
	for (NSUInteger i = 0; i < _hwLimitBtns.count; i++)  _hwLimitBtns[i].active  = ((NSInteger)i == limIdx);
	for (NSUInteger i = 0; i < _hwSwitchBtns.count; i++) _hwSwitchBtns[i].active = ((NSInteger)i == swIdx);
	for (NSUInteger i = 0; i < _hwRgbBtns.count; i++)    _hwRgbBtns[i].active    = ((NSInteger)i == rgbIdx);
	for (NSUInteger i = 0; i < _hwTriggerBtns.count; i++) _hwTriggerBtns[i].active = ((i == 0 && !d.trig_en) || (i == 1 && d.trig_en));

	/* Bottom-right 3 Hex Quick Toggles */
	_hexBypassBtn.active = (d.bypass_active != 0 || d.bypass_mode > 0);
	_hexRgbBtn.active    = (cfg.rgb_mode > 0);
	_hexFanBtn.active    = (cfg.fan_policy != RW_FAN_POLICY_OFF);
}

/* ---- Actions ---- */

- (void)_selectGameRow:(UIControl *)sender
{
	rmc_haptic(UIImpactFeedbackStyleLight);
	[self _playUiSfxNamed:@"gs_switch" volume:0.55f];
	_selectedGameIdx = sender.tag;
	_listSig = nil;
	[self _refreshUI];
}

- (void)_jumpCubeTap
{
	rmc_haptic(UIImpactFeedbackStyleLight);
	[self _playUiSfxNamed:@"gs_click" volume:0.50f];
	[self _switchTab:1];
}

- (void)_launchSelectedGameTap
{
	rw_gs_cfg_t gs = [RMCDataStore shared].gsCfg;
	if (gs.count == 0) { [self _addGameTap]; return; }
	if (_selectedGameIdx < 0 || (size_t)_selectedGameIdx >= gs.count) _selectedGameIdx = 0;
	rmc_haptic(UIImpactFeedbackStyleHeavy);
	[self _playUiSfxNamed:@"gs_click" volume:0.65f];
	NSString *bid = [NSString stringWithUTF8String:gs.games[(size_t)_selectedGameIdx].bundle_id];
	[[RMCDataStore shared] launchGameWithBundleID:bid];
}

- (void)_editSelectedGameTap
{
	rw_gs_cfg_t gs = [RMCDataStore shared].gsCfg;
	if (gs.count == 0) return;
	if (_selectedGameIdx < 0 || (size_t)_selectedGameIdx >= gs.count) _selectedGameIdx = 0;
	rmc_haptic(UIImpactFeedbackStyleLight);
	[self _playUiSfxNamed:@"gs_click" volume:0.50f];
	rw_gs_game_t g = gs.games[(size_t)_selectedGameIdx];
	NSString *bid = [NSString stringWithUTF8String:g.bundle_id];
	RMCGameEditViewController *ed = [[RMCGameEditViewController alloc] initWithGame:g isExisting:YES];
	ed.landscapeMode = YES;
	ed.appIcon = _iconCache[bid];
	__weak typeof(self) weakSelf = self;
	ed.onSaved = ^{
		__strong typeof(self) ss = weakSelf;
		if (ss) { ss->_listSig = nil; [ss _refreshUI]; }
	};
	[self presentViewController:ed animated:YES completion:nil];
}

- (void)_addGameTap
{
	rmc_haptic(UIImpactFeedbackStyleLight);
	[self _playUiSfxNamed:@"gs_click" volume:0.50f];
	RMCAppPickerViewController *picker = [[RMCAppPickerViewController alloc] init];
	picker.landscapeMode = YES;
	__weak typeof(self) weakSelf = self;
	picker.onChanged = ^{
		__strong typeof(self) ss = weakSelf;
		if (ss) { ss->_listSig = nil; [ss _refreshUI]; }
	};
	picker.onEditGame = ^(rw_gs_game_t g) {
		__strong typeof(self) ss = weakSelf;
		if (!ss) return;
		NSString *bid = [NSString stringWithUTF8String:g.bundle_id];
		RMCGameEditViewController *ed = [[RMCGameEditViewController alloc] initWithGame:g isExisting:YES];
		ed.landscapeMode = YES;
		ed.appIcon = ss->_iconCache[bid];
		ed.onSaved = ^{
			__strong typeof(self) ss2 = weakSelf;
			if (ss2) { ss2->_listSig = nil; [ss2 _refreshUI]; }
		};
		[ss presentViewController:ed animated:YES completion:nil];
	};
	[self presentViewController:picker animated:YES completion:nil];
}

- (void)_cubeModeTap:(GS5GlassButton *)sender
{
	rmc_haptic(UIImpactFeedbackStyleMedium);
	[self _playUiSfxNamed:@"gs_click" volume:0.55f];
	rw_perf_mode_t m = (rw_perf_mode_t)rw_ctrl_clamp_int((int)sender.tag, 0, 3);
	rw_control_cfg_t opt = [RMCDataStore shared].cfg;
	rw_control_apply_scene_preset(&opt, m);
	[[RMCDataStore shared] runArgs:@[@"scene", [NSString stringWithUTF8String:rw_control_scene_cli_name(m)]] optimisticCfg:opt];
}

- (void)_hwFanTap:(GS5GlassButton *)sender
{
	rmc_haptic(UIImpactFeedbackStyleLight);
	NSInteger idx = sender.tag;
	rw_control_cfg_t opt = [RMCDataStore shared].cfg;
	NSArray<NSString *> *args = nil;
	if (idx == 0)      { opt.fan_policy = RW_FAN_POLICY_OFF;    args = @[@"fan", @"off"]; }
	else if (idx == 1) { opt.fan_policy = RW_FAN_POLICY_QUIET;  args = @[@"fan", @"quiet"]; }
	else if (idx == 2) { opt.fan_policy = RW_FAN_POLICY_AUTO;   args = @[@"fan", @"auto"]; }
	else               { opt.fan_policy = RW_FAN_POLICY_MANUAL; opt.fan_manual_duty = 100; args = @[@"fan", @"manual", @"100"]; }
	[[RMCDataStore shared] runArgs:args optimisticCfg:opt];
}

- (void)_hwHzTap:(GS5GlassButton *)sender
{
	rmc_haptic(UIImpactFeedbackStyleLight);
	static const int kHz[3] = {60, 90, 120};
	int hz = kHz[rw_ctrl_clamp_int((int)sender.tag, 0, 2)];
	rw_gs_dock_telem_t d = [RMCDataStore shared].dockTelem;
	d.panel_hz = hz;
	[[RMCDataStore shared] runDockArgs:@[@"hz", [NSString stringWithFormat:@"%d", hz]] optimisticDock:d];
}

- (void)_hwBypassTap:(GS5GlassButton *)sender
{
	rmc_haptic(UIImpactFeedbackStyleLight);
	rw_gs_dock_telem_t d = [RMCDataStore shared].dockTelem;
	d.bypass_mode = (int)sender.tag;
	[[RMCDataStore shared] runDockArgs:@[@"bypass", [NSString stringWithFormat:@"%ld", (long)sender.tag]] optimisticDock:d];
}

- (void)_hwGamePaceTap:(GS5GlassButton *)sender
{
	rmc_haptic(UIImpactFeedbackStyleLight);
	int en = (sender.tag != 0) ? 1 : 0;
	rw_gs_dock_telem_t d = [RMCDataStore shared].dockTelem;
	d.game_pace_en = en;
	[[RMCDataStore shared] runDockArgs:@[@"game-pace", en ? @"1" : @"0"] optimisticDock:d];
	[self _showToast:(en ? @"稳帧温控 · 开启" : @"稳帧温控 · 关闭")];
}

- (void)_hwLowlatTap:(GS5GlassButton *)sender
{
	rmc_haptic(UIImpactFeedbackStyleLight);
	rw_gs_dock_telem_t d = [RMCDataStore shared].dockTelem;
	d.lowlat_mode = (int)sender.tag;
	[[RMCDataStore shared] runDockArgs:@[@"lowlat", [NSString stringWithFormat:@"%ld", (long)sender.tag]] optimisticDock:d];
}

- (void)_hwHbmTap:(GS5GlassButton *)sender
{
	rmc_haptic(UIImpactFeedbackStyleLight);
	rw_gs_dock_telem_t d = [RMCDataStore shared].dockTelem;
	d.panel_hbm = (int)sender.tag;
	[[RMCDataStore shared] runDockArgs:@[@"hbm", [NSString stringWithFormat:@"%ld", (long)sender.tag]] optimisticDock:d];
}

- (void)_hwLimitTap:(GS5GlassButton *)sender
{
	rmc_haptic(UIImpactFeedbackStyleLight);
	static const int kLim[3] = {0, 80, 90};
	int lim = kLim[rw_ctrl_clamp_int((int)sender.tag, 0, 2)];
	rw_gs_dock_telem_t d = [RMCDataStore shared].dockTelem;
	d.limit_soc = lim;
	[[RMCDataStore shared] runDockArgs:@[@"limit-soc", [NSString stringWithFormat:@"%d", lim]] optimisticDock:d];
}

- (void)_hwSwitchTap:(GS5GlassButton *)sender
{
	rmc_haptic(UIImpactFeedbackStyleLight);
	int mode = (sender.tag == 0) ? RW_SLIDER_MODE_GAMESPACE : RW_SLIDER_MODE_MUTE;
	rw_gs_cfg_t opt = [RMCDataStore shared].gsCfg;
	opt.slider_mode = mode;
	[[RMCDataStore shared] runGameSpaceArgs:@[@"slider-mode", [NSString stringWithFormat:@"%d", mode]] optimisticGs:opt];
}

- (void)_hwRgbTap:(GS5GlassButton *)sender
{
	rmc_haptic(UIImpactFeedbackStyleLight);
	NSInteger idx = sender.tag;
	rw_control_cfg_t opt = [RMCDataStore shared].cfg;
	opt.rgb_zones = RW_RGB_ZONE_ALL;
	opt.rgb_imax = RW_RGB_IMAX_DEFAULT;
	if (idx == 0)      { opt.rgb_mode = 0; }
	else if (idx == 1) { opt.rgb_mode = 1; opt.rgb_color = 0xE51D2Bu; opt.rgb_bright = 220; }
	else if (idx == 2) { opt.rgb_mode = 1; opt.rgb_color = 0x00D6FDu; opt.rgb_bright = 220; }
	else if (idx == 3) { opt.rgb_mode = 3; opt.rgb_bright = 220; }
	else               { opt.rgb_mode = 4; opt.rgb_bright = 230; }
	NSString *hex = [NSString stringWithFormat:@"%06X", (unsigned)(opt.rgb_color & 0x00FFFFFFu)];
	[[RMCDataStore shared] runArgs:@[
		@"rgb", [NSString stringWithFormat:@"%d", opt.rgb_mode], hex,
		[NSString stringWithFormat:@"%d", opt.rgb_bright],
		[NSString stringWithFormat:@"%d", opt.rgb_zones],
		[NSString stringWithFormat:@"%d", opt.rgb_imax],
	] optimisticCfg:opt];
}

- (void)_hwTriggerTap:(GS5GlassButton *)sender
{
	rmc_haptic(UIImpactFeedbackStyleLight);
	if (sender.tag == 0 || sender.tag == 1) {
		int en = (sender.tag == 1) ? 1 : 0;
		rw_gs_dock_telem_t d = [RMCDataStore shared].dockTelem;
		d.trig_en = en;
		[[RMCDataStore shared] runRawCtlArgs:@[@"triggers-enable", en ? @"1" : @"0"] completion:^(int rc) {
			(void)rc;
			[[RMCDataStore shared] refreshNow];
		}];
		[self _showToast:(en ? @"双肩键 · 520Hz 激活" : @"双肩键 · 休眠")];
	} else if (sender.tag == 2) {
		RMCTriggerMapperViewController *vc = [[RMCTriggerMapperViewController alloc] init];
		vc.landscapeMode = YES;
		vc.modalPresentationStyle = UIModalPresentationFullScreen;
		__weak typeof(self) weakSelf = self;
		vc.onSaved = ^{
			__strong typeof(self) ss = weakSelf;
			if (ss) [ss _showToast:@"肩键映射已保存"];
		};
		[self presentViewController:vc animated:YES completion:nil];
	} else {
		[[RMCDataStore shared] runRawCtlArgs:@[@"triggers-aot"] completion:^(int rc) {
			(void)rc;
			[[RMCDataStore shared] refreshNow];
		}];
		[self _showToast:@"双肩键 · AOT 基线已校准"];
	}
}

- (void)_quickBypassTap
{
	rw_gs_dock_telem_t d = [RMCDataStore shared].dockTelem;
	int next = (d.bypass_mode + 1) % 3;
	GS5GlassButton *tmp = [[GS5GlassButton alloc] init];
	tmp.tag = next;
	[self _hwBypassTap:tmp];
	[self _showToast:(next == 0 ? @"充电分离 · 关" : (next == 1 ? @"充电分离 · 手动" : @"充电分离 · 游戏自动"))];
}

- (void)_quickRgbTap
{
	rw_control_cfg_t c = [RMCDataStore shared].cfg;
	int idx = 0;
	if (c.rgb_mode == 1 && (c.rgb_color & 0x00FFFFu) > 0x008000u) idx = 2;
	else if (c.rgb_mode == 1) idx = 1;
	else if (c.rgb_mode == 3) idx = 3;
	else if (c.rgb_mode >= 4) idx = 4;
	int next = (idx + 1) % 5;
	GS5GlassButton *tmp = [[GS5GlassButton alloc] init];
	tmp.tag = next;
	[self _hwRgbTap:tmp];
	static NSString *const kNames[5] = {@"机身光效 · 关", @"机身光效 · 红魔红", @"机身光效 · 赛博青", @"机身光效 · 幻彩", @"机身光效 · 流光"};
	[self _showToast:kNames[next]];
}

- (void)_quickFanTap
{
	rw_control_cfg_t c = [RMCDataStore shared].cfg;
	int next = (c.fan_policy == RW_FAN_POLICY_OFF) ? 1 : (c.fan_policy == RW_FAN_POLICY_QUIET ? 2 : (c.fan_policy == RW_FAN_POLICY_AUTO ? 3 : 0));
	GS5GlassButton *tmp = [[GS5GlassButton alloc] init];
	tmp.tag = next;
	[self _hwFanTap:tmp];
	static NSString *const kNames[4] = {@"涡轮风扇 · 关", @"涡轮风扇 · 静音", @"涡轮风扇 · 智能", @"涡轮风扇 · 满速"};
	[self _showToast:kNames[next]];
}

- (void)_dismissOnly
{
	if (_dismissing) return;
	_dismissing = YES;
	[self _teardownCeremonyOverlay];
	[self _playSfxNamed:@"gs_exit_lock" deactivateAfterMs:650];
	rmc_haptic(UIImpactFeedbackStyleMedium);
	UIView *veil = [[UIView alloc] initWithFrame:self.view.bounds];
	veil.backgroundColor = [UIColor blackColor];
	veil.alpha = 0.0;
	veil.userInteractionEnabled = NO;
	[self.view addSubview:veil];
	__weak typeof(self) weakSelf = self;
	[UIView animateWithDuration:0.22 delay:0 options:UIViewAnimationOptionCurveEaseIn animations:^{
		veil.alpha = 1.0;
		self->_topBar.alpha = 0.0;
		self->_lobbyLayer.alpha = 0.0;
		self->_cubeLayer.alpha = 0.0;
		self->_trapDock.alpha = 0.0;
		self->_hexBypassBtn.alpha = 0.0;
		self->_hexRgbBtn.alpha = 0.0;
		self->_hexFanBtn.alpha = 0.0;
	} completion:^(BOOL finished) {
		(void)finished;
		[self dismissViewControllerAnimated:NO completion:^{
			__strong typeof(self) ss = weakSelf;
			if (ss && ss.onDismiss) ss.onDismiss();
		}];
	}];
}

- (void)_exitTap
{
	if (_dismissing) return;
	rmc_haptic(UIImpactFeedbackStyleMedium);
	[[RMCDataStore shared] runRawCtlArgs:@[@"lobby-exit"] completion:nil];
	[self _dismissOnly];
}

- (void)dealloc
{
	[self _teardownCeremonyOverlay];
	[[NSNotificationCenter defaultCenter] removeObserver:self];
	if (_exitNotifyToken >= 0) {
		notify_cancel(_exitNotifyToken);
		_exitNotifyToken = -1;
	}
}

@end

/* ---- Tab 4 main view controller ---- */

@interface RMCGameSpaceViewController : UIViewController
- (void)openAddGameModal;
@end

@implementation RMCGameSpaceViewController {
	RMCAmbientBackdropView *_ambientView;
	UIScrollView *_scroll;
	UILabel *_heroStateLbl;
	UILabel *_heroDetailLbl;
	UIView *_heroDot;
	UIButton *_lobbyBtn;
	UIButton *_restoreBtn;
	UISwitch *_masterSw;
	UISwitch *_autoRestoreSw;
	UISwitch *_sliderModeSw;
	UISwitch *_trigSw;
	UILabel *_trigDetailLbl;
	UIStackView *_gamesStack;
	NSDictionary<NSString *, UIImage *> *_iconCache;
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
	_heroDot.backgroundColor = rmc_silver();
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

	_lobbyBtn = rmc_make_glass_button(@"进入竞技空间大厅",
	    rmc_symbol(@"gamecontroller.fill", @"play.circle.fill", 15.0, UIImageSymbolWeightBlack),
	    15.0, YES, [UIColor whiteColor], rmc_crimson(), 21.0, YES, UIControlContentHorizontalAlignmentCenter);
	[_lobbyBtn.heightAnchor constraintEqualToConstant:44].active = YES;
	[_lobbyBtn addTarget:self action:@selector(_enterLobbyTap) forControlEvents:UIControlEventTouchUpInside];
	[hStack addArrangedSubview:_lobbyBtn];

	_restoreBtn = rmc_make_glass_button(@"立即恢复日常",
	    rmc_symbol(@"arrow.uturn.backward", @"arrow.counterclockwise", 13.5, UIImageSymbolWeightBold),
	    13.5, NO, rmc_silver(), nil, 14.0, NO, UIControlContentHorizontalAlignmentCenter);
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

	NSArray<NSString *> *titles = @[@"游戏空间总开关", @"切后台/锁屏自动恢复日常", @"侧边红键触发竞技空间（关=iOS 静音）"];
	for (NSUInteger i = 0; i < titles.count; i++) {
		UIView *row = [[UIView alloc] init];
		row.translatesAutoresizingMaskIntoConstraints = NO;
		UILabel *lbl = [[UILabel alloc] init];
		lbl.translatesAutoresizingMaskIntoConstraints = NO;
		lbl.text = titles[i];
		lbl.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightMedium];
		lbl.textColor = [UIColor colorWithWhite:0.95 alpha:1.0];
		lbl.numberOfLines = 1;
		lbl.adjustsFontSizeToFitWidth = YES;
		lbl.minimumScaleFactor = 0.85;
		UISwitch *sw = [[UISwitch alloc] init];
		sw.translatesAutoresizingMaskIntoConstraints = NO;
		sw.onTintColor = rmc_crimson();
		sw.tag = (NSInteger)i;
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
		if (i == 0) _masterSw = sw;
		else if (i == 1) _autoRestoreSw = sw;
		else _sliderModeSw = sw;
		[optStack addArrangedSubview:row];
		if (i + 1 < titles.count) {
			UIView *div = [[UIView alloc] init];
			div.translatesAutoresizingMaskIntoConstraints = NO;
			div.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
			[div.heightAnchor constraintEqualToConstant:0.6].active = YES;
			[optStack addArrangedSubview:div];
		}
	}
	[stack addArrangedSubview:optCard];

	/* 2.5 Dual 520Hz shoulder triggers cockpit card (AW96205) */
	[stack addArrangedSubview:rmc_section_eyebrow(@"520Hz 双触控肩键（AW96205）")];
	RMCGlassCard *trigCard = rmc_make_cockpit_card(24.0, nil);
	UIStackView *tStack = [[UIStackView alloc] init];
	tStack.translatesAutoresizingMaskIntoConstraints = NO;
	tStack.axis = UILayoutConstraintAxisVertical;
	tStack.spacing = 10.0;
	[trigCard.contentView addSubview:tStack];
	[NSLayoutConstraint activateConstraints:@[
		[tStack.topAnchor constraintEqualToAnchor:trigCard.contentView.topAnchor constant:14],
		[tStack.bottomAnchor constraintEqualToAnchor:trigCard.contentView.bottomAnchor constant:-14],
		[tStack.leadingAnchor constraintEqualToAnchor:trigCard.contentView.leadingAnchor constant:16],
		[tStack.trailingAnchor constraintEqualToAnchor:trigCard.contentView.trailingAnchor constant:-16],
	]];
	UIView *tTop = [[UIView alloc] init];
	tTop.translatesAutoresizingMaskIntoConstraints = NO;
	UILabel *tTitle = [[UILabel alloc] init];
	tTitle.translatesAutoresizingMaskIntoConstraints = NO;
	tTitle.text = @"手动激活 520Hz 双肩键";
	tTitle.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightSemibold];
	tTitle.textColor = [UIColor colorWithWhite:0.95 alpha:1.0];
	_trigSw = [[UISwitch alloc] init];
	_trigSw.translatesAutoresizingMaskIntoConstraints = NO;
	_trigSw.onTintColor = rmc_crimson();
	[_trigSw addTarget:self action:@selector(_trigSwitchChanged:) forControlEvents:UIControlEventValueChanged];
	[tTop addSubview:tTitle];
	[tTop addSubview:_trigSw];
	[NSLayoutConstraint activateConstraints:@[
		[tTop.heightAnchor constraintEqualToConstant:34],
		[tTitle.leadingAnchor constraintEqualToAnchor:tTop.leadingAnchor],
		[tTitle.centerYAnchor constraintEqualToAnchor:tTop.centerYAnchor],
		[_trigSw.trailingAnchor constraintEqualToAnchor:tTop.trailingAnchor],
		[_trigSw.centerYAnchor constraintEqualToAnchor:tTop.centerYAnchor],
	]];
	[tStack addArrangedSubview:tTop];

	_trigDetailLbl = [[UILabel alloc] init];
	_trigDetailLbl.translatesAutoresizingMaskIntoConstraints = NO;
	_trigDetailLbl.text = @"进游戏自动激活 · 退游戏/息屏自动休眠防误触";
	_trigDetailLbl.font = [UIFont monospacedDigitSystemFontOfSize:11.5 weight:UIFontWeightMedium];
	_trigDetailLbl.textColor = [UIColor colorWithWhite:0.68 alpha:1.0];
	_trigDetailLbl.numberOfLines = 0;
	[tStack addArrangedSubview:_trigDetailLbl];

	UIStackView *tBtns = [[UIStackView alloc] init];
	tBtns.axis = UILayoutConstraintAxisHorizontal;
	tBtns.spacing = 10.0;
	tBtns.distribution = UIStackViewDistributionFillEqually;
	UIButton *mapBtn = rmc_make_glass_button(@"可视化键位映射", nil, 13.5, YES, [UIColor whiteColor], rmc_crimson(), 18.0, YES, UIControlContentHorizontalAlignmentCenter);
	[mapBtn.heightAnchor constraintEqualToConstant:38].active = YES;
	[mapBtn addTarget:self action:@selector(_openTrigMapperTap) forControlEvents:UIControlEventTouchUpInside];
	UIButton *calBtn = rmc_make_glass_button(@"一键 AOT 校准", nil, 13.5, NO, rmc_silver(), nil, 18.0, NO, UIControlContentHorizontalAlignmentCenter);
	[calBtn.heightAnchor constraintEqualToConstant:38].active = YES;
	[calBtn addTarget:self action:@selector(_trigAotTap) forControlEvents:UIControlEventTouchUpInside];
	[tBtns addArrangedSubview:mapBtn];
	[tBtns addArrangedSubview:calBtn];
	[tStack addArrangedSubview:tBtns];
	[stack addArrangedSubview:trigCard];

	/* 3. Managed game cards */
	[stack addArrangedSubview:rmc_section_eyebrow(@"已托管游戏（点击配置独立策略）")];
	_gamesStack = [[UIStackView alloc] init];
	_gamesStack.translatesAutoresizingMaskIntoConstraints = NO;
	_gamesStack.axis = UILayoutConstraintAxisVertical;
	_gamesStack.spacing = 12.0;
	[stack addArrangedSubview:_gamesStack];

	UIButton *addBtn = rmc_make_glass_button(@"+ 添加游戏",
	    nil, 15.0, YES, [UIColor whiteColor], rmc_crimson(), 22.0, YES, UIControlContentHorizontalAlignmentCenter);
	[addBtn.heightAnchor constraintEqualToConstant:48].active = YES;
	[addBtn addTarget:self action:@selector(_addGameTap) forControlEvents:UIControlEventTouchUpInside];
	[stack addArrangedSubview:addBtn];

	__weak typeof(self) weakSelf = self;
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		NSDictionary<NSString *, UIImage *> *cache = rmc_build_icon_cache();
		dispatch_async(dispatch_get_main_queue(), ^{
			__strong typeof(self) ss = weakSelf;
			if (!ss) return;
			ss->_iconCache = cache;
			ss->_renderedSig = nil;
			[ss _refreshUI];
		});
	});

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

- (void)_enterLobbyTap
{
	rmc_haptic(UIImpactFeedbackStyleHeavy);
	[[RMCDataStore shared] runRawCtlArgs:@[@"lobby-enter"] completion:nil];
	id delegate = [UIApplication sharedApplication].delegate;
	if ([delegate respondsToSelector:@selector(presentGameSpaceLobby)]) {
		((void (*)(id, SEL))objc_msgSend)(delegate, @selector(presentGameSpaceLobby));
	} else {
		RMCGameSpaceLobbyViewController *lobby = [[RMCGameSpaceLobbyViewController alloc] init];
		[self presentViewController:lobby animated:YES completion:nil];
	}
}

- (void)_optChanged:(UISwitch *)sender
{
	rmc_haptic(UIImpactFeedbackStyleLight);
	rw_gs_cfg_t optGs = [RMCDataStore shared].gsCfg;
	int val = sender.isOn ? 1 : 0;
	if (sender.tag == 2) {
		optGs.slider_mode = val;
		[[RMCDataStore shared] runGameSpaceArgs:@[@"slider-mode", [NSString stringWithFormat:@"%d", val]] optimisticGs:optGs];
		return;
	}
	NSString *key = (sender.tag == 0) ? @"enabled" : @"auto_restore";
	if (sender.tag == 0) {
		optGs.enabled = val;
	} else {
		optGs.auto_restore = val;
	}
	[[RMCDataStore shared] runGameSpaceArgs:@[@"gs-opt", key, [NSString stringWithFormat:@"%d", val]] optimisticGs:optGs];
}

- (void)openAddGameModal
{
	[self _addGameTap];
}

- (void)_trigSwitchChanged:(UISwitch *)sender
{
	rmc_haptic(UIImpactFeedbackStyleLight);
	int en = sender.isOn ? 1 : 0;
	[[RMCDataStore shared] runRawCtlArgs:@[@"triggers-enable", en ? @"1" : @"0"] completion:^(int rc) {
		(void)rc;
		[[RMCDataStore shared] refreshNow];
	}];
}

- (void)_openTrigMapperTap
{
	rmc_haptic(UIImpactFeedbackStyleLight);
	RMCTriggerMapperViewController *vc = [[RMCTriggerMapperViewController alloc] init];
	vc.landscapeMode = NO;
	vc.modalPresentationStyle = UIModalPresentationFullScreen;
	__weak typeof(self) weakSelf = self;
	vc.onSaved = ^{
		__strong typeof(self) ss = weakSelf;
		if (ss) [ss _refreshUI];
	};
	[self presentViewController:vc animated:YES completion:nil];
}

- (void)_trigAotTap
{
	rmc_haptic(UIImpactFeedbackStyleMedium);
	[[RMCDataStore shared] runRawCtlArgs:@[@"triggers-aot"] completion:^(int rc) {
		(void)rc;
		[[RMCDataStore shared] refreshNow];
	}];
}

- (void)_addGameTap
{
	rmc_haptic(UIImpactFeedbackStyleLight);
	RMCAppPickerViewController *picker = [[RMCAppPickerViewController alloc] init];
	picker.landscapeMode = NO;
	__weak typeof(self) weakSelf = self;
	picker.onChanged = ^{
		__strong typeof(self) ss = weakSelf;
		if (ss) {
			ss->_renderedSig = nil;
			[ss _refreshUI];
		}
	};
	picker.onEditGame = ^(rw_gs_game_t g) {
		__strong typeof(self) ss = weakSelf;
		if (!ss) return;
		[ss _presentEditorForGame:g existing:YES];
	};
	[self presentViewController:picker animated:YES completion:nil];
}

- (void)_presentEditorForGame:(rw_gs_game_t)game existing:(BOOL)existing
{
	NSString *bid = [NSString stringWithUTF8String:game.bundle_id];
	RMCGameEditViewController *ed = [[RMCGameEditViewController alloc] initWithGame:game isExisting:existing];
	ed.landscapeMode = NO;
	ed.appIcon = _iconCache[bid];
	__weak typeof(self) weakSelf = self;
	ed.onSaved = ^{
		__strong typeof(self) ss = weakSelf;
		if (ss) {
			ss->_renderedSig = nil;
			[ss _refreshUI];
		}
	};
	[self presentViewController:ed animated:YES completion:nil];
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
		RMCGlassCard *card = rmc_make_cockpit_card(16.0, isActive ? [rmc_crimson() colorWithAlphaComponent:0.28] : nil);

		UIControl *tapArea = [[UIControl alloc] init];
		tapArea.translatesAutoresizingMaskIntoConstraints = NO;
		tapArea.tag = (NSInteger)i;
		[tapArea addTarget:self action:@selector(_gameCardTap:) forControlEvents:UIControlEventTouchUpInside];
		[card.contentView addSubview:tapArea];

		NSString *bid = [NSString stringWithUTF8String:g->bundle_id];
		NSString *dn = [NSString stringWithUTF8String:g->display_name];
		if (dn.length == 0) dn = @"游戏";
		UIImage *icon = _iconCache[bid] ?: rmc_make_monogram_icon(dn, [UIColor colorWithRed:0.20 green:0.22 blue:0.28 alpha:1.0]);

		UIImageView *iv = [[UIImageView alloc] initWithImage:icon];
		iv.translatesAutoresizingMaskIntoConstraints = NO;
		iv.userInteractionEnabled = NO;
		iv.contentMode = UIViewContentModeScaleAspectFill;
		iv.layer.cornerRadius = 11.0;
		iv.layer.cornerCurve = kCACornerCurveContinuous;
		iv.clipsToBounds = YES;
		iv.layer.borderWidth = 0.6;
		iv.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;

		UILabel *nameLbl = [[UILabel alloc] init];
		nameLbl.translatesAutoresizingMaskIntoConstraints = NO;
		nameLbl.userInteractionEnabled = NO;
		nameLbl.text = isActive ? [dn stringByAppendingString:@" · 运行中"] : dn;
		nameLbl.font = [UIFont systemFontOfSize:15.5 weight:UIFontWeightBold];
		nameLbl.textColor = isActive ? rmc_crimson() : [UIColor whiteColor];
		nameLbl.lineBreakMode = NSLineBreakByTruncatingTail;

		UILabel *sumLbl = [[UILabel alloc] init];
		sumLbl.translatesAutoresizingMaskIntoConstraints = NO;
		sumLbl.userInteractionEnabled = NO;
		sumLbl.text = rmc_gs_summary_line(g);
		sumLbl.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightMedium];
		sumLbl.textColor = [UIColor colorWithWhite:0.70 alpha:1.0];
		sumLbl.numberOfLines = 2;

		UISwitch *sw = [[UISwitch alloc] init];
		sw.translatesAutoresizingMaskIntoConstraints = NO;
		sw.onTintColor = rmc_crimson();
		sw.on = (g->enabled != 0);
		sw.tag = (NSInteger)i;
		[sw addTarget:self action:@selector(_gameToggle:) forControlEvents:UIControlEventValueChanged];

		[tapArea addSubview:iv];
		[tapArea addSubview:nameLbl];
		[tapArea addSubview:sumLbl];
		[card.contentView addSubview:sw];

		[NSLayoutConstraint activateConstraints:@[
			[tapArea.topAnchor constraintEqualToAnchor:card.contentView.topAnchor],
			[tapArea.bottomAnchor constraintEqualToAnchor:card.contentView.bottomAnchor],
			[tapArea.leadingAnchor constraintEqualToAnchor:card.contentView.leadingAnchor],
			[tapArea.trailingAnchor constraintEqualToAnchor:sw.leadingAnchor constant:-10],

			[iv.leadingAnchor constraintEqualToAnchor:tapArea.leadingAnchor constant:14],
			[iv.centerYAnchor constraintEqualToAnchor:tapArea.centerYAnchor],
			[iv.widthAnchor constraintEqualToConstant:46],
			[iv.heightAnchor constraintEqualToConstant:46],

			[nameLbl.topAnchor constraintEqualToAnchor:tapArea.topAnchor constant:14],
			[nameLbl.leadingAnchor constraintEqualToAnchor:iv.trailingAnchor constant:12],
			[nameLbl.trailingAnchor constraintEqualToAnchor:tapArea.trailingAnchor constant:-4],

			[sumLbl.topAnchor constraintEqualToAnchor:nameLbl.bottomAnchor constant:4],
			[sumLbl.leadingAnchor constraintEqualToAnchor:nameLbl.leadingAnchor],
			[sumLbl.trailingAnchor constraintEqualToAnchor:nameLbl.trailingAnchor],
			[sumLbl.bottomAnchor constraintLessThanOrEqualToAnchor:tapArea.bottomAnchor constant:-14],

			[tapArea.heightAnchor constraintGreaterThanOrEqualToConstant:74],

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
	if (_sliderModeSw != nil && _sliderModeSw.isOn != (gs.slider_mode == RW_SLIDER_MODE_GAMESPACE)) {
		_sliderModeSw.on = (gs.slider_mode == RW_SLIDER_MODE_GAMESPACE);
	}
	rw_gs_dock_telem_t dt = [RMCDataStore shared].dockTelem;
	if (_trigSw != nil && _trigSw.isOn != (dt.trig_en != 0)) {
		_trigSw.on = (dt.trig_en != 0);
	}
	if (_trigDetailLbl != nil) {
		if (dt.trig_valid) {
			_trigDetailLbl.text = [NSString stringWithFormat:@"L%@ R%@ · %@ · L(%u,%u) R(%u,%u) · 校准:%u",
			    dt.trig_sar0_ok ? @"✓" : @"×",
			    dt.trig_sar1_ok ? @"✓" : @"×",
			    (dt.trig_mode == 1) ? @"520Hz 活跃" : @"休眠",
			    dt.trig_lx, dt.trig_ly, dt.trig_rx, dt.trig_ry, dt.trig_aot];
		} else {
			_trigDetailLbl.text = @"进游戏自动激活 · 退游戏/息屏自动休眠防误触";
		}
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
		_heroDot.backgroundColor = gs.enabled ? rmc_silver() : [UIColor colorWithWhite:0.45 alpha:1.0];
		_restoreBtn.hidden = YES;
		[_ambientView updatePrimary:rmc_cobalt() secondary:rmc_crimson() tertiary:[UIColor colorWithRed:0.35 green:0.12 blue:0.65 alpha:1.0]];
	}

	char buf[4096];
	char actBuf[512];
	(void)rw_gs_cfg_format(&gs, buf, sizeof(buf));
	(void)rw_gs_active_format(&act, actBuf, sizeof(actBuf));
	NSString *sig = [NSString stringWithFormat:@"%s|%s|%lu", buf, actBuf, (unsigned long)_iconCache.count];
	if (![sig isEqualToString:_renderedSig]) {
		_renderedSig = sig;
		[self _rebuildGamesList:&gs active:&act];
	}
}

@end

/* ---- Tab 5: 录音 (Auto Call Recorder Phase 2, Obsidian + Crimson Cockpit) --------------------- */

@interface RMCCallRecItem : NSObject
@property (nonatomic, copy) NSString *fileName;
@property (nonatomic, copy) NSString *fullPath;
@property (nonatomic, copy) NSString *sourceKey;
@property (nonatomic, copy) NSString *sourceLabel;
@property (nonatomic, copy) NSString *timeLabel;
@property (nonatomic, assign) unsigned long long sizeBytes;
@property (nonatomic, assign) double durationSec;
@property (nonatomic, strong) NSDate *mtime;
@end

@implementation RMCCallRecItem
@end

static NSString *
rmc_callrec_source_zh(NSString *key)
{
	if ([key isEqualToString:@"phone"])    return @"电话";
	if ([key isEqualToString:@"wechat"])   return @"微信";
	if ([key isEqualToString:@"qq"])       return @"QQ";
	if ([key isEqualToString:@"wecom"])    return @"企微";
	if ([key isEqualToString:@"dingtalk"]) return @"钉钉";
	if ([key isEqualToString:@"feishu"])   return @"飞书";
	if ([key isEqualToString:@"manual"])   return @"手动";
	return @"通话";
}

static NSString *
rmc_callrec_fmt_dur(double sec)
{
	if (!isfinite(sec) || sec < 0.0) sec = 0.0;
	int s = (int)llround(sec);
	int m = s / 60;
	int r = s % 60;
	if (m >= 60) {
		return [NSString stringWithFormat:@"%d:%02d:%02d", m / 60, m % 60, r];
	}
	return [NSString stringWithFormat:@"%02d:%02d", m, r];
}

static NSString *
rmc_callrec_fmt_size(unsigned long long bytes)
{
	if (bytes < 1024ULL) return [NSString stringWithFormat:@"%llu B", bytes];
	if (bytes < 1024ULL * 1024ULL) return [NSString stringWithFormat:@"%.0f KB", (double)bytes / 1024.0];
	return [NSString stringWithFormat:@"%.2f MB", (double)bytes / (1024.0 * 1024.0)];
}

static int
rmc_spawn_callrecctl(NSArray<NSString *> *args)
{
	if (access(kRMCCallRecCtlPath, X_OK) != 0) return ENOENT;
	NSMutableArray<NSString *> *full = [NSMutableArray arrayWithObject:[NSString stringWithUTF8String:kRMCCallRecCtlPath]];
	[full addObjectsFromArray:args];
	size_t argc = full.count;
	char **argv = (char **)calloc(argc + 1, sizeof(char *));
	if (argv == NULL) return ENOMEM;
	for (size_t i = 0; i < argc; i++) {
		argv[i] = strdup([full[i] UTF8String]);
	}
	char *const envp[] = { (char *)"PATH=/var/jb/usr/bin:/var/jb/bin:/usr/bin:/bin:/usr/sbin:/sbin", NULL };
	pid_t pid = -1;
	int rc = posix_spawn(&pid, kRMCCallRecCtlPath, NULL, NULL, argv, envp);
	if (rc == 0) {
		int status = 0;
		while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
		rc = WIFEXITED(status) ? WEXITSTATUS(status) : 1;
	}
	for (size_t i = 0; i < argc; i++) free(argv[i]);
	free(argv);
	return rc;
}

static BOOL
rmc_callrec_read_live_status(BOOL *shmOnlineOut, BOOL *recordingOut, BOOL *manualOut, NSString *__strong *appOut, time_t *startEpochOut)
{
	BOOL shmOk = NO;
	BOOL rec = NO;
	BOOL man = NO;
	NSString *app = @"";
	time_t startEp = 0;

	int fd = open(RW_CALLREC_SHM_PATH, O_RDONLY);
	if (fd >= 0) {
		struct stat st;
		if (fstat(fd, &st) == 0 && st.st_size >= (off_t)RW_CALLREC_SHM_SIZE) {
			const struct rw_callrec_shm *shm = (const struct rw_callrec_shm *)mmap(
			    NULL, RW_CALLREC_SHM_SIZE, PROT_READ, MAP_SHARED, fd, 0);
			if (shm != MAP_FAILED) {
				if (rw_callrec_shm_valid(shm)) {
					shmOk = YES;
					uint32_t ls = __atomic_load_n(&shm->live_state, __ATOMIC_ACQUIRE);
					uint32_t mr = __atomic_load_n(&shm->manual_req, __ATOMIC_ACQUIRE);
					if (ls == (uint32_t)RW_FSM_RECORDING || mr == 1u) {
						rec = YES;
					}
					if (mr == 1u) man = YES;
				}
				munmap((void *)shm, RW_CALLREC_SHM_SIZE);
			}
		}
		close(fd);
	}

	NSString *liveTxt = [NSString stringWithContentsOfFile:[NSString stringWithUTF8String:RW_CALLREC_LIVE_STATE_PATH]
	                                              encoding:NSUTF8StringEncoding
	                                                 error:nil];
	if (liveTxt.length > 0) {
		for (NSString *line in [liveTxt componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
			NSRange eq = [line rangeOfString:@"="];
			if (eq.location == NSNotFound) continue;
			NSString *k = [line substringToIndex:eq.location];
			NSString *v = [line substringFromIndex:eq.location + 1];
			if ([k isEqualToString:@"recording"]) rec = ([v integerValue] != 0);
			else if ([k isEqualToString:@"manual"]) man = ([v integerValue] != 0);
			else if ([k isEqualToString:@"app"]) app = v;
			else if ([k isEqualToString:@"started_epoch"]) startEp = (time_t)[v longLongValue];
		}
	}

	if (shmOnlineOut) *shmOnlineOut = shmOk;
	if (recordingOut) *recordingOut = rec;
	if (manualOut) *manualOut = man;
	if (appOut) *appOut = app;
	if (startEpochOut) *startEpochOut = startEp;
	return shmOk;
}

static NSArray<RMCCallRecItem *> *
rmc_scan_call_recordings(NSString *dirPath)
{
	NSMutableArray<RMCCallRecItem *> *out = [NSMutableArray array];
	if (dirPath.length == 0) dirPath = [NSString stringWithUTF8String:RW_CALLREC_DEFAULT_DIR];
	NSFileManager *fm = [NSFileManager defaultManager];
	NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:dirPath error:nil];
	for (NSString *name in names) {
		if (!rw_callrec_is_safe_basename([name UTF8String])) continue;
		NSString *full = [dirPath stringByAppendingPathComponent:name];
		NSDictionary *attrs = [fm attributesOfItemAtPath:full error:nil];
		if (attrs == nil || ![attrs[NSFileType] isEqualToString:NSFileTypeRegular]) continue;

		RMCCallRecItem *it = [[RMCCallRecItem alloc] init];
		it.fileName = name;
		it.fullPath = full;
		it.sizeBytes = [attrs[NSFileSize] unsignedLongLongValue];
		it.mtime = attrs[NSFileModificationDate] ?: [NSDate distantPast];

		/* Expected format: YYYYMMDD_HHMMSS_<src>_<label>.m4a */
		NSString *stem = [name stringByDeletingPathExtension];
		NSArray<NSString *> *parts = [stem componentsSeparatedByString:@"_"];
		if (parts.count >= 3 && parts[0].length == 8 && parts[1].length == 6) {
			NSString *d = parts[0], *t = parts[1];
			it.timeLabel = [NSString stringWithFormat:@"%@-%@ %@:%@",
			    [d substringWithRange:NSMakeRange(4, 2)],
			    [d substringWithRange:NSMakeRange(6, 2)],
			    [t substringWithRange:NSMakeRange(0, 2)],
			    [t substringWithRange:NSMakeRange(2, 2)]];
			it.sourceKey = parts[2].lowercaseString;
		} else {
			NSDateFormatter *df = [[NSDateFormatter alloc] init];
			df.dateFormat = @"MM-dd HH:mm";
			it.timeLabel = [df stringFromDate:it.mtime];
			it.sourceKey = @"voip";
		}
		it.sourceLabel = rmc_callrec_source_zh(it.sourceKey);

		/* Estimate duration quickly from AVURLAsset (no blocking decode). */
		AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:full] options:nil];
		CMTime dur = asset.duration;
		double sec = CMTIME_IS_NUMERIC(dur) ? CMTimeGetSeconds(dur) : 0.0;
		it.durationSec = (isfinite(sec) && sec > 0.0) ? sec : 0.0;
		[out addObject:it];
	}
	[out sortUsingComparator:^NSComparisonResult(RMCCallRecItem *a, RMCCallRecItem *b) {
		return [b.mtime compare:a.mtime];
	}];
	return out;
}

@interface RMCCallRecViewController : UIViewController <AVAudioPlayerDelegate>
@end

@implementation RMCCallRecViewController {
	RMCAmbientBackdropView *_ambientView;
	UIScrollView *_scroll;
	UIView *_heroDot;
	UILabel *_heroStateLbl;
	UILabel *_heroSubLbl;
	UISwitch *_masterSw;
	UIButton *_manualBtn;

	UISwitch *_appSwitches[RW_APP_COUNT];
	UIImageView *_appIconViews[RW_APP_COUNT];
	NSDictionary<NSString *, UIImage *> *_iconCache;

	RMCTileButton *_modeTiles[2];
	RMCTileButton *_retTiles[4];
	RMCTileButton *_minTiles[3];

	UILabel *_listHeaderLbl;
	UIStackView *_listStack;

	struct rw_callrec_config _cfg;
	BOOL _shmOnline;
	BOOL _recording;
	BOOL _manualRec;
	NSString *_recApp;
	time_t _recStartEpoch;
	NSArray<RMCCallRecItem *> *_items;
	NSString *_itemsSig;
	dispatch_queue_t _ioQueue;

	AVAudioPlayer *_player;
	NSString *_playingPath;
	UISlider *_activeScrub;
	UILabel *_activeTimeLbl;
	NSTimer *_playTimer;
	BOOL _scrubbing;
	BOOL _visible;
}

- (void)viewDidLoad
{
	[super viewDidLoad];
	self.extendedLayoutIncludesOpaqueBars = YES;
	rmc_setup_nav_bar_badge(self, @"通话录音", @"AUDIO");
	_ambientView = rmc_attach_ambient_bg(self.view, rmc_crimson(), rmc_crimson(), rmc_crimson());
	_ioQueue = dispatch_queue_create("com.nx789j.redmagiccontrol.callrec", DISPATCH_QUEUE_SERIAL);
	rw_callrec_config_default(&_cfg);
	_items = @[];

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

	/* 1. Hero Status & Master Toggle Card */
	RMCGlassCard *heroCard = rmc_make_cockpit_card(18.0, nil);
	UIStackView *hStack = [[UIStackView alloc] init];
	hStack.translatesAutoresizingMaskIntoConstraints = NO;
	hStack.axis = UILayoutConstraintAxisVertical;
	hStack.spacing = 10.0;
	[heroCard.contentView addSubview:hStack];
	[NSLayoutConstraint activateConstraints:@[
		[hStack.topAnchor constraintEqualToAnchor:heroCard.contentView.topAnchor constant:16],
		[hStack.bottomAnchor constraintEqualToAnchor:heroCard.contentView.bottomAnchor constant:-16],
		[hStack.leadingAnchor constraintEqualToAnchor:heroCard.contentView.leadingAnchor constant:16],
		[hStack.trailingAnchor constraintEqualToAnchor:heroCard.contentView.trailingAnchor constant:-16],
	]];

	UIView *tRow = [[UIView alloc] init];
	tRow.translatesAutoresizingMaskIntoConstraints = NO;
	_heroDot = [[UIView alloc] init];
	_heroDot.translatesAutoresizingMaskIntoConstraints = NO;
	_heroDot.layer.cornerRadius = 5.0;
	_heroDot.backgroundColor = [UIColor colorWithWhite:0.45 alpha:1.0];
	_heroStateLbl = [[UILabel alloc] init];
	_heroStateLbl.translatesAutoresizingMaskIntoConstraints = NO;
	_heroStateLbl.text = @"自动录音未开启";
	_heroStateLbl.font = [UIFont systemFontOfSize:18.5 weight:UIFontWeightBold];
	_heroStateLbl.textColor = [UIColor whiteColor];
	[tRow addSubview:_heroDot];
	[tRow addSubview:_heroStateLbl];
	[NSLayoutConstraint activateConstraints:@[
		[_heroDot.leadingAnchor constraintEqualToAnchor:tRow.leadingAnchor],
		[_heroDot.centerYAnchor constraintEqualToAnchor:_heroStateLbl.centerYAnchor],
		[_heroDot.widthAnchor constraintEqualToConstant:10],
		[_heroDot.heightAnchor constraintEqualToConstant:10],
		[_heroStateLbl.leadingAnchor constraintEqualToAnchor:_heroDot.trailingAnchor constant:10],
		[_heroStateLbl.trailingAnchor constraintEqualToAnchor:tRow.trailingAnchor],
		[_heroStateLbl.topAnchor constraintEqualToAnchor:tRow.topAnchor],
		[_heroStateLbl.bottomAnchor constraintEqualToAnchor:tRow.bottomAnchor],
	]];
	[hStack addArrangedSubview:tRow];

	_heroSubLbl = [[UILabel alloc] init];
	_heroSubLbl.translatesAutoresizingMaskIntoConstraints = NO;
	_heroSubLbl.text = @"检测中 · 双向双声道 AAC-LC 48 kHz";
	_heroSubLbl.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightMedium];
	_heroSubLbl.textColor = [UIColor colorWithWhite:0.65 alpha:1.0];
	_heroSubLbl.numberOfLines = 0;
	[hStack addArrangedSubview:_heroSubLbl];

	UIView *sep0 = [[UIView alloc] init];
	sep0.translatesAutoresizingMaskIntoConstraints = NO;
	sep0.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
	[sep0.heightAnchor constraintEqualToConstant:0.6].active = YES;
	[hStack addArrangedSubview:sep0];

	UIView *swRow = [[UIView alloc] init];
	swRow.translatesAutoresizingMaskIntoConstraints = NO;
	UILabel *swLbl = [[UILabel alloc] init];
	swLbl.translatesAutoresizingMaskIntoConstraints = NO;
	swLbl.text = @"自动通话录音";
	swLbl.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
	swLbl.textColor = [UIColor whiteColor];
	_masterSw = [[UISwitch alloc] init];
	_masterSw.translatesAutoresizingMaskIntoConstraints = NO;
	_masterSw.onTintColor = rmc_crimson();
	[_masterSw addTarget:self action:@selector(_masterChanged:) forControlEvents:UIControlEventValueChanged];
	[swRow addSubview:swLbl];
	[swRow addSubview:_masterSw];
	[NSLayoutConstraint activateConstraints:@[
		[swRow.heightAnchor constraintEqualToConstant:36],
		[swLbl.leadingAnchor constraintEqualToAnchor:swRow.leadingAnchor],
		[swLbl.centerYAnchor constraintEqualToAnchor:swRow.centerYAnchor],
		[_masterSw.trailingAnchor constraintEqualToAnchor:swRow.trailingAnchor],
		[_masterSw.centerYAnchor constraintEqualToAnchor:swRow.centerYAnchor],
	]];
	[hStack addArrangedSubview:swRow];

	UILabel *compLbl = [[UILabel alloc] init];
	compLbl.translatesAutoresizingMaskIntoConstraints = NO;
	compLbl.text = @"开启后自动录制双向通话（左声道本机 / 右声道对方），请遵守当地通话录音法规。";
	compLbl.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightRegular];
	compLbl.textColor = [UIColor colorWithWhite:0.52 alpha:1.0];
	compLbl.numberOfLines = 0;
	[hStack addArrangedSubview:compLbl];

	_manualBtn = rmc_make_glass_button(@"开始手动录音",
	    rmc_symbol(@"record.circle", @"mic.fill", 15.0, UIImageSymbolWeightBold),
	    14.5, YES, [UIColor whiteColor], rmc_crimson(), 20.0, YES, UIControlContentHorizontalAlignmentCenter);
	[_manualBtn.heightAnchor constraintEqualToConstant:44].active = YES;
	[_manualBtn addTarget:self action:@selector(_manualTap) forControlEvents:UIControlEventTouchUpInside];
	[hStack addArrangedSubview:_manualBtn];
	[stack addArrangedSubview:heroCard];

	/* 2. Per-App Auto-Record Switches (6 apps) */
	[stack addArrangedSubview:rmc_section_eyebrow(@"自动录音应用")];
	RMCGlassCard *appsCard = rmc_make_cockpit_card(16.0, nil);
	UIStackView *aStack = [[UIStackView alloc] init];
	aStack.translatesAutoresizingMaskIntoConstraints = NO;
	aStack.axis = UILayoutConstraintAxisVertical;
	[appsCard.contentView addSubview:aStack];
	[NSLayoutConstraint activateConstraints:@[
		[aStack.topAnchor constraintEqualToAnchor:appsCard.contentView.topAnchor constant:2],
		[aStack.bottomAnchor constraintEqualToAnchor:appsCard.contentView.bottomAnchor constant:-2],
		[aStack.leadingAnchor constraintEqualToAnchor:appsCard.contentView.leadingAnchor],
		[aStack.trailingAnchor constraintEqualToAnchor:appsCard.contentView.trailingAnchor],
	]];

	static NSString *const kAppNames[RW_APP_COUNT] = { @"系统电话", @"微信", @"QQ", @"企业微信", @"钉钉", @"飞书" };
	static NSString *const kAppSyms[RW_APP_COUNT]  = { @"phone.fill", @"message.fill", @"bubble.left.and.bubble.right.fill", @"briefcase.fill", @"bolt.horizontal.circle.fill", @"paperplane.fill" };
	for (int i = 0; i < RW_APP_COUNT; i++) {
		UIView *row = [[UIView alloc] init];
		row.translatesAutoresizingMaskIntoConstraints = NO;
		UIImageView *iv = [[UIImageView alloc] initWithImage:rmc_symbol(kAppSyms[i], @"app.fill", 18.0, UIImageSymbolWeightMedium)];
		iv.translatesAutoresizingMaskIntoConstraints = NO;
		iv.tintColor = rmc_silver();
		iv.contentMode = UIViewContentModeScaleAspectFit;
		iv.layer.cornerRadius = 7.0;
		iv.layer.cornerCurve = kCACornerCurveContinuous;
		iv.clipsToBounds = YES;
		_appIconViews[i] = iv;

		UILabel *lbl = [[UILabel alloc] init];
		lbl.translatesAutoresizingMaskIntoConstraints = NO;
		lbl.text = kAppNames[i];
		lbl.font = [UIFont systemFontOfSize:14.5 weight:UIFontWeightMedium];
		lbl.textColor = [UIColor colorWithWhite:0.95 alpha:1.0];

		UISwitch *sw = [[UISwitch alloc] init];
		sw.translatesAutoresizingMaskIntoConstraints = NO;
		sw.onTintColor = rmc_crimson();
		sw.tag = i;
		[sw addTarget:self action:@selector(_appSwitchChanged:) forControlEvents:UIControlEventValueChanged];
		_appSwitches[i] = sw;

		[row addSubview:iv];
		[row addSubview:lbl];
		[row addSubview:sw];
		[NSLayoutConstraint activateConstraints:@[
			[row.heightAnchor constraintEqualToConstant:50],
			[iv.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:16],
			[iv.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
			[iv.widthAnchor constraintEqualToConstant:28],
			[iv.heightAnchor constraintEqualToConstant:28],
			[lbl.leadingAnchor constraintEqualToAnchor:iv.trailingAnchor constant:12],
			[lbl.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
			[lbl.trailingAnchor constraintLessThanOrEqualToAnchor:sw.leadingAnchor constant:-10],
			[sw.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-16],
			[sw.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
		]];
		[aStack addArrangedSubview:row];
		if (i + 1 < RW_APP_COUNT) {
			UIView *dv = [[UIView alloc] init];
			dv.translatesAutoresizingMaskIntoConstraints = NO;
			dv.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.09];
			[dv.heightAnchor constraintEqualToConstant:0.6].active = YES;
			[aStack addArrangedSubview:dv];
		}
	}
	[stack addArrangedSubview:appsCard];

	/* 3. Recording Parameters Card */
	[stack addArrangedSubview:rmc_section_eyebrow(@"录音参数")];
	RMCGlassCard *pCard = rmc_make_cockpit_card(16.0, nil);
	UIStackView *pStack = [[UIStackView alloc] init];
	pStack.translatesAutoresizingMaskIntoConstraints = NO;
	pStack.axis = UILayoutConstraintAxisVertical;
	pStack.spacing = 12.0;
	[pCard.contentView addSubview:pStack];
	[NSLayoutConstraint activateConstraints:@[
		[pStack.topAnchor constraintEqualToAnchor:pCard.contentView.topAnchor constant:14],
		[pStack.bottomAnchor constraintEqualToAnchor:pCard.contentView.bottomAnchor constant:-14],
		[pStack.leadingAnchor constraintEqualToAnchor:pCard.contentView.leadingAnchor constant:14],
		[pStack.trailingAnchor constraintEqualToAnchor:pCard.contentView.trailingAnchor constant:-14],
	]];

	[pStack addArrangedSubview:rmc_section_eyebrow(@"声道模式")];
	static NSString *const kModeLbls[2] = { @"立体声 双轨", @"单声道 混音" };
	for (int i = 0; i < 2; i++) {
		_modeTiles[i] = [[RMCTileButton alloc] initWithTitle:kModeLbls[i] sub:nil];
		_modeTiles[i].tag = i;
		[_modeTiles[i] addTarget:self action:@selector(_modeTileTap:) forControlEvents:UIControlEventTouchUpInside];
	}
	UIStackView *mRow = [[UIStackView alloc] initWithArrangedSubviews:@[_modeTiles[0], _modeTiles[1]]];
	mRow.distribution = UIStackViewDistributionFillEqually;
	mRow.spacing = 8.0;
	[pStack addArrangedSubview:mRow];

	[pStack addArrangedSubview:rmc_section_eyebrow(@"自动清理")];
	static NSString *const kRetLbls[4] = { @"7 天", @"30 天", @"90 天", @"永久" };
	static const int kRetVals[4] = { 7, 30, 90, 0 };
	for (int i = 0; i < 4; i++) {
		_retTiles[i] = [[RMCTileButton alloc] initWithTitle:kRetLbls[i] sub:nil];
		_retTiles[i].tag = kRetVals[i];
		[_retTiles[i] addTarget:self action:@selector(_retTileTap:) forControlEvents:UIControlEventTouchUpInside];
	}
	UIStackView *rRow = [[UIStackView alloc] initWithArrangedSubviews:@[_retTiles[0], _retTiles[1], _retTiles[2], _retTiles[3]]];
	rRow.distribution = UIStackViewDistributionFillEqually;
	rRow.spacing = 7.0;
	[pStack addArrangedSubview:rRow];

	[pStack addArrangedSubview:rmc_section_eyebrow(@"忽略短通话")];
	static NSString *const kMinLbls[3] = { @"3 秒", @"5 秒", @"10 秒" };
	static const int kMinVals[3] = { 3, 5, 10 };
	for (int i = 0; i < 3; i++) {
		_minTiles[i] = [[RMCTileButton alloc] initWithTitle:kMinLbls[i] sub:nil];
		_minTiles[i].tag = kMinVals[i];
		[_minTiles[i] addTarget:self action:@selector(_minTileTap:) forControlEvents:UIControlEventTouchUpInside];
	}
	UIStackView *minRow = [[UIStackView alloc] initWithArrangedSubviews:@[_minTiles[0], _minTiles[1], _minTiles[2]]];
	minRow.distribution = UIStackViewDistributionFillEqually;
	minRow.spacing = 8.0;
	[pStack addArrangedSubview:minRow];
	[stack addArrangedSubview:pCard];

	/* 4. Call Recordings List */
	_listHeaderLbl = rmc_section_eyebrow(@"通话录音记录（共 0 条）");
	[stack addArrangedSubview:_listHeaderLbl];
	_listStack = [[UIStackView alloc] init];
	_listStack.translatesAutoresizingMaskIntoConstraints = NO;
	_listStack.axis = UILayoutConstraintAxisVertical;
	_listStack.spacing = 10.0;
	[stack addArrangedSubview:_listStack];

	/* Load real installed app icons in background */
	__weak typeof(self) weakSelf = self;
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		NSDictionary<NSString *, UIImage *> *cache = rmc_build_icon_cache();
		dispatch_async(dispatch_get_main_queue(), ^{
			__strong typeof(self) ss = weakSelf;
			if (!ss) return;
			ss->_iconCache = cache;
			for (int i = 0; i < RW_APP_COUNT; i++) {
				const char *bidC = rw_callrec_app_bundle_id((enum rw_callrec_app)i);
				NSString *bid = (bidC && bidC[0]) ? [NSString stringWithUTF8String:bidC] : @"";
				UIImage *ic = cache[bid];
				if (ic != nil) {
					ss->_appIconViews[i].image = ic;
					ss->_appIconViews[i].contentMode = UIViewContentModeScaleAspectFill;
				}
			}
		});
	});

	[[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(_refreshFromServer) name:kRMCDataUpdated object:nil];
	[self _refreshFromServer];
}

- (void)viewWillAppear:(BOOL)animated
{
	[super viewWillAppear:animated];
	_visible = YES;
	[self _refreshFromServer];
}

- (void)viewWillDisappear:(BOOL)animated
{
	[super viewWillDisappear:animated];
	_visible = NO;
	[self _stopPlayback];
}

- (void)dealloc
{
	[[NSNotificationCenter defaultCenter] removeObserver:self];
	[self _stopPlayback];
}

- (void)_navBadgeRefresh
{
	rmc_haptic(UIImpactFeedbackStyleLight);
	_itemsSig = nil;
	[self _refreshFromServer];
}

- (void)_refreshFromServer
{
	__weak typeof(self) weakSelf = self;
	dispatch_async(_ioQueue, ^{
		struct rw_callrec_config c;
		rw_callrec_config_load(&c, RW_CALLREC_CONF_PATH);
		BOOL shmOk = NO, rec = NO, man = NO;
		NSString *app = @"";
		time_t stEp = 0;
		(void)rmc_callrec_read_live_status(&shmOk, &rec, &man, &app, &stEp);
		NSString *dir = c.output_dir[0] ? [NSString stringWithUTF8String:c.output_dir] : [NSString stringWithUTF8String:RW_CALLREC_DEFAULT_DIR];
		NSArray<RMCCallRecItem *> *list = rmc_scan_call_recordings(dir);
		dispatch_async(dispatch_get_main_queue(), ^{
			__strong typeof(self) ss = weakSelf;
			if (!ss) return;
			ss->_cfg = c;
			ss->_shmOnline = shmOk;
			ss->_recording = rec;
			ss->_manualRec = man;
			ss->_recApp = app ?: @"";
			ss->_recStartEpoch = stEp;
			ss->_items = list;
			[ss _applyUI];
		});
	});
}

- (void)_runCtl:(NSArray<NSString *> *)args
{
	__weak typeof(self) weakSelf = self;
	dispatch_async(_ioQueue, ^{
		(void)rmc_spawn_callrecctl(args);
		usleep(220000);
		dispatch_async(dispatch_get_main_queue(), ^{
			__strong typeof(self) ss = weakSelf;
			if (ss) [ss _refreshFromServer];
		});
	});
}

- (void)_applyUI
{
	if (_recording) {
		double elapsed = (_recStartEpoch > 0) ? MAX(0.0, (double)(time(NULL) - _recStartEpoch)) : 0.0;
		NSString *src = rmc_callrec_source_zh(_recApp.length > 0 ? _recApp : (_manualRec ? @"manual" : @"voip"));
		_heroStateLbl.text = [NSString stringWithFormat:@"正在录音 · %@ %@", src, rmc_callrec_fmt_dur(elapsed)];
		_heroDot.backgroundColor = rmc_crimson();
		rmc_update_glass_button(_manualBtn, @"停止并保存录音",
		    rmc_symbol(@"stop.circle.fill", @"stop.fill", 15.0, UIImageSymbolWeightBold),
		    14.5, YES, [UIColor whiteColor], rmc_crimson(), 20.0, YES, UIControlContentHorizontalAlignmentCenter);
	} else if (_cfg.enabled) {
		_heroStateLbl.text = @"待命监听中";
		_heroDot.backgroundColor = rmc_silver();
		rmc_update_glass_button(_manualBtn, @"开始手动录音",
		    rmc_symbol(@"record.circle", @"mic.fill", 15.0, UIImageSymbolWeightBold),
		    14.5, YES, [UIColor whiteColor], rmc_crimson(), 20.0, YES, UIControlContentHorizontalAlignmentCenter);
	} else {
		_heroStateLbl.text = @"自动录音未开启";
		_heroDot.backgroundColor = [UIColor colorWithWhite:0.45 alpha:1.0];
		rmc_update_glass_button(_manualBtn, @"开始手动录音",
		    rmc_symbol(@"record.circle", @"mic.fill", 15.0, UIImageSymbolWeightBold),
		    14.5, NO, [UIColor whiteColor], rmc_crimson(), 20.0, YES, UIControlContentHorizontalAlignmentCenter);
	}

	_heroSubLbl.text = [NSString stringWithFormat:@"%@ · %@ · AAC-LC 48 kHz",
	    _shmOnline ? @"RedwoodAudio 链路在线" : @"音频链路未连接",
	    _cfg.stereo ? @"双轨立体声" : @"单声道混音"];

	if (_masterSw.isOn != (_cfg.enabled != 0)) {
		[_masterSw setOn:(_cfg.enabled != 0) animated:YES];
	}
	for (int i = 0; i < RW_APP_COUNT; i++) {
		BOOL on = ((_cfg.app_mask & RW_APP_BIT(i)) != 0u);
		if (_appSwitches[i].isOn != on) {
			[_appSwitches[i] setOn:on animated:YES];
		}
	}

	[_modeTiles[0] setTileSelected:(_cfg.stereo != 0) accent:rmc_crimson()];
	[_modeTiles[1] setTileSelected:(_cfg.stereo == 0) accent:rmc_crimson()];

	static const int kRetVals[4] = { 7, 30, 90, 0 };
	for (int i = 0; i < 4; i++) {
		[_retTiles[i] setTileSelected:((int)_cfg.retention_days == kRetVals[i]) accent:rmc_crimson()];
	}
	static const int kMinVals[3] = { 3, 5, 10 };
	for (int i = 0; i < 3; i++) {
		[_minTiles[i] setTileSelected:((int)_cfg.min_duration_s == kMinVals[i]) accent:rmc_crimson()];
	}

	_listHeaderLbl.text = [NSString stringWithFormat:@"通话录音记录（共 %lu 条）", (unsigned long)_items.count];
	NSMutableString *sig = [NSMutableString stringWithFormat:@"%@|", _playingPath ?: @""];
	for (RMCCallRecItem *it in _items) {
		[sig appendFormat:@"%@:%llu;", it.fileName, it.sizeBytes];
	}
	if (![sig isEqualToString:_itemsSig]) {
		_itemsSig = sig;
		[self _rebuildRecordingsList];
	}
}

- (void)_rebuildRecordingsList
{
	for (UIView *sub in [_listStack.arrangedSubviews copy]) {
		[_listStack removeArrangedSubview:sub];
		[sub removeFromSuperview];
	}
	_activeScrub = nil;
	_activeTimeLbl = nil;

	if (_items.count == 0) {
		RMCGlassCard *empty = rmc_make_cockpit_card(16.0, nil);
		UILabel *lbl = [[UILabel alloc] init];
		lbl.translatesAutoresizingMaskIntoConstraints = NO;
		lbl.text = @"暂无通话录音，开启总开关后接听通话将自动保存，也可点上方手动录音测试。";
		lbl.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
		lbl.textColor = [UIColor colorWithWhite:0.58 alpha:1.0];
		lbl.textAlignment = NSTextAlignmentCenter;
		lbl.numberOfLines = 0;
		[empty.contentView addSubview:lbl];
		[NSLayoutConstraint activateConstraints:@[
			[lbl.topAnchor constraintEqualToAnchor:empty.contentView.topAnchor constant:20],
			[lbl.bottomAnchor constraintEqualToAnchor:empty.contentView.bottomAnchor constant:-20],
			[lbl.leadingAnchor constraintEqualToAnchor:empty.contentView.leadingAnchor constant:16],
			[lbl.trailingAnchor constraintEqualToAnchor:empty.contentView.trailingAnchor constant:-16],
		]];
		[_listStack addArrangedSubview:empty];
		return;
	}

	for (NSUInteger i = 0; i < _items.count; i++) {
		RMCCallRecItem *it = _items[i];
		BOOL isPlayingThis = (_playingPath != nil && [_playingPath isEqualToString:it.fullPath]);
		RMCGlassCard *card = rmc_make_cockpit_card(16.0, isPlayingThis ? [rmc_crimson() colorWithAlphaComponent:0.24] : nil);

		UIStackView *vStack = [[UIStackView alloc] init];
		vStack.translatesAutoresizingMaskIntoConstraints = NO;
		vStack.axis = UILayoutConstraintAxisVertical;
		vStack.spacing = 8.0;
		[card.contentView addSubview:vStack];
		[NSLayoutConstraint activateConstraints:@[
			[vStack.topAnchor constraintEqualToAnchor:card.contentView.topAnchor constant:12],
			[vStack.bottomAnchor constraintEqualToAnchor:card.contentView.bottomAnchor constant:-12],
			[vStack.leadingAnchor constraintEqualToAnchor:card.contentView.leadingAnchor constant:14],
			[vStack.trailingAnchor constraintEqualToAnchor:card.contentView.trailingAnchor constant:-14],
		]];

		UIView *topRow = [[UIView alloc] init];
		topRow.translatesAutoresizingMaskIntoConstraints = NO;

		UILabel *pill = [[UILabel alloc] init];
		pill.translatesAutoresizingMaskIntoConstraints = NO;
		pill.text = [NSString stringWithFormat:@"  %@  ", it.sourceLabel];
		pill.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightBold];
		pill.textColor = [UIColor colorWithRed:0.96 green:0.58 blue:0.62 alpha:1.0];
		pill.backgroundColor = [UIColor colorWithRed:0.73 green:0.09 blue:0.13 alpha:0.24];
		pill.layer.cornerRadius = 6.0;
		pill.clipsToBounds = YES;

		UILabel *timeLbl = [[UILabel alloc] init];
		timeLbl.translatesAutoresizingMaskIntoConstraints = NO;
		timeLbl.text = it.timeLabel;
		timeLbl.font = [UIFont monospacedDigitSystemFontOfSize:14.0 weight:UIFontWeightSemibold];
		timeLbl.textColor = [UIColor whiteColor];

		UILabel *metaLbl = [[UILabel alloc] init];
		metaLbl.translatesAutoresizingMaskIntoConstraints = NO;
		metaLbl.text = [NSString stringWithFormat:@"%@ · %@", rmc_callrec_fmt_dur(it.durationSec), rmc_callrec_fmt_size(it.sizeBytes)];
		metaLbl.font = [UIFont monospacedDigitSystemFontOfSize:11.5 weight:UIFontWeightMedium];
		metaLbl.textColor = [UIColor colorWithWhite:0.60 alpha:1.0];

		UIButton *playBtn = rmc_make_glass_button(nil,
		    rmc_symbol(isPlayingThis ? @"pause.fill" : @"play.fill", @"play.fill", 13.0, UIImageSymbolWeightBold),
		    12.0, isPlayingThis, [UIColor whiteColor], isPlayingThis ? rmc_crimson() : nil, 16.0, YES,
		    UIControlContentHorizontalAlignmentCenter);
		playBtn.tag = (NSInteger)i;
		[playBtn addTarget:self action:@selector(_playTap:) forControlEvents:UIControlEventTouchUpInside];

		UIButton *shareBtn = rmc_make_glass_button(nil,
		    rmc_symbol(@"square.and.arrow.up", @"square.and.arrow.up", 13.0, UIImageSymbolWeightSemibold),
		    12.0, NO, rmc_silver(), nil, 16.0, YES,
		    UIControlContentHorizontalAlignmentCenter);
		shareBtn.tag = (NSInteger)i;
		[shareBtn addTarget:self action:@selector(_shareTap:) forControlEvents:UIControlEventTouchUpInside];

		UIButton *delBtn = rmc_make_glass_button(nil,
		    rmc_symbol(@"trash", @"xmark", 13.0, UIImageSymbolWeightSemibold),
		    12.0, NO, gs5_crimson_text(), nil, 16.0, YES,
		    UIControlContentHorizontalAlignmentCenter);
		delBtn.tag = (NSInteger)i;
		[delBtn addTarget:self action:@selector(_deleteTap:) forControlEvents:UIControlEventTouchUpInside];

		[topRow addSubview:pill];
		[topRow addSubview:timeLbl];
		[topRow addSubview:metaLbl];
		[topRow addSubview:playBtn];
		[topRow addSubview:shareBtn];
		[topRow addSubview:delBtn];
		[NSLayoutConstraint activateConstraints:@[
			[topRow.heightAnchor constraintEqualToConstant:44],
			[pill.leadingAnchor constraintEqualToAnchor:topRow.leadingAnchor],
			[pill.topAnchor constraintEqualToAnchor:topRow.topAnchor constant:2],
			[pill.heightAnchor constraintEqualToConstant:20],
			[timeLbl.leadingAnchor constraintEqualToAnchor:pill.trailingAnchor constant:8],
			[timeLbl.centerYAnchor constraintEqualToAnchor:pill.centerYAnchor],
			[metaLbl.leadingAnchor constraintEqualToAnchor:topRow.leadingAnchor],
			[metaLbl.bottomAnchor constraintEqualToAnchor:topRow.bottomAnchor constant:-1],
			[delBtn.trailingAnchor constraintEqualToAnchor:topRow.trailingAnchor],
			[delBtn.centerYAnchor constraintEqualToAnchor:topRow.centerYAnchor],
			[delBtn.widthAnchor constraintEqualToConstant:34],
			[delBtn.heightAnchor constraintEqualToConstant:34],
			[shareBtn.trailingAnchor constraintEqualToAnchor:delBtn.leadingAnchor constant:-6],
			[shareBtn.centerYAnchor constraintEqualToAnchor:topRow.centerYAnchor],
			[shareBtn.widthAnchor constraintEqualToConstant:34],
			[shareBtn.heightAnchor constraintEqualToConstant:34],
			[playBtn.trailingAnchor constraintEqualToAnchor:shareBtn.leadingAnchor constant:-6],
			[playBtn.centerYAnchor constraintEqualToAnchor:topRow.centerYAnchor],
			[playBtn.widthAnchor constraintEqualToConstant:34],
			[playBtn.heightAnchor constraintEqualToConstant:34],
		]];
		[vStack addArrangedSubview:topRow];

		if (isPlayingThis) {
			UIView *pRow = [[UIView alloc] init];
			pRow.translatesAutoresizingMaskIntoConstraints = NO;
			UISlider *sl = [[UISlider alloc] init];
			sl.translatesAutoresizingMaskIntoConstraints = NO;
			sl.minimumValue = 0.0f;
			sl.maximumValue = MAX(0.1f, (float)(_player.duration > 0.0 ? _player.duration : it.durationSec));
			sl.value = (float)_player.currentTime;
			sl.minimumTrackTintColor = rmc_crimson();
			sl.maximumTrackTintColor = [UIColor colorWithWhite:1.0 alpha:0.18];
			[sl addTarget:self action:@selector(_scrubBegin) forControlEvents:UIControlEventTouchDown];
			[sl addTarget:self action:@selector(_scrubMoved:) forControlEvents:UIControlEventValueChanged];
			[sl addTarget:self action:@selector(_scrubEnd:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
			UILabel *tl = [[UILabel alloc] init];
			tl.translatesAutoresizingMaskIntoConstraints = NO;
			tl.font = [UIFont monospacedDigitSystemFontOfSize:11.0 weight:UIFontWeightMedium];
			tl.textColor = rmc_silver();
			tl.textAlignment = NSTextAlignmentRight;
			tl.text = rmc_callrec_fmt_dur(_player.currentTime);
			[pRow addSubview:sl];
			[pRow addSubview:tl];
			[NSLayoutConstraint activateConstraints:@[
				[pRow.heightAnchor constraintEqualToConstant:28],
				[sl.leadingAnchor constraintEqualToAnchor:pRow.leadingAnchor],
				[sl.centerYAnchor constraintEqualToAnchor:pRow.centerYAnchor],
				[sl.trailingAnchor constraintEqualToAnchor:tl.leadingAnchor constant:-10],
				[tl.trailingAnchor constraintEqualToAnchor:pRow.trailingAnchor],
				[tl.centerYAnchor constraintEqualToAnchor:pRow.centerYAnchor],
				[tl.widthAnchor constraintEqualToConstant:44],
			]];
			_activeScrub = sl;
			_activeTimeLbl = tl;
			[vStack addArrangedSubview:pRow];
		}

		[_listStack addArrangedSubview:card];
	}
}

/* ---- Actions ---- */

- (void)_masterChanged:(UISwitch *)sw
{
	rmc_haptic(UIImpactFeedbackStyleMedium);
	_cfg.enabled = sw.isOn ? 1 : 0;
	[self _applyUI];
	[self _runCtl:@[sw.isOn ? @"enable" : @"disable"]];
}

- (void)_manualTap
{
	rmc_haptic(UIImpactFeedbackStyleHeavy);
	BOOL stop = _recording;
	_recording = !stop;
	_manualRec = !stop;
	if (!stop) {
		_recApp = @"manual";
		_recStartEpoch = time(NULL);
	}
	[self _applyUI];
	[self _runCtl:@[stop ? @"manual-stop" : @"manual-start"]];
}

- (void)_appSwitchChanged:(UISwitch *)sw
{
	int idx = (int)sw.tag;
	if (idx < 0 || idx >= RW_APP_COUNT) return;
	rmc_haptic(UIImpactFeedbackStyleLight);
	const char *name = rw_callrec_app_name((enum rw_callrec_app)idx);
	if (sw.isOn) _cfg.app_mask |= RW_APP_BIT(idx);
	else _cfg.app_mask &= ~RW_APP_BIT(idx);
	[self _runCtl:@[@"app", [NSString stringWithUTF8String:name], sw.isOn ? @"1" : @"0"]];
}

- (void)_modeTileTap:(RMCTileButton *)sender
{
	rmc_haptic(UIImpactFeedbackStyleLight);
	BOOL stereo = (sender.tag == 0);
	_cfg.stereo = stereo ? 1 : 0;
	[self _applyUI];
	[self _runCtl:@[@"mode", stereo ? @"stereo" : @"mono"]];
}

- (void)_retTileTap:(RMCTileButton *)sender
{
	rmc_haptic(UIImpactFeedbackStyleLight);
	_cfg.retention_days = (uint32_t)sender.tag;
	[self _applyUI];
	[self _runCtl:@[@"retention", [NSString stringWithFormat:@"%ld", (long)sender.tag]]];
}

- (void)_minTileTap:(RMCTileButton *)sender
{
	rmc_haptic(UIImpactFeedbackStyleLight);
	_cfg.min_duration_s = (uint32_t)sender.tag;
	[self _applyUI];
	[self _runCtl:@[@"min-duration", [NSString stringWithFormat:@"%ld", (long)sender.tag]]];
}

- (void)_playTap:(UIButton *)sender
{
	NSInteger idx = sender.tag;
	if (idx < 0 || (NSUInteger)idx >= _items.count) return;
	RMCCallRecItem *it = _items[(NSUInteger)idx];
	rmc_haptic(UIImpactFeedbackStyleLight);

	if (_playingPath != nil && [_playingPath isEqualToString:it.fullPath]) {
		if (_player.isPlaying) {
			[_player pause];
			[_playTimer invalidate];
			_playTimer = nil;
		} else {
			[_player play];
			[self _startPlayTimer];
		}
		_itemsSig = nil;
		[self _applyUI];
		return;
	}

	[self _stopPlayback];
	NSError *err = nil;
	AVAudioSession *sess = [AVAudioSession sharedInstance];
	[sess setCategory:AVAudioSessionCategoryPlayback error:&err];
	[sess setActive:YES error:&err];
	_player = [[AVAudioPlayer alloc] initWithContentsOfURL:[NSURL fileURLWithPath:it.fullPath] error:&err];
	if (_player == nil || err != nil) {
		_player = nil;
		return;
	}
	_player.delegate = self;
	_playingPath = [it.fullPath copy];
	[_player prepareToPlay];
	[_player play];
	[self _startPlayTimer];
	_itemsSig = nil;
	[self _applyUI];
}

- (void)_startPlayTimer
{
	[_playTimer invalidate];
	__weak typeof(self) weakSelf = self;
	_playTimer = [NSTimer scheduledTimerWithTimeInterval:0.15 repeats:YES block:^(NSTimer *timer) {
		(void)timer;
		__strong typeof(self) ss = weakSelf;
		if (!ss || ss->_player == nil || ss->_scrubbing) return;
		if (ss->_activeScrub) ss->_activeScrub.value = (float)ss->_player.currentTime;
		if (ss->_activeTimeLbl) ss->_activeTimeLbl.text = rmc_callrec_fmt_dur(ss->_player.currentTime);
	}];
}

- (void)_stopPlayback
{
	[_playTimer invalidate];
	_playTimer = nil;
	if (_player != nil) {
		[_player stop];
		_player = nil;
	}
	_playingPath = nil;
}

- (void)_scrubBegin { _scrubbing = YES; }
- (void)_scrubMoved:(UISlider *)sl
{
	if (_activeTimeLbl) _activeTimeLbl.text = rmc_callrec_fmt_dur(sl.value);
}
- (void)_scrubEnd:(UISlider *)sl
{
	_scrubbing = NO;
	if (_player != nil) _player.currentTime = sl.value;
}

- (void)audioPlayerDidFinishPlaying:(AVAudioPlayer *)player successfully:(BOOL)flag
{
	(void)player; (void)flag;
	[self _stopPlayback];
	_itemsSig = nil;
	[self _applyUI];
}

- (void)_shareTap:(UIButton *)sender
{
	NSInteger idx = sender.tag;
	if (idx < 0 || (NSUInteger)idx >= _items.count) return;
	RMCCallRecItem *it = _items[(NSUInteger)idx];
	NSURL *url = [NSURL fileURLWithPath:it.fullPath];
	UIActivityViewController *av = [[UIActivityViewController alloc] initWithActivityItems:@[url] applicationActivities:nil];
	[self presentViewController:av animated:YES completion:nil];
}

- (void)_deleteTap:(UIButton *)sender
{
	NSInteger idx = sender.tag;
	if (idx < 0 || (NSUInteger)idx >= _items.count) return;
	RMCCallRecItem *it = _items[(NSUInteger)idx];
	UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"删除录音"
	                                                            message:[NSString stringWithFormat:@"确认永久删除 %@（%@）？", it.sourceLabel, it.timeLabel]
	                                                     preferredStyle:UIAlertControllerStyleAlert];
	[ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
	__weak typeof(self) weakSelf = self;
	[ac addAction:[UIAlertAction actionWithTitle:@"删除" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *act) {
		(void)act;
		__strong typeof(self) ss = weakSelf;
		if (!ss) return;
		if (ss->_playingPath != nil && [ss->_playingPath isEqualToString:it.fullPath]) {
			[ss _stopPlayback];
		}
		ss->_itemsSig = nil;
		[ss _runCtl:@[@"delete", it.fileName]];
	}]];
	[self presentViewController:ac animated:YES completion:nil];
}

@end

/* ---- AppDelegate (Pure iOS 26 Liquid Glass UITabBarController) -------------------------------- */

@interface RMCAppDelegate : UIResponder <UIApplicationDelegate>
@property (strong, nonatomic) UIWindow *window;
- (void)presentGameSpaceLobby;
@end

@implementation RMCAppDelegate {
	int _lobbyEnterToken;
	__weak RMCGameSpaceLobbyViewController *_activeLobby;
	UITabBarController *_tabController;
	RMCGameSpaceViewController *_gameVC;
}

- (BOOL)_handleCustomURL:(NSURL *)url
{
	if (url == nil) return NO;
	if (![url.scheme.lowercaseString isEqualToString:@"redmagiccontrol"]) return NO;
	NSString *host = url.host.lowercaseString ?: @"";
	NSURLComponents *comps = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
	NSMutableDictionary<NSString *, NSString *> *query = [NSMutableDictionary dictionary];
	for (NSURLQueryItem *item in comps.queryItems) {
		if (item.name.length > 0 && item.value != nil) {
			query[item.name] = item.value;
		}
	}

	if ([host isEqualToString:@"gamespace"]) {
		BOOL skip = [query[@"skip"] isEqualToString:@"1"];
		NSString *screen = query[@"screen"];
		NSInteger initTab = [screen isEqualToString:@"cube"] ? 1 : 0;
		NSString *initModal = ([screen isEqualToString:@"add"] || [screen isEqualToString:@"edit"]) ? screen : nil;
		[self presentGameSpaceLobbySkipCeremony:skip initialTab:initTab initialModal:initModal];
		return YES;
	}
	if ([host isEqualToString:@"tab"]) {
		NSString *path = [url.path stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"/"]];
		NSInteger idx = [path integerValue];
		if (idx < 0 || idx > 4) idx = 0;
		BOOL openAdd = [query[@"add"] isEqualToString:@"1"];
		void (^switchBlock)(void) = ^{
			if (self->_tabController != nil) {
				self->_tabController.selectedIndex = (NSUInteger)idx;
			}
			if (idx == 3 && openAdd && self->_gameVC != nil) {
				dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(160 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
					if (self->_gameVC.presentedViewController == nil) {
						[self->_gameVC openAddGameModal];
					}
				});
			}
		};
		if (self.window.rootViewController.presentedViewController != nil) {
			_activeLobby = nil;
			[self.window.rootViewController dismissViewControllerAnimated:NO completion:^{
				gs_request_orientation(self.window.rootViewController, UIInterfaceOrientationMaskPortrait);
				switchBlock();
			}];
		} else {
			switchBlock();
		}
		return YES;
	}
	return NO;
}

- (UIViewController *)_topPresenter
{
	UIViewController *vc = self.window.rootViewController;
	while (vc.presentedViewController != nil) {
		vc = vc.presentedViewController;
	}
	return vc;
}

- (void)presentGameSpaceLobby
{
	[self presentGameSpaceLobbySkipCeremony:NO initialTab:0 initialModal:nil];
}

- (void)presentGameSpaceLobbySkipCeremony:(BOOL)skip initialTab:(NSInteger)initTab initialModal:(NSString *)initModal
{
	if (_activeLobby != nil && !_activeLobby.isBeingDismissed) {
		if (skip) {
			[_activeLobby dismissViewControllerAnimated:NO completion:^{
				self->_activeLobby = nil;
				[self presentGameSpaceLobbySkipCeremony:YES initialTab:initTab initialModal:initModal];
			}];
		}
		return;
	}
	UIViewController *top = [self _topPresenter];
	if (top == nil || [top isKindOfClass:[RMCGameSpaceLobbyViewController class]]) {
		return;
	}
	RMCGameSpaceLobbyViewController *lobby = [[RMCGameSpaceLobbyViewController alloc] init];
	lobby.skipCeremony = skip;
	lobby.initialTab = initTab;
	lobby.initialModal = initModal;
	__weak typeof(self) weakSelf = self;
	lobby.onDismiss = ^{
		__strong typeof(self) ss = weakSelf;
		if (ss) {
			ss->_activeLobby = nil;
			gs_request_orientation(ss.window.rootViewController, UIInterfaceOrientationMaskPortrait);
		}
	};
	_activeLobby = lobby;
	[top presentViewController:lobby animated:(!skip) completion:nil];
}

- (UIInterfaceOrientationMask)application:(UIApplication *)application supportedInterfaceOrientationsForWindow:(UIWindow *)window
{
	(void)application;
	(void)window;
	if (_activeLobby != nil && !_activeLobby.isBeingDismissed) {
		return UIInterfaceOrientationMaskLandscape;
	}
	return UIInterfaceOrientationMaskPortrait;
}

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions
{
	(void)application;
	_lobbyEnterToken = -1;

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
	_gameVC = gameVC;
	UINavigationController *gameNav = [[UINavigationController alloc] initWithRootViewController:gameVC];
	gameNav.navigationBar.prefersLargeTitles = YES;
	gameNav.tabBarItem = [[UITabBarItem alloc] initWithTitle:@"游戏"
	                                                   image:rmc_symbol(@"gamecontroller", @"play.circle", 19.0, UIImageSymbolWeightMedium)
	                                           selectedImage:rmc_symbol(@"gamecontroller.fill", @"play.circle.fill", 19.0, UIImageSymbolWeightSemibold)];

	RMCCallRecViewController *callRecVC = [[RMCCallRecViewController alloc] init];
	UINavigationController *callRecNav = [[UINavigationController alloc] initWithRootViewController:callRecVC];
	callRecNav.navigationBar.prefersLargeTitles = YES;
	callRecNav.tabBarItem = [[UITabBarItem alloc] initWithTitle:@"录音"
	                                                      image:rmc_symbol(@"waveform.circle", @"mic.circle", 19.0, UIImageSymbolWeightMedium)
	                                              selectedImage:rmc_symbol(@"waveform.circle.fill", @"mic.circle.fill", 19.0, UIImageSymbolWeightSemibold)];

	/*
	 * CRITICAL for iOS 26 Liquid Glass: do NOT override UITabBarAppearance,
	 * barTintColor, or backgroundImage on UITabBar. Linked with sdk=26.0,
	 * UIKit automatically renders the floating Liquid Glass pill tab bar.
	 */
	UITabBarController *tabs = [[UITabBarController alloc] init];
	tabs.viewControllers = @[perfNav, fanNav, rgbNav, gameNav, callRecNav];
	_tabController = tabs;
	self.window.rootViewController = tabs;
	[self.window makeKeyAndVisible];

	[[RMCDataStore shared] startForegroundPolling];

	__weak typeof(self) weakSelf = self;
	notify_register_dispatch(RW_NOTIFY_GS_LOBBY_ENTER, &_lobbyEnterToken, dispatch_get_main_queue(), ^(int token) {
		(void)token;
		__strong typeof(self) ss = weakSelf;
		if (ss && [UIApplication sharedApplication].applicationState == UIApplicationStateActive) {
			[ss presentGameSpaceLobby];
		}
	});

	NSURL *launchURL = launchOptions[UIApplicationLaunchOptionsURLKey];
	if (launchURL != nil) {
		dispatch_async(dispatch_get_main_queue(), ^{
			[self _handleCustomURL:launchURL];
		});
	}
	return YES;
}

- (BOOL)application:(UIApplication *)application openURL:(NSURL *)url options:(NSDictionary<UIApplicationOpenURLOptionsKey, id> *)options
{
	(void)application;
	(void)options;
	return [self _handleCustomURL:url];
}

- (void)dealloc
{
	if (_lobbyEnterToken >= 0) {
		notify_cancel(_lobbyEnterToken);
		_lobbyEnterToken = -1;
	}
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
