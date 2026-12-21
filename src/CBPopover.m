#import "CBPopover.h"
#import <CoreText/CoreText.h>
#import <QuartzCore/QuartzCore.h>
#include <ctype.h>
#include <math.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

@implementation CBKeyPanel
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

// Popover geometry constants (356 x 412 pt, Cocoa bottom-up coordinates)
static const CGFloat kCBPopW        = 356.0;
static const CGFloat kCBRowH        = 32.0;
static const CGFloat kCBListTopY    = 354.0;
static const CGFloat kCBListPausedY = 330.0;

// History view rects
static const NSRect kSearchBoxRect   = {{12.0,  370.0}, {246.0, 28.0}};
static const NSRect kSearchClearRect = {{236.0, 374.0}, {18.0,  20.0}};
static const NSRect kPauseBtnRect    = {{264.0, 371.0}, {26.0,  26.0}};
static const NSRect kAutoPasteRect   = {{292.0, 371.0}, {26.0,  26.0}};
static const NSRect kSettingsBtnRect = {{320.0, 371.0}, {26.0,  26.0}};
static const NSRect kPausedStripRect = {{12.0,  334.0}, {332.0, 20.0}};
static const NSRect kClearFooterRect = {{300.0,   7.0}, {46.0,  18.0}};

// Settings view rects (cleanly spaced inside 356 x 412 pt)
static const NSRect kSetDoneRect      = {{292.0, 372.0}, {52.0,  24.0}};
static const NSRect kSetCopyRect      = {{12.0,  322.0}, {162.0, 22.0}};
static const NSRect kSetPasteRect     = {{182.0, 322.0}, {162.0, 22.0}};
static const NSRect kSetAccessRect    = {{12.0,  299.0}, {332.0, 19.0}};

static const NSRect kSetPosRects[3] = {
    {{12.0,  262.0}, {106.0, 22.0}},
    {{125.0, 262.0}, {106.0, 22.0}},
    {{238.0, 262.0}, {106.0, 22.0}}
};

static const NSRect kSetPrevRects[3] = {
    {{12.0,  220.0}, {106.0, 22.0}},
    {{125.0, 220.0}, {106.0, 22.0}},
    {{238.0, 220.0}, {106.0, 22.0}}
};

static const NSRect kSetLimitRects[4] = {
    {{12.0,  178.0}, {78.0, 22.0}},
    {{97.0,  178.0}, {78.0, 22.0}},
    {{182.0, 178.0}, {78.0, 22.0}},
    {{267.0, 178.0}, {77.0, 22.0}}
};
static const size_t kLimitChoices[4] = { 50, 100, 200, 500 };

static const NSRect kSetCapImgRect   = {{12.0,  136.0}, {162.0, 22.0}};
static const NSRect kSetCapFileRect  = {{182.0, 136.0}, {162.0, 22.0}};
static const NSRect kSetLoginRect    = {{12.0,   92.0}, {332.0, 24.0}};
static const NSRect kSetClearUnpRect = {{12.0,   48.0}, {122.0, 24.0}};
static const NSRect kSetClearAllRect = {{142.0,  48.0}, {104.0, 24.0}};
static const NSRect kSetQuitRect     = {{254.0,  48.0}, {90.0,  24.0}};
static const NSRect kSetUpdateRect   = {{218.0,   6.0}, {128.0, 20.0}};

enum {
    kCBHitNone = 0,
    kCBHitSearchClear,
    kCBHitPause,
    kCBHitAutoPaste,
    kCBHitSettings,
    kCBHitPausedStrip,
    kCBHitClearFooter,
    kCBHitRow,
    kCBHitRowPin,
    kCBHitRowDelete,
    // Settings hits
    kCBHitSetDone = 100,
    kCBHitSetCopy,
    kCBHitSetPaste,
    kCBHitSetAccess,
    kCBHitSetPos0,
    kCBHitSetPos1,
    kCBHitSetPos2,
    kCBHitSetPrev0,
    kCBHitSetPrev1,
    kCBHitSetPrev2,
    kCBHitSetLimit0,
    kCBHitSetLimit1,
    kCBHitSetLimit2,
    kCBHitSetLimit3,
    kCBHitSetCapImg,
    kCBHitSetCapFile,
    kCBHitSetLogin,
    kCBHitSetClearUnp,
    kCBHitSetClearAll,
    kCBHitSetQuit,
    kCBHitSetUpdate
};

@implementation CBPopoverView {
    const CBHistoryStore *_store;
    NSString             *_dataDir;
    CBPopoverSettings     _settings;

    BOOL                  _settingsMode;
    char                  _query[128];
    size_t                _queryLen;

    size_t                _filtered[kCBMaxCapacity + 4];
    size_t                _filteredCount;
    NSInteger             _selectedIdx;  // index into _filtered
    NSInteger             _scrollOffset; // first visible index in _filtered
    CGFloat               _scrollAccum;

    int                   _hoveredHit;
    NSInteger             _hoveredRow;   // 0..visibleRows-1, or -1

    BOOL                  _caretOn;
    CALayer              *_caretLayer;
    dispatch_source_t     _caretTimer;
    NSTrackingArea       *_trackingArea;

    // Ephemeral thumbnail cache (CGImageRef wrapped via __bridge id), cleared on dealloc
    NSMutableDictionary<NSNumber *, id> *_thumbCache;
}

- (instancetype)initWithFrame:(NSRect)frame
                        store:(const CBHistoryStore *)store
                dataDirectory:(NSString *)dataDir
                     settings:(const CBPopoverSettings *)settings {
    self = [super initWithFrame:frame];
    if (self) {
        self.wantsLayer = YES;
        _store = store;
        _dataDir = [dataDir copy];
        if (settings) _settings = *settings;
        _hoveredRow = -1;
        _caretOn = YES;
        _thumbCache = [NSMutableDictionary dictionaryWithCapacity:16];

        // Dedicated 1.5x16 pt CALayer for the blinking caret -> 0 bitmap repaints & 0% CPU while open!
        _caretLayer = [CALayer layer];
        CGColorRef caretBlue = CGColorCreateSRGB(0.04, 0.52, 1.0, 1.0);
        _caretLayer.backgroundColor = caretBlue;
        CGColorRelease(caretBlue);
        _caretLayer.cornerRadius = 0.75;
        _caretLayer.frame = CGRectMake(37.0, 376.0, 1.5, 16.0);
        [self.layer addSublayer:_caretLayer];

        [self refilterResetSelection:YES];
        [self startCaretTimer];
    }
    return self;
}

- (void)dealloc {
    [self stopTimers];
    [_thumbCache removeAllObjects];
}

- (void)stopTimers {
    if (_caretTimer) {
        dispatch_source_cancel(_caretTimer);
        _caretTimer = nil;
    }
}

- (void)startCaretTimer {
    [self stopTimers];
    if (_settingsMode) return;
    __weak typeof(self) weakSelf = self;
    dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(t,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(550 * NSEC_PER_MSEC)),
                              550ULL * NSEC_PER_MSEC,
                              80ULL * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(t, ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || s->_settingsMode) return;
        s->_caretOn = !s->_caretOn;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        s->_caretLayer.opacity = s->_caretOn ? 1.0f : 0.0f;
        [CATransaction commit];
    });
    _caretTimer = t;
    dispatch_resume(t);
}

- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { (void)event; return YES; }
- (BOOL)isOpaque { return NO; }

- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    if (self.window) [self renderContents];
}

- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    [self renderContents];
}

- (void)viewDidChangeBackingProperties {
    [super viewDidChangeBackingProperties];
    [self renderContents];
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (_trackingArea) [self removeTrackingArea:_trackingArea];
    _trackingArea = [[NSTrackingArea alloc] initWithRect:self.bounds
                                                 options:(NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways)
                                                   owner:self
                                                userInfo:nil];
    [self addTrackingArea:_trackingArea];
}

- (NSInteger)visibleRowCount {
    return _settings.paused ? 8 : 9;
}

- (CGFloat)listTopY {
    return _settings.paused ? kCBListPausedY : kCBListTopY;
}

- (void)reloadWithStore:(const CBHistoryStore *)store
               settings:(const CBPopoverSettings *)settings {
    _store = store;
    if (settings) _settings = *settings;
    [self refilterResetSelection:NO];
    [self renderContents];
}

- (void)refilterResetSelection:(BOOL)resetSel {
    uint64_t prevId = 0;
    if (!resetSel && _store && _selectedIdx >= 0 && (size_t)_selectedIdx < _filteredCount) {
        size_t sIdx = _filtered[_selectedIdx];
        if (sIdx < _store->count) prevId = _store->items[sIdx].id;
    }

    _filteredCount = _store ? cb_store_filter(_store, _query, _filtered, kCBMaxCapacity + 4) : 0;

    if (_filteredCount == 0) {
        _selectedIdx = -1;
        _scrollOffset = 0;
        return;
    }

    if (resetSel) {
        _selectedIdx = 0;
        _scrollOffset = 0;
    } else {
        NSInteger found = -1;
        if (prevId != 0 && _store) {
            for (size_t i = 0; i < _filteredCount; i++) {
                if (_store->items[_filtered[i]].id == prevId) {
                    found = (NSInteger)i;
                    break;
                }
            }
        }
        if (found >= 0) {
            _selectedIdx = found;
        } else if (_selectedIdx < 0) {
            _selectedIdx = 0;
        } else if ((size_t)_selectedIdx >= _filteredCount) {
            _selectedIdx = (NSInteger)_filteredCount - 1;
        }
    }
    [self clampScroll];
}

