#import "CBClipboardMonitor.h"
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>

#include <fcntl.h>
#include <malloc/malloc.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

// Coalesced poll interval: 600ms + 150ms OS timer leeway -> ~0.0% idle CPU.
// Instant checks also run on app activation, hotkey press, and menu bar click.
static const uint64_t kCBPollIntervalMs = 600ULL;
static const uint64_t kCBPollLeewayMs   = 150ULL;

static BOOL cb_write_private_file(NSString *path, const void *bytes, size_t len) {
    if (!path.length || (!bytes && len > 0)) return NO;
    const char *cpath = path.fileSystemRepresentation;
    if (!cpath || !cpath[0]) return NO;

    char tmp[1024];
    int n = snprintf(tmp, sizeof(tmp), "%s.tmp", cpath);
    if (n <= 0 || (size_t)n >= sizeof(tmp)) return NO;

    int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0600);
    if (fd < 0) return NO;

    const uint8_t *p = (const uint8_t *)bytes;
    size_t rem = len;
    BOOL ok = YES;
    while (rem > 0) {
        ssize_t w = write(fd, p, rem);
        if (w < 0) {
            if (errno == EINTR) continue;
            ok = NO;
            break;
        }
        p += (size_t)w;
        rem -= (size_t)w;
    }
    close(fd);
    if (!ok || rename(tmp, cpath) != 0) {
        unlink(tmp);
        return NO;
    }
    return YES;
}

static NSData *cb_create_thumbnail_png(NSBitmapImageRep *srcRep, uint32_t *outW, uint32_t *outH) {
    if (!srcRep) return nil;
    NSInteger pw = srcRep.pixelsWide;
    NSInteger ph = srcRep.pixelsHigh;
    if (pw <= 0 || ph <= 0) return nil;
    if (outW) *outW = (uint32_t)pw;
    if (outH) *outH = (uint32_t)ph;

    CGImageRef cgImg = srcRep.CGImage;
    if (!cgImg) return nil;

    // Max 88x64 px Retina thumbnail (~2-5 KB PNG on disk, 0 bytes in idle RAM)
    CGFloat maxW = 88.0;
    CGFloat maxH = 64.0;
    CGFloat scaleX = maxW / (CGFloat)pw;
    CGFloat scaleY = maxH / (CGFloat)ph;
    CGFloat scale = MIN(1.0, MIN(scaleX, scaleY));
    size_t tw = (size_t)MAX(1.0, round((CGFloat)pw * scale));
    size_t th = (size_t)MAX(1.0, round((CGFloat)ph * scale));

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, tw, th, 8, tw * 4, cs,
                                             (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs);
    if (!ctx) return nil;

    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)tw, (CGFloat)th), cgImg);
    CGImageRef thumbCG = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    if (!thumbCG) return nil;

    NSBitmapImageRep *thumbRep = [[NSBitmapImageRep alloc] initWithCGImage:thumbCG];
    CGImageRelease(thumbCG);
    return [thumbRep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
}

@implementation CBClipboardMonitor {
    dispatch_source_t _pollTimer;
    dispatch_queue_t  _ioQueue;
    NSInteger         _lastChangeCount;
    NSInteger         _ignoredSelfChangeCount;
    BOOL              _running;
    BOOL              _sleepingOrLocked;
    uint64_t          _blobSeq;
}

- (instancetype)initWithDataDirectory:(NSString *)dataDir {
    self = [super init];
    if (self) {
        _dataDirectory = [dataDir copy];
        _captureImages = YES;
        _captureFiles  = YES;
        _lastChangeCount = [NSPasteboard generalPasteboard].changeCount;
        _ignoredSelfChangeCount = -1;
        _blobSeq = (uint64_t)time(NULL) << 16;

        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,
                                                                             QOS_CLASS_UTILITY, 0);
        _ioQueue = dispatch_queue_create("com.local.ClipBar.io", attr);
        [self ensureSubdirectories];
    }
    return self;
}

- (void)ensureSubdirectories {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDictionary *attrs = @{ NSFilePosixPermissions: @0700 };
    [fm createDirectoryAtPath:_dataDirectory withIntermediateDirectories:YES attributes:attrs error:nil];
    [fm createDirectoryAtPath:[_dataDirectory stringByAppendingPathComponent:@"images"]
        withIntermediateDirectories:YES attributes:attrs error:nil];
    [fm createDirectoryAtPath:[_dataDirectory stringByAppendingPathComponent:@"blobs"]
        withIntermediateDirectories:YES attributes:attrs error:nil];
}

