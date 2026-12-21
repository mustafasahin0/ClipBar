#import <AppKit/AppKit.h>

NS_ASSUME_NONNULL_BEGIN

// Pure CALayer.contents Retina monochrome clipboard status bar icon (zero drawRect:, zero idle redraws).
@interface CBStatusDisplayView : NSView

- (void)setPaused:(BOOL)paused;
- (void)flashCaptured;

@end

NS_ASSUME_NONNULL_END