- (void)clampScroll {
    NSInteger vis = [self visibleRowCount];
    if (_filteredCount <= (size_t)vis) {
        _scrollOffset = 0;
        return;
    }
    NSInteger maxOff = (NSInteger)_filteredCount - vis;
    if (_scrollOffset < 0) _scrollOffset = 0;
    if (_scrollOffset > maxOff) _scrollOffset = maxOff;
    if (_selectedIdx >= 0) {
        if (_selectedIdx < _scrollOffset) _scrollOffset = _selectedIdx;
        if (_selectedIdx >= _scrollOffset + vis) _scrollOffset = _selectedIdx - vis + 1;
    }
}

// -----------------------------------------------------------------------------
// Ephemeral Disk-Backed Thumbnail Loader (zero idle RAM)
// -----------------------------------------------------------------------------

- (CGImageRef)thumbnailForItem:(const CBItem *)item {
    if (!item || item->kind != CBItemKindImage || !item->thumbFile[0]) return NULL;
    NSNumber *key = @(item->id);
    id cached = _thumbCache[key];
    if (cached) {
        return (__bridge CGImageRef)cached;
    }
    if (_thumbCache.count >= 32) {
        [_thumbCache removeAllObjects];
    }
    if (strstr(item->thumbFile, "..") != NULL || item->thumbFile[0] == '/') return NULL;
    NSString *path = [_dataDir stringByAppendingPathComponent:[NSString stringWithUTF8String:item->thumbFile]];
    NSData *data = [NSData dataWithContentsOfFile:path options:0 error:nil];
    if (data.length == 0) return NULL;

    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithData:data];
    CGImageRef cg = rep.CGImage;
    if (!cg) return NULL;
    _thumbCache[key] = (__bridge id)cg;
    return cg;
}

// -----------------------------------------------------------------------------
// Pure CoreText & Vector Drawing Primitives
// -----------------------------------------------------------------------------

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

- (void)drawText:(const char *)utf8
         atPoint:(NSPoint)pt
        maxWidth:(CGFloat)maxW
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

    if (maxW > 4.0) {
        double w = CTLineGetTypographicBounds(line, NULL, NULL, NULL);
        if (w > (double)maxW) {
            CFStringRef ellStr = CFSTR("\u2026");
            CFAttributedStringRef ellAttr = CFAttributedStringCreate(kCFAllocatorDefault, ellStr, attrs);
            CTLineRef ellToken = CTLineCreateWithAttributedString(ellAttr);
            truncLine = CTLineCreateTruncatedLine(line, (double)maxW, kCTLineTruncationEnd, ellToken);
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

- (void)drawCenteredText:(const char *)utf8 inRect:(NSRect)rect font:(CTFontRef)font color:(CGColorRef)color inContext:(CGContextRef)ctx {
    CGFloat w = [self measureText:utf8 font:font];
    CGFloat capH = CTFontGetCapHeight(font);
    CGFloat x = rect.origin.x + floor((rect.size.width - w) * 0.5);
    CGFloat y = rect.origin.y + floor((rect.size.height - capH) * 0.5) + 0.5;
    [self drawText:utf8 atPoint:NSMakePoint(x, y) maxWidth:rect.size.width - 6.0 font:font color:color inContext:ctx];
}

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

// -----------------------------------------------------------------------------
// Crisp Vector Icons
// -----------------------------------------------------------------------------

- (void)drawSearchIcon:(CGContextRef)ctx center:(CGPoint)c color:(CGColorRef)color {
    CGContextSaveGState(ctx);
    CGContextSetStrokeColorWithColor(ctx, color);
    CGContextSetLineWidth(ctx, 1.35);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextAddArc(ctx, c.x - 1.2, c.y + 1.2, 4.0, 0, 2.0 * M_PI, 0);
    CGContextStrokePath(ctx);
    CGContextMoveToPoint(ctx, c.x + 1.8, c.y - 1.8);
    CGContextAddLineToPoint(ctx, c.x + 4.8, c.y - 4.8);
    CGContextStrokePath(ctx);
    CGContextRestoreGState(ctx);
}

- (void)drawPausePlayIcon:(CGContextRef)ctx center:(CGPoint)c color:(CGColorRef)color isPaused:(BOOL)isPaused {
    CGContextSaveGState(ctx);
    CGContextSetFillColorWithColor(ctx, color);
    CGContextSetStrokeColorWithColor(ctx, color);
    if (isPaused) {
        // Play triangle (resume)
        CGContextMoveToPoint(ctx, c.x - 3.2, c.y - 4.5);
        CGContextAddLineToPoint(ctx, c.x + 4.6, c.y);
        CGContextAddLineToPoint(ctx, c.x - 3.2, c.y + 4.5);
        CGContextClosePath(ctx);
        CGContextFillPath(ctx);
    } else {
        // Two rounded vertical pause bars
        [self fillRoundedRect:NSMakeRect(c.x - 3.8, c.y - 4.5, 2.5, 9.0) radius:1.0 inContext:ctx];
        [self fillRoundedRect:NSMakeRect(c.x + 1.3, c.y - 4.5, 2.5, 9.0) radius:1.0 inContext:ctx];
    }
    CGContextRestoreGState(ctx);
}

- (void)drawAutoPasteIcon:(CGContextRef)ctx center:(CGPoint)c color:(CGColorRef)color {
    // Crisp lightning bolt symbolizing instant auto-paste
    CGContextSaveGState(ctx);
    CGContextSetFillColorWithColor(ctx, color);
    CGContextMoveToPoint(ctx, c.x + 0.8, c.y + 5.6);
    CGContextAddLineToPoint(ctx, c.x - 4.2, c.y - 0.4);
    CGContextAddLineToPoint(ctx, c.x - 0.2, c.y - 0.4);
    CGContextAddLineToPoint(ctx, c.x - 1.4, c.y - 5.6);
    CGContextAddLineToPoint(ctx, c.x + 4.2, c.y + 0.8);
    CGContextAddLineToPoint(ctx, c.x + 0.2, c.y + 0.8);
    CGContextClosePath(ctx);
    CGContextFillPath(ctx);
    CGContextRestoreGState(ctx);
}

- (void)drawGearIcon:(CGContextRef)ctx center:(CGPoint)c color:(CGColorRef)color {
    CGContextSaveGState(ctx);
    CGContextSetStrokeColorWithColor(ctx, color);
    CGContextSetLineWidth(ctx, 1.35);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextAddArc(ctx, c.x, c.y, 2.6, 0, 2.0 * M_PI, 0);
    CGContextStrokePath(ctx);
    for (int i = 0; i < 6; i++) {
        double ang = (double)i * M_PI / 3.0;
        CGFloat x1 = c.x + (CGFloat)(cos(ang) * 3.8);
        CGFloat y1 = c.y + (CGFloat)(sin(ang) * 3.8);
        CGFloat x2 = c.x + (CGFloat)(cos(ang) * 5.6);
        CGFloat y2 = c.y + (CGFloat)(sin(ang) * 5.6);
        CGContextMoveToPoint(ctx, x1, y1);
        CGContextAddLineToPoint(ctx, x2, y2);
    }
    CGContextStrokePath(ctx);
    CGContextRestoreGState(ctx);
}

- (void)drawPinIcon:(CGContextRef)ctx center:(CGPoint)c color:(CGColorRef)color filled:(BOOL)filled {
    CGContextSaveGState(ctx);
    CGContextSetStrokeColorWithColor(ctx, color);
    CGContextSetFillColorWithColor(ctx, color);
    CGContextSetLineWidth(ctx, 1.25);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);

    // Classic angled pushpin
    CGContextMoveToPoint(ctx, c.x - 0.8, c.y + 4.2);
    CGContextAddLineToPoint(ctx, c.x + 4.2, c.y - 0.8);
    CGContextAddLineToPoint(ctx, c.x + 1.8, c.y - 2.2);
    CGContextAddLineToPoint(ctx, c.x - 2.2, c.y + 1.8);
    CGContextClosePath(ctx);
    if (filled) CGContextFillPath(ctx);
    else CGContextStrokePath(ctx);

    // Needle
    CGContextMoveToPoint(ctx, c.x - 1.2, c.y - 1.2);
    CGContextAddLineToPoint(ctx, c.x - 4.4, c.y - 4.4);
    CGContextStrokePath(ctx);
    CGContextRestoreGState(ctx);
}

- (void)drawCrossIcon:(CGContextRef)ctx center:(CGPoint)c size:(CGFloat)d color:(CGColorRef)color {
    CGContextSaveGState(ctx);
    CGContextSetStrokeColorWithColor(ctx, color);
    CGContextSetLineWidth(ctx, 1.4);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextMoveToPoint(ctx, c.x - d, c.y - d);
    CGContextAddLineToPoint(ctx, c.x + d, c.y + d);
    CGContextMoveToPoint(ctx, c.x - d, c.y + d);
    CGContextAddLineToPoint(ctx, c.x + d, c.y - d);
    CGContextStrokePath(ctx);
    CGContextRestoreGState(ctx);
}

- (void)drawFileIcon:(CGContextRef)ctx center:(CGPoint)c color:(CGColorRef)color {
    CGContextSaveGState(ctx);
    CGContextSetStrokeColorWithColor(ctx, color);
    CGContextSetLineWidth(ctx, 1.2);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);
    CGContextMoveToPoint(ctx, c.x - 4.2, c.y - 5.5);
    CGContextAddLineToPoint(ctx, c.x + 4.2, c.y - 5.5);
    CGContextAddLineToPoint(ctx, c.x + 4.2, c.y + 2.2);
    CGContextAddLineToPoint(ctx, c.x + 1.0, c.y + 5.5);
    CGContextAddLineToPoint(ctx, c.x - 4.2, c.y + 5.5);
    CGContextClosePath(ctx);
    CGContextStrokePath(ctx);
    CGContextMoveToPoint(ctx, c.x + 1.0, c.y + 5.5);
    CGContextAddLineToPoint(ctx, c.x + 1.0, c.y + 2.2);
    CGContextAddLineToPoint(ctx, c.x + 4.2, c.y + 2.2);
    CGContextStrokePath(ctx);
    CGContextRestoreGState(ctx);
}

