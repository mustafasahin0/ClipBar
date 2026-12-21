#import "CBStatusDisplay.h"
#import <QuartzCore/QuartzCore.h>
#include <math.h>

@implementation CBStatusDisplayView {
    CGImageRef _normalIcon;
    CGImageRef _pausedIcon;
    CGImageRef _flashIcon;
    CGFloat    _scale;
    BOOL       _lastDark;
    BOOL       _paused;
    BOOL       _flashing;
    uint64_t   _flashToken;
}

- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.wantsLayer = YES;
        self.layer.contentsGravity = kCAGravityCenter;
        _scale = 2.0;
        _lastDark = NO;
        [self rebuildIconsForce:YES];
    }
    return self;
}

- (void)dealloc {
    if (_normalIcon) CGImageRelease(_normalIcon);
    if (_pausedIcon) CGImageRelease(_pausedIcon);
    if (_flashIcon)  CGImageRelease(_flashIcon);
}

- (NSView *)hitTest:(NSPoint)point { (void)point; return nil; }

- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    [self rebuildIconsForce:NO];
}

- (void)viewDidChangeBackingProperties {
    [super viewDidChangeBackingProperties];
    CGFloat s = self.window.backingScaleFactor;
    if (s >= 1.0 && fabs(s - _scale) > 0.01) {
        _scale = s;
        [self rebuildIconsForce:YES];
    }
}

- (CGImageRef)renderClipboardIconDark:(BOOL)isDark paused:(BOOL)paused accent:(BOOL)accent {
    CGFloat w = 22.0;
    CGFloat h = 22.0;
    size_t pxW = (size_t)ceil(w * _scale);
    size_t pxH = (size_t)ceil(h * _scale);

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, pxW, pxH, 8, pxW * 4, cs,
                                             (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs);
    if (!ctx) return NULL;

    CGContextScaleCTM(ctx, _scale, _scale);
    CGContextSetAllowsAntialiasing(ctx, true);
    CGContextSetShouldAntialias(ctx, true);

    CGFloat alpha = paused ? 0.45 : (isDark ? 0.94 : 0.86);
    if (accent) {
        CGContextSetRGBStrokeColor(ctx, 0.19, isDark ? 0.82 : 0.70, 0.35, 1.0);
        CGContextSetRGBFillColor(ctx,   0.19, isDark ? 0.82 : 0.70, 0.35, 1.0);
    } else {
        CGFloat c = isDark ? 1.0 : 0.0;
        CGContextSetRGBStrokeColor(ctx, c, c, c, alpha);
        CGContextSetRGBFillColor(ctx,   c, c, c, alpha);
    }

    CGContextSetLineWidth(ctx, 1.35);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);

    // Outer clipboard board (centered in 22x22)
    CGRect board = CGRectMake(5.5, 3.5, 11.0, 13.5);
    CGPathRef bp = CGPathCreateWithRoundedRect(board, 2.2, 2.2, NULL);
    CGContextAddPath(ctx, bp);
    CGContextStrokePath(ctx);
    CGPathRelease(bp);

    // Top metal clip tab (clears board top behind it cleanly)
    CGRect clipTab = CGRectMake(8.2, 15.4, 5.6, 2.6);
    CGContextSaveGState(ctx);
    CGContextSetBlendMode(ctx, kCGBlendModeClear);
    CGContextFillRect(ctx, CGRectInset(clipTab, -0.8, -0.4));
    CGContextRestoreGState(ctx);

    CGPathRef cp = CGPathCreateWithRoundedRect(clipTab, 1.1, 1.1, NULL);
    CGContextAddPath(ctx, cp);
    CGContextFillPath(ctx);
    CGPathRelease(cp);

    if (accent) {
        // Crisp checkmark inside clipboard on copy capture
        CGContextSetLineWidth(ctx, 1.45);
        CGContextMoveToPoint(ctx, 8.4, 9.8);
        CGContextAddLineToPoint(ctx, 10.3, 7.9);
        CGContextAddLineToPoint(ctx, 13.9, 11.7);
        CGContextStrokePath(ctx);
    } else if (paused) {
        // Pause bars inside clipboard
        CGContextSetLineWidth(ctx, 1.5);
        CGContextMoveToPoint(ctx, 9.6, 7.5);
        CGContextAddLineToPoint(ctx, 9.6, 12.2);
        CGContextMoveToPoint(ctx, 12.4, 7.5);
        CGContextAddLineToPoint(ctx, 12.4, 12.2);
        CGContextStrokePath(ctx);
    } else {
        // Two crisp document lines inside clipboard
        CGContextSetLineWidth(ctx, 1.2);
        CGContextMoveToPoint(ctx, 8.2, 11.6);
        CGContextAddLineToPoint(ctx, 13.8, 11.6);
        CGContextMoveToPoint(ctx, 8.2, 8.6);
        CGContextAddLineToPoint(ctx, 12.2, 8.6);
        CGContextStrokePath(ctx);
    }

    CGImageRef img = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    return img;
}

- (void)applyActiveLayerContents {
    CGImageRef active = _flashing ? _flashIcon : (_paused ? _pausedIcon : _normalIcon);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.layer.contentsScale = _scale;
    self.layer.contents = (__bridge id)active;
    [CATransaction commit];
}

- (void)rebuildIconsForce:(BOOL)force {
    NSAppearance *app = self.effectiveAppearance ?: [NSAppearance currentDrawingAppearance];
    NSAppearanceName best = [app bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]];
    BOOL isDark = [best isEqualToString:NSAppearanceNameDarkAqua];
    if (!force && isDark == _lastDark && _normalIcon != NULL) {
        return;
    }
    _lastDark = isDark;

    CGFloat s = self.window.backingScaleFactor;
    if (s >= 1.0) _scale = s;

    CGImageRef n = [self renderClipboardIconDark:isDark paused:NO accent:NO];
    CGImageRef p = [self renderClipboardIconDark:isDark paused:YES accent:NO];
    CGImageRef f = [self renderClipboardIconDark:isDark paused:NO accent:YES];

    if (_normalIcon) CGImageRelease(_normalIcon);
    if (_pausedIcon) CGImageRelease(_pausedIcon);
    if (_flashIcon)  CGImageRelease(_flashIcon);
    _normalIcon = n;
    _pausedIcon = p;
    _flashIcon  = f;

    [self applyActiveLayerContents];
}

- (void)setPaused:(BOOL)paused {
    if (_paused == paused) return;
    _paused = paused;
    _flashing = NO;
    [self applyActiveLayerContents];
}

- (void)flashCaptured {
    if ([NSWorkspace sharedWorkspace].accessibilityDisplayShouldReduceMotion) return;
    _flashing = YES;
    uint64_t tok = ++_flashToken;
    [self applyActiveLayerContents];

    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(420 * NSEC_PER_MSEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || s->_flashToken != tok) return;
        s->_flashing = NO;
        [s applyActiveLayerContents];
    });
}

@end