- (void)setPaused:(BOOL)paused {
    if (_paused == paused) return;
    _paused = paused;
    if (!paused) {
        // Sync baseline changeCount so items copied while paused are NOT retroactively captured
        _lastChangeCount = [NSPasteboard generalPasteboard].changeCount;
    }
    [self syncTimerState];
}

- (void)setSleepingOrLocked:(BOOL)sleeping {
    if (_sleepingOrLocked == sleeping) return;
    _sleepingOrLocked = sleeping;
    [self syncTimerState];
    if (!sleeping && _running && !_paused) {
        [self pollNow];
    }
}

- (void)start {
    _running = YES;
    _lastChangeCount = [NSPasteboard generalPasteboard].changeCount;
    [self syncTimerState];
}

- (void)stop {
    _running = NO;
    [self cancelTimer];
}

- (void)cancelTimer {
    if (_pollTimer) {
        dispatch_source_cancel(_pollTimer);
        _pollTimer = nil;
    }
}

- (void)syncTimerState {
    BOOL shouldRun = _running && !_paused && !_sleepingOrLocked;
    if (!shouldRun) {
        [self cancelTimer];
        return;
    }
    if (_pollTimer) return;

    __weak typeof(self) weakSelf = self;
    dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(t,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kCBPollIntervalMs * NSEC_PER_MSEC)),
                              kCBPollIntervalMs * NSEC_PER_MSEC,
                              kCBPollLeewayMs * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(t, ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (s) [s pollNow];
    });
    _pollTimer = t;
    dispatch_resume(t);
}

- (void)pollNow {
    if (!_running || _paused || _sleepingOrLocked) return;

    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    NSInteger cc = pb.changeCount;
    if (cc == _lastChangeCount) return; // Ultra-fast 0-alloc idle path
    _lastChangeCount = cc;

    if (cc == _ignoredSelfChangeCount) {
        _ignoredSelfChangeCount = -1;
        return;
    }

    @autoreleasepool {
        [self inspectPasteboard:pb];
    }
}

- (BOOL)pasteboardIsConcealed:(NSPasteboard *)pb {
    NSArray<NSPasteboardType> *types = pb.types;
    for (NSPasteboardType t in types) {
        if (cb_is_concealed_pasteboard_type(t.UTF8String)) return YES;
    }
    for (NSPasteboardItem *pi in pb.pasteboardItems) {
        for (NSPasteboardType t in pi.types) {
            if (cb_is_concealed_pasteboard_type(t.UTF8String)) return YES;
        }
    }
    return NO;
}