- (void)drawLinkIcon:(CGContextRef)ctx center:(CGPoint)c color:(CGColorRef)color {
    CGContextSaveGState(ctx);
    CGContextSetStrokeColorWithColor(ctx, color);
    CGContextSetLineWidth(ctx, 1.25);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    // Two tilted chain links
    CGRect l1 = CGRectMake(c.x - 5.2, c.y - 2.3, 6.2, 4.6);
    CGRect l2 = CGRectMake(c.x - 1.0, c.y - 2.3, 6.2, 4.6);
    [self strokeRoundedRect:l1 radius:2.3 width:1.2 inContext:ctx];
    [self strokeRoundedRect:l2 radius:2.3 width:1.2 inContext:ctx];
    CGContextRestoreGState(ctx);
}

// -----------------------------------------------------------------------------
// Pure CPU CGBitmapContext -> CALayer.contents Render Pass (zero Metal/AGX)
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
    NSAppearance *app = self.effectiveAppearance ?: [NSAppearance currentDrawingAppearance];
    BOOL isDark = [[app bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]]
                   isEqualToString:NSAppearanceNameDarkAqua];

    // 1. Outer frosted-obsidian / crisp-light card matching QuietBar & BasicTimer
    CGContextSetRGBFillColor(ctx, isDark ? 0.135 : 0.975, isDark ? 0.138 : 0.978, isDark ? 0.152 : 0.988, 0.975);
    [self fillRoundedRect:NSInsetRect(bounds, 0.5, 0.5) radius:12.0 inContext:ctx];

    CGContextSetRGBStrokeColor(ctx, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 0.16 : 0.12);
    [self strokeRoundedRect:NSInsetRect(bounds, 0.5, 0.5) radius:12.0 width:1.0 inContext:ctx];

    if (isDark) {
        CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, 0.05);
        [self strokeRoundedRect:NSInsetRect(bounds, 1.5, 1.5) radius:11.0 width:1.0 inContext:ctx];
    }

    // Palette
    CGColorRef fg       = CGColorCreateSRGB(isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 0.95 : 0.90);
    CGColorRef secFG    = CGColorCreateSRGB(isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 0.62 : 0.56);
    CGColorRef mutedFG  = CGColorCreateSRGB(isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 0.40 : 0.42);
    CGColorRef whiteCG  = CGColorCreateSRGB(1.0, 1.0, 1.0, 1.0);
    CGColorRef blueCG   = CGColorCreateSRGB(0.04, 0.52, 1.0, 1.0);
    CGColorRef greenCG  = CGColorCreateSRGB(0.19, isDark ? 0.82 : 0.70, 0.35, 1.0);
    CGColorRef amberCG  = CGColorCreateSRGB(1.0, isDark ? 0.62 : 0.52, 0.04, 1.0);
    CGColorRef redCG    = CGColorCreateSRGB(1.0, isDark ? 0.271 : 0.231, isDark ? 0.227 : 0.188, 1.0);

    if (_settingsMode) {
        [self renderSettingsInContext:ctx isDark:isDark fg:fg secFG:secFG mutedFG:mutedFG
                              whiteCG:whiteCG blueCG:blueCG greenCG:greenCG amberCG:amberCG redCG:redCG];
    } else {
        [self renderHistoryInContext:ctx isDark:isDark fg:fg secFG:secFG mutedFG:mutedFG
                             whiteCG:whiteCG blueCG:blueCG greenCG:greenCG amberCG:amberCG redCG:redCG];
    }

    CGColorRelease(fg);
    CGColorRelease(secFG);
    CGColorRelease(mutedFG);
    CGColorRelease(whiteCG);
    CGColorRelease(blueCG);
    CGColorRelease(greenCG);
    CGColorRelease(amberCG);
    CGColorRelease(redCG);
}

