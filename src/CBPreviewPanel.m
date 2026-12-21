#import "CBPreviewPanel.h"
#import <CoreText/CoreText.h>
#import <QuartzCore/QuartzCore.h>
#include <malloc/malloc.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static const CGFloat kCBPreviewW          = 360.0;
static const CGFloat kCBPreviewPad        = 12.0;
static const CGFloat kCBPreviewFooterH    = 66.0;
static const CGFloat kCBPreviewGap        = 8.0;
static const CGFloat kCBPreviewTextMaxH   = 252.0;
static const CGFloat kCBPreviewTextMinH   = 84.0;
static const CGFloat kCBPreviewImgMaxW    = 336.0;
static const CGFloat kCBPreviewImgMaxH    = 226.0;
static const CGFloat kCBPreviewImgMinH    = 120.0;
static const CGFloat kCBPreviewLineH      = 16.5;

@interface CBPreviewWindow : NSPanel
@end

@implementation CBPreviewWindow
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

// Helper: decode a PNG/image file and immediately downscale into a bounded CGImageRef
static CGImageRef cb_decode_bounded_image(NSString *path, size_t maxPxW, size_t maxPxH) {
    if (!path.length) return NULL;
    CGImageRef result = NULL;
    @autoreleasepool {
        NSData *data = [NSData dataWithContentsOfFile:path options:0 error:nil];
        if (data.length > 0 && data.length <= kCBMaxImageBytes) {
            NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithData:data];
            CGImageRef src = rep.CGImage;
            if (src) {
                size_t sw = CGImageGetWidth(src);
                size_t sh = CGImageGetHeight(src);
                if (sw > 0 && sh > 0) {
                    double sx = (double)maxPxW / (double)sw;
                    double sy = (double)maxPxH / (double)sh;
                    double sc = MIN(1.0, MIN(sx, sy));
                    size_t dw = (size_t)MAX(1.0, round((double)sw * sc));
                    size_t dh = (size_t)MAX(1.0, round((double)sh * sc));

                    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
                    CGContextRef ctx = CGBitmapContextCreate(NULL, dw, dh, 8, dw * 4, cs,
                                                             (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
                    CGColorSpaceRelease(cs);
                    if (ctx) {
                        CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
                        CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)dw, (CGFloat)dh), src);
                        result = CGBitmapContextCreateImage(ctx);
                        CGContextRelease(ctx);
                    }
                }
            }
        }
    }
    return result;
}

// =============================================================================
// CBPreviewView (Pure CPU CGBitmapContext -> CALayer.contents, zero Metal)
// =============================================================================

@implementation CBPreviewView {
    CBItem          _item;
    char           *_textCopy;
    BOOL            _autoPaste;
    CGImageRef      _image;
    int             _scrollLines;
    int             _totalVisualLines;
    int             _visibleVisualLines;
    double          _scrollAccum;
    BOOL            _pointerInside;
    NSTrackingArea *_trackingArea;
}

- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.wantsLayer = YES;
        memset(&_item, 0, sizeof(_item));
    }
    return self;
}

- (void)dealloc {
    if (_textCopy) {
        free(_textCopy);
        _textCopy = NULL;
    }
    if (_image) {
        CGImageRelease(_image);
        _image = NULL;
    }
}

- (BOOL)isOpaque { return NO; }
- (BOOL)pointerInside { return _pointerInside; }

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (_trackingArea) {
        [self removeTrackingArea:_trackingArea];
        _trackingArea = nil;
    }
    _trackingArea = [[NSTrackingArea alloc]
        initWithRect:self.bounds
             options:(NSTrackingMouseEnteredAndExited |
                      NSTrackingActiveAlways |
                      NSTrackingInVisibleRect)
               owner:self
            userInfo:nil];
    [self addTrackingArea:_trackingArea];
}

- (void)mouseEntered:(NSEvent *)event {
    (void)event;
    BOOL changed = !_pointerInside;
    _pointerInside = YES;
    if (changed && [self maxScrollOffset] > 0) {
        [self renderContents];
    }
    if (self.onPointerHoverChanged) {
        self.onPointerHoverChanged(YES);
    }
}

- (void)mouseExited:(NSEvent *)event {
    (void)event;
    BOOL changed = _pointerInside;
    _pointerInside = NO;
    if (changed && [self maxScrollOffset] > 0) {
        [self renderContents];
    }
    if (self.onPointerHoverChanged) {
        self.onPointerHoverChanged(NO);
    }
}

- (void)mouseDown:(NSEvent *)event {
    (void)event;
}

- (void)scrollWheel:(NSEvent *)event {
    if (!_pointerInside) {
        _pointerInside = YES;
        if (self.onPointerHoverChanged) {
            self.onPointerHoverChanged(YES);
        }
        if ([self maxScrollOffset] > 0) {
            [self renderContents];
        }
    }
    if (event.phase == NSEventPhaseBegan) {
        _scrollAccum = 0.0;
    }
    int maxOff = [self maxScrollOffset];
    if (maxOff <= 0) return;

    double lineH = (_item.kind == CBItemKindFiles) ? 19.0 : (double)kCBPreviewLineH;
    int delta = cb_preview_scroll_step(&_scrollAccum,
                                       (double)event.scrollingDeltaY,
                                       event.hasPreciseScrollingDeltas ? true : false,
                                       lineH,
                                       _scrollLines,
                                       maxOff);
    if (delta != 0) {
        if (self.onScrollLines) {
            self.onScrollLines(delta);
        } else {
            [self setScrollOffset:_scrollLines + delta];
            [self renderContents];
        }
    }
}

- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    [self renderContents];
}

- (void)viewDidChangeBackingProperties {
    [super viewDidChangeBackingProperties];
    [self renderContents];
}

- (void)configureWithItem:(const CBItem *)item
                 autoPaste:(BOOL)autoPaste
                imageToDraw:(nullable CGImageRef)cgImage
               scrollOffset:(int)scrollLines {
    uint64_t prevId = _item.id;
    if (_textCopy) {
        free(_textCopy);
        _textCopy = NULL;
    }
    if (_image) {
        CGImageRelease(_image);
        _image = NULL;
    }
    memset(&_item, 0, sizeof(_item));
    if (item) {
        _item = *item;
        _item.text = NULL;
        if (item->text && item->textLen > 0) {
            _textCopy = (char *)malloc((size_t)item->textLen + 1);
            if (_textCopy) {
                memcpy(_textCopy, item->text, item->textLen);
                _textCopy[item->textLen] = '\0';
                _item.text = _textCopy;
            }
        }
    }
    _autoPaste = autoPaste;
    if (cgImage) _image = CGImageRetain(cgImage);
    if (!item || item->id != prevId) {
        _scrollAccum = 0.0;
    }
    _scrollLines = (scrollLines > 0) ? scrollLines : 0;
    _totalVisualLines = 0;
    _visibleVisualLines = 0;
}

