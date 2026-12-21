#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#include <math.h>
#include <stdio.h>

static void draw_icon(CGContextRef ctx, CGFloat size) {
    CGFloat s = size / 1024.0;
    CGContextSaveGState(ctx);
    CGContextScaleCTM(ctx, s, s);
    CGContextSetAllowsAntialiasing(ctx, true);
    CGContextSetShouldAntialias(ctx, true);

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();

    // Standard macOS squircle geometry (824x824 centered in 1024x1024, matching QuietBar & BasicTimer)
    CGRect sqRect = CGRectMake(100.0, 100.0, 824.0, 824.0);
    CGFloat radius = 186.0;
    CGPathRef sqPath = CGPathCreateWithRoundedRect(sqRect, radius, radius, NULL);

    // 1. Soft outer drop shadow
    CGContextSaveGState(ctx);
    CGColorRef shadowColor = CGColorCreateSRGB(0.0, 0.0, 0.0, 0.38);
    CGContextSetShadowWithColor(ctx, CGSizeMake(0.0, -14.0 * s), 26.0 * s, shadowColor);
    CGContextSetRGBFillColor(ctx, 0.09, 0.095, 0.11, 1.0);
    CGContextAddPath(ctx, sqPath);
    CGContextFillPath(ctx);
    CGColorRelease(shadowColor);
    CGContextRestoreGState(ctx);

    // 2. Obsidian vertical gradient background
    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, sqPath);
    CGContextClip(ctx);

    CGFloat bgComps[8] = {
        0.165, 0.175, 0.210, 1.0,
        0.072, 0.078, 0.098, 1.0
    };
    CGGradientRef bgGrad = CGGradientCreateWithColorComponents(cs, bgComps, NULL, 2);
    CGContextDrawLinearGradient(ctx, bgGrad, CGPointMake(512, 924), CGPointMake(512, 100), 0);
    CGGradientRelease(bgGrad);

    // Subtle top highlight sheen
    CGFloat sheenComps[8] = {
        1.0, 1.0, 1.0, 0.07,
        1.0, 1.0, 1.0, 0.00
    };
    CGGradientRef sheen = CGGradientCreateWithColorComponents(cs, sheenComps, NULL, 2);
    CGContextDrawRadialGradient(ctx, sheen, CGPointMake(512, 820), 0, CGPointMake(512, 760), 560, 0);
    CGGradientRelease(sheen);

    // Subtle Apple-blue ambient glow behind clipboard
    CGFloat glowComps[8] = {
        0.04, 0.52, 1.0, 0.26,
        0.04, 0.52, 1.0, 0.00
    };
    CGGradientRef blueGlow = CGGradientCreateWithColorComponents(cs, glowComps, NULL, 2);
    CGContextDrawRadialGradient(ctx, blueGlow, CGPointMake(512, 470), 0, CGPointMake(512, 470), 340, 0);
    CGGradientRelease(blueGlow);

    // 3. Stacked history card silhouette behind main board
    CGRect backCard = CGRectMake(314.0, 212.0, 396.0, 494.0);
    CGPathRef backPath = CGPathCreateWithRoundedRect(backCard, 48.0, 48.0, NULL);
    CGContextSetRGBFillColor(ctx, 0.85, 0.90, 0.98, 0.10);
    CGContextAddPath(ctx, backPath);
    CGContextFillPath(ctx);
    CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, 0.14);
    CGContextSetLineWidth(ctx, 5.0);
    CGContextAddPath(ctx, backPath);
    CGContextStrokePath(ctx);
    CGPathRelease(backPath);

    // 4. Main luminous clipboard body
    CGRect board = CGRectMake(286.0, 248.0, 452.0, 514.0);
    CGPathRef boardPath = CGPathCreateWithRoundedRect(board, 54.0, 54.0, NULL);
    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, boardPath);
    CGContextClip(ctx);
    CGFloat cardComps[8] = {
        0.24, 0.26, 0.31, 0.96,
        0.14, 0.15, 0.19, 0.98
    };
    CGGradientRef cardGrad = CGGradientCreateWithColorComponents(cs, cardComps, NULL, 2);
    CGContextDrawLinearGradient(ctx, cardGrad, CGPointMake(512, 762), CGPointMake(512, 248), 0);
    CGGradientRelease(cardGrad);
    CGContextRestoreGState(ctx);

    CGContextSetRGBStrokeColor(ctx, 0.92, 0.95, 1.0, 0.42);
    CGContextSetLineWidth(ctx, 8.0);
    CGContextAddPath(ctx, boardPath);
    CGContextStrokePath(ctx);
    CGPathRelease(boardPath);

    // 5. Top metallic Apple-blue clip clasp
    CGRect clasp = CGRectMake(396.0, 718.0, 232.0, 82.0);
    CGPathRef claspPath = CGPathCreateWithRoundedRect(clasp, 32.0, 32.0, NULL);
    CGContextSetRGBFillColor(ctx, 0.04, 0.52, 1.0, 1.0);
    CGContextAddPath(ctx, claspPath);
    CGContextFillPath(ctx);
    CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, 0.35);
    CGContextSetLineWidth(ctx, 5.0);
    CGContextAddPath(ctx, claspPath);
    CGContextStrokePath(ctx);
    CGPathRelease(claspPath);

    // Small luminous hole in clasp
    CGContextSetRGBFillColor(ctx, 0.12, 0.14, 0.18, 0.95);
    CGContextAddArc(ctx, 512.0, 759.0, 14.0, 0, 2.0 * M_PI, 0);
    CGContextFillPath(ctx);

    // 6. Three crisp history snippet bars inside clipboard (top one highlighted blue!)
    CGRect r1 = CGRectMake(346.0, 578.0, 332.0, 62.0);
    CGPathRef p1 = CGPathCreateWithRoundedRect(r1, 20.0, 20.0, NULL);
    CGContextSetRGBFillColor(ctx, 0.04, 0.52, 1.0, 0.92);
    CGContextAddPath(ctx, p1);
    CGContextFillPath(ctx);
    CGPathRelease(p1);
    // White text line inside highlighted bar
    CGRect t1 = CGRectMake(374.0, 599.0, 210.0, 20.0);
    CGPathRef tp1 = CGPathCreateWithRoundedRect(t1, 10.0, 10.0, NULL);
    CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 0.96);
    CGContextAddPath(ctx, tp1);
    CGContextFillPath(ctx);
    CGPathRelease(tp1);

    // Row 2
    CGRect r2 = CGRectMake(346.0, 474.0, 332.0, 62.0);
    CGPathRef p2 = CGPathCreateWithRoundedRect(r2, 20.0, 20.0, NULL);
    CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 0.10);
    CGContextAddPath(ctx, p2);
    CGContextFillPath(ctx);
    CGPathRelease(p2);
    CGRect t2 = CGRectMake(374.0, 495.0, 248.0, 20.0);
    CGPathRef tp2 = CGPathCreateWithRoundedRect(t2, 10.0, 10.0, NULL);
    CGContextSetRGBFillColor(ctx, 0.94, 0.96, 1.0, 0.72);
    CGContextAddPath(ctx, tp2);
    CGContextFillPath(ctx);
    CGPathRelease(tp2);

    // Row 3
    CGRect r3 = CGRectMake(346.0, 370.0, 332.0, 62.0);
    CGPathRef p3 = CGPathCreateWithRoundedRect(r3, 20.0, 20.0, NULL);
    CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 0.07);
    CGContextAddPath(ctx, p3);
    CGContextFillPath(ctx);
    CGPathRelease(p3);
    CGRect t3 = CGRectMake(374.0, 391.0, 176.0, 20.0);
    CGPathRef tp3 = CGPathCreateWithRoundedRect(t3, 10.0, 10.0, NULL);
    CGContextSetRGBFillColor(ctx, 0.94, 0.96, 1.0, 0.45);
    CGContextAddPath(ctx, tp3);
    CGContextFillPath(ctx);
    CGPathRelease(tp3);

    // 7. Subtle glass inner rim on squircle
    CGPathRef rimPath = CGPathCreateWithRoundedRect(CGRectInset(sqRect, 2.5, 2.5), radius - 2.5, radius - 2.5, NULL);
    CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, 0.14);
    CGContextSetLineWidth(ctx, 4.5);
    CGContextAddPath(ctx, rimPath);
    CGContextStrokePath(ctx);
    CGPathRelease(rimPath);

    CGContextRestoreGState(ctx);
    CGPathRelease(sqPath);
    CGColorSpaceRelease(cs);
    CGContextRestoreGState(ctx);
}

