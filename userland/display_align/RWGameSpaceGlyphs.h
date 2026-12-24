#pragma once

/* Monochrome masks in a 24-unit grid. The action order is specified at the call site. */
typedef enum {
    GSBlade, GSInfo, GSSpeaker, GSWatch, GSMute, GSPrism, GSDisplay, GSGuard, GSRefresh, GSExit,
    GSHome, GSClose, GSFold, GSSun, GSEco, GSBalance, GSRise, GSDiablo
} RWGSGlyph;

static void rw_gs_polygon(CGContextRef c, const CGPoint *points, size_t count)
{
    CGContextAddLines(c, points, count);
    CGContextClosePath(c);
    CGContextFillPath(c);
}

static void rw_gs_draw_glyph(CGContextRef c, RWGSGlyph glyph)
{
#define GS_FILL(...) rw_gs_polygon(c, (const CGPoint[]){__VA_ARGS__}, sizeof((const CGPoint[]){__VA_ARGS__}) / sizeof(CGPoint))
    CGContextSetLineWidth(c, 2.4);
    CGContextSetLineJoin(c, kCGLineJoinMiter);
    switch (glyph) {
    case GSBlade:
        CGContextTranslateCTM(c, 12, 12);
        for (int i = 0; i < 6; i++) {
            CGContextMoveToPoint(c, -1, -1);
            CGContextAddCurveToPoint(c, -6, -4, -4, -10, 1, -11);
            CGContextAddCurveToPoint(c, 5, -11, 5, -8, 3, -7);
            CGContextAddCurveToPoint(c, 1, -6, 0, -4, 1, -1);
            CGContextFillPath(c);
            CGContextRotateCTM(c, M_PI / 3);
        }
        CGContextFillEllipseInRect(c, CGRectMake(-2,-2,4,4));
        break;
    case GSInfo:
        CGContextStrokeRect(c, CGRectMake(2,3,20,15));
        CGContextFillRect(c, CGRectMake(8,20,8,2));
        CGContextMoveToPoint(c, 3, 11);
        CGContextAddLineToPoint(c, 8, 11);
        CGContextAddLineToPoint(c, 10, 7);
        CGContextAddLineToPoint(c, 13, 14);
        CGContextAddLineToPoint(c, 16, 10);
        CGContextAddLineToPoint(c, 21, 10);
        CGContextStrokePath(c);
        break;
    case GSWatch:
        CGContextStrokeEllipseInRect(c, CGRectMake(3,5,18,17));
        CGContextFillRect(c, CGRectMake(9,0,6,2.5));
        GS_FILL({18,5},{21,2},{23,4},{20,7});
        GS_FILL({10.8,8},{13.2,8},{13.2,13},{16,16},{14.5,17.5},{10.8,14});
        break;
    case GSSpeaker:
        GS_FILL({1,9},{5,9},{12,3},{12,21},{5,15},{1,15});
        for (int i = 0; i < 2; i++) {
            CGContextAddArc(c, 11, 12, 6+i*4, -0.80, 0.80, 0);
            CGContextStrokePath(c);
        }
        break;
    case GSMute:
        GS_FILL({1,9},{5,9},{12,3},{12,21},{5,15},{1,15});
        GS_FILL({14,10},{16,8},{18.5,10.5},{21,8},{23,10},{20.5,12.5},{23,15},{21,17},{18.5,14.5},{16,17},{14,15},{16.5,12.5});
        break;
    case GSPrism:
        GS_FILL({12,1},{22,7},{12,13},{2,7});
        GS_FILL({2,10},{12,16},{22,10},{22,13},{12,19},{2,13});
        GS_FILL({3,16},{12,21},{21,16},{21,18},{12,23},{3,18});
        break;
    case GSDisplay:
        for (int i = 0; i < 2; i++) {
            GS_FILL({1,4},{10,4},{10,7},{4,7},{4,17},{10,17},{10,20},{1,20});
            CGContextTranslateCTM(c, 24, 24);
            CGContextRotateCTM(c, M_PI);
        }
        GS_FILL({6,9},{18,9},{18,15},{6,15});
        break;
    case GSGuard:
        CGContextMoveToPoint(c, 12, 2);
        CGContextAddLineToPoint(c, 21, 5);
        CGContextAddCurveToPoint(c, 21, 14, 20, 17, 12, 22);
        CGContextAddCurveToPoint(c, 4, 17, 3, 14, 3, 5);
        CGContextClosePath(c);
        CGContextStrokePath(c);
        GS_FILL({8,8},{11,8},{11,15},{8,15});
        GS_FILL({13,8},{16,8},{16,15},{13,15});
        break;
    case GSRefresh:
        for (int i = 0; i < 2; i++) {
            CGContextAddArc(c, 12, 12, 8.5, 3.28, 5.84, 0);
            CGContextStrokePath(c);
            GS_FILL({22,3},{22,11},{14,11});
            CGContextTranslateCTM(c, 24, 24);
            CGContextRotateCTM(c, M_PI);
        }
        break;
    case GSExit:
        GS_FILL({2,2},{13,2},{13,5},{5,5},{5,19},{13,19},{13,22},{2,22});
        GS_FILL({9,10.5},{16,10.5},{16,6},{23,12},{16,18},{16,13.5},{9,13.5});
        break;
    case GSHome:
        GS_FILL({1,11},{12,1},{23,11},{20,11},{20,21},{14,21},{14,15},{10,15},{10,21},{4,21},{4,11});
        break;
    case GSClose:
        CGContextTranslateCTM(c, 12, 12);
        CGContextRotateCTM(c, M_PI / 4);
        CGContextFillRect(c, CGRectMake(-11,-1.8,22,3.6));
        CGContextFillRect(c, CGRectMake(-1.8,-11,3.6,22));
        break;
    case GSFold:
        GS_FILL({1,7},{6,7},{12,13},{18,7},{23,7},{12,19});
        break;
    case GSSun:
        CGContextTranslateCTM(c, 12, 12);
        CGContextFillEllipseInRect(c, CGRectMake(-5,-5,10,10));
        for (int i = 0; i < 8; i++) {
            CGContextFillRect(c, CGRectMake(-1,-11,2,4));
            CGContextRotateCTM(c, M_PI / 4);
        }
        break;
    case GSEco:
        GS_FILL({2,7},{21,3},{14,10},{6,11},{18,11},{12,16},{8,16},{11,21});
        break;
    case GSBalance:
        GS_FILL({1,7},{12,2},{23,7},{12,12});
        GS_FILL({1,11},{12,16},{23,11},{23,16},{12,22},{1,16});
        break;
    case GSRise:
        GS_FILL({11,1},{21,1},{13,10},{20,10},{5,23},{10,13},{4,13});
        break;
    case GSDiablo:
        GS_FILL({1,2},{8,9},{12,5},{16,9},{23,2},{20,14},{12,23},{4,14},{11,16});
        break;
    }
#undef GS_FILL
}