- (void)setScrollOffset:(int)scrollLines {
    int maxOff = [self maxScrollOffset];
    int next = scrollLines;
    if (next < 0) next = 0;
    if (next > maxOff) next = maxOff;
    _scrollLines = next;
}

- (void)updatePinned:(BOOL)pinned autoPaste:(BOOL)autoPaste {
    _item.pinned = pinned ? true : false;
    _autoPaste = autoPaste;
}

- (int)maxScrollOffset {
    int maxOff = _totalVisualLines - _visibleVisualLines;
    return (maxOff > 0) ? maxOff : 0;
}

- (NSFont *)fontForTextItem:(const CBItem *)it {
    BOOL isCode = it->isURL || (it->text && cb_looks_like_code(it->text, it->textLen));
    if (isCode) {
        return [NSFont monospacedSystemFontOfSize:11.5 weight:NSFontWeightRegular];
    }
    return [NSFont systemFontOfSize:12.0 weight:NSFontWeightRegular];
}

// Counts wrapped visual lines cleanly via CoreText CTTypesetter (zero TextKit!)
- (int)countWrappedLinesForText:(const char *)utf8 font:(CTFontRef)font maxWidth:(CGFloat)maxW capLines:(int)capLines {
    if (!utf8 || !utf8[0]) return 1;
    CFStringRef str = CFStringCreateWithCString(kCFAllocatorDefault, utf8, kCFStringEncodingUTF8);
    if (!str) return 1;
    CFIndex totalLen = CFStringGetLength(str);
    if (totalLen == 0) {
        CFRelease(str);
        return 1;
    }
    const void *keys[1] = { kCTFontAttributeName };
    const void *vals[1] = { font };
    CFDictionaryRef attrs = CFDictionaryCreate(kCFAllocatorDefault, keys, vals, 1,
                                               &kCFTypeDictionaryKeyCallBacks,
                                               &kCFTypeDictionaryValueCallBacks);
    CFAttributedStringRef astr = CFAttributedStringCreate(kCFAllocatorDefault, str, attrs);
    CTTypesetterRef ts = CTTypesetterCreateWithAttributedString(astr);

    int lines = 0;
    CFIndex idx = 0;
    while (idx < totalLen && lines < capLines) {
        CFIndex count = CTTypesetterSuggestLineBreak(ts, idx, (double)maxW);
        if (count <= 0) break;
        idx += count;
        lines++;
    }
    if (lines < 1) lines = 1;

    CFRelease(ts);
    CFRelease(astr);
    CFRelease(attrs);
    CFRelease(str);
    return lines;
}

- (CGFloat)recommendedHeightForItem:(const CBItem *)item {
    if (!item) return 160.0;

    if (item->hasColor) {
        return 198.0;
    }
    if (item->kind == CBItemKindImage) {
        CGFloat boxH = 190.0;
        if (item->imgWidth > 0 && item->imgHeight > 0) {
            CGFloat aspect = (CGFloat)item->imgHeight / (CGFloat)item->imgWidth;
            boxH = round(kCBPreviewImgMaxW * aspect);
            if (boxH < kCBPreviewImgMinH) boxH = kCBPreviewImgMinH;
            if (boxH > kCBPreviewImgMaxH) boxH = kCBPreviewImgMaxH;
        }
        return kCBPreviewFooterH + boxH + 24.0;
    }
    if (item->kind == CBItemKindFiles) {
        int rows = (int)item->charCount;
        if (rows < 1) rows = 1;
        if (rows > 10) rows = 10;
        CGFloat bodyH = MAX(56.0, (CGFloat)rows * 19.0 + 10.0);
        return kCBPreviewFooterH + bodyH + 22.0;
    }

    // Text item: measure wrapped line count cleanly
    const char *txt = (item->text && item->text[0]) ? item->text : item->preview;
    CTFontRef ctFont = (__bridge CTFontRef)[self fontForTextItem:item];
    int lines = [self countWrappedLinesForText:txt font:ctFont maxWidth:(kCBPreviewW - 2.0 * kCBPreviewPad - 16.0) capLines:32];
    CGFloat bodyH = (CGFloat)lines * kCBPreviewLineH + 14.0;
    if (bodyH < kCBPreviewTextMinH) bodyH = kCBPreviewTextMinH;
    if (bodyH > kCBPreviewTextMaxH) bodyH = kCBPreviewTextMaxH;
    return kCBPreviewFooterH + bodyH + 22.0;
}

// -----------------------------------------------------------------------------
// Drawing Helpers
// -----------------------------------------------------------------------------

- (void)fillRoundedRect:(NSRect)r radius:(CGFloat)rad inContext:(CGContextRef)ctx {
    CGPathRef p = CGPathCreateWithRoundedRect(r, rad, rad, NULL);
    CGContextAddPath(ctx, p);
    CGContextFillPath(ctx);
    CGPathRelease(p);
}

- (void)strokeRoundedRect:(NSRect)r radius:(CGFloat)rad width:(CGFloat)lw inContext:(CGContextRef)ctx {
    CGPathRef p = CGPathCreateWithRoundedRect(r, rad, rad, NULL);
    CGContextSetLineWidth(ctx, lw);
    CGContextAddPath(ctx, p);
    CGContextStrokePath(ctx);
    CGPathRelease(p);
}

- (CGFloat)measureText:(const char *)utf8 font:(CTFontRef)font {
    if (!utf8 || !utf8[0]) return 0.0;
    CFStringRef str = CFStringCreateWithCString(kCFAllocatorDefault, utf8, kCFStringEncodingUTF8);
    if (!str) return 0.0;
    const void *keys[1] = { kCTFontAttributeName };
    const void *vals[1] = { font };
    CFDictionaryRef attrs = CFDictionaryCreate(kCFAllocatorDefault, keys, vals, 1,
                                               &kCFTypeDictionaryKeyCallBacks,
                                               &kCFTypeDictionaryValueCallBacks);
    CFAttributedStringRef astr = CFAttributedStringCreate(kCFAllocatorDefault, str, attrs);
    CTLineRef line = CTLineCreateWithAttributedString(astr);
    CGFloat w = (CGFloat)CTLineGetTypographicBounds(line, NULL, NULL, NULL);
    CFRelease(line);
    CFRelease(astr);
    CFRelease(attrs);
    CFRelease(str);
    return w;
}