static BOOL write_png(const char *path, int px) {
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc]
        initWithBitmapDataPlanes:NULL
                      pixelsWide:px
                      pixelsHigh:px
                   bitsPerSample:8
                 samplesPerPixel:4
                        hasAlpha:YES
                        isPlanar:NO
                  colorSpaceName:NSCalibratedRGBColorSpace
                     bytesPerRow:0
                    bitsPerPixel:0];
    NSGraphicsContext *gctx = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
    [NSGraphicsContext saveGraphicsState];
    [NSGraphicsContext setCurrentContext:gctx];
    CGContextRef ctx = gctx.CGContext;
    CGContextClearRect(ctx, CGRectMake(0, 0, px, px));
    draw_icon(ctx, (CGFloat)px);
    [NSGraphicsContext restoreGraphicsState];

    NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    return [png writeToFile:[NSString stringWithUTF8String:path] atomically:YES];
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 3) {
            fprintf(stderr, "Usage: make_icon <iconset_dir> <preview_png>\n");
            return 1;
        }
        const char *dir = argv[1];
        const char *preview = argv[2];

        struct { const char *name; int px; } specs[] = {
            { "icon_16x16.png",       16 },
            { "icon_16x16@2x.png",    32 },
            { "icon_32x32.png",       32 },
            { "icon_32x32@2x.png",    64 },
            { "icon_128x128.png",    128 },
            { "icon_128x128@2x.png", 256 },
            { "icon_256x256.png",    256 },
            { "icon_256x256@2x.png", 512 },
            { "icon_512x512.png",    512 },
            { "icon_512x512@2x.png",1024 }
        };

        for (size_t i = 0; i < sizeof(specs) / sizeof(specs[0]); i++) {
            char path[512];
            snprintf(path, sizeof(path), "%s/%s", dir, specs[i].name);
            if (!write_png(path, specs[i].px)) {
                fprintf(stderr, "Failed writing %s\n", path);
                return 1;
            }
        }
        if (!write_png(preview, 512)) {
            fprintf(stderr, "Failed writing %s\n", preview);
            return 1;
        }
    }
    return 0;
}