static UIImage *rw_gs_glyph(RWGSGlyph glyph, CGFloat side)
{
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side, side)];
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGContextRef c = context.CGContext;
        CGContextScaleCTM(c, side / 24, side / 24);
        CGContextSetGrayFillColor(c, 1, 1);
        CGContextSetGrayStrokeColor(c, 1, 1);
        rw_gs_draw_glyph(c, glyph);
    }];
    return [image imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

/* Joined, squared strokes for the two frequency readouts. */
static void rw_gs_digit(CGContextRef c, unichar ch)
{
    static const unsigned char segments[10] = {
        0x3f, 0x06, 0x5b, 0x4f, 0x66, 0x6d, 0x7d, 0x07, 0x7f, 0x6f
    };
    static const CGRect strokes[] = {
        {{0,0},{17,4}}, {{13,0},{4,11}}, {{13,10},{4,11}},
        {{0,17},{17,4}}, {{0,10},{4,11}}, {{0,0},{4,11}}, {{0,8.5},{17,4}}
    };
    if (ch == '.') {
        CGContextFillRect(c, CGRectMake(0,17,4,4));
    } else if (ch == '1') {
        const CGPoint one[] = {{0,2},{8,0},{8,21},{3.5,21},{3.5,5},{0,6}};
        rw_gs_polygon(c, one, 6);
    } else {
        unsigned mask = ch >= '0' && ch <= '9' ? segments[ch - '0'] : 0x40;
        for (unsigned i = 0; i < 7; i++) {
            if (mask & (1u << i)) CGContextFillRect(c, strokes[i]);
        }
    }
}


// Keep a constant pitch even for 1. A narrower glyph must never move its neighbours.
static UIImage *rw_gs_number_image(unichar ch)
{
    static UIImage *images[12];
    int index = ch == '.' ? 10 : (ch >= '0' && ch <= '9' ? ch - '0' : 11);
    if (!images[index]) {
        CGSize size = CGSizeMake(ch == '.' ? 8 : 21, 24);
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size];
        images[index] = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            CGContextRef c = ctx.CGContext;
            CGContextSetGrayFillColor(c, 1, 1);
            CGContextTranslateCTM(c, ch == '1' ? 8 : 3.6, 1.5);
            CGContextConcatCTM(c, CGAffineTransformMake(1, 0, -0.15, 1, 0, 0));
            rw_gs_digit(c, ch);
        }];
    }
    return images[index];
}