- (void)drawSingleLine:(const char *)utf8
               atPoint:(NSPoint)pt
              maxWidth:(CGFloat)maxW
              truncEnd:(BOOL)truncEnd
                  font:(CTFontRef)font
                 color:(CGColorRef)color
             inContext:(CGContextRef)ctx {
    if (!utf8 || !utf8[0] || !ctx) return;
    CFStringRef str = CFStringCreateWithCString(kCFAllocatorDefault, utf8, kCFStringEncodingUTF8);
    if (!str) return;
    const void *keys[2] = { kCTFontAttributeName, kCTForegroundColorAttributeName };
    const void *vals[2] = { font, color };
    CFDictionaryRef attrs = CFDictionaryCreate(kCFAllocatorDefault, keys, vals, 2,
                                               &kCFTypeDictionaryKeyCallBacks,
                                               &kCFTypeDictionaryValueCallBacks);
    CFAttributedStringRef astr = CFAttributedStringCreate(kCFAllocatorDefault, str, attrs);
    CTLineRef line = CTLineCreateWithAttributedString(astr);
    CTLineRef drawLine = line;
    CTLineRef truncLine = NULL;

    if (maxW > 6.0) {
        double w = CTLineGetTypographicBounds(line, NULL, NULL, NULL);
        if (w > (double)maxW) {
            CFStringRef ellStr = CFSTR("\u2026");
            CFAttributedStringRef ellAttr = CFAttributedStringCreate(kCFAllocatorDefault, ellStr, attrs);
            CTLineRef ellToken = CTLineCreateWithAttributedString(ellAttr);
            CTLineTruncationType mode = truncEnd ? kCTLineTruncationEnd : kCTLineTruncationMiddle;
            truncLine = CTLineCreateTruncatedLine(line, (double)maxW, mode, ellToken);
            CFRelease(ellToken);
            CFRelease(ellAttr);
            if (truncLine) drawLine = truncLine;
        }
    }

    CGContextSetTextPosition(ctx, pt.x, pt.y);
    CTLineDraw(drawLine, ctx);

    if (truncLine) CFRelease(truncLine);
    CFRelease(line);
    CFRelease(astr);
    CFRelease(attrs);
    CFRelease(str);
}

- (void)drawCheckerboardInRect:(CGRect)rect isDark:(BOOL)isDark inContext:(CGContextRef)ctx {
    CGFloat tile = 8.0;
    CGContextSetRGBFillColor(ctx, isDark ? 0.19 : 0.90, isDark ? 0.195 : 0.905, isDark ? 0.215 : 0.92, 1.0);
    CGContextFillRect(ctx, rect);
    CGContextSetRGBFillColor(ctx, isDark ? 0.145 : 0.83, isDark ? 0.15 : 0.835, isDark ? 0.17 : 0.855, 1.0);

    int cols = (int)ceil(rect.size.width / tile);
    int rows = (int)ceil(rect.size.height / tile);
    for (int r = 0; r < rows; r++) {
        for (int c = (r & 1); c < cols; c += 2) {
            CGContextFillRect(ctx, CGRectMake(rect.origin.x + (CGFloat)c * tile,
                                              rect.origin.y + (CGFloat)r * tile,
                                              tile, tile));
        }
    }
}

// -----------------------------------------------------------------------------
// Pure CPU CGBitmapContext -> CALayer.contents Render Pass
// -----------------------------------------------------------------------------

- (void)renderContents {
    NSRect bounds = self.bounds;
    if (bounds.size.width <= 0.0 || bounds.size.height <= 0.0) return;
    CGFloat scale = self.window.backingScaleFactor;
    if (scale < 1.0) scale = 2.0;
    size_t pxW = (size_t)ceil(bounds.size.width * scale);
    size_t pxH = (size_t)ceil(bounds.size.height * scale);

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, pxW, pxH, 8, pxW * 4, cs,
                                             (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs);
    if (!ctx) return;

    CGContextScaleCTM(ctx, scale, scale);
    CGContextSetAllowsAntialiasing(ctx, true);
    CGContextSetShouldAntialias(ctx, true);
    CGContextSetAllowsFontSmoothing(ctx, false);
    CGContextSetAllowsFontSubpixelPositioning(ctx, true);

    [self renderInContext:ctx];

    CGImageRef img = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    if (!img) return;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.layer.contentsScale = scale;
    self.layer.contents = (__bridge id)img;
    [CATransaction commit];
    CGImageRelease(img);
}