- (void)renderHistoryInContext:(CGContextRef)ctx
                        isDark:(BOOL)isDark
                            fg:(CGColorRef)fg
                         secFG:(CGColorRef)secFG
                       mutedFG:(CGColorRef)mutedFG
                       whiteCG:(CGColorRef)whiteCG
                        blueCG:(CGColorRef)blueCG
                       greenCG:(CGColorRef)greenCG
                       amberCG:(CGColorRef)amberCG
                         redCG:(CGColorRef)redCG {
    (void)greenCG;

    NSFont *searchFont = [NSFont systemFontOfSize:13.0 weight:NSFontWeightRegular];
    NSFont *rowFont    = [NSFont systemFontOfSize:12.5 weight:NSFontWeightRegular];
    NSFont *rowBold    = [NSFont systemFontOfSize:12.5 weight:NSFontWeightMedium];
    NSFont *badgeFont  = [NSFont monospacedDigitSystemFontOfSize:10.5 weight:NSFontWeightMedium];
    NSFont *smallFont  = [NSFont monospacedDigitSystemFontOfSize:10.0 weight:NSFontWeightRegular];
    NSFont *smallBold  = [NSFont monospacedDigitSystemFontOfSize:10.0 weight:NSFontWeightSemibold];

    CTFontRef ctSearch = (__bridge CTFontRef)searchFont;
    CTFontRef ctRow    = (__bridge CTFontRef)rowFont;
    CTFontRef ctRowB   = (__bridge CTFontRef)rowBold;
    CTFontRef ctBadge  = (__bridge CTFontRef)badgeFont;
    CTFontRef ctSmall  = (__bridge CTFontRef)smallFont;
    CTFontRef ctSmallB = (__bridge CTFontRef)smallBold;

    // 1. Search capsule
    CGContextSetRGBFillColor(ctx, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 0.08 : 0.055);
    [self fillRoundedRect:kSearchBoxRect radius:8.0 inContext:ctx];
    CGContextSetRGBStrokeColor(ctx, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 0.14 : 0.10);
    [self strokeRoundedRect:kSearchBoxRect radius:8.0 width:0.8 inContext:ctx];

    [self drawSearchIcon:ctx center:CGPointMake(25.0, 384.0) color:secFG];

    CGFloat searchTextX = 37.0;
    CGFloat searchMaxW = _queryLen > 0 ? 196.0 : 212.0;
    CGFloat searchTextY = 379.5;
    CGFloat caretX = searchTextX;
    if (_queryLen > 0) {
        [self drawText:_query atPoint:NSMakePoint(searchTextX, searchTextY)
              maxWidth:searchMaxW font:ctSearch color:fg inContext:ctx];
        CGFloat tw = [self measureText:_query font:ctSearch];
        if (tw > searchMaxW) tw = searchMaxW;
        caretX = searchTextX + tw + 1.5;
        // Clear search pill
        if (_hoveredHit == kCBHitSearchClear) {
            CGContextSetRGBFillColor(ctx, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 0.18 : 0.12);
            [self fillRoundedRect:kSearchClearRect radius:9.0 inContext:ctx];
        }
        [self drawCrossIcon:ctx center:CGPointMake(NSMidX(kSearchClearRect), NSMidY(kSearchClearRect))
                       size:3.2 color:secFG];
    } else {
        [self drawText:"Type to search\xE2\x80\xA6" atPoint:NSMakePoint(searchTextX + 4.0, searchTextY)
              maxWidth:140.0 font:ctSearch color:mutedFG inContext:ctx];
        const char *hk = "\xE2\x87\xA7\xE2\x8C\x98" "C"; // ⇧⌘C
        CGFloat hkW = [self measureText:hk font:ctSmall];
        [self drawText:hk atPoint:NSMakePoint(NSMaxX(kSearchBoxRect) - hkW - 8.0, 380.5)
              maxWidth:40.0 font:ctSmall color:mutedFG inContext:ctx];
    }
    if (_caretLayer) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _caretLayer.hidden = NO;
        _caretLayer.frame = CGRectMake(caretX, 376.0, 1.5, 16.0);
        _caretLayer.opacity = _caretOn ? 1.0f : 0.0f;
        [CATransaction commit];
    }

    // 2. Top-right action buttons: Pause, Auto-Paste, Settings
    if (_hoveredHit == kCBHitPause || _settings.paused) {
        if (_settings.paused) {
            CGContextSetRGBFillColor(ctx, 1.0, 0.62, 0.04, isDark ? 0.24 : 0.18);
        } else {
            CGContextSetRGBFillColor(ctx, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 0.12 : 0.07);
        }
        [self fillRoundedRect:kPauseBtnRect radius:7.0 inContext:ctx];
    }
    [self drawPausePlayIcon:ctx center:CGPointMake(NSMidX(kPauseBtnRect), NSMidY(kPauseBtnRect))
                      color:(_settings.paused ? amberCG : secFG) isPaused:_settings.paused];

    if (_hoveredHit == kCBHitAutoPaste || _settings.autoPasteEnabled) {
        if (_settings.autoPasteEnabled) {
            CGContextSetRGBFillColor(ctx, 0.04, 0.52, 1.0, isDark ? 0.24 : 0.16);
        } else {
            CGContextSetRGBFillColor(ctx, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 0.12 : 0.07);
        }
        [self fillRoundedRect:kAutoPasteRect radius:7.0 inContext:ctx];
    }
    [self drawAutoPasteIcon:ctx center:CGPointMake(NSMidX(kAutoPasteRect), NSMidY(kAutoPasteRect))
                      color:(_settings.autoPasteEnabled ? blueCG : secFG)];

    if (_hoveredHit == kCBHitSettings) {
        CGContextSetRGBFillColor(ctx, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 0.12 : 0.07);
        [self fillRoundedRect:kSettingsBtnRect radius:7.0 inContext:ctx];
    }
    [self drawGearIcon:ctx center:CGPointMake(NSMidX(kSettingsBtnRect), NSMidY(kSettingsBtnRect)) color:secFG];

    // Top divider
    CGContextSetRGBFillColor(ctx, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 0.10 : 0.08);
    CGContextFillRect(ctx, CGRectMake(12.0, 361.0, kCBPopW - 24.0, 0.75));

    // Paused banner strip
    if (_settings.paused) {
        CGContextSetRGBFillColor(ctx, 1.0, 0.62, 0.04, (_hoveredHit == kCBHitPausedStrip) ? 0.28 : 0.18);
        [self fillRoundedRect:kPausedStripRect radius:6.0 inContext:ctx];
        [self drawCenteredText:"Monitoring paused (0% CPU) \xC2\xB7 Click to resume"
                        inRect:kPausedStripRect font:ctSmallB color:amberCG inContext:ctx];
    }

    // 3. History list rows
    NSInteger visRows = [self visibleRowCount];
    CGFloat topY = [self listTopY];

    if (_filteredCount == 0 || !_store) {
        const char *msg = (_queryLen > 0) ? "No matching clips" : "Clipboard history is empty";
        const char *sub = (_queryLen > 0) ? "Press Esc to clear search" : "Copy text, images, or files to start";
        [self drawCenteredText:msg inRect:NSMakeRect(20.0, 212.0, kCBPopW - 40.0, 24.0)
                          font:ctRowB color:secFG inContext:ctx];
        [self drawCenteredText:sub inRect:NSMakeRect(20.0, 190.0, kCBPopW - 40.0, 20.0)
                          font:ctSmall color:mutedFG inContext:ctx];
    } else {
        for (NSInteger r = 0; r < visRows; r++) {
            NSInteger fi = _scrollOffset + r;
            if (fi < 0 || (size_t)fi >= _filteredCount) break;
            size_t storeIdx = _filtered[fi];
            if (storeIdx >= _store->count) continue;
            const CBItem *it = &_store->items[storeIdx];

            CGFloat rowY = topY - (CGFloat)(r + 1) * kCBRowH;
            NSRect rowRect = NSMakeRect(8.0, rowY, kCBPopW - 16.0, kCBRowH - 2.0);
            BOOL isSel = (fi == _selectedIdx);
            BOOL isHov = (r == _hoveredRow);

            if (isSel) {
                CGContextSetFillColorWithColor(ctx, blueCG);
                [self fillRoundedRect:rowRect radius:7.0 inContext:ctx];
            } else if (isHov) {
                CGContextSetRGBFillColor(ctx, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 0.09 : 0.06);
                [self fillRoundedRect:rowRect radius:7.0 inContext:ctx];
            }

            CGColorRef rowFG    = isSel ? whiteCG : fg;
            CGColorRef rowSubFG = isSel ? whiteCG : mutedFG;
            CGFloat textX = 36.0;

            // Leading visual indicator
            if (it->kind == CBItemKindImage) {
                CGRect tr = CGRectMake(14.0, rowY + 5.0, 26.0, 20.0);
                CGImageRef thumb = [self thumbnailForItem:it];
                CGContextSaveGState(ctx);
                CGPathRef tp = CGPathCreateWithRoundedRect(tr, 4.0, 4.0, NULL);
                CGContextAddPath(ctx, tp);
                CGContextClip(ctx);
                if (thumb) {
                    CGContextDrawImage(ctx, tr, thumb);
                } else {
                    CGContextSetRGBFillColor(ctx, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, 0.14);
                    CGContextFillRect(ctx, tr);
                }
                CGContextRestoreGState(ctx);
                CGPathRelease(tp);
                CGContextSetRGBStrokeColor(ctx, isSel ? 1.0 : (isDark ? 1.0 : 0.0),
                                           isSel ? 1.0 : (isDark ? 1.0 : 0.0),
                                           isSel ? 1.0 : (isDark ? 1.0 : 0.0), isSel ? 0.45 : 0.20);
                [self strokeRoundedRect:tr radius:4.0 width:0.75 inContext:ctx];
                textX = 46.0;
            } else if (it->hasColor) {
                CGRect cr = CGRectMake(16.0, rowY + 8.0, 14.0, 14.0);
                CGContextSetRGBFillColor(ctx, it->colorR / 255.0, it->colorG / 255.0, it->colorB / 255.0, 1.0);
                [self fillRoundedRect:cr radius:4.0 inContext:ctx];
                CGContextSetRGBStrokeColor(ctx, isSel ? 1.0 : (isDark ? 1.0 : 0.0),
                                           isSel ? 1.0 : (isDark ? 1.0 : 0.0),
                                           isSel ? 1.0 : (isDark ? 1.0 : 0.0), isSel ? 0.70 : 0.28);
                [self strokeRoundedRect:cr radius:4.0 width:0.8 inContext:ctx];
                textX = 36.0;
            } else if (it->kind == CBItemKindFiles) {
                [self drawFileIcon:ctx center:CGPointMake(23.0, rowY + 15.0) color:(isSel ? whiteCG : secFG)];
                textX = 36.0;
            } else if (it->isURL) {
                [self drawLinkIcon:ctx center:CGPointMake(23.0, rowY + 15.0) color:(isSel ? whiteCG : blueCG)];
                textX = 36.0;
            } else if (it->pinned) {
                [self drawPinIcon:ctx center:CGPointMake(23.0, rowY + 15.0) color:(isSel ? whiteCG : amberCG) filled:YES];
                textX = 36.0;
            } else {
                // Subtle dot
                CGContextSetRGBFillColor(ctx, isSel ? 1.0 : (isDark ? 1.0 : 0.0),
                                         isSel ? 1.0 : (isDark ? 1.0 : 0.0),
                                         isSel ? 1.0 : (isDark ? 1.0 : 0.0), isSel ? 0.55 : 0.25);
                CGContextAddArc(ctx, 23.0, rowY + 15.0, 2.2, 0, 2.0 * M_PI, 0);
                CGContextFillPath(ctx);
                textX = 36.0;
            }

            // Right accessory: hover action icons (Pin + Delete) OR shortcut badge (⌘1..⌘9) + pin marker
            CGFloat rightLimit = 302.0;
            if (isHov) {
                NSRect pinR = NSMakeRect(294.0, rowY + 4.0, 22.0, 22.0);
                NSRect delR = NSMakeRect(318.0, rowY + 4.0, 22.0, 22.0);
                if (_hoveredHit == kCBHitRowPin) {
                    CGContextSetRGBFillColor(ctx, isSel ? 1.0 : (isDark ? 1.0 : 0.0),
                                             isSel ? 1.0 : (isDark ? 1.0 : 0.0),
                                             isSel ? 1.0 : (isDark ? 1.0 : 0.0), isSel ? 0.24 : 0.14);
                    [self fillRoundedRect:pinR radius:5.0 inContext:ctx];
                } else if (_hoveredHit == kCBHitRowDelete) {
                    CGContextSetFillColorWithColor(ctx, redCG);
                    CGContextSaveGState(ctx);
                    CGContextSetAlpha(ctx, isSel ? 0.85 : 0.22);
                    [self fillRoundedRect:delR radius:5.0 inContext:ctx];
                    CGContextRestoreGState(ctx);
                }
                [self drawPinIcon:ctx center:CGPointMake(NSMidX(pinR), NSMidY(pinR))
                            color:(it->pinned ? (isSel ? whiteCG : amberCG) : (isSel ? whiteCG : secFG))
                           filled:it->pinned];
                [self drawCrossIcon:ctx center:CGPointMake(NSMidX(delR), NSMidY(delR))
                               size:3.4 color:(_hoveredHit == kCBHitRowDelete ? (isSel ? whiteCG : redCG) : (isSel ? whiteCG : secFG))];
                rightLimit = 288.0;
            } else {
                if (it->pinned && (it->kind != CBItemKindText || it->hasColor || it->isURL)) {
                    [self drawPinIcon:ctx center:CGPointMake(300.0, rowY + 15.0)
                                color:(isSel ? whiteCG : amberCG) filled:YES];
                    rightLimit = 288.0;
                }
                if (r < 9) {
                    char hkBuf[8];
                    snprintf(hkBuf, sizeof(hkBuf), "\xE2\x8C\x98%ld", (long)(r + 1)); // ⌘1..⌘9
                    CGContextSaveGState(ctx);
                    CGContextSetAlpha(ctx, isSel ? 0.85 : 0.65);
                    CGFloat kw = [self measureText:hkBuf font:ctBadge];
                    [self drawText:hkBuf atPoint:NSMakePoint(340.0 - kw, rowY + 10.5)
                          maxWidth:30.0 font:ctBadge color:rowSubFG inContext:ctx];
                    CGContextRestoreGState(ctx);
                }
            }

            // Snippet preview text
            CGFloat maxTextW = MAX(40.0, rightLimit - textX);
            [self drawText:it->preview
                   atPoint:NSMakePoint(textX, rowY + 10.5)
                  maxWidth:maxTextW
                      font:((isSel || it->pinned) ? ctRowB : ctRow)
                     color:rowFG
                 inContext:ctx];
        }

        // Thin scrollbar when overflowing
        if (_filteredCount > (size_t)visRows) {
            CGFloat trackH = (CGFloat)visRows * kCBRowH - 4.0;
            CGFloat trackY = topY - trackH - 2.0;
            CGFloat thumbH = MAX(20.0, trackH * ((CGFloat)visRows / (CGFloat)_filteredCount));
            CGFloat maxOff = (CGFloat)(_filteredCount - (size_t)visRows);
            CGFloat ratio = maxOff > 0.0 ? ((CGFloat)_scrollOffset / maxOff) : 0.0;
            CGFloat thumbY = (trackY + trackH - thumbH) - ratio * (trackH - thumbH);

            CGContextSetRGBFillColor(ctx, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 0.24 : 0.18);
            [self fillRoundedRect:NSMakeRect(kCBPopW - 5.5, thumbY, 2.5, thumbH) radius:1.25 inContext:ctx];
        }
    }

    // 4. Bottom metadata & shortcut legend footer
    CGContextSetRGBFillColor(ctx, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 0.10 : 0.08);
    CGContextFillRect(ctx, CGRectMake(12.0, 54.0, kCBPopW - 24.0, 0.75));

    char metaBuf[96] = {0};
    if (_hoveredHit == kCBHitPause) {
        strlcpy(metaBuf, _settings.paused ? "Resume clipboard monitoring" : "Pause monitoring (0% CPU)", sizeof(metaBuf));
    } else if (_hoveredHit == kCBHitAutoPaste) {
        strlcpy(metaBuf, _settings.autoPasteEnabled ? "Auto-Paste ON (\xE2\x8C\x98V) \xC2\xB7 Click for Copy Only"
                                                    : "Copy Only \xC2\xB7 Click to enable Auto-Paste (\xE2\x8C\x98V)", sizeof(metaBuf));
    } else if (_hoveredHit == kCBHitSettings) {
        strlcpy(metaBuf, "Settings, History Limit & Launch at Login (\xE2\x8C\x98,)", sizeof(metaBuf));
    } else if (_hoveredHit == kCBHitClearFooter) {
        strlcpy(metaBuf, "Clear all unpinned clipboard items", sizeof(metaBuf));
    } else if (_hoveredHit == kCBHitRowPin) {
        strlcpy(metaBuf, "Pin / unpin item (\xE2\x8C\xA5P)", sizeof(metaBuf));
    } else if (_hoveredHit == kCBHitRowDelete) {
        strlcpy(metaBuf, "Delete item from history (\xE2\x8C\xA5\xE2\x8C\xAB)", sizeof(metaBuf));
    } else if (_store && _selectedIdx >= 0 && (size_t)_selectedIdx < _filteredCount) {
        size_t sIdx = _filtered[_selectedIdx];
        if (sIdx < _store->count) {
            cb_format_item_meta(&_store->items[sIdx], (int64_t)time(NULL), metaBuf, sizeof(metaBuf));
        }
    } else {
        strlcpy(metaBuf, "ClipBar \xC2\xB7 Ultra-light clipboard manager", sizeof(metaBuf));
    }

    // Count pill on right of upper footer line
    char countBuf[24];
    size_t totalCount = _store ? _store->count : 0;
    if (_queryLen > 0) {
        snprintf(countBuf, sizeof(countBuf), "%zu of %zu", _filteredCount, totalCount);
    } else {
        snprintf(countBuf, sizeof(countBuf), "%zu / %zu", totalCount, _settings.historyLimit);
    }
    CGFloat countW = [self measureText:countBuf font:ctSmall];
    [self drawText:metaBuf atPoint:NSMakePoint(12.0, 34.0)
          maxWidth:(kCBPopW - 32.0 - countW) font:ctSmall color:secFG inContext:ctx];
    [self drawText:countBuf atPoint:NSMakePoint(kCBPopW - 12.0 - countW, 34.0)
          maxWidth:70.0 font:ctSmall color:mutedFG inContext:ctx];

    // Bottom legend + clickable Clear
    const char *legend = _settings.autoPasteEnabled
        ? "\xE2\x86\xB5 Paste  \xC2\xB7  \xE2\x8C\x98" "1-9  \xC2\xB7  \xE2\x8C\x98Y Preview  \xC2\xB7  \xE2\x8C\xA5P Pin"
        : "\xE2\x86\xB5 Copy  \xC2\xB7  \xE2\x8C\x98" "1-9  \xC2\xB7  \xE2\x8C\x98Y Preview  \xC2\xB7  \xE2\x8C\xA5P Pin";
    [self drawText:legend atPoint:NSMakePoint(12.0, 12.5) maxWidth:284.0 font:ctSmall color:mutedFG inContext:ctx];

    if (_hoveredHit == kCBHitClearFooter) {
        CGContextSetRGBFillColor(ctx, 1.0, 0.27, 0.23, isDark ? 0.20 : 0.12);
        [self fillRoundedRect:kClearFooterRect radius:5.0 inContext:ctx];
    }
    [self drawCenteredText:"Clear" inRect:kClearFooterRect font:ctSmallB
                     color:(_hoveredHit == kCBHitClearFooter ? redCG : secFG) inContext:ctx];
}