- (void)inspectPasteboard:(NSPasteboard *)pb {
    NSRunningApplication *frontApp = [NSWorkspace sharedWorkspace].frontmostApplication;
    if (frontApp && frontApp.bundleIdentifier.length > 0) {
        if (cb_is_ignored_bundle_id(frontApp.bundleIdentifier.UTF8String)) {
            return;
        }
    }
    if ([self pasteboardIsConcealed:pb]) {
        return;
    }

    NSString *appName = frontApp.localizedName ?: @"";
    int64_t nowTs = (int64_t)time(NULL);
    NSArray<NSPasteboardType> *types = pb.types;
    if (types.count == 0) return;

    // Priority 1: File URLs (Finder copies also attach icon TIFF + filename string; keep lightweight paths only)
    if (_captureFiles && [types containsObject:NSPasteboardTypeFileURL]) {
        NSMutableArray<NSString *> *paths = [NSMutableArray array];
        for (NSPasteboardItem *pi in pb.pasteboardItems) {
            NSString *urlStr = [pi stringForType:NSPasteboardTypeFileURL];
            if (!urlStr.length) continue;
            NSURL *url = [NSURL URLWithString:urlStr];
            if (url.isFileURL && url.path.length > 0) {
                [paths addObject:url.path];
                if (paths.count >= 64) break;
            }
        }
        if (paths.count > 0) {
            NSString *joined = [paths componentsJoinedByString:@"\n"];
            const char *utf8 = joined.UTF8String;
            size_t len = utf8 ? strlen(utf8) : 0;
            if (len > 0 && len <= kCBMaxTextBytes) {
                CBItem item;
                memset(&item, 0, sizeof(item));
                item.kind = CBItemKindFiles;
                item.timestamp = nowTs;
                item.byteLength = (uint32_t)len;
                item.charCount = (uint32_t)paths.count;
                item.lineCount = (uint32_t)paths.count;
                item.contentHash = cb_hash_bytes(utf8, len);
                if (appName.length > 0) {
                    strlcpy(item.sourceApp, appName.UTF8String, sizeof(item.sourceApp));
                }

                NSString *firstBase = paths.firstObject.lastPathComponent ?: paths.firstObject;
                if (paths.count == 1) {
                    strlcpy(item.preview, firstBase.UTF8String ?: "File", sizeof(item.preview));
                } else {
                    snprintf(item.preview, sizeof(item.preview), "%.140s (+%lu more)",
                             firstBase.UTF8String ?: "File", (unsigned long)(paths.count - 1));
                }

                if (len > kCBInlineTextCap) {
                    uint64_t seq = ++_blobSeq;
                    snprintf(item.blobFile, sizeof(item.blobFile), "blobs/%llx.txt", (unsigned long long)seq);
                    NSString *fullPath = [_dataDirectory stringByAppendingPathComponent:
                                          [NSString stringWithUTF8String:item.blobFile]];
                    if (cb_write_private_file(fullPath, utf8, len)) {
                        item.hasExternalBlob = true;
                    }
                }
                if (self.onItemCaptured) {
                    self.onItemCaptured(&item, utf8, len);
                }
            }
            return;
        }
    }

    // Check for non-empty plain text
    NSString *plainText = nil;
    if ([types containsObject:NSPasteboardTypeString]) {
        plainText = [pb stringForType:NSPasteboardTypeString];
    }
    BOOL hasText = (plainText.length > 0);
    BOOL hasPNG  = [types containsObject:NSPasteboardTypePNG];
    BOOL hasTIFF = [types containsObject:NSPasteboardTypeTIFF];

    // Priority 2: Images (screenshots, Preview, Copy Image in browsers) when plain text is absent
    if (_captureImages && !hasText && (hasPNG || hasTIFF)) {
        NSData *rawData = hasPNG ? [pb dataForType:NSPasteboardTypePNG]
                                 : [pb dataForType:NSPasteboardTypeTIFF];
        if (!rawData || rawData.length == 0 || rawData.length > kCBMaxImageBytes) {
            return;
        }
        BOOL isAlreadyPNG = hasPNG;
        uint64_t seq = ++_blobSeq;
        NSString *dataDir = _dataDirectory;
        NSString *srcApp = [appName copy];
        __weak typeof(self) weakSelf = self;

        // Encode PNG + tiny thumbnail completely off the main thread, then drop all image RAM
        dispatch_async(_ioQueue, ^{
            @autoreleasepool {
                NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithData:rawData];
                if (!rep) return;

                NSData *pngData = isAlreadyPNG
                    ? rawData
                    : [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
                if (!pngData || pngData.length == 0 || pngData.length > kCBMaxImageBytes) return;

                uint32_t imgW = 0, imgH = 0;
                NSData *thumbData = cb_create_thumbnail_png(rep, &imgW, &imgH);

                char imgRel[kCBBlobFileCap];
                char thumbRel[kCBThumbFileCap];
                snprintf(imgRel, sizeof(imgRel), "images/%llx.png", (unsigned long long)seq);
                thumbRel[0] = '\0';

                NSString *imgFull = [dataDir stringByAppendingPathComponent:
                                     [NSString stringWithUTF8String:imgRel]];
                if (!cb_write_private_file(imgFull, pngData.bytes, pngData.length)) {
                    return;
                }

                if (thumbData.length > 0) {
                    snprintf(thumbRel, sizeof(thumbRel), "images/%llx_thumb.png", (unsigned long long)seq);
                    NSString *thumbFull = [dataDir stringByAppendingPathComponent:
                                           [NSString stringWithUTF8String:thumbRel]];
                    if (!cb_write_private_file(thumbFull, thumbData.bytes, thumbData.length)) {
                        thumbRel[0] = '\0';
                    }
                }

                CBItem item;
                memset(&item, 0, sizeof(item));
                item.kind = CBItemKindImage;
                item.timestamp = nowTs;
                item.hasExternalBlob = true;
                item.byteLength = (uint32_t)pngData.length;
                item.imgWidth = imgW;
                item.imgHeight = imgH;
                item.contentHash = cb_hash_bytes(pngData.bytes, pngData.length);
                if (srcApp.length > 0) {
                    strlcpy(item.sourceApp, srcApp.UTF8String, sizeof(item.sourceApp));
                }
                strlcpy(item.blobFile, imgRel, sizeof(item.blobFile));
                strlcpy(item.thumbFile, thumbRel, sizeof(item.thumbFile));

                char sz[20];
                cb_format_byte_size(item.byteLength, sz, sizeof(sz));
                if (imgW > 0 && imgH > 0) {
                    snprintf(item.preview, sizeof(item.preview), "Image %u\xC3\x97%u (%s)", imgW, imgH, sz);
                } else {
                    snprintf(item.preview, sizeof(item.preview), "Image (%s)", sz);
                }

                dispatch_async(dispatch_get_main_queue(), ^{
                    __strong typeof(weakSelf) s = weakSelf;
                    if (!s) return;
                    if (s.onItemCaptured) {
                        s.onItemCaptured(&item, NULL, 0);
                    }
                });
            }
            // Immediately return transient PNG decoding/encoding pages to macOS
            malloc_zone_pressure_relief(NULL, 0);
        });
        return;
    }

    // Priority 3: Plain UTF-8 Text
    if (hasText) {
        const char *utf8 = plainText.UTF8String;
        if (!utf8) return;
        size_t len = strlen(utf8);
        if (len == 0 || len > kCBMaxTextBytes) return;

        CBItem item;
        memset(&item, 0, sizeof(item));
        item.kind = CBItemKindText;
        item.timestamp = nowTs;
        item.byteLength = (uint32_t)len;
        item.contentHash = cb_hash_bytes(utf8, len);
        if (appName.length > 0) {
            strlcpy(item.sourceApp, appName.UTF8String, sizeof(item.sourceApp));
        }
        cb_normalize_preview(utf8, len, item.preview, sizeof(item.preview),
                             &item.lineCount, &item.charCount);
        item.hasColor = cb_parse_hex_color(utf8, len, &item.colorR, &item.colorG, &item.colorB);
        if (!item.hasColor) {
            item.isURL = cb_looks_like_url(utf8, len);
        }

        // Spill texts larger than 4 KB to disk so idle RAM stays flat
        if (len > kCBInlineTextCap) {
            uint64_t seq = ++_blobSeq;
            snprintf(item.blobFile, sizeof(item.blobFile), "blobs/%llx.txt", (unsigned long long)seq);
            NSString *fullPath = [_dataDirectory stringByAppendingPathComponent:
                                  [NSString stringWithUTF8String:item.blobFile]];
            if (cb_write_private_file(fullPath, utf8, len)) {
                item.hasExternalBlob = true;
            }
        }

        if (self.onItemCaptured) {
            self.onItemCaptured(&item, utf8, len);
        }
    }
}