- (void)renderInContext:(CGContextRef)ctx {
    NSRect bounds = self.bounds;
    CGFloat w = bounds.size.width;
    CGFloat h = bounds.size.height;

    NSAppearance *app = self.effectiveAppearance ?: [NSAppearance currentDrawingAppearance];
    BOOL isDark = [[app bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]]
                   isEqualToString:NSAppearanceNameDarkAqua];

    // 1. Card background (matching CBPopoverView frosted obsidian / crisp light)
    CGContextSetRGBFillColor(ctx, isDark ? 0.135 : 0.975, isDark ? 0.138 : 0.978, isDark ? 0.152 : 0.988, 0.98);
    [self fillRoundedRect:NSInsetRect(bounds, 0.5, 0.5) radius:12.0 inContext:ctx];

    CGContextSetRGBStrokeColor(ctx, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 0.16 : 0.12);
    [self strokeRoundedRect:NSInsetRect(bounds, 0.5, 0.5) radius:12.0 width:1.0 inContext:ctx];

    if (isDark) {
        CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, 0.05);
        [self strokeRoundedRect:NSInsetRect(bounds, 1.5, 1.5) radius:11.0 width:1.0 inContext:ctx];
    }

    // Palette
    CGColorRef fg      = CGColorCreateSRGB(isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 0.95 : 0.90);
    CGColorRef secFG   = CGColorCreateSRGB(isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 0.65 : 0.58);
    CGColorRef mutedFG = CGColorCreateSRGB(isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 0.44 : 0.45);
    CGColorRef blueCG  = CGColorCreateSRGB(0.04, 0.52, 1.0, 1.0);
    CGColorRef amberCG = CGColorCreateSRGB(1.0, isDark ? 0.62 : 0.52, 0.04, 1.0);

    NSFont *metaBold  = [NSFont systemFontOfSize:11.0 weight:NSFontWeightSemibold];
    NSFont *metaFont  = [NSFont monospacedDigitSystemFontOfSize:10.5 weight:NSFontWeightRegular];
    NSFont *smallFont = [NSFont monospacedDigitSystemFontOfSize:10.0 weight:NSFontWeightRegular];
    NSFont *monoSmall = [NSFont monospacedSystemFontOfSize:11.0 weight:NSFontWeightMedium];

    CTFontRef ctMetaB = (__bridge CTFontRef)metaBold;
    CTFontRef ctMeta  = (__bridge CTFontRef)metaFont;
    CTFontRef ctSmall = (__bridge CTFontRef)smallFont;
    CTFontRef ctMonoS = (__bridge CTFontRef)monoSmall;

    NSRect contentRect = NSMakeRect(kCBPreviewPad, kCBPreviewFooterH + 10.0,
                                    w - 2.0 * kCBPreviewPad, h - kCBPreviewFooterH - 22.0);
    char scrollStatus[40] = {0};

    // 2. Main content preview area
    if (_item.hasColor) {
        // Large vivid swatch + HEX / RGB / HSL badges
        NSRect swatchR = NSMakeRect(contentRect.origin.x, contentRect.origin.y + 30.0,
                                    contentRect.size.width, MAX(50.0, contentRect.size.height - 30.0));
        CGContextSetRGBFillColor(ctx, _item.colorR / 255.0, _item.colorG / 255.0, _item.colorB / 255.0, 1.0);
        [self fillRoundedRect:swatchR radius:8.0 inContext:ctx];
        CGContextSetRGBStrokeColor(ctx, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, 0.18);
        [self strokeRoundedRect:swatchR radius:8.0 width:1.0 inContext:ctx];

        int ch = 0, cs = 0, cl = 0;
        cb_rgb_to_hsl(_item.colorR, _item.colorG, _item.colorB, &ch, &cs, &cl);
        char hexBuf[16], rgbBuf[24], hslBuf[24];
        snprintf(hexBuf, sizeof(hexBuf), "#%02X%02X%02X", _item.colorR, _item.colorG, _item.colorB);
        snprintf(rgbBuf, sizeof(rgbBuf), "RGB %u, %u, %u", _item.colorR, _item.colorG, _item.colorB);
        snprintf(hslBuf, sizeof(hslBuf), "HSL %d\xC2\xB0 %d%% %d%%", ch, cs, cl);

        CGFloat pillY = contentRect.origin.y + 2.0;
        CGContextSetRGBFillColor(ctx, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 0.07 : 0.05);
        [self fillRoundedRect:NSMakeRect(contentRect.origin.x, pillY, contentRect.size.width, 22.0) radius:6.0 inContext:ctx];
        [self drawSingleLine:hexBuf atPoint:NSMakePoint(contentRect.origin.x + 8.0, pillY + 6.5)
                    maxWidth:80.0 truncEnd:YES font:ctMonoS color:fg inContext:ctx];
        [self drawSingleLine:rgbBuf atPoint:NSMakePoint(contentRect.origin.x + 92.0, pillY + 6.5)
                    maxWidth:118.0 truncEnd:YES font:ctSmall color:secFG inContext:ctx];
        [self drawSingleLine:hslBuf atPoint:NSMakePoint(contentRect.origin.x + 216.0, pillY + 6.5)
                    maxWidth:116.0 truncEnd:YES font:ctSmall color:secFG inContext:ctx];
    } else if (_item.kind == CBItemKindImage) {
        // Aspect-fit image over transparency checkerboard
        CGContextSaveGState(ctx);
        CGPathRef clipP = CGPathCreateWithRoundedRect(contentRect, 8.0, 8.0, NULL);
        CGContextAddPath(ctx, clipP);
        CGContextClip(ctx);
        [self drawCheckerboardInRect:contentRect isDark:isDark inContext:ctx];

        if (_image) {
            CGFloat iw = (CGFloat)CGImageGetWidth(_image);
            CGFloat ih = (CGFloat)CGImageGetHeight(_image);
            if (iw > 0.0 && ih > 0.0) {
                CGFloat sc = MIN(contentRect.size.width / iw, contentRect.size.height / ih);
                CGFloat dw = iw * sc;
                CGFloat dh = ih * sc;
                CGRect dest = CGRectMake(contentRect.origin.x + (contentRect.size.width - dw) * 0.5,
                                         contentRect.origin.y + (contentRect.size.height - dh) * 0.5,
                                         dw, dh);
                CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
                CGContextDrawImage(ctx, dest, _image);
            }
        } else {
            [self drawSingleLine:"Loading preview\xE2\x80\xA6"
                         atPoint:NSMakePoint(contentRect.origin.x + 115.0, NSMidY(contentRect) - 5.0)
                        maxWidth:140.0 truncEnd:YES font:ctMeta color:mutedFG inContext:ctx];
        }
        CGContextRestoreGState(ctx);
        CGPathRelease(clipP);

        CGContextSetRGBStrokeColor(ctx, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 0.16 : 0.12);
        [self strokeRoundedRect:contentRect radius:8.0 width:0.8 inContext:ctx];
    } else if (_item.kind == CBItemKindFiles) {
        // Inset well with scrollable full file paths
        CGContextSetRGBFillColor(ctx, 0.0, 0.0, 0.0, isDark ? 0.24 : 0.04);
        [self fillRoundedRect:contentRect radius:8.0 inContext:ctx];
        CGContextSetRGBStrokeColor(ctx, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 0.08 : 0.08);
        [self strokeRoundedRect:contentRect radius:8.0 width:0.75 inContext:ctx];

        const char *txt = (_item.text && _item.text[0]) ? _item.text : _item.preview;
        int totalFiles = 0;
        const char *scan = txt;
        while (scan && *scan && totalFiles < 256) {
            const char *nl = strchr(scan, '\n');
            size_t lineLen = nl ? (size_t)(nl - scan) : strlen(scan);
            if (lineLen > 0) totalFiles++;
            if (!nl) break;
            scan = nl + 1;
        }

        int maxVis = (int)floor((contentRect.size.height - 10.0) / 19.0);
        if (maxVis < 1) maxVis = 1;
        _visibleVisualLines = maxVis;
        _totalVisualLines = totalFiles;

        int maxOff = MAX(0, totalFiles - maxVis);
        if (_scrollLines > maxOff) _scrollLines = maxOff;
        if (_scrollLines < 0) _scrollLines = 0;

        const char *p = txt;
        CGFloat y = NSMaxY(contentRect) - 19.0;
        int idx = 0;
        int drawn = 0;
        CGFloat pathMaxW = contentRect.size.width - ((totalFiles > maxVis) ? 22.0 : 18.0);
        while (p && *p && drawn < maxVis && y >= contentRect.origin.y + 4.0) {
            const char *nl = strchr(p, '\n');
            size_t lineLen = nl ? (size_t)(nl - p) : strlen(p);
            if (lineLen > 0) {
                if (idx >= _scrollLines) {
                    char pathBuf[512];
                    size_t cp = lineLen < sizeof(pathBuf) - 1 ? lineLen : sizeof(pathBuf) - 1;
                    memcpy(pathBuf, p, cp);
                    pathBuf[cp] = '\0';
                    // Highlight filename vs path via middle truncation so both folder & name remain visible
                    [self drawSingleLine:pathBuf
                                 atPoint:NSMakePoint(contentRect.origin.x + 9.0, y)
                                maxWidth:pathMaxW
                                truncEnd:NO
                                    font:ctMonoS
                                   color:fg
                               inContext:ctx];
                    y -= 19.0;
                    drawn++;
                }
                idx++;
            }
            if (!nl) break;
            p = nl + 1;
        }

        if (totalFiles > maxVis) {
            CGFloat trH = contentRect.size.height - 12.0;
            CGFloat trY = contentRect.origin.y + 6.0;
            CGFloat thH = MAX(18.0, trH * ((CGFloat)maxVis / (CGFloat)totalFiles));
            CGFloat ratio = (maxOff > 0) ? ((CGFloat)_scrollLines / (CGFloat)maxOff) : 0.0;
            CGFloat thY = (trY + trH - thH) - ratio * (trH - thH);
            CGFloat barAlpha = _pointerInside ? (isDark ? 0.38 : 0.30) : (isDark ? 0.25 : 0.18);
            CGContextSetRGBFillColor(ctx, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, barAlpha);
            [self fillRoundedRect:NSMakeRect(NSMaxX(contentRect) - 5.0, thY, 2.5, thH) radius:1.25 inContext:ctx];

            snprintf(scrollStatus, sizeof(scrollStatus), "Files %d\xE2\x80\x93%d / %d",
                     _scrollLines + 1, MIN(totalFiles, _scrollLines + drawn), totalFiles);
        } else if ((int)_item.charCount > totalFiles) {
            snprintf(scrollStatus, sizeof(scrollStatus), "+%d more", (int)_item.charCount - totalFiles);
        }
    } else {
        // Multi-line wrapped text preview using CoreText CTTypesetter (zero TextKit!)
        CGContextSetRGBFillColor(ctx, 0.0, 0.0, 0.0, isDark ? 0.24 : 0.035);
        [self fillRoundedRect:contentRect radius:8.0 inContext:ctx];
        CGContextSetRGBStrokeColor(ctx, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 0.08 : 0.08);
        [self strokeRoundedRect:contentRect radius:8.0 width:0.75 inContext:ctx];

        const char *txt = (_item.text && _item.text[0]) ? _item.text : _item.preview;
        NSFont *bodyFont = [self fontForTextItem:&_item];
        CTFontRef ctBody = (__bridge CTFontRef)bodyFont;
        CGFloat textMaxW = contentRect.size.width - 18.0;

        CFStringRef str = CFStringCreateWithCString(kCFAllocatorDefault, txt ?: "", kCFStringEncodingUTF8);
        if (str) {
            CFIndex totalLen = CFStringGetLength(str);
            const void *keys[2] = { kCTFontAttributeName, kCTForegroundColorAttributeName };
            const void *vals[2] = { ctBody, fg };
            CFDictionaryRef attrs = CFDictionaryCreate(kCFAllocatorDefault, keys, vals, 2,
                                                       &kCFTypeDictionaryKeyCallBacks,
                                                       &kCFTypeDictionaryValueCallBacks);
            CFAttributedStringRef astr = CFAttributedStringCreate(kCFAllocatorDefault, str, attrs);
            CTTypesetterRef ts = CTTypesetterCreateWithAttributedString(astr);

            int maxVis = (int)floor((contentRect.size.height - 12.0) / kCBPreviewLineH);
            if (maxVis < 1) maxVis = 1;
            _visibleVisualLines = maxVis;

            // Count all visual lines (capped at 400 lines over our 4 KB buffer)
            int totalLines = 0;
            CFIndex scanIdx = 0;
            while (scanIdx < totalLen && totalLines < 400) {
                CFIndex cnt = CTTypesetterSuggestLineBreak(ts, scanIdx, (double)textMaxW);
                if (cnt <= 0) break;
                scanIdx += cnt;
                totalLines++;
            }
            _totalVisualLines = totalLines;

            int maxOff = MAX(0, totalLines - maxVis);
            if (_scrollLines > maxOff) _scrollLines = maxOff;
            if (_scrollLines < 0) _scrollLines = 0;

            CGContextSaveGState(ctx);
            CGContextClipToRect(ctx, NSInsetRect(contentRect, 6.0, 5.0));

            CFIndex idx = 0;
            int lineNum = 0;
            CGFloat drawY = NSMaxY(contentRect) - 18.0;
            int drawn = 0;
            while (idx < totalLen && lineNum < 400) {
                CFIndex cnt = CTTypesetterSuggestLineBreak(ts, idx, (double)textMaxW);
                if (cnt <= 0) break;
                if (lineNum >= _scrollLines && drawn < maxVis) {
                    CTLineRef line = CTTypesetterCreateLine(ts, CFRangeMake(idx, cnt));
                    CGContextSetTextPosition(ctx, contentRect.origin.x + 8.0, drawY);
                    CTLineDraw(line, ctx);
                    CFRelease(line);
                    drawY -= kCBPreviewLineH;
                    drawn++;
                }
                idx += cnt;
                lineNum++;
                if (drawn >= maxVis) break;
            }
            CGContextRestoreGState(ctx);

            // Thin scrollbar inside text well if overflowing
            if (totalLines > maxVis) {
                CGFloat trH = contentRect.size.height - 12.0;
                CGFloat trY = contentRect.origin.y + 6.0;
                CGFloat thH = MAX(18.0, trH * ((CGFloat)maxVis / (CGFloat)totalLines));
                CGFloat ratio = (maxOff > 0) ? ((CGFloat)_scrollLines / (CGFloat)maxOff) : 0.0;
                CGFloat thY = (trY + trH - thH) - ratio * (trH - thH);
                CGFloat barAlpha = _pointerInside ? (isDark ? 0.38 : 0.30) : (isDark ? 0.25 : 0.18);
                CGContextSetRGBFillColor(ctx, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, barAlpha);
                [self fillRoundedRect:NSMakeRect(NSMaxX(contentRect) - 5.0, thY, 2.5, thH) radius:1.25 inContext:ctx];

                snprintf(scrollStatus, sizeof(scrollStatus), "Lines %d\xE2\x80\x93%d / %d",
                         _scrollLines + 1, MIN(totalLines, _scrollLines + drawn), totalLines);
            } else if (_item.hasExternalBlob && _item.byteLength > _item.textLen) {
                char remSz[20];
                cb_format_byte_size(_item.byteLength - _item.textLen, remSz, sizeof(remSz));
                snprintf(scrollStatus, sizeof(scrollStatus), "+%s more", remSz);
            }

            CFRelease(ts);
            CFRelease(astr);
            CFRelease(attrs);
            CFRelease(str);
        }
    }

    // 3. Maccy-style metadata footer
    CGContextSetRGBFillColor(ctx, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 0.10 : 0.08);
    CGContextFillRect(ctx, CGRectMake(kCBPreviewPad, kCBPreviewFooterH, w - 2.0 * kCBPreviewPad, 0.75));

    // Row 1: Application + Exact copy time + optional Pinned badge
    const char *appName = _item.sourceApp[0] ? _item.sourceApp : "Clipboard";
    char timeBuf[64];
    cb_format_exact_time(_item.timestamp, (int64_t)time(NULL), timeBuf, sizeof(timeBuf));

    CGFloat pinBadgeW = 0.0;
    if (_item.pinned) {
        const char *pinTxt = "Pinned";
        pinBadgeW = [self measureText:pinTxt font:ctSmall] + 12.0;
        NSRect pinR = NSMakeRect(w - kCBPreviewPad - pinBadgeW, 43.0, pinBadgeW, 15.0);
        CGContextSetRGBFillColor(ctx, 1.0, 0.62, 0.04, 0.22);
        [self fillRoundedRect:pinR radius:7.5 inContext:ctx];
        [self drawSingleLine:pinTxt atPoint:NSMakePoint(pinR.origin.x + 6.0, 46.5)
                    maxWidth:pinBadgeW truncEnd:YES font:ctSmall color:amberCG inContext:ctx];
    }

    CGFloat appW = [self measureText:appName font:ctMetaB];
    if (appW > 110.0) appW = 110.0;
    [self drawSingleLine:appName atPoint:NSMakePoint(kCBPreviewPad, 46.0)
                maxWidth:appW truncEnd:YES font:ctMetaB color:fg inContext:ctx];
    char dotTime[72];
    snprintf(dotTime, sizeof(dotTime), "\xC2\xB7  %s", timeBuf);
    [self drawSingleLine:dotTime atPoint:NSMakePoint(kCBPreviewPad + appW + 6.0, 46.0)
                maxWidth:(w - 2.0 * kCBPreviewPad - appW - 8.0 - pinBadgeW)
                truncEnd:YES font:ctMeta color:secFG inContext:ctx];

    // Row 2: Type / size stats + scroll/truncation badge
    char statsBuf[80];
    char szBuf[20];
    cb_format_byte_size(_item.byteLength, szBuf, sizeof(szBuf));
    if (_item.kind == CBItemKindImage) {
        if (_item.imgWidth > 0 && _item.imgHeight > 0) {
            snprintf(statsBuf, sizeof(statsBuf), "PNG Image \xC2\xB7 %u\xC3\x97%u px \xC2\xB7 %s",
                     _item.imgWidth, _item.imgHeight, szBuf);
        } else {
            snprintf(statsBuf, sizeof(statsBuf), "PNG Image \xC2\xB7 %s", szBuf);
        }
    } else if (_item.kind == CBItemKindFiles) {
        snprintf(statsBuf, sizeof(statsBuf), "%u %s", _item.charCount, (_item.charCount == 1 ? "file" : "files"));
    } else if (_item.hasColor) {
        snprintf(statsBuf, sizeof(statsBuf), "Hex Color \xC2\xB7 %u chars", _item.charCount);
    } else if (_item.isURL) {
        snprintf(statsBuf, sizeof(statsBuf), "URL \xC2\xB7 %u chars \xC2\xB7 %s", _item.charCount, szBuf);
    } else if (_item.lineCount > 1) {
        snprintf(statsBuf, sizeof(statsBuf), "%u chars \xC2\xB7 %u lines \xC2\xB7 %s", _item.charCount, _item.lineCount, szBuf);
    } else {
        snprintf(statsBuf, sizeof(statsBuf), "%u chars \xC2\xB7 %s", _item.charCount, szBuf);
    }

    CGFloat statusW = scrollStatus[0] ? [self measureText:scrollStatus font:ctSmall] : 0.0;
    [self drawSingleLine:statsBuf atPoint:NSMakePoint(kCBPreviewPad, 28.0)
                maxWidth:(w - 2.0 * kCBPreviewPad - (statusW > 0 ? statusW + 10.0 : 0.0))
                truncEnd:YES font:ctSmall color:secFG inContext:ctx];
    if (scrollStatus[0]) {
        [self drawSingleLine:scrollStatus atPoint:NSMakePoint(w - kCBPreviewPad - statusW, 28.0)
                    maxWidth:statusW + 4.0 truncEnd:YES font:ctSmall color:blueCG inContext:ctx];
    }

    // Row 3: Compact shortcut legend
    BOOL scrollable = (((_item.kind == CBItemKindText && !_item.hasColor) || _item.kind == CBItemKindFiles) &&
                       _totalVisualLines > _visibleVisualLines);
    const char *hint = scrollable
        ? (_autoPaste ? "\xE2\x86\xB5 Paste  \xC2\xB7  \xE2\x8C\xA5\xE2\x86\x91\xE2\x86\x93 Scroll  \xC2\xB7  \xE2\x8C\xA5P Pin  \xC2\xB7  \xE2\x8C\x98Y Hide"
                      : "\xE2\x86\xB5 Copy  \xC2\xB7  \xE2\x8C\xA5\xE2\x86\x91\xE2\x86\x93 Scroll  \xC2\xB7  \xE2\x8C\xA5P Pin  \xC2\xB7  \xE2\x8C\x98Y Hide")
        : (_autoPaste ? "\xE2\x86\xB5 Paste  \xC2\xB7  \xE2\x8C\xA5P Pin  \xC2\xB7  \xE2\x8C\xA5\xE2\x8C\xAB Delete  \xC2\xB7  \xE2\x8C\x98Y Hide"
                      : "\xE2\x86\xB5 Copy  \xC2\xB7  \xE2\x8C\xA5P Pin  \xC2\xB7  \xE2\x8C\xA5\xE2\x8C\xAB Delete  \xC2\xB7  \xE2\x8C\x98Y Hide");
    [self drawSingleLine:hint atPoint:NSMakePoint(kCBPreviewPad, 10.5)
                maxWidth:(w - 2.0 * kCBPreviewPad) truncEnd:YES font:ctSmall color:mutedFG inContext:ctx];

    CGColorRelease(fg);
    CGColorRelease(secFG);
    CGColorRelease(mutedFG);
    CGColorRelease(blueCG);
    CGColorRelease(amberCG);
}

