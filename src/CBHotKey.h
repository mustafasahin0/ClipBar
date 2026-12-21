#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Zero-polling global shortcut manager using Carbon RegisterEventHotKey (Shift+Cmd+C).
// Requires zero Accessibility permissions and 0.0% idle CPU.
@interface CBHotKey : NSObject

@property (nonatomic, copy, nullable) void (^onTriggered)(void);
@property (nonatomic, readonly) BOOL isRegistered;

- (BOOL)registerShiftCommandC;
- (void)unregister;

@end

NS_ASSUME_NONNULL_END