// -----------------------------------------------------------------------------
// Restore to Pasteboard & Optional Auto-Paste (Cmd+V)
// -----------------------------------------------------------------------------

+ (BOOL)isAccessibilityTrusted {
    return AXIsProcessTrusted() ? YES : NO;
}

+ (BOOL)requestAccessibilityPrompt {
    NSDictionary *opts = @{ (__bridge id)kAXTrustedCheckOptionPrompt: @YES };
    return AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts) ? YES : NO;
}

- (NSData *)readBlobData:(const char *)relPath {
    if (!relPath || !relPath[0]) return nil;
    if (strstr(relPath, "..") != NULL || relPath[0] == '/') return nil;
    NSString *full = [_dataDirectory stringByAppendingPathComponent:
                      [NSString stringWithUTF8String:relPath]];
    return [NSData dataWithContentsOfFile:full options:0 error:nil];
}

- (void)sendSyntheticCommandV {
    CGEventSourceRef src = CGEventSourceCreate(kCGEventSourceStateCombinedSessionState);
    CGEventRef keyDown = CGEventCreateKeyboardEvent(src, (CGKeyCode)kVK_ANSI_V, true);
    CGEventRef keyUp   = CGEventCreateKeyboardEvent(src, (CGKeyCode)kVK_ANSI_V, false);
    if (keyDown && keyUp) {
        CGEventSetFlags(keyDown, kCGEventFlagMaskCommand);
        CGEventSetFlags(keyUp, kCGEventFlagMaskCommand);
        CGEventPost(kCGAnnotatedSessionEventTap, keyDown);
        CGEventPost(kCGAnnotatedSessionEventTap, keyUp);
    }
    if (keyDown) CFRelease(keyDown);
    if (keyUp) CFRelease(keyUp);
    if (src) CFRelease(src);
}