// -----------------------------------------------------------------------------
// Inline Settings Drawer (zero extra windows!)
// -----------------------------------------------------------------------------

- (void)drawPillButton:(NSRect)r
                 title:(const char *)title
                active:(BOOL)active
               hovered:(BOOL)hovered
                danger:(BOOL)danger
                isDark:(BOOL)isDark
                  font:(CTFontRef)font
                    fg:(CGColorRef)fg
                 secFG:(CGColorRef)secFG
               whiteCG:(CGColorRef)whiteCG
                blueCG:(CGColorRef)blueCG
                 redCG:(CGColorRef)redCG
             inContext:(CGContextRef)ctx {
    if (active) {
        CGContextSetFillColorWithColor(ctx, blueCG);
        [self fillRoundedRect:r radius:7.0 inContext:ctx];
        [self drawCenteredText:title inRect:r font:font color:whiteCG inContext:ctx];
    } else if (danger) {
        CGContextSetRGBFillColor(ctx, 1.0, 0.27, 0.23, hovered ? (isDark ? 0.30 : 0.20) : (isDark ? 0.16 : 0.10));
        [self fillRoundedRect:r radius:7.0 inContext:ctx];
        [self drawCenteredText:title inRect:r font:font color:redCG inContext:ctx];
    } else {
        CGContextSetRGBFillColor(ctx, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0,
                                 hovered ? (isDark ? 0.14 : 0.09) : (isDark ? 0.075 : 0.05));
        [self fillRoundedRect:r radius:7.0 inContext:ctx];
        [self drawCenteredText:title inRect:r font:font color:(hovered ? fg : secFG) inContext:ctx];
    }
}