@end

// =============================================================================
// CBPreviewController (Ephemeral lifecycle + coalesced dwell timer + async PNG)
// =============================================================================

@implementation CBPreviewController {
    NSString          *_dataDir;
    dispatch_queue_t   _decodeQueue;
    dispatch_source_t  _dwellTimer;
    dispatch_source_t  _dismissTimer;
    CBPreviewWindow   *_panel;
    CBPreviewView     *_view;
    uint64_t           _currentItemId;
    uint64_t           _decodeGen;
    int                _scrollLines;
    // Pending snapshot for dwell timer
    CBItem             _pendingItem;
    char              *_pendingText;
    BOOL               _pendingAutoPaste;
    NSRect             _pendingPopFrame;
    NSRect             _pendingRowRect;
    NSRect             _pendingScreenVis;
}

- (instancetype)initWithDataDirectory:(NSString *)dataDir {
    self = [super init];
    if (self) {
        _dataDir = [dataDir copy];
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,
                                                                             QOS_CLASS_UTILITY, 0);
        _decodeQueue = dispatch_queue_create("com.local.ClipBar.preview", attr);
    }
    return self;
}

- (void)dealloc {
    [self cancelPendingDwell];
    [self cancelPendingDismiss];
    if (_pendingText) {
        free(_pendingText);
        _pendingText = NULL;
    }
}