- (BOOL)restoreItem:(const CBItem *)item
          autoPaste:(BOOL)autoPaste
          targetApp:(nullable NSRunningApplication *)targetApp {
    if (!item) return NO;

    BOOL wrote = NO;
    @autoreleasepool {
        NSPasteboard *pb = [NSPasteboard generalPasteboard];

        if (item->kind == CBItemKindImage) {
            NSData *png = [self readBlobData:item->blobFile];
            if (png.length > 0) {
                [pb clearContents];
                wrote = [pb setData:png forType:NSPasteboardTypePNG];
            }
        } else if (item->kind == CBItemKindFiles) {
            NSString *joined = nil;
            if (item->hasExternalBlob && item->blobFile[0]) {
                NSData *d = [self readBlobData:item->blobFile];
                if (d.length > 0) joined = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
            }
            if (!joined && item->text) {
                joined = [[NSString alloc] initWithBytes:item->text length:item->textLen encoding:NSUTF8StringEncoding];
            }
            if (joined.length > 0) {
                NSArray<NSString *> *lines = [joined componentsSeparatedByString:@"\n"];
                NSMutableArray<NSURL *> *urls = [NSMutableArray arrayWithCapacity:lines.count];
                for (NSString *p in lines) {
                    if (p.length > 0) [urls addObject:[NSURL fileURLWithPath:p]];
                }
                if (urls.count > 0) {
                    [pb clearContents];
                    wrote = [pb writeObjects:urls];
                }
            }
        } else {
            NSString *str = nil;
            if (item->hasExternalBlob && item->blobFile[0]) {
                NSData *d = [self readBlobData:item->blobFile];
                if (d.length > 0) str = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
            }
            if (!str && item->text) {
                str = [[NSString alloc] initWithBytes:item->text length:item->textLen encoding:NSUTF8StringEncoding];
            }
            if (str) {
                [pb clearContents];
                wrote = [pb setString:str forType:NSPasteboardTypeString];
            }
        }

        if (wrote) {
            _ignoredSelfChangeCount = pb.changeCount;
            _lastChangeCount = pb.changeCount;
        }
    }

    if (!wrote) return NO;

    // Return focus smoothly to the app user was working in
    if (targetApp && !targetApp.terminated &&
        targetApp.processIdentifier != [NSRunningApplication currentApplication].processIdentifier) {
        #pragma clang diagnostic push
        #pragma clang diagnostic ignored "-Wdeprecated-declarations"
        [targetApp activateWithOptions:NSApplicationActivateIgnoringOtherApps];
        #pragma clang diagnostic pop
    }

    if (autoPaste && [CBClipboardMonitor isAccessibilityTrusted]) {
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(65 * NSEC_PER_MSEC)),
                       dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) s = weakSelf;
            if (s) [s sendSyntheticCommandV];
        });
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(250 * NSEC_PER_MSEC)),
                   dispatch_get_main_queue(), ^{
        malloc_zone_pressure_relief(NULL, 0);
    });
    return YES;
}

- (void)deleteRelativeFile:(const char *)relPath {
    if (!relPath || !relPath[0]) return;
    if (strstr(relPath, "..") != NULL || relPath[0] == '/') return;
    NSString *full = [_dataDirectory stringByAppendingPathComponent:
                      [NSString stringWithUTF8String:relPath]];
    unlink(full.fileSystemRepresentation);
}

- (uint64_t)computeDiskUsageBytes {
    uint64_t total = 0;
    @autoreleasepool {
        NSFileManager *fm = [NSFileManager defaultManager];
        NSDirectoryEnumerator<NSString *> *en = [fm enumeratorAtPath:_dataDirectory];
        NSString *rel = nil;
        while ((rel = [en nextObject]) != nil) {
            NSString *full = [_dataDirectory stringByAppendingPathComponent:rel];
            struct stat st;
            if (lstat(full.fileSystemRepresentation, &st) == 0 && S_ISREG(st.st_mode)) {
                total += (uint64_t)st.st_size;
            }
        }
    }
    return total;
}

@end