- (void)renderSettingsInContext:(CGContextRef)ctx
                         isDark:(BOOL)isDark
                             fg:(CGColorRef)fg
                          secFG:(CGColorRef)secFG
                        mutedFG:(CGColorRef)mutedFG
                        whiteCG:(CGColorRef)whiteCG
                         blueCG:(CGColorRef)blueCG
                        greenCG:(CGColorRef)greenCG
                        amberCG:(CGColorRef)amberCG
                          redCG:(CGColorRef)redCG {
    NSFont *titleFont = [NSFont systemFontOfSize:14.0 weight:NSFontWeightSemibold];
    NSFont *labelFont = [NSFont systemFontOfSize:10.5 weight:NSFontWeightMedium];
    NSFont *pillFont  = [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium];
    NSFont *smallFont = [NSFont monospacedDigitSystemFontOfSize:10.0 weight:NSFontWeightRegular];
    NSFont *smallBold = [NSFont monospacedDigitSystemFontOfSize:10.0 weight:NSFontWeightSemibold];

    CTFontRef ctTitle  = (__bridge CTFontRef)titleFont;
    CTFontRef ctLabel  = (__bridge CTFontRef)labelFont;
    CTFontRef ctPill   = (__bridge CTFontRef)pillFont;
    CTFontRef ctSmall  = (__bridge CTFontRef)smallFont;
    CTFontRef ctSmallB = (__bridge CTFontRef)smallBold;

    // Header
    [self drawText:"ClipBar Settings" atPoint:NSMakePoint(14.0, 378.0) maxWidth:240.0 font:ctTitle color:fg inContext:ctx];
    [self drawPillButton:kSetDoneRect title:"Done" active:YES hovered:(_hoveredHit == kCBHitSetDone) danger:NO
                  isDark:isDark font:ctPill fg:fg secFG:secFG whiteCG:whiteCG blueCG:blueCG redCG:redCG inContext:ctx];

    CGContextSetRGBFillColor(ctx, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 0.10 : 0.08);
    CGContextFillRect(ctx, CGRectMake(12.0, 362.0, kCBPopW - 24.0, 0.75));

    // 1. On Select: Copy Only vs Auto-Paste
    [self drawText:"ON ITEM SELECT" atPoint:NSMakePoint(14.0, 348.0) maxWidth:200.0 font:ctLabel color:mutedFG inContext:ctx];
    [self drawPillButton:kSetCopyRect title:"Copy Only" active:(!_settings.autoPasteEnabled)
                 hovered:(_hoveredHit == kCBHitSetCopy) danger:NO isDark:isDark font:ctPill
                      fg:fg secFG:secFG whiteCG:whiteCG blueCG:blueCG redCG:redCG inContext:ctx];
    [self drawPillButton:kSetPasteRect title:"Auto-Paste (\xE2\x8C\x98V)" active:_settings.autoPasteEnabled
                 hovered:(_hoveredHit == kCBHitSetPaste) danger:NO isDark:isDark font:ctPill
                      fg:fg secFG:secFG whiteCG:whiteCG blueCG:blueCG redCG:redCG inContext:ctx];

    if (_settings.autoPasteEnabled && !_settings.accessibilityTrusted) {
        CGContextSetRGBFillColor(ctx, 1.0, 0.62, 0.04, (_hoveredHit == kCBHitSetAccess) ? 0.28 : 0.18);
        [self fillRoundedRect:kSetAccessRect radius:6.0 inContext:ctx];
        [self drawCenteredText:"Grant Accessibility Permission for \xE2\x8C\x98V \xE2\x86\x92"
                        inRect:kSetAccessRect font:ctSmallB color:amberCG inContext:ctx];
    } else if (_settings.autoPasteEnabled) {
        [self drawText:"Accessibility granted \xC2\xB7 pastes into active app"
               atPoint:NSMakePoint(14.0, 305.0) maxWidth:328.0 font:ctSmall color:greenCG inContext:ctx];
    } else {
        [self drawText:"Zero permissions needed \xC2\xB7 \xE2\x8C\xA5\xE2\x86\xB5 pastes once if enabled"
               atPoint:NSMakePoint(14.0, 305.0) maxWidth:328.0 font:ctSmall color:mutedFG inContext:ctx];
    }

    // 2. Popup position on ⇧⌘C
    [self drawText:"SHORTCUT (\xE2\x87\xA7\xE2\x8C\x98" "C) POPUP POSITION"
           atPoint:NSMakePoint(14.0, 287.0) maxWidth:260.0 font:ctLabel color:mutedFG inContext:ctx];
    static const char *const kPosNames[3] = { "Near Cursor", "Menu Bar", "Center" };
    for (int i = 0; i < 3; i++) {
        [self drawPillButton:kSetPosRects[i] title:kPosNames[i] active:(_settings.popupPosition == (CBPopupPosition)i)
                     hovered:(_hoveredHit == kCBHitSetPos0 + i) danger:NO isDark:isDark font:ctPill
                          fg:fg secFG:secFG whiteCG:whiteCG blueCG:blueCG redCG:redCG inContext:ctx];
    }

    // 3. Hover & keyboard preview sidecar
    [self drawText:"HOVER PREVIEW (\xE2\x8C\x98Y / \xE2\x8C\xA5Space)"
           atPoint:NSMakePoint(14.0, 246.0) maxWidth:280.0 font:ctLabel color:mutedFG inContext:ctx];
    static const char *const kPrevNames[3] = { "Auto (1.5s)", "\xE2\x8C\x98Y Only", "Off" };
    for (int i = 0; i < 3; i++) {
        [self drawPillButton:kSetPrevRects[i] title:kPrevNames[i] active:(_settings.previewMode == (CBPreviewMode)i)
                     hovered:(_hoveredHit == kCBHitSetPrev0 + i) danger:NO isDark:isDark font:ctPill
                          fg:fg secFG:secFG whiteCG:whiteCG blueCG:blueCG redCG:redCG inContext:ctx];
    }

    // 4. History limit
    [self drawText:"HISTORY LIMIT (PINNED ITEMS KEPT)"
           atPoint:NSMakePoint(14.0, 204.0) maxWidth:260.0 font:ctLabel color:mutedFG inContext:ctx];
    static const char *const kLimNames[4] = { "50", "100", "200", "500" };
    for (int i = 0; i < 4; i++) {
        [self drawPillButton:kSetLimitRects[i] title:kLimNames[i] active:(_settings.historyLimit == kLimitChoices[i])
                     hovered:(_hoveredHit == kCBHitSetLimit0 + i) danger:NO isDark:isDark font:ctPill
                          fg:fg secFG:secFG whiteCG:whiteCG blueCG:blueCG redCG:redCG inContext:ctx];
    }

    // 5. Capture types
    [self drawText:"CAPTURE TYPES (PASSWORDS ALWAYS IGNORED)"
           atPoint:NSMakePoint(14.0, 162.0) maxWidth:320.0 font:ctLabel color:mutedFG inContext:ctx];
    [self drawPillButton:kSetCapImgRect
                   title:(_settings.captureImages ? "Images (Disk): On" : "Images (Disk): Off")
                  active:_settings.captureImages hovered:(_hoveredHit == kCBHitSetCapImg) danger:NO
                  isDark:isDark font:ctPill fg:fg secFG:secFG whiteCG:whiteCG blueCG:blueCG redCG:redCG inContext:ctx];
    [self drawPillButton:kSetCapFileRect
                   title:(_settings.captureFiles ? "File Paths: On" : "File Paths: Off")
                  active:_settings.captureFiles hovered:(_hoveredHit == kCBHitSetCapFile) danger:NO
                  isDark:isDark font:ctPill fg:fg secFG:secFG whiteCG:whiteCG blueCG:blueCG redCG:redCG inContext:ctx];

    // 6. Launch at Login pill switch (matching QuietBar)
    BOOL loginOn = _settings.launchAtLoginEnabled;
    CGContextSetRGBFillColor(ctx, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0,
                             (_hoveredHit == kCBHitSetLogin && _settings.launchAtLoginAvailable)
                                 ? (isDark ? 0.14 : 0.09) : (isDark ? 0.075 : 0.05));
    [self fillRoundedRect:kSetLoginRect radius:7.0 inContext:ctx];
    [self drawText:"Launch at Login" atPoint:NSMakePoint(24.0, 99.5) maxWidth:180.0
              font:ctPill color:(_settings.launchAtLoginAvailable ? fg : mutedFG) inContext:ctx];

    if (_settings.launchAtLoginRequiresApproval) {
        [self drawText:"Approve in Settings \xE2\x86\x92" atPoint:NSMakePoint(210.0, 100.0)
              maxWidth:124.0 font:ctSmallB color:amberCG inContext:ctx];
    } else {
        CGFloat swW = 28.0, swH = 15.0;
        NSRect swRect = NSMakeRect(NSMaxX(kSetLoginRect) - 10.0 - swW,
                                   kSetLoginRect.origin.y + (kSetLoginRect.size.height - swH) * 0.5,
                                   swW, swH);
        if (loginOn) {
            CGContextSetFillColorWithColor(ctx, greenCG);
        } else {
            CGContextSetRGBFillColor(ctx, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0,
                                     _settings.launchAtLoginAvailable ? (isDark ? 0.22 : 0.18) : 0.10);
        }
        [self fillRoundedRect:swRect radius:7.5 inContext:ctx];
        CGFloat knobCX = loginOn ? (NSMaxX(swRect) - 7.5) : (NSMinX(swRect) + 7.5);
        CGContextSetFillColorWithColor(ctx, whiteCG);
        CGContextAddArc(ctx, knobCX, NSMidY(swRect), 5.5, 0, 2.0 * M_PI, 0);
        CGContextFillPath(ctx);
    }

    // 6. Maintenance & Quit row
    [self drawPillButton:kSetClearUnpRect title:"Clear Unpinned" active:NO
                 hovered:(_hoveredHit == kCBHitSetClearUnp) danger:NO isDark:isDark font:ctPill
                      fg:fg secFG:secFG whiteCG:whiteCG blueCG:blueCG redCG:redCG inContext:ctx];
    [self drawPillButton:kSetClearAllRect title:"Clear All" active:NO
                 hovered:(_hoveredHit == kCBHitSetClearAll) danger:YES isDark:isDark font:ctPill
                      fg:fg secFG:secFG whiteCG:whiteCG blueCG:blueCG redCG:redCG inContext:ctx];
    [self drawPillButton:kSetQuitRect title:"Quit" active:NO
                 hovered:(_hoveredHit == kCBHitSetQuit) danger:YES isDark:isDark font:ctPill
                      fg:fg secFG:secFG whiteCG:whiteCG blueCG:blueCG redCG:redCG inContext:ctx];

    // 7. Footer: disk usage + version/update
    CGContextSetRGBFillColor(ctx, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 1.0 : 0.0, isDark ? 0.10 : 0.08);
    CGContextFillRect(ctx, CGRectMake(12.0, 32.0, kCBPopW - 24.0, 0.75));

    char diskSz[20];
    uint32_t clampedBytes = (_settings.diskUsageBytes > UINT32_MAX) ? UINT32_MAX : (uint32_t)_settings.diskUsageBytes;
    cb_format_byte_size(clampedBytes, diskSz, sizeof(diskSz));
    char footL[48];
    snprintf(footL, sizeof(footL), "%zu items \xC2\xB7 %s on disk", _store ? _store->count : 0, diskSz);
    [self drawText:footL atPoint:NSMakePoint(14.0, 12.0) maxWidth:196.0 font:ctSmall color:mutedFG inContext:ctx];

    char updBuf[28];
    CGColorRef updCol = (_hoveredHit == kCBHitSetUpdate) ? blueCG : mutedFG;
    CTFontRef updFont = ctSmall;
    if (_settings.updateState == CBUpdateStateChecking) {
        strlcpy(updBuf, "Checking\xE2\x80\xA6", sizeof(updBuf));
        updCol = secFG;
    } else if (_settings.updateState == CBUpdateStateUpToDate) {
        strlcpy(updBuf, "Up to date", sizeof(updBuf));
        updCol = greenCG;
    } else if (_settings.updateState == CBUpdateStateAvailable && _settings.latestVersion[0]) {
        snprintf(updBuf, sizeof(updBuf), "Update %s \xE2\x86\x97", _settings.latestVersion);
        updCol = blueCG;
        updFont = ctSmallB;
    } else if (_settings.updateState == CBUpdateStateOffline) {
        strlcpy(updBuf, "Offline \xC2\xB7 Retry", sizeof(updBuf));
        updCol = amberCG;
    } else {
        snprintf(updBuf, sizeof(updBuf), "%s \xC2\xB7 Update", _settings.versionText);
    }
    CGFloat updW = [self measureText:updBuf font:updFont];
    [self drawText:updBuf atPoint:NSMakePoint(kCBPopW - 14.0 - updW, 12.0) maxWidth:130.0 font:updFont color:updCol inContext:ctx];
}

// -----------------------------------------------------------------------------
// Hit Testing, Mouse, Scroll & Keyboard Handling
// -----------------------------------------------------------------------------