- (BOOL)isVisible {
    return (_panel != nil);
}

- (uint64_t)currentItemId {
    return _currentItemId;
}

- (BOOL)isPointerInside {
    if (!_panel) return NO;
    if (_view && _view.pointerInside) return YES;
    return NSPointInRect([NSEvent mouseLocation], _panel.frame);
}

- (void)cancelPendingDwell {
    if (_dwellTimer) {
        dispatch_source_cancel(_dwellTimer);
        _dwellTimer = nil;
    }
}

- (void)cancelPendingDismiss {
    if (_dismissTimer) {
        dispatch_source_cancel(_dismissTimer);
        _dismissTimer = nil;
    }
}

- (void)scheduleDismissAfterDelayMs:(uint64_t)delayMs {
    if (!_panel) return;
    if ([self isPointerInside]) {
        [self cancelPendingDismiss];
        return;
    }
    if (delayMs == 0) {
        [self hideAndRelease];
        return;
    }
    [self cancelPendingDismiss];
    __weak typeof(self) weakSelf = self;
    dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(t,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delayMs * NSEC_PER_MSEC)),
                              DISPATCH_TIME_FOREVER,
                              30ULL * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(t, ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        [s cancelPendingDismiss];
        if (!s->_panel) return;
        if ([s isPointerInside]) return;
        [s hideAndRelease];
    });
    _dismissTimer = t;
    dispatch_resume(t);
}

