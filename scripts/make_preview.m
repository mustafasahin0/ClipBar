#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#import <QuartzCore/QuartzCore.h>
#import "../src/CBEngine.h"
#import "../src/CBPopover.h"
#import "../src/CBPreviewPanel.h"
#include <stdio.h>
#include <string.h>
#include <time.h>

static CGImageRef create_demo_artwork(size_t w, size_t h) {
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef c = CGBitmapContextCreate(NULL, w, h, 8, w * 4, cs,
                                           (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGFloat comps[8] = { 0.08, 0.48, 0.98, 1.0,  0.48, 0.20, 0.94, 1.0 };
    CGGradientRef g = CGGradientCreateWithColorComponents(cs, comps, NULL, 2);
    CGContextDrawLinearGradient(c, g, CGPointMake(0, (CGFloat)h), CGPointMake((CGFloat)w, 0), 0);
    CGGradientRelease(g);

    CGContextSetRGBFillColor(c, 1.0, 1.0, 1.0, 0.85);
    CGContextAddArc(c, (CGFloat)w * 0.28, (CGFloat)h * 0.66, (CGFloat)h * 0.14, 0, 6.28318, 0);
    CGContextFillPath(c);

    CGContextMoveToPoint(c, 0, 0);
    CGContextAddLineToPoint(c, (CGFloat)w * 0.34, (CGFloat)h * 0.48);
    CGContextAddLineToPoint(c, (CGFloat)w * 0.58, (CGFloat)h * 0.26);
    CGContextAddLineToPoint(c, (CGFloat)w * 0.80, (CGFloat)h * 0.52);
    CGContextAddLineToPoint(c, (CGFloat)w, (CGFloat)h * 0.18);
    CGContextAddLineToPoint(c, (CGFloat)w, 0);
    CGContextClosePath(c);
    CGContextSetRGBFillColor(c, 0.05, 0.08, 0.16, 0.42);
    CGContextFillPath(c);

    CGImageRef cg = CGBitmapContextCreateImage(c);
    CGContextRelease(c);
    CGColorSpaceRelease(cs);
    return cg;
}

static void populate_sample_store(CBHistoryStore *st, NSString *tmpDir, CGImageRef *outHiResImg) {
    cb_store_init(st, 200);
    int64_t now = (int64_t)time(NULL);
    bool dup = false;

    NSString *imgDir = [tmpDir stringByAppendingPathComponent:@"images"];
    [[NSFileManager defaultManager] createDirectoryAtPath:imgDir withIntermediateDirectories:YES attributes:nil error:nil];
    {
        CGImageRef thumb = create_demo_artwork(88, 64);
        NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:thumb];
        CGImageRelease(thumb);
        NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        [png writeToFile:[imgDir stringByAppendingPathComponent:@"demo_thumb.png"] atomically:YES];
    }
    if (outHiResImg) {
        *outHiResImg = create_demo_artwork(640, 380);
    }

    const char *longCode =
        "{\n"
        "  \"app\": \"ClipBar\",\n"
        "  \"runtime\": \"Pure Objective-C + C\",\n"
        "  \"idleMemoryMB\": 11.5,\n"
        "  \"idleCPU\": \"0.0%\",\n"
        "  \"preview\": {\n"
        "    \"trigger\": [\"hover (1.5s)\", \"arrows\", \"Cmd+Y\"],\n"
        "    \"renderer\": \"CPU CGBitmapContext + CoreText\",\n"
        "    \"zeroMetal\": true\n"
        "  }\n"
        "}";

    struct { const char *text; const char *app; int64_t ago; BOOL pin; } rows[] = {
        { longCode, "Ghostty", 120, YES },
        { "#0A84FF", "Figma", 740, YES },
        { "make universal && codesign --verify --deep --strict ClipBar.app", "Terminal", 45, NO },
        { "https://github.com/mustafasahin0/ClipBar", "Safari", 130, NO },
        { "#FF453A", "Xcode", 240, NO },
        { "Physical footprint: ~11.5 MB (0.0% idle CPU, 304 KB Universal Binary)", "Notes", 380, NO },
        { "git commit -m \"feat: zero-Metal ephemeral clipboard preview sidecar\"", "Terminal", 610, NO },
        { "SELECT id, title, updated_at FROM clips ORDER BY pinned DESC LIMIT 20;", "DataGrip", 1420, NO }
    };

    for (int i = (int)(sizeof(rows) / sizeof(rows[0])) - 1; i >= 0; i--) {
        CBItem it;
        memset(&it, 0, sizeof(it));
        const char *txt = rows[i].text;
        size_t len = strlen(txt);
        it.kind = CBItemKindText;
        it.timestamp = now - rows[i].ago;
        it.byteLength = (uint32_t)len;
        it.contentHash = cb_hash_bytes(txt, len);
        strlcpy(it.sourceApp, rows[i].app, sizeof(it.sourceApp));
        cb_normalize_preview(txt, len, it.preview, sizeof(it.preview), &it.lineCount, &it.charCount);
        it.hasColor = cb_parse_hex_color(txt, len, &it.colorR, &it.colorG, &it.colorB);
        it.isURL = !it.hasColor && cb_looks_like_url(txt, len);
        const CBItem *added = cb_store_add_item(st, &it, txt, len, &dup, NULL, NULL);
        if (added && rows[i].pin) {
            cb_store_toggle_pin(st, added->id);
        }
    }

    CBItem img;
    memset(&img, 0, sizeof(img));
    img.kind = CBItemKindImage;
    img.timestamp = now - 95;
    img.byteLength = 188416;
    img.imgWidth = 1920;
    img.imgHeight = 1080;
    img.contentHash = 0x1122334455667788ULL;
    img.hasExternalBlob = true;
    strlcpy(img.preview, "Image 1920\xC3\x97" "1080 (184 KB)", sizeof(img.preview));
    strlcpy(img.sourceApp, "Screenshot", sizeof(img.sourceApp));
    strlcpy(img.blobFile, "images/demo_thumb.png", sizeof(img.blobFile));
    strlcpy(img.thumbFile, "images/demo_thumb.png", sizeof(img.thumbFile));
    cb_store_add_item(st, &img, NULL, 0, &dup, NULL, NULL);

    CBItem fl;
    memset(&fl, 0, sizeof(fl));
    fl.kind = CBItemKindFiles;
    fl.timestamp = now - 180;
    fl.byteLength = 42;
    fl.charCount = 2;
    fl.lineCount = 2;
    fl.contentHash = 0x9988776655443322ULL;
    strlcpy(fl.preview, "ClipBar-1.0.0-universal.dmg (+1 more)", sizeof(fl.preview));
    strlcpy(fl.sourceApp, "Finder", sizeof(fl.sourceApp));
    cb_store_add_item(st, &fl, "/Users/demo/ClipBar.dmg\n/Users/demo/README.md", 45, &dup, NULL, NULL);
}

static CGImageRef render_popover_image(const CBHistoryStore *st, NSString *tmpDir, BOOL showSettings) {
    CBPopoverSettings cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.paused = NO;
    cfg.autoPasteEnabled = NO;
    cfg.accessibilityTrusted = NO;
    cfg.captureImages = YES;
    cfg.captureFiles = YES;
    cfg.popupPosition = CBPopupPosCursor;
    cfg.previewMode = CBPreviewModeAuto;
    cfg.historyLimit = 200;
    cfg.launchAtLoginAvailable = YES;
    cfg.launchAtLoginEnabled = YES;
    cfg.diskUsageBytes = 428032;
    strlcpy(cfg.versionText, "v1.0.0", sizeof(cfg.versionText));

    NSAppearance *app = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    CBPopoverView *pv = [[CBPopoverView alloc] initWithFrame:NSMakeRect(0, 0, 356, 412)
                                                       store:st
                                               dataDirectory:tmpDir
                                                    settings:&cfg];
    pv.appearance = app;
    if (showSettings) {
        SEL toggleSel = NSSelectorFromString(@"toggleSettingsMode:");
        if ([pv respondsToSelector:toggleSel]) {
            NSMethodSignature *sig = [pv methodSignatureForSelector:toggleSel];
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
            [inv setTarget:pv];
            [inv setSelector:toggleSel];
            BOOL yesVal = YES;
            [inv setArgument:&yesVal atIndex:2];
            [inv invoke];
        }
    }
    SEL renderSel = NSSelectorFromString(@"renderContents");
    if ([pv respondsToSelector:renderSel]) {
        #pragma clang diagnostic push
        #pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        [pv performSelector:renderSel];
        #pragma clang diagnostic pop
    }
    [pv stopTimers];
    CGImageRef cg = (__bridge CGImageRef)pv.layer.contents;
    return cg ? CGImageRetain(cg) : NULL;
}

static CGImageRef render_sidecar_preview(const CBItem *it, CGImageRef img, CGFloat *outH) {
    NSAppearance *app = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    CBPreviewView *v = [[CBPreviewView alloc] initWithFrame:NSMakeRect(0, 0, 360, 260)];
    v.appearance = app;
    CGFloat h = [v recommendedHeightForItem:it];
    if (outH) *outH = h;
    v.frame = NSMakeRect(0, 0, 360, h);
    [v configureWithItem:it autoPaste:NO imageToDraw:img scrollOffset:0];
    [v renderContents];
    CGImageRef cg = (__bridge CGImageRef)v.layer.contents;
    return cg ? CGImageRetain(cg) : NULL;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 2) {
            fprintf(stderr, "Usage: make_preview <output.png>\n");
            return 1;
        }
        [NSApplication sharedApplication];

        NSString *tmpDir = @"/tmp/cb-preview-tmp";
        [[NSFileManager defaultManager] removeItemAtPath:tmpDir error:nil];

        CBHistoryStore st;
        CGImageRef hiResImg = NULL;
        populate_sample_store(&st, tmpDir, &hiResImg);

        CGImageRef popImg  = render_popover_image(&st, tmpDir, NO);
        CGImageRef setImg  = render_popover_image(&st, tmpDir, YES);

        CGFloat textPrevH = 0.0;
        CGImageRef textPrevImg = render_sidecar_preview(&st.items[0], NULL, &textPrevH);

        // Find the image item
        const CBItem *imgItem = NULL;
        for (size_t i = 0; i < st.count; i++) {
            if (st.items[i].kind == CBItemKindImage) { imgItem = &st.items[i]; break; }
        }
        CGFloat imgPrevH = 0.0;
        CGImageRef imgPrevImg = imgItem ? render_sidecar_preview(imgItem, hiResImg, &imgPrevH) : NULL;

        CGFloat w = 1170.0, h = 496.0;
        CGFloat scale = 2.0;
        size_t pxW = (size_t)(w * scale), pxH = (size_t)(h * scale);

        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGContextRef ctx = CGBitmapContextCreate(NULL, pxW, pxH, 8, pxW * 4, cs,
                                                 (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
        CGContextScaleCTM(ctx, scale, scale);
        CGContextSetAllowsAntialiasing(ctx, true);

        CGFloat bgComps[8] = { 0.07, 0.09, 0.14, 1.0,  0.03, 0.04, 0.07, 1.0 };
        CGGradientRef bg = CGGradientCreateWithColorComponents(cs, bgComps, NULL, 2);
        CGContextDrawLinearGradient(ctx, bg, CGPointMake(0, h), CGPointMake(w, 0), 0);
        CGGradientRelease(bg);

        CGFloat gComps[8] = { 0.04, 0.52, 1.0, 0.15,  0.04, 0.52, 1.0, 0.0 };
        CGGradientRef glow = CGGradientCreateWithColorComponents(cs, gComps, NULL, 2);
        CGContextDrawRadialGradient(ctx, glow, CGPointMake(360, 260), 0, CGPointMake(360, 260), 380, 0);
        CGContextDrawRadialGradient(ctx, glow, CGPointMake(960, 250), 0, CGPointMake(960, 250), 320, 0);
        CGGradientRelease(glow);

        CGColorRef shadow = CGColorCreateSRGB(0, 0, 0, 0.55);

        // Left: main history popover (356 x 412)
        if (popImg) {
            CGContextSaveGState(ctx);
            CGContextSetShadowWithColor(ctx, CGSizeMake(0, -10), 28, shadow);
            CGContextDrawImage(ctx, CGRectMake(28, 42, 356, 412), popImg);
            CGContextRestoreGState(ctx);
            CGImageRelease(popImg);
        }

        // Center: attached floating Text Preview Sidecar (8pt right of popover, aligned to row 1!)
        if (textPrevImg) {
            CGContextSaveGState(ctx);
            CGContextSetShadowWithColor(ctx, CGSizeMake(0, -10), 28, shadow);
            CGContextDrawImage(ctx, CGRectMake(392, 454 - textPrevH, 360, textPrevH), textPrevImg);
            CGContextRestoreGState(ctx);
            CGImageRelease(textPrevImg);
        }

        // Right: floating Image Preview Sidecar (zero overlap, full aspect-fit Retina image + checkerboard)
        if (imgPrevImg) {
            CGContextSaveGState(ctx);
            CGContextSetShadowWithColor(ctx, CGSizeMake(0, -10), 28, shadow);
            CGContextDrawImage(ctx, CGRectMake(782, (h - imgPrevH) * 0.5, 360, imgPrevH), imgPrevImg);
            CGContextRestoreGState(ctx);
            CGImageRelease(imgPrevImg);
        }

        if (setImg) CGImageRelease(setImg);

        CGColorRelease(shadow);
        if (hiResImg) CGImageRelease(hiResImg);

        CGImageRef outCG = CGBitmapContextCreateImage(ctx);
        CGContextRelease(ctx);
        CGColorSpaceRelease(cs);

        NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:outCG];
        CGImageRelease(outCG);
        NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        [png writeToFile:[NSString stringWithUTF8String:argv[1]] atomically:YES];

        cb_store_free(&st);
        [[NSFileManager defaultManager] removeItemAtPath:tmpDir error:nil];
    }
    return 0;
}