@interface RWGSFrequencyLabel : UIView
@property(nonatomic, copy) NSString *text;
@end

@implementation RWGSFrequencyLabel {
    UIView *_slots[4];
    UIImageView *_current[4];
    UIImageView *_outgoing[4];
}
@synthesize text = _text;

- (void)setText:(NSString *)text
{
    if ([_text isEqualToString:text]) return;
    if (text.length > 4) text = @"--";
    BOOL roll = self.window && _text.length && ![_text isEqualToString:@"--"] &&
        ![text isEqualToString:@"--"] && !UIAccessibilityIsReduceMotionEnabled();
    CGFloat width = text.length * 20 - ([text containsString:@"."] ? 13 : 0);
    CGFloat x = CGRectGetMidX(self.bounds) + width / 2;
    // Index from the units end, so 998 -> 1000 still matches the correct columns.
    for (NSUInteger i = 0; i < 4; i++) {
        if (i >= text.length) {
            _slots[i].hidden = YES;
            continue;
        }
        unichar ch = [text characterAtIndex:text.length - 1 - i];
        CGFloat pitch = ch == '.' ? 7 : 20;
        CGRect frame = CGRectMake(x - pitch - 0.5, CGRectGetMidY(self.bounds) - 12, pitch + 1, 24);
        x -= pitch;
        if (!_slots[i]) {
            _slots[i] = [[UIView alloc] initWithFrame:frame];
            _slots[i].clipsToBounds = YES;
            _outgoing[i] = [[UIImageView alloc] initWithFrame:CGRectZero];
            _current[i] = [[UIImageView alloc] initWithFrame:CGRectZero];
            [_slots[i] addSubview:_outgoing[i]];
            [_slots[i] addSubview:_current[i]];
            [self addSubview:_slots[i]];
        }
        UIView *slot = _slots[i];
        slot.hidden = NO;
        slot.frame = frame;
        if (i < _text.length && [_text characterAtIndex:_text.length - 1 - i] == ch) continue;
        UIImageView *old = _outgoing[i], *next = _current[i];
        [old.layer removeAllAnimations];
        [next.layer removeAllAnimations];
        old.transform = next.transform = CGAffineTransformIdentity;
        old.frame = next.frame = slot.bounds;
        old.image = roll && i < _text.length ? next.image : nil;
        next.image = rw_gs_number_image(ch);
        if (old.image) {
            next.transform = CGAffineTransformMakeTranslation(0, 24);
            [UIView animateWithDuration:0.235 delay:i * 0.018
                options:UIViewAnimationOptionCurveEaseInOut | UIViewAnimationOptionAllowUserInteraction
                animations:^{
                    old.transform = CGAffineTransformMakeTranslation(0, -24);
                    next.transform = CGAffineTransformIdentity;
                } completion:nil];
        }
    }
    _text = [text copy];
    self.isAccessibilityElement = YES;
    self.accessibilityLabel = text;
}
@end
