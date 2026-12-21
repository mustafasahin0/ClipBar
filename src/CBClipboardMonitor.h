#import <AppKit/AppKit.h>
#import "CBEngine.h"

NS_ASSUME_NONNULL_BEGIN

@interface CBClipboardMonitor : NSObject

@property (nonatomic, copy) NSString *dataDirectory;
@property (nonatomic, assign) BOOL paused;
@property (nonatomic, assign) BOOL captureImages;
@property (nonatomic, assign) BOOL captureFiles;

// Called on main queue when a new clipboard entry is ready to insert into CBHistoryStore.
// inlineText is optional UTF-8 (may be NULL for images).
@property (nonatomic, copy, nullable) void (^onItemCaptured)(const CBItem *item,
                                                             const char * _Nullable inlineText,
                                                             size_t inlineTextLen);

- (instancetype)initWithDataDirectory:(NSString *)dataDir;

- (void)start;
- (void)stop;
- (void)setSleepingOrLocked:(BOOL)sleeping;
- (void)pollNow;

// Restores an item back to NSPasteboard.generalPasteboard (and optionally sends Cmd+V to targetApp).
- (BOOL)restoreItem:(const CBItem *)item
          autoPaste:(BOOL)autoPaste
          targetApp:(nullable NSRunningApplication *)targetApp;

// Accessibility permission helpers (only queried / prompted when Auto-Paste is used).
+ (BOOL)isAccessibilityTrusted;
+ (BOOL)requestAccessibilityPrompt;

// Deletes a relative file path inside dataDirectory safely.
- (void)deleteRelativeFile:(const char *)relPath;

// Computes approximate total disk usage (in bytes) of dataDirectory.
- (uint64_t)computeDiskUsageBytes;

@end

NS_ASSUME_NONNULL_END