- (int)hitTestPoint:(NSPoint)pt outRow:(NSInteger *)outRow {
    if (outRow) *outRow = -1;

    if (_settingsMode) {
        if (NSPointInRect(pt, kSetDoneRect))     return kCBHitSetDone;
        if (NSPointInRect(pt, kSetCopyRect))     return kCBHitSetCopy;
        if (NSPointInRect(pt, kSetPasteRect))    return kCBHitSetPaste;
        if (_settings.autoPasteEnabled && !_settings.accessibilityTrusted && NSPointInRect(pt, kSetAccessRect)) {
            return kCBHitSetAccess;
        }
        for (int i = 0; i < 3; i++) {
            if (NSPointInRect(pt, kSetPosRects[i])) return kCBHitSetPos0 + i;
        }
        for (int i = 0; i < 3; i++) {
            if (NSPointInRect(pt, kSetPrevRects[i])) return kCBHitSetPrev0 + i;
        }
        for (int i = 0; i < 4; i++) {
            if (NSPointInRect(pt, kSetLimitRects[i])) return kCBHitSetLimit0 + i;
        }
        if (NSPointInRect(pt, kSetCapImgRect))   return kCBHitSetCapImg;
        if (NSPointInRect(pt, kSetCapFileRect))  return kCBHitSetCapFile;
        if (NSPointInRect(pt, kSetLoginRect))    return kCBHitSetLogin;
        if (NSPointInRect(pt, kSetClearUnpRect)) return kCBHitSetClearUnp;
        if (NSPointInRect(pt, kSetClearAllRect)) return kCBHitSetClearAll;
        if (NSPointInRect(pt, kSetQuitRect))     return kCBHitSetQuit;
        if (NSPointInRect(pt, kSetUpdateRect))   return kCBHitSetUpdate;
        return kCBHitNone;
    }

    if (_queryLen > 0 && NSPointInRect(pt, kSearchClearRect)) return kCBHitSearchClear;
    if (NSPointInRect(pt, kPauseBtnRect))     return kCBHitPause;
    if (NSPointInRect(pt, kAutoPasteRect))    return kCBHitAutoPaste;
    if (NSPointInRect(pt, kSettingsBtnRect))  return kCBHitSettings;
    if (_settings.paused && NSPointInRect(pt, kPausedStripRect)) return kCBHitPausedStrip;
    if (NSPointInRect(pt, kClearFooterRect))  return kCBHitClearFooter;

    // Row hit test
    NSInteger visRows = [self visibleRowCount];
    CGFloat topY = [self listTopY];
    if (pt.x >= 8.0 && pt.x <= kCBPopW - 8.0 && pt.y <= topY && pt.y > topY - (CGFloat)visRows * kCBRowH) {
        NSInteger r = (NSInteger)floor((topY - pt.y) / kCBRowH);
        NSInteger fi = _scrollOffset + r;
        if (r >= 0 && r < visRows && fi >= 0 && (size_t)fi < _filteredCount) {
            if (outRow) *outRow = r;
            CGFloat rowY = topY - (CGFloat)(r + 1) * kCBRowH;
            NSRect pinR = NSMakeRect(294.0, rowY + 4.0, 22.0, 22.0);
            NSRect delR = NSMakeRect(318.0, rowY + 4.0, 22.0, 22.0);
            if (NSPointInRect(pt, pinR)) return kCBHitRowPin;
            if (NSPointInRect(pt, delR)) return kCBHitRowDelete;
            return kCBHitRow;
        }
    }
    return kCBHitNone;
}

- (NSRect)screenRectForVisibleRow:(NSInteger)row {
    if (!self.window || row < 0) return NSZeroRect;
    CGFloat topY = [self listTopY];
    CGFloat rowY = topY - (CGFloat)(row + 1) * kCBRowH;
    NSRect localR = NSMakeRect(8.0, rowY, kCBPopW - 16.0, kCBRowH - 2.0);
    return [self.window convertRectToScreen:[self convertRect:localR toView:nil]];
}

- (void)notifyHighlightForFilteredIndex:(NSInteger)fi fromHover:(BOOL)fromHover {
    if (_settingsMode || !self.window) return;
    if (fi < 0 || (size_t)fi >= _filteredCount) {
        [self.delegate popoverDidHighlightItemId:0 rowScreenRect:NSZeroRect fromHover:fromHover];
        return;
    }
    uint64_t itemId = [self itemIdAtFilteredIndex:fi];
    NSInteger visRow = fi - _scrollOffset;
    if (visRow < 0) visRow = 0;
    NSRect sr = [self screenRectForVisibleRow:visRow];
    [self.delegate popoverDidHighlightItemId:itemId rowScreenRect:sr fromHover:fromHover];
}

- (void)notifyInitialHighlight {
    if (!_settingsMode && _selectedIdx >= 0 && (size_t)_selectedIdx < _filteredCount) {
        [self notifyHighlightForFilteredIndex:_selectedIdx fromHover:NO];
    }
}

- (void)toggleSettingsMode:(BOOL)show {
    if (_settingsMode == show) return;
    _settingsMode = show;
    _hoveredHit = kCBHitNone;
    _hoveredRow = -1;
    if (show) {
        [self stopTimers];
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _caretLayer.hidden = YES;
        [CATransaction commit];
    } else {
        _caretOn = YES;
        [self startCaretTimer];
    }
    [self.delegate popoverDidEnterSettingsMode:show];
    [self renderContents];
    if (!show) {
        [self notifyInitialHighlight];
    }
}

- (void)mouseMoved:(NSEvent *)event {
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    NSInteger row = -1;
    int hit = [self hitTestPoint:pt outRow:&row];
    NSInteger prevRow = _hoveredRow;
    if (hit != _hoveredHit || row != _hoveredRow) {
        _hoveredHit = hit;
        _hoveredRow = row;
        [self renderContents];
    }
    if (!_settingsMode && row != prevRow) {
        if (row >= 0) {
            [self notifyHighlightForFilteredIndex:(_scrollOffset + row) fromHover:YES];
        } else {
            [self.delegate popoverDidClearHover];
        }
    }
}

- (void)mouseExited:(NSEvent *)event {
    (void)event;
    BOOL wasHoveringRow = (_hoveredRow >= 0);
    if (_hoveredHit != kCBHitNone || _hoveredRow != -1) {
        _hoveredHit = kCBHitNone;
        _hoveredRow = -1;
        [self renderContents];
    }
    if (!_settingsMode && wasHoveringRow) {
        [self.delegate popoverDidClearHover];
    }
}

- (void)scrollWheel:(NSEvent *)event {
    if (_settingsMode) return;
    NSInteger visRows = [self visibleRowCount];
    if (_filteredCount <= (size_t)visRows) return;

    CGFloat dy = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : (event.scrollingDeltaY * 18.0);
    _scrollAccum += dy;
    NSInteger step = 0;
    const CGFloat threshold = 18.0;
    while (_scrollAccum >= threshold) {
        step--; // scrolling up moves toward top (index 0)
        _scrollAccum -= threshold;
    }
    while (_scrollAccum <= -threshold) {
        step++; // scrolling down moves toward older items
        _scrollAccum += threshold;
    }
    if (step != 0) {
        NSInteger maxOff = (NSInteger)_filteredCount - visRows;
        NSInteger next = _scrollOffset + step;
        if (next < 0) next = 0;
        if (next > maxOff) next = maxOff;
        if (next != _scrollOffset) {
            _scrollOffset = next;
            [self renderContents];
            if (_hoveredRow >= 0) {
                [self notifyHighlightForFilteredIndex:(_scrollOffset + _hoveredRow) fromHover:YES];
            }
        }
    }
}

- (uint64_t)itemIdAtFilteredIndex:(NSInteger)fi {
    if (!_store || fi < 0 || (size_t)fi >= _filteredCount) return 0;
    size_t idx = _filtered[fi];
    if (idx >= _store->count) return 0;
    return _store->items[idx].id;
}

- (void)mouseDown:(NSEvent *)event {
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    NSInteger row = -1;
    int hit = [self hitTestPoint:pt outRow:&row];
    BOOL optDown = ((event.modifierFlags & NSEventModifierFlagOption) != 0);

    switch (hit) {
        case kCBHitSearchClear:
            _queryLen = 0;
            _query[0] = '\0';
            [self refilterResetSelection:YES];
            [self renderContents];
            break;
        case kCBHitPause:
        case kCBHitPausedStrip:
            [self.delegate popoverDidTogglePause];
            break;
        case kCBHitAutoPaste:
            [self.delegate popoverDidSetAutoPaste:!_settings.autoPasteEnabled];
            break;
        case kCBHitSettings:
            [self toggleSettingsMode:YES];
            break;
        case kCBHitClearFooter:
            [self.delegate popoverDidClearUnpinned];
            break;
        case kCBHitRow: {
            uint64_t itemId = [self itemIdAtFilteredIndex:_scrollOffset + row];
            if (itemId != 0) {
                [self.delegate popoverDidSelectItemWithId:itemId forceOppositePaste:optDown];
            }
            break;
        }
        case kCBHitRowPin: {
            uint64_t itemId = [self itemIdAtFilteredIndex:_scrollOffset + row];
            if (itemId != 0) [self.delegate popoverDidTogglePinForItemId:itemId];
            break;
        }
        case kCBHitRowDelete: {
            uint64_t itemId = [self itemIdAtFilteredIndex:_scrollOffset + row];
            if (itemId != 0) [self.delegate popoverDidDeleteItemId:itemId];
            break;
        }
        case kCBHitSetDone:
            [self toggleSettingsMode:NO];
            break;
        case kCBHitSetCopy:
            [self.delegate popoverDidSetAutoPaste:NO];
            break;
        case kCBHitSetPaste:
            [self.delegate popoverDidSetAutoPaste:YES];
            break;
        case kCBHitSetAccess:
            [self.delegate popoverDidRequestAccessibilityPrompt];
            break;
        case kCBHitSetPos0:
        case kCBHitSetPos1:
        case kCBHitSetPos2:
            [self.delegate popoverDidSetPopupPosition:(CBPopupPosition)(hit - kCBHitSetPos0)];
            break;
        case kCBHitSetPrev0:
        case kCBHitSetPrev1:
        case kCBHitSetPrev2:
            [self.delegate popoverDidSetPreviewMode:(CBPreviewMode)(hit - kCBHitSetPrev0)];
            break;
        case kCBHitSetLimit0:
        case kCBHitSetLimit1:
        case kCBHitSetLimit2:
        case kCBHitSetLimit3:
            [self.delegate popoverDidSetHistoryLimit:kLimitChoices[hit - kCBHitSetLimit0]];
            break;
        case kCBHitSetCapImg:
            [self.delegate popoverDidToggleCaptureImages];
            break;
        case kCBHitSetCapFile:
            [self.delegate popoverDidToggleCaptureFiles];
            break;
        case kCBHitSetLogin:
            if (_settings.launchAtLoginAvailable) [self.delegate popoverDidToggleLaunchAtLogin];
            break;
        case kCBHitSetClearUnp:
            [self.delegate popoverDidClearUnpinned];
            break;
        case kCBHitSetClearAll:
            [self.delegate popoverDidClearAll];
            break;
        case kCBHitSetQuit:
            [self.delegate popoverDidRequestQuit];
            break;
        case kCBHitSetUpdate:
            [self.delegate popoverDidRequestUpdateAction];
            break;
        default:
            break;
    }
}

