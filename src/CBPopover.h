#import <AppKit/AppKit.h>
#import "CBEngine.h"

NS_ASSUME_NONNULL_BEGIN

typedef struct {
    BOOL               paused;
    BOOL               autoPasteEnabled;
    BOOL               accessibilityTrusted;
    BOOL               captureImages;
    BOOL               captureFiles;
    CBPopupPosition    popupPosition;
    CBPreviewMode      previewMode;
    size_t             historyLimit;
    BOOL               launchAtLoginAvailable;
    BOOL               launchAtLoginEnabled;
    BOOL               launchAtLoginRequiresApproval;
    CBUpdateCheckState updateState;
    uint64_t           diskUsageBytes;
    char               versionText[16];
    char               latestVersion[16];
} CBPopoverSettings;

@protocol CBPopoverDelegate <NSObject>
- (void)popoverDidSelectItemWithId:(uint64_t)itemId forceOppositePaste:(BOOL)oppositePaste;
- (void)popoverDidTogglePinForItemId:(uint64_t)itemId;
- (void)popoverDidDeleteItemId:(uint64_t)itemId;
- (void)popoverDidTogglePause;
- (void)popoverDidSetAutoPaste:(BOOL)enabled;
- (void)popoverDidRequestAccessibilityPrompt;
- (void)popoverDidSetPopupPosition:(CBPopupPosition)pos;
- (void)popoverDidSetPreviewMode:(CBPreviewMode)mode;
- (void)popoverDidSetHistoryLimit:(size_t)limit;
- (void)popoverDidToggleCaptureImages;
- (void)popoverDidToggleCaptureFiles;
- (void)popoverDidToggleLaunchAtLogin;
- (void)popoverDidClearUnpinned;
- (void)popoverDidClearAll;
- (void)popoverDidRequestUpdateAction;
- (void)popoverDidRequestClose;
- (void)popoverDidRequestQuit;
- (void)popoverDidHighlightItemId:(uint64_t)itemId
                    rowScreenRect:(NSRect)rowScreenRect
                        fromHover:(BOOL)fromHover;
- (void)popoverDidClearHover;
- (void)popoverDidRequestTogglePreviewForItemId:(uint64_t)itemId
                                  rowScreenRect:(NSRect)rowScreenRect;
- (void)popoverDidScrollPreviewByLines:(int)delta;
- (void)popoverDidEnterSettingsMode:(BOOL)inSettings;
@end

@interface CBKeyPanel : NSPanel
@end

// Ephemeral zero-Metal CPU-bitmap popover (no drawRect:, no NSTextField/TextKit, no NSVisualEffectView).
@interface CBPopoverView : NSView

@property (nonatomic, weak, nullable) id<CBPopoverDelegate> delegate;

- (instancetype)initWithFrame:(NSRect)frame
                        store:(const CBHistoryStore *)store
                dataDirectory:(NSString *)dataDir
                     settings:(const CBPopoverSettings *)settings;

- (void)reloadWithStore:(const CBHistoryStore *)store
               settings:(const CBPopoverSettings *)settings;

- (void)stopTimers;
- (void)notifyInitialHighlight;

@end

NS_ASSUME_NONNULL_END
