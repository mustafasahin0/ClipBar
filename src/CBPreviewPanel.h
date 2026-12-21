#import <AppKit/AppKit.h>
#import "CBEngine.h"

NS_ASSUME_NONNULL_BEGIN

// Pure CPU-bitmap preview view (exported so scripts/make_preview.m can render live previews too).
@interface CBPreviewView : NSView

@property (nonatomic, copy, nullable) void (^onScrollLines)(int delta);
@property (nonatomic, copy, nullable) void (^onPointerHoverChanged)(BOOL inside);
@property (nonatomic, readonly) BOOL pointerInside;

- (instancetype)initWithFrame:(NSRect)frame;
- (void)configureWithItem:(const CBItem *)item
                 autoPaste:(BOOL)autoPaste
                imageToDraw:(nullable CGImageRef)cgImage
               scrollOffset:(int)scrollLines;
- (void)setScrollOffset:(int)scrollLines;
- (void)updatePinned:(BOOL)pinned autoPaste:(BOOL)autoPaste;
- (CGFloat)recommendedHeightForItem:(const CBItem *)item;
- (int)maxScrollOffset;
- (void)renderContents;

@end

// Ephemeral Maccy-style floating preview sidecar controller.
// 0 bytes when closed, 0% idle CPU, zero Metal, zero TextKit, zero focus stealing.
@interface CBPreviewController : NSObject

@property (nonatomic, readonly) BOOL isVisible;
@property (nonatomic, readonly) uint64_t currentItemId;
@property (nonatomic, readonly) BOOL isPointerInside;
@property (nonatomic, copy, nullable) void (^onPointerExited)(void);

- (instancetype)initWithDataDirectory:(NSString *)dataDir;

// Schedules a preview after delayMs (coalesced one-shot timer; cancels any previous pending dwell).
- (void)schedulePreviewForItem:(const CBItem *)item
                     autoPaste:(BOOL)autoPaste
                  popoverFrame:(NSRect)popoverFrame
                 rowScreenRect:(NSRect)rowScreenRect
                 screenVisible:(NSRect)screenVisible
                       delayMs:(uint64_t)delayMs;

// Immediately opens/updates the preview (0 ms delay, used by Cmd+Y / Opt+Space).
- (void)showImmediatelyForItem:(const CBItem *)item
                     autoPaste:(BOOL)autoPaste
                  popoverFrame:(NSRect)popoverFrame
                 rowScreenRect:(NSRect)rowScreenRect
                 screenVisible:(NSRect)screenVisible;

// Updates metadata (e.g. pin badge) if the given item is currently shown.
- (void)refreshIfShowingItem:(const CBItem *)item autoPaste:(BOOL)autoPaste;

// Scrolls wrapped text inside the currently open preview by delta visual lines.
- (void)scrollTextByLines:(int)delta;

// Cancels any pending dwell timer without closing an already-open preview.
- (void)cancelPendingDwell;

// Schedules a one-shot grace dismissal unless pointer enters/stays inside the preview.
- (void)scheduleDismissAfterDelayMs:(uint64_t)delayMs;

// Cancels any pending hover-dismiss grace timer.
- (void)cancelPendingDismiss;

// Immediately destroys preview panel, cancels timers/decodes, frees CGImage, trims heap.
- (void)hideAndRelease;

@end

NS_ASSUME_NONNULL_END