- (void)storePendingItem:(const CBItem *)item
               autoPaste:(BOOL)autoPaste
            popoverFrame:(NSRect)popoverFrame
           rowScreenRect:(NSRect)rowScreenRect
           screenVisible:(NSRect)screenVisible {
    if (_pendingText) {
        free(_pendingText);
        _pendingText = NULL;
    }
    memset(&_pendingItem, 0, sizeof(_pendingItem));
    if (item) {
        _pendingItem = *item;
        _pendingItem.text = NULL;
        if (item->text && item->textLen > 0) {
            _pendingText = (char *)malloc((size_t)item->textLen + 1);
            if (_pendingText) {
                memcpy(_pendingText, item->text, item->textLen);
                _pendingText[item->textLen] = '\0';
                _pendingItem.text = _pendingText;
            }
        }
    }
    _pendingAutoPaste = autoPaste;
    _pendingPopFrame  = popoverFrame;
    _pendingRowRect   = rowScreenRect;
    _pendingScreenVis = screenVisible;
}

- (void)schedulePreviewForItem:(const CBItem *)item
                     autoPaste:(BOOL)autoPaste
                  popoverFrame:(NSRect)popoverFrame
                 rowScreenRect:(NSRect)rowScreenRect
                 screenVisible:(NSRect)screenVisible
                       delayMs:(uint64_t)delayMs {
    [self cancelPendingDwell];
    if (!item || item->id == 0) return;

    if (delayMs == 0) {
        [self showImmediatelyForItem:item
                           autoPaste:autoPaste
                        popoverFrame:popoverFrame
                       rowScreenRect:rowScreenRect
                       screenVisible:screenVisible];
        return;
    }

    [self storePendingItem:item
                 autoPaste:autoPaste
              popoverFrame:popoverFrame
             rowScreenRect:rowScreenRect
             screenVisible:screenVisible];

    __weak typeof(self) weakSelf = self;
    dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    uint64_t leeway = (delayMs >= 300) ? 50ULL : 20ULL;
    dispatch_source_set_timer(t,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delayMs * NSEC_PER_MSEC)),
                              DISPATCH_TIME_FOREVER,
                              leeway * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(t, ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        [s cancelPendingDwell];
        if (s->_pendingItem.id != 0) {
            [s showImmediatelyForItem:&s->_pendingItem
                            autoPaste:s->_pendingAutoPaste
                         popoverFrame:s->_pendingPopFrame
                        rowScreenRect:s->_pendingRowRect
                        screenVisible:s->_pendingScreenVis];
        }
    });
    _dwellTimer = t;
    dispatch_resume(t);
}