- (void)moveSelectionBy:(NSInteger)delta {
    if (_filteredCount == 0) return;
    NSInteger next = _selectedIdx + delta;
    if (next < 0) next = 0;
    if ((size_t)next >= _filteredCount) next = (NSInteger)_filteredCount - 1;
    if (next != _selectedIdx) {
        _selectedIdx = next;
        [self clampScroll];
        [self renderContents];
        [self notifyHighlightForFilteredIndex:_selectedIdx fromHover:NO];
    }
}

- (void)requestTogglePreview {
    NSInteger targetFI = (_hoveredRow >= 0 && (size_t)(_scrollOffset + _hoveredRow) < _filteredCount)
        ? (_scrollOffset + _hoveredRow)
        : _selectedIdx;
    if (targetFI < 0 || (size_t)targetFI >= _filteredCount) return;
    uint64_t itemId = [self itemIdAtFilteredIndex:targetFI];
    NSInteger visRow = targetFI - _scrollOffset;
    if (visRow < 0) visRow = 0;
    [self.delegate popoverDidRequestTogglePreviewForItemId:itemId
                                             rowScreenRect:[self screenRectForVisibleRow:visRow]];
}

- (void)keyDown:(NSEvent *)event {
    unsigned short code = event.keyCode;
    NSEventModifierFlags mods = event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
    BOOL cmd  = (mods & NSEventModifierFlagCommand) != 0;
    BOOL opt  = (mods & NSEventModifierFlagOption) != 0;
    BOOL ctrl = (mods & NSEventModifierFlagControl) != 0;

    // Esc: close settings -> clear search -> close popover
    if (code == 53) {
        if (_settingsMode) {
            [self toggleSettingsMode:NO];
        } else if (_queryLen > 0) {
            _queryLen = 0;
            _query[0] = '\0';
            [self refilterResetSelection:YES];
            [self renderContents];
            [self notifyHighlightForFilteredIndex:_selectedIdx fromHover:NO];
        } else {
            [self.delegate popoverDidRequestClose];
        }
        return;
    }

    // Command shortcuts
    if (cmd) {
        NSString *ign = event.charactersIgnoringModifiers.lowercaseString;
        if (ign.length > 0) {
            unichar ch = [ign characterAtIndex:0];
            if (ch == 'q') { [self.delegate popoverDidRequestQuit]; return; }
            if (ch == 'w') { [self.delegate popoverDidRequestClose]; return; }
            if (ch == ',') { [self toggleSettingsMode:!_settingsMode]; return; }
            if (!_settingsMode && ch == 'y') {
                [self requestTogglePreview];
                return;
            }
            if (!_settingsMode && ch == 'p') {
                uint64_t itemId = [self itemIdAtFilteredIndex:_selectedIdx];
                if (itemId != 0) [self.delegate popoverDidTogglePinForItemId:itemId];
                return;
            }
            if (!_settingsMode && ch >= '1' && ch <= '9') {
                NSInteger row = (NSInteger)(ch - '1');
                uint64_t itemId = [self itemIdAtFilteredIndex:_scrollOffset + row];
                if (itemId != 0) {
                    [self.delegate popoverDidSelectItemWithId:itemId forceOppositePaste:opt];
                }
                return;
            }
        }
        if (code == 51 && !_settingsMode) { // Cmd+Backspace clears search
            if (_queryLen > 0) {
                _queryLen = 0;
                _query[0] = '\0';
                [self refilterResetSelection:YES];
                [self renderContents];
                [self notifyHighlightForFilteredIndex:_selectedIdx fromHover:NO];
            }
            return;
        }
        return;
    }

    if (_settingsMode) return;

    // Option shortcuts (Opt+Space quick preview, Opt+Up/Down scroll preview, Opt+P pin, Opt+Backspace delete)
    if (opt) {
        if (code == 49) { // Option+Space toggles preview immediately
            [self requestTogglePreview];
            return;
        }
        if (code == 125) { // Option+Down scrolls long text preview down
            [self.delegate popoverDidScrollPreviewByLines:+5];
            return;
        }
        if (code == 126) { // Option+Up scrolls long text preview up
            [self.delegate popoverDidScrollPreviewByLines:-5];
            return;
        }
        NSString *ign = event.charactersIgnoringModifiers.lowercaseString;
        if (ign.length > 0 && [ign characterAtIndex:0] == 'p') {
            uint64_t itemId = [self itemIdAtFilteredIndex:_selectedIdx];
            if (itemId != 0) [self.delegate popoverDidTogglePinForItemId:itemId];
            return;
        }
        if (code == 51) { // Opt+Backspace
            if (_queryLen == 0) {
                uint64_t itemId = [self itemIdAtFilteredIndex:_selectedIdx];
                if (itemId != 0) [self.delegate popoverDidDeleteItemId:itemId];
            } else {
                // Delete last word from search query
                while (_queryLen > 0 && _query[_queryLen - 1] == ' ') _query[--_queryLen] = '\0';
                while (_queryLen > 0 && _query[_queryLen - 1] != ' ') {
                    _queryLen = cb_utf8_prev_char_index(_query, _queryLen);
                    _query[_queryLen] = '\0';
                }
                [self refilterResetSelection:YES];
                [self renderContents];
                [self notifyHighlightForFilteredIndex:_selectedIdx fromHover:NO];
            }
            return;
        }
    }

    // Control+N / Control+P navigation
    if (ctrl) {
        NSString *ign = event.charactersIgnoringModifiers.lowercaseString;
        if (ign.length > 0) {
            unichar ch = [ign characterAtIndex:0];
            if (ch == 'n') { [self moveSelectionBy:+1]; return; }
            if (ch == 'p') { [self moveSelectionBy:-1]; return; }
        }
        return;
    }

    // Arrows / PageUp / PageDown / Tab
    if (code == 125) { [self moveSelectionBy:+1]; return; } // Down
    if (code == 126) { [self moveSelectionBy:-1]; return; } // Up
    if (code == 121) { [self moveSelectionBy:+[self visibleRowCount]]; return; } // PageDown
    if (code == 116) { [self moveSelectionBy:-[self visibleRowCount]]; return; } // PageUp
    if (code == 48)  { [self moveSelectionBy:((mods & NSEventModifierFlagShift) ? -1 : +1)]; return; } // Tab

    // Return / Keypad Enter
    if (code == 36 || code == 76) {
        uint64_t itemId = [self itemIdAtFilteredIndex:_selectedIdx];
        if (itemId != 0) {
            [self.delegate popoverDidSelectItemWithId:itemId forceOppositePaste:opt];
        }
        return;
    }

    // Forward Delete deletes selected item
    if (code == 117) {
        uint64_t itemId = [self itemIdAtFilteredIndex:_selectedIdx];
        if (itemId != 0) [self.delegate popoverDidDeleteItemId:itemId];
        return;
    }

    // Backspace deletes last UTF-8 character in search query
    if (code == 51) {
        if (_queryLen > 0) {
            _queryLen = cb_utf8_prev_char_index(_query, _queryLen);
            _query[_queryLen] = '\0';
            _caretOn = YES;
            [self refilterResetSelection:YES];
            [self renderContents];
            [self notifyHighlightForFilteredIndex:_selectedIdx fromHover:NO];
        }
        return;
    }

    // UTF-8 printable text input into search bar (zero TextKit!)
    NSString *chars = event.characters;
    if (chars.length == 0) return;
    const char *utf8 = chars.UTF8String;
    if (!utf8 || !utf8[0]) return;
    unsigned char first = (unsigned char)utf8[0];
    if (first < 0x20 || first == 0x7F) return;
    // Ignore macOS function-key private-use range (0xF700..0xF8FF)
    unichar firstU = [chars characterAtIndex:0];
    if (firstU >= 0xF700 && firstU <= 0xF8FF) return;

    size_t addLen = strlen(utf8);
    if (_queryLen + addLen < sizeof(_query) - 1) {
        memcpy(_query + _queryLen, utf8, addLen);
        _queryLen += addLen;
        _query[_queryLen] = '\0';
        _caretOn = YES;
        [self refilterResetSelection:YES];
        [self renderContents];
        [self notifyHighlightForFilteredIndex:_selectedIdx fromHover:NO];
    }
}

@end