- (void)showImmediatelyForItem:(const CBItem *)item
                     autoPaste:(BOOL)autoPaste
                  popoverFrame:(NSRect)popoverFrame
                 rowScreenRect:(NSRect)rowScreenRect
                 screenVisible:(NSRect)screenVisible {
    [self cancelPendingDwell];
    [self cancelPendingDismiss];
    if (!item || item->id == 0) return;

    BOOL sameItem = (_panel != nil && _view != nil && _currentItemId == item->id);
    if (sameItem) {
        CGFloat cardH = [_view recommendedHeightForItem:item];
        CBRect popR = { popoverFrame.origin.x, popoverFrame.origin.y, popoverFrame.size.width, popoverFrame.size.height };
        CBRect rowR = { rowScreenRect.origin.x, rowScreenRect.origin.y, rowScreenRect.size.width, rowScreenRect.size.height };
        CBRect visR = { screenVisible.origin.x, screenVisible.origin.y, screenVisible.size.width, screenVisible.size.height };
        CBRect outR = cb_compute_preview_rect(popR, rowR, visR, kCBPreviewW, cardH, kCBPreviewGap, NULL);
        NSRect panelFrame = NSMakeRect(outR.x, outR.y, outR.w, outR.h);
        if (!NSEqualRects(_panel.frame, panelFrame)) {
            [_panel setFrame:panelFrame display:NO];
            _view.frame = NSMakeRect(0, 0, outR.w, outR.h);
        }
        [_view updatePinned:(item->pinned ? YES : NO) autoPaste:autoPaste];
        [_view renderContents];
        [_panel orderFrontRegardless];
        return;
    }

    _scrollLines = 0;
    _currentItemId = item->id;
    _decodeGen++;
    uint64_t gen = _decodeGen;

    if (!_view) {
        _view = [[CBPreviewView alloc] initWithFrame:NSMakeRect(0, 0, kCBPreviewW, 200.0)];
        __weak typeof(self) weakSelf = self;
        _view.onScrollLines = ^(int delta) {
            __strong typeof(weakSelf) s = weakSelf;
            if (s) [s scrollTextByLines:delta];
        };
        _view.onPointerHoverChanged = ^(BOOL inside) {
            __strong typeof(weakSelf) s = weakSelf;
            if (!s) return;
            if (inside) {
                [s cancelPendingDismiss];
                [s cancelPendingDwell];
            } else if (s.onPointerExited) {
                s.onPointerExited();
            }
        };
    }

    CGFloat cardH = [_view recommendedHeightForItem:item];
    CBRect popR = { popoverFrame.origin.x, popoverFrame.origin.y, popoverFrame.size.width, popoverFrame.size.height };
    CBRect rowR = { rowScreenRect.origin.x, rowScreenRect.origin.y, rowScreenRect.size.width, rowScreenRect.size.height };
    CBRect visR = { screenVisible.origin.x, screenVisible.origin.y, screenVisible.size.width, screenVisible.size.height };
    CBRect outR = cb_compute_preview_rect(popR, rowR, visR, kCBPreviewW, cardH, kCBPreviewGap, NULL);
    NSRect panelFrame = NSMakeRect(outR.x, outR.y, outR.w, outR.h);

    if (!_panel) {
        CBPreviewWindow *panel = [[CBPreviewWindow alloc]
            initWithContentRect:panelFrame
                      styleMask:(NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel)
                        backing:NSBackingStoreBuffered
                          defer:NO];
        panel.level = NSPopUpMenuWindowLevel;
        panel.collectionBehavior = (NSWindowCollectionBehaviorCanJoinAllSpaces |
                                    NSWindowCollectionBehaviorTransient |
                                    NSWindowCollectionBehaviorFullScreenAuxiliary);
        panel.hidesOnDeactivate = NO;
        panel.ignoresMouseEvents = NO;
        panel.becomesKeyOnlyIfNeeded = YES;
        panel.opaque = NO;
        panel.backgroundColor = [NSColor clearColor];
        panel.hasShadow = YES;
        panel.releasedWhenClosed = NO;
        _view.frame = NSMakeRect(0, 0, outR.w, outR.h);
        panel.contentView = _view;
        _panel = panel;
    } else {
        [_panel setFrame:panelFrame display:NO];
        _view.frame = NSMakeRect(0, 0, outR.w, outR.h);
    }

    // For images: show tiny thumb immediately (0ms flicker-free), then decode bounded Retina PNG off-thread
    CGImageRef initialImg = NULL;
    NSString *fullImgPath = nil;
    if (item->kind == CBItemKindImage) {
        if (item->thumbFile[0] && strstr(item->thumbFile, "..") == NULL && item->thumbFile[0] != '/') {
            NSString *thumbPath = [_dataDir stringByAppendingPathComponent:
                                   [NSString stringWithUTF8String:item->thumbFile]];
            initialImg = cb_decode_bounded_image(thumbPath, 160, 120);
        }
        if (item->blobFile[0] && strstr(item->blobFile, "..") == NULL && item->blobFile[0] != '/') {
            fullImgPath = [_dataDir stringByAppendingPathComponent:
                           [NSString stringWithUTF8String:item->blobFile]];
        }
    }

    [_view configureWithItem:item autoPaste:autoPaste imageToDraw:initialImg scrollOffset:_scrollLines];
    if (initialImg) CGImageRelease(initialImg);
    [_view renderContents];
    [_panel orderFrontRegardless];

    if (fullImgPath.length > 0) {
        CBItem itemCopy = *item;
        itemCopy.text = NULL;
        itemCopy.textLen = 0;
        __weak typeof(self) weakSelf = self;
        dispatch_async(_decodeQueue, ^{
            // Bounded <= 672x472 px Retina decode (~1.2 MB max), full decode buffer freed immediately
            CGImageRef hiRes = cb_decode_bounded_image(fullImgPath, 672, 472);
            malloc_zone_pressure_relief(NULL, 0);
            if (!hiRes) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) s = weakSelf;
                if (!s || !s->_panel || !s->_view || s->_decodeGen != gen) {
                    CGImageRelease(hiRes);
                    return;
                }
                [s->_view configureWithItem:&itemCopy autoPaste:autoPaste imageToDraw:hiRes scrollOffset:0];
                CGImageRelease(hiRes);
                [s->_view renderContents];
            });
        });
    }
}

- (void)refreshIfShowingItem:(const CBItem *)item autoPaste:(BOOL)autoPaste {
    if (!_panel || !_view || !item || item->id != _currentItemId) return;
    [_view updatePinned:(item->pinned ? YES : NO) autoPaste:autoPaste];
    [_view renderContents];
}

- (void)scrollTextByLines:(int)delta {
    if (!_panel || !_view || delta == 0) return;
    int maxOff = [_view maxScrollOffset];
    int next = _scrollLines + delta;
    if (next < 0) next = 0;
    if (next > maxOff) next = maxOff;
    if (next == _scrollLines) return;
    _scrollLines = next;
    [_view setScrollOffset:_scrollLines];
    [_view renderContents];
}

- (void)hideAndRelease {
    [self cancelPendingDwell];
    [self cancelPendingDismiss];
    _decodeGen++;
    _currentItemId = 0;
    _scrollLines = 0;
    if (_pendingText) {
        free(_pendingText);
        _pendingText = NULL;
    }
    memset(&_pendingItem, 0, sizeof(_pendingItem));

    if (!_panel && !_view) return;

    CBPreviewWindow *p = _panel;
    CBPreviewView *v = _view;
    _panel = nil;
    _view = nil;
    if (v) {
        v.onScrollLines = nil;
        v.onPointerHoverChanged = nil;
    }
    if (p) {
        [p orderOut:nil];
        p.contentView = nil;
        [p close];
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(200 * NSEC_PER_MSEC)),
                   dispatch_get_main_queue(), ^{
        malloc_zone_pressure_relief(NULL, 0);
    });
}

@end
