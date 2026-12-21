#import "CBAppDelegate.h"
#import "CBClipboardMonitor.h"
#import "CBEngine.h"
#import "CBHotKey.h"
#import "CBPopover.h"
#import "CBPreviewPanel.h"
#import "CBStatusDisplay.h"

#import <ServiceManagement/ServiceManagement.h>
#include <malloc/malloc.h>
#include <math.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

static NSString *const kPrefAutoPaste      = @"AutoPasteEnabled";
static NSString *const kPrefPopupPosition  = @"PopupPosition";
static NSString *const kPrefPreviewMode    = @"PreviewMode";
static NSString *const kPrefPreviewDelayMs = @"PreviewDelayMs";
static NSString *const kPrefHistoryLimit   = @"HistoryLimit";
static NSString *const kPrefCaptureImages  = @"CaptureImages";
static NSString *const kPrefCaptureFiles   = @"CaptureFiles";
static NSString *const kPrefPaused         = @"MonitoringPaused";

static double cb_monotonic_now(void) {
    return (double)clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1e9;
}

static void cb_evict_file_trampoline(const char *relPath, void *ctx) {
    if (!relPath || !relPath[0] || !ctx) return;
    CBClipboardMonitor *mon = (__bridge CBClipboardMonitor *)ctx;
    [mon deleteRelativeFile:relPath];
}

@interface CBAppDelegate () <CBPopoverDelegate, NSWindowDelegate>
@end

@implementation CBAppDelegate {
    NSStatusItem         *_statusItem;
    CBStatusDisplayView  *_displayView;
    CBClipboardMonitor   *_monitor;
    CBHotKey             *_hotKey;

    NSString             *_dataDir;
    NSString             *_historyPath;
    CBHistoryStore        _store;
    dispatch_source_t     _saveDebounceTimer;
    BOOL                  _dirtyStore;

    CBKeyPanel           *_panel;
    CBPreviewController  *_previewController;
    BOOL                  _previewTriggeredByHover;
    BOOL                  _panelBecameKey;
    id                    _globalClickMonitor;
    double                _lastAutoCloseMonotonic;
    NSPoint               _lastAutoCloseMouse;
    NSRunningApplication *_previousFrontmostApp;

    // Preferences
    BOOL                  _paused;
    BOOL                  _autoPasteEnabled;
    CBPopupPosition       _popupPosition;
    CBPreviewMode         _previewMode;
    int                   _previewDelayMs;
    size_t                _historyLimit;
    BOOL                  _captureImages;
    BOOL                  _captureFiles;

    // Cached IPC / UI metadata (avoid repeated XPC/FS scans)
    BOOL                  _cachedLaunchAtLoginAvailable;
    BOOL                  _cachedLaunchAtLoginEnabled;
    BOOL                  _cachedLaunchAtLoginRequiresApproval;
    uint64_t              _cachedDiskUsageBytes;
    CBUpdateCheckState    _updateState;
    char                  _versionText[16];
    char                  _latestVersion[16];
}

// -----------------------------------------------------------------------------
// Application Lifecycle
// -----------------------------------------------------------------------------

- (void)applicationWillFinishLaunching:(NSNotification *)notification {
    (void)notification;
    [[NSAppleEventManager sharedAppleEventManager]
        setEventHandler:self
            andSelector:@selector(handleGetURLEvent:withReplyEvent:)
          forEventClass:kInternetEventClass
             andEventID:kAEGetURL];
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    (void)notification;
    [self loadPreferences];

    NSString *ver = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    if ([ver isKindOfClass:[NSString class]] && ver.length > 0) {
        snprintf(_versionText, sizeof(_versionText), "v%s", ver.UTF8String);
    } else {
        strlcpy(_versionText, "v1.0.0", sizeof(_versionText));
    }

    // Per-user private Application Support directory
    NSArray<NSString *> *appSup = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory,
                                                                      NSUserDomainMask, YES);
    NSString *baseDir = appSup.firstObject ?: NSTemporaryDirectory();
    _dataDir = [baseDir stringByAppendingPathComponent:@"ClipBar"];
    _historyPath = [_dataDir stringByAppendingPathComponent:@"history.bin"];

    cb_store_init(&_store, _historyLimit);
    cb_store_load_file(&_store, _historyPath.fileSystemRepresentation);

    // Compact fixed-width status bar item (26 pt)
    _statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:26.0];
    NSStatusBarButton *btn = _statusItem.button;
    if (btn) {
        btn.target = self;
        btn.action = @selector(handleStatusItemClick:);
        [btn sendActionOn:(NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown)];

        _displayView = [[CBStatusDisplayView alloc] initWithFrame:btn.bounds];
        _displayView.autoresizingMask = (NSViewWidthSizable | NSViewHeightSizable);
        [_displayView setPaused:_paused];
        [btn addSubview:_displayView];
    }

    __weak typeof(self) weakSelf = self;

    _monitor = [[CBClipboardMonitor alloc] initWithDataDirectory:_dataDir];
    _monitor.captureImages = _captureImages;
    _monitor.captureFiles  = _captureFiles;
    _monitor.paused        = _paused;
    _monitor.onItemCaptured = ^(const CBItem *item, const char *inlineText, size_t inlineTextLen) {
        __strong typeof(weakSelf) s = weakSelf;
        if (s) [s handleCapturedItem:item inlineText:inlineText inlineTextLen:inlineTextLen];
    };
    [_monitor start];

    _hotKey = [[CBHotKey alloc] init];
    _hotKey.onTriggered = ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (s) [s handleGlobalHotKey];
    };
    [_hotKey registerShiftCommandC];

    // Sleep / Wake / Screen Lock / App Switch observers
    NSNotificationCenter *wsNC = [[NSWorkspace sharedWorkspace] notificationCenter];
    [wsNC addObserver:self selector:@selector(handleSystemWillSleep:)
                 name:NSWorkspaceWillSleepNotification object:nil];
    [wsNC addObserver:self selector:@selector(handleSystemDidWake:)
                 name:NSWorkspaceDidWakeNotification object:nil];
    [wsNC addObserver:self selector:@selector(handleScreensDidSleep:)
                 name:NSWorkspaceScreensDidSleepNotification object:nil];
    [wsNC addObserver:self selector:@selector(handleScreensDidWake:)
                 name:NSWorkspaceScreensDidWakeNotification object:nil];
    [wsNC addObserver:self selector:@selector(handleAppDidActivate:)
                 name:NSWorkspaceDidActivateApplicationNotification object:nil];

    NSDistributedNotificationCenter *dnc = [NSDistributedNotificationCenter defaultCenter];
    [dnc addObserver:self selector:@selector(handleScreenLocked:)
                name:@"com.apple.screenIsLocked" object:nil];
    [dnc addObserver:self selector:@selector(handleScreenUnlocked:)
                name:@"com.apple.screenIsUnlocked" object:nil];

    [self refreshLaunchAtLoginCache];
    [self updateStatusTooltip];

    // Return startup transient allocations promptly
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(800 * NSEC_PER_MSEC)),
                   dispatch_get_main_queue(), ^{
        malloc_zone_pressure_relief(NULL, 0);
    });

    // Silent one-shot out-of-process update check 10s after launch (zero CFNetwork in RAM)
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (s) [s checkForUpdatesInteractive:NO];
    });
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    (void)notification;
    [_hotKey unregister];
    [_monitor stop];
    [self closePopover];
    [self flushStoreToDiskNow];
    cb_store_free(&_store);
}

- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)flag {
    (void)sender; (void)flag;
    if (!_panel) {
        [self openPopoverAnchoredToMenuBar:YES];
    }
    return YES;
}

// -----------------------------------------------------------------------------
// Preferences & Persistence
// -----------------------------------------------------------------------------

- (void)loadPreferences {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];

    NSNumber *ap = [ud objectForKey:kPrefAutoPaste];
    _autoPasteEnabled = ap ? ap.boolValue : NO;

    NSNumber *pp = [ud objectForKey:kPrefPopupPosition];
    int posVal = pp ? pp.intValue : (int)CBPopupPosCursor;
    if (posVal < CBPopupPosCursor || posVal > CBPopupPosCenter) posVal = CBPopupPosCursor;
    _popupPosition = (CBPopupPosition)posVal;

    NSNumber *pm = [ud objectForKey:kPrefPreviewMode];
    int pmVal = pm ? pm.intValue : (int)CBPreviewModeAuto;
    if (pmVal < CBPreviewModeAuto || pmVal > CBPreviewModeOff) pmVal = CBPreviewModeAuto;
    _previewMode = (CBPreviewMode)pmVal;

    NSNumber *pd = [ud objectForKey:kPrefPreviewDelayMs];
    _previewDelayMs = pd ? cb_clamp_preview_delay_ms(pd.intValue) : kCBDefaultPreviewDelayMs;

    NSNumber *hl = [ud objectForKey:kPrefHistoryLimit];
    _historyLimit = hl ? cb_clamp_history_limit((size_t)hl.unsignedIntegerValue) : kCBDefaultHistoryLimit;

    NSNumber *ci = [ud objectForKey:kPrefCaptureImages];
    _captureImages = ci ? ci.boolValue : YES;

    NSNumber *cf = [ud objectForKey:kPrefCaptureFiles];
    _captureFiles = cf ? cf.boolValue : YES;

    NSNumber *pa = [ud objectForKey:kPrefPaused];
    _paused = pa ? pa.boolValue : NO;
}

- (void)savePreferences {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setBool:_autoPasteEnabled forKey:kPrefAutoPaste];
    [ud setInteger:(NSInteger)_popupPosition forKey:kPrefPopupPosition];
    [ud setInteger:(NSInteger)_previewMode forKey:kPrefPreviewMode];
    [ud setInteger:(NSInteger)_historyLimit forKey:kPrefHistoryLimit];
    [ud setBool:_captureImages forKey:kPrefCaptureImages];
    [ud setBool:_captureFiles forKey:kPrefCaptureFiles];
    [ud setBool:_paused forKey:kPrefPaused];
}

- (void)scheduleStoreSave {
    _dirtyStore = YES;
    if (_saveDebounceTimer) return;
    __weak typeof(self) weakSelf = self;
    dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(t,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(400 * NSEC_PER_MSEC)),
                              DISPATCH_TIME_FOREVER,
                              100ULL * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(t, ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (s) [s flushStoreToDiskNow];
    });
    _saveDebounceTimer = t;
    dispatch_resume(t);
}

- (void)flushStoreToDiskNow {
    if (_saveDebounceTimer) {
        dispatch_source_cancel(_saveDebounceTimer);
        _saveDebounceTimer = nil;
    }
    if (!_dirtyStore) return;
    _dirtyStore = NO;
    cb_store_save_file(&_store, _historyPath.fileSystemRepresentation);
}

// -----------------------------------------------------------------------------
// System Sleep, Lock & App Switch Observers
// -----------------------------------------------------------------------------

- (void)handleSystemWillSleep:(NSNotification *)note {
    (void)note;
    [self closePopover];
    [self flushStoreToDiskNow];
    [_monitor setSleepingOrLocked:YES];
}

- (void)handleSystemDidWake:(NSNotification *)note {
    (void)note;
    [_monitor setSleepingOrLocked:NO];
}

- (void)handleScreensDidSleep:(NSNotification *)note {
    (void)note;
    [_monitor setSleepingOrLocked:YES];
}

- (void)handleScreensDidWake:(NSNotification *)note {
    (void)note;
    [_monitor setSleepingOrLocked:NO];
}

- (void)handleScreenLocked:(NSNotification *)note {
    (void)note;
    [self closePopover];
    [_monitor setSleepingOrLocked:YES];
}

- (void)handleScreenUnlocked:(NSNotification *)note {
    (void)note;
    [_monitor setSleepingOrLocked:NO];
}

- (void)handleAppDidActivate:(NSNotification *)note {
    (void)note;
    [_monitor pollNow];
}

// -----------------------------------------------------------------------------
// Clipboard Capture Callback
// -----------------------------------------------------------------------------

- (void)handleCapturedItem:(const CBItem *)item
                inlineText:(const char *)inlineText
             inlineTextLen:(size_t)inlineTextLen {
    if (!item) return;

    bool wasDup = false;
    const CBItem *stored = cb_store_add_item(&_store,
                                             item,
                                             inlineText, inlineTextLen,
                                             &wasDup,
                                             cb_evict_file_trampoline,
                                             (__bridge void *)_monitor);
    if (wasDup) {
        // Incoming duplicate may have written fresh temp image/blob files — remove orphans immediately
        if (item->blobFile[0] && (!stored || strcmp(item->blobFile, stored->blobFile) != 0)) {
            [_monitor deleteRelativeFile:item->blobFile];
        }
        if (item->thumbFile[0] && (!stored || strcmp(item->thumbFile, stored->thumbFile) != 0)) {
            [_monitor deleteRelativeFile:item->thumbFile];
        }
    }

    if (stored) {
        [_displayView flashCaptured];
        [self scheduleStoreSave];
        [self updateStatusTooltip];
        [self refreshPopoverIfOpen];
    }
}

- (void)updateStatusTooltip {
    NSStatusBarButton *btn = _statusItem.button;
    if (!btn) return;
    NSString *tip;
    if (_paused) {
        tip = [NSString stringWithFormat:@"ClipBar — Paused (%zu clips · \xE2\x87\xA7\xE2\x8C\x98" "C · \xE2\x8C\xA5-Click to resume)",
               _store.count];
    } else {
        tip = [NSString stringWithFormat:@"ClipBar — %zu clips (\xE2\x87\xA7\xE2\x8C\x98" "C · \xE2\x8C\xA5-Click to pause)",
               _store.count];
    }
    btn.toolTip = tip;
    [btn setAccessibilityLabel:tip];
}

- (void)refreshLaunchAtLoginCache {
    if (@available(macOS 13.0, *)) {
        BOOL isApp = [[[NSBundle mainBundle] bundleURL].pathExtension isEqualToString:@"app"];
        _cachedLaunchAtLoginAvailable = isApp;
        if (isApp) {
            SMAppServiceStatus st = [SMAppService mainAppService].status;
            _cachedLaunchAtLoginEnabled = (st == SMAppServiceStatusEnabled);
            _cachedLaunchAtLoginRequiresApproval = (st == SMAppServiceStatusRequiresApproval);
        } else {
            _cachedLaunchAtLoginEnabled = NO;
            _cachedLaunchAtLoginRequiresApproval = NO;
        }
    } else {
        _cachedLaunchAtLoginAvailable = NO;
        _cachedLaunchAtLoginEnabled = NO;
        _cachedLaunchAtLoginRequiresApproval = NO;
    }
}

- (CBPopoverSettings)currentPopoverSettings {
    CBPopoverSettings st;
    memset(&st, 0, sizeof(st));
    st.paused = _paused;
    st.autoPasteEnabled = _autoPasteEnabled;
    st.accessibilityTrusted = [CBClipboardMonitor isAccessibilityTrusted];
    st.captureImages = _captureImages;
    st.captureFiles = _captureFiles;
    st.popupPosition = _popupPosition;
    st.previewMode = _previewMode;
    st.historyLimit = _historyLimit;
    st.launchAtLoginAvailable = _cachedLaunchAtLoginAvailable;
    st.launchAtLoginEnabled = _cachedLaunchAtLoginEnabled;
    st.launchAtLoginRequiresApproval = _cachedLaunchAtLoginRequiresApproval;
    st.updateState = _updateState;
    st.diskUsageBytes = _cachedDiskUsageBytes;
    strlcpy(st.versionText, _versionText, sizeof(st.versionText));
    strlcpy(st.latestVersion, _latestVersion, sizeof(st.latestVersion));
    return st;
}

- (void)refreshPopoverIfOpen {
    if (_panel && [_panel.contentView isKindOfClass:[CBPopoverView class]]) {
        CBPopoverSettings st = [self currentPopoverSettings];
        [(CBPopoverView *)_panel.contentView reloadWithStore:&_store settings:&st];
    }
}

// -----------------------------------------------------------------------------
// Status Bar Click, Global Hotkey & Ephemeral Popover Lifecycle
// -----------------------------------------------------------------------------

- (void)capturePreviousFrontmostApp {
    NSRunningApplication *front = [NSWorkspace sharedWorkspace].frontmostApplication;
    if (front && front.processIdentifier != [NSRunningApplication currentApplication].processIdentifier) {
        _previousFrontmostApp = front;
    }
}

- (void)handleGlobalHotKey {
    if (_panel) {
        NSRunningApplication *prev = _previousFrontmostApp;
        [self closePopover];
        if (prev && !prev.terminated) {
            #pragma clang diagnostic push
            #pragma clang diagnostic ignored "-Wdeprecated-declarations"
            [prev activateWithOptions:NSApplicationActivateIgnoringOtherApps];
            #pragma clang diagnostic pop
        }
        return;
    }
    [self capturePreviousFrontmostApp];
    [_monitor pollNow];
    [self openPopoverAnchoredToMenuBar:(_popupPosition == CBPopupPosMenuBar)];
}

- (void)handleStatusItemClick:(id)sender {
    (void)sender;
    NSEvent *ev = [NSApp currentEvent];
    BOOL isQuick = ev && (ev.type == NSEventTypeRightMouseDown ||
                          ev.type == NSEventTypeRightMouseUp ||
                          (ev.modifierFlags & (NSEventModifierFlagOption | NSEventModifierFlagControl)));
    if (isQuick) {
        _lastAutoCloseMonotonic = 0.0;
        [self closePopover];
        [self popoverDidTogglePause];
        return;
    }

    if (_panel) {
        _lastAutoCloseMonotonic = 0.0;
        [self closePopover];
        return;
    }
    if (_lastAutoCloseMonotonic > 0.0) {
        double dt = cb_monotonic_now() - _lastAutoCloseMonotonic;
        NSPoint mouse = [NSEvent mouseLocation];
        _lastAutoCloseMonotonic = 0.0;
        if (dt < 0.30 &&
            fabs(mouse.x - _lastAutoCloseMouse.x) <= 16.0 &&
            fabs(mouse.y - _lastAutoCloseMouse.y) <= 16.0) {
            return;
        }
    }

    [self capturePreviousFrontmostApp];
    [_monitor pollNow];
    [self openPopoverAnchoredToMenuBar:YES];
}

- (void)autoClosePopover {
    if (!_panel) return;
    _lastAutoCloseMonotonic = cb_monotonic_now();
    _lastAutoCloseMouse = [NSEvent mouseLocation];
    [self closePopover];
}

- (void)openPopoverAnchoredToMenuBar:(BOOL)anchorMenuBar {
    if (_panel) return;

    NSStatusBarButton *btn = _statusItem.button;
    NSPoint mouse = [NSEvent mouseLocation];
    NSScreen *screen = nil;
    for (NSScreen *s in [NSScreen screens]) {
        if (NSPointInRect(mouse, s.frame)) { screen = s; break; }
    }
    if (!screen) screen = btn.window.screen ?: [NSScreen mainScreen];

    NSRect vf = screen ? screen.visibleFrame : NSMakeRect(0, 0, 1440, 875);
    CGFloat w = 356.0, h = 412.0;
    CGFloat x = 0.0, y = 0.0;

    if (anchorMenuBar) {
        NSRect btnRect = btn.window ? [btn.window convertRectToScreen:[btn convertRect:btn.bounds toView:nil]] : NSZeroRect;
        if (btnRect.size.width > 0 && screen && NSIntersectsRect(btnRect, screen.frame) && btnRect.origin.y >= NSMaxY(vf) - 44.0) {
            x = NSMidX(btnRect) - w * 0.5;
            y = NSMinY(btnRect) - h - 4.0;
        } else {
            x = mouse.x - w * 0.5;
            y = NSMaxY(vf) - h - 4.0;
        }
    } else if (_popupPosition == CBPopupPosCenter) {
        x = vf.origin.x + (vf.size.width - w) * 0.5;
        y = vf.origin.y + (vf.size.height - h) * 0.58;
    } else {
        // Near Cursor (Maccy default ergonomic position)
        x = mouse.x - 28.0;
        y = mouse.y - h + 18.0;
    }

    if (x + w > NSMaxX(vf) - 6.0) x = NSMaxX(vf) - w - 6.0;
    if (x < vf.origin.x + 6.0)    x = vf.origin.x + 6.0;
    if (y + h > NSMaxY(vf) - 4.0) y = NSMaxY(vf) - h - 4.0;
    if (y < vf.origin.y + 6.0)    y = vf.origin.y + 6.0;

    CBKeyPanel *panel = [[CBKeyPanel alloc] initWithContentRect:NSMakeRect(x, y, w, h)
                                                      styleMask:(NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel)
                                                        backing:NSBackingStoreBuffered
                                                          defer:NO];
    panel.level = NSPopUpMenuWindowLevel;
    panel.collectionBehavior = (NSWindowCollectionBehaviorCanJoinAllSpaces |
                                NSWindowCollectionBehaviorTransient |
                                NSWindowCollectionBehaviorFullScreenAuxiliary);
    panel.hidesOnDeactivate = NO;
    panel.becomesKeyOnlyIfNeeded = NO;
    panel.opaque = NO;
    panel.backgroundColor = [NSColor clearColor];
    panel.hasShadow = YES;
    panel.acceptsMouseMovedEvents = YES;
    panel.releasedWhenClosed = NO;

    // Refresh cached settings/disk usage once on open (zero polling in idle!)
    if (_updateState == CBUpdateStateUpToDate || _updateState == CBUpdateStateOffline) {
        _updateState = CBUpdateStateIdle;
    }
    [self refreshLaunchAtLoginCache];
    _cachedDiskUsageBytes = [_monitor computeDiskUsageBytes];
    CBPopoverSettings st = [self currentPopoverSettings];

    CBPopoverView *pv = [[CBPopoverView alloc] initWithFrame:NSMakeRect(0, 0, w, h)
                                                       store:&_store
                                               dataDirectory:_dataDir
                                                    settings:&st];
    pv.delegate = self;
    panel.contentView = pv;

    _panel = panel;
    _panelBecameKey = NO;
    panel.delegate = self;

    #pragma clang diagnostic push
    #pragma clang diagnostic ignored "-Wdeprecated-declarations"
    [NSApp activateIgnoringOtherApps:YES];
    #pragma clang diagnostic pop
    [panel orderFrontRegardless];
    [panel makeKeyAndOrderFront:nil];
    [panel makeFirstResponder:pv];
    [pv notifyInitialHighlight];

    __weak typeof(self) weakSelf = self;
    _globalClickMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:(NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown)
                                                                 handler:^(NSEvent *e) {
        (void)e;
        [weakSelf autoClosePopover];
    }];
}

- (void)closePopover {
    _previewController.onPointerExited = nil;
    [_previewController hideAndRelease];
    _previewController = nil;
    _previewTriggeredByHover = NO;
    if (!_panel) return;
    if (_globalClickMonitor) {
        [NSEvent removeMonitor:_globalClickMonitor];
        _globalClickMonitor = nil;
    }
    CBKeyPanel *p = _panel;
    _panel = nil;
    _panelBecameKey = NO;
    p.delegate = nil;
    if ([p.contentView isKindOfClass:[CBPopoverView class]]) {
        [(CBPopoverView *)p.contentView stopTimers];
    }
    [p orderOut:nil];
    p.contentView = nil;
    [p close];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(300 * NSEC_PER_MSEC)),
                   dispatch_get_main_queue(), ^{
        malloc_zone_pressure_relief(NULL, 0);
    });
}

- (void)windowDidBecomeKey:(NSNotification *)notification {
    (void)notification;
    _panelBecameKey = YES;
}

- (void)windowDidResignKey:(NSNotification *)notification {
    (void)notification;
    if (_panelBecameKey) {
        [self autoClosePopover];
    }
}

// -----------------------------------------------------------------------------
// CBPopoverDelegate
// -----------------------------------------------------------------------------

- (void)popoverDidSelectItemWithId:(uint64_t)itemId forceOppositePaste:(BOOL)oppositePaste {
    const CBItem *it = cb_store_find_by_id(&_store, itemId, NULL);
    if (!it) {
        [self closePopover];
        return;
    }

    BOOL wantAutoPaste = oppositePaste ? !_autoPasteEnabled : _autoPasteEnabled;
    if (wantAutoPaste && ![CBClipboardMonitor isAccessibilityTrusted]) {
        [CBClipboardMonitor requestAccessibilityPrompt];
        wantAutoPaste = NO;
    }

    NSRunningApplication *targetApp = _previousFrontmostApp;
    [self closePopover];

    BOOL ok = [_monitor restoreItem:it autoPaste:wantAutoPaste targetApp:targetApp];
    if (ok) {
        cb_store_promote_by_id(&_store, itemId, (int64_t)time(NULL));
        [self scheduleStoreSave];
        [_displayView flashCaptured];
    }
}

- (void)popoverDidTogglePinForItemId:(uint64_t)itemId {
    if (cb_store_toggle_pin(&_store, itemId)) {
        [self scheduleStoreSave];
        [self refreshPopoverIfOpen];
        const CBItem *it = cb_store_find_by_id(&_store, itemId, NULL);
        if (it) [_previewController refreshIfShowingItem:it autoPaste:_autoPasteEnabled];
    }
}

- (void)popoverDidDeleteItemId:(uint64_t)itemId {
    if (cb_store_delete_by_id(&_store, itemId, cb_evict_file_trampoline, (__bridge void *)_monitor)) {
        if (_previewController.currentItemId == itemId) {
            [_previewController hideAndRelease];
        }
        _cachedDiskUsageBytes = [_monitor computeDiskUsageBytes];
        [self scheduleStoreSave];
        [self updateStatusTooltip];
        [self refreshPopoverIfOpen];
    }
}

- (void)popoverDidTogglePause {
    _paused = !_paused;
    _monitor.paused = _paused;
    [_displayView setPaused:_paused];
    [self savePreferences];
    [self updateStatusTooltip];
    [self refreshPopoverIfOpen];
}

- (void)popoverDidSetAutoPaste:(BOOL)enabled {
    _autoPasteEnabled = enabled;
    [self savePreferences];
    if (enabled && ![CBClipboardMonitor isAccessibilityTrusted]) {
        [CBClipboardMonitor requestAccessibilityPrompt];
    }
    [self refreshPopoverIfOpen];
    if (_previewController.isVisible) {
        const CBItem *it = cb_store_find_by_id(&_store, _previewController.currentItemId, NULL);
        if (it) [_previewController refreshIfShowingItem:it autoPaste:_autoPasteEnabled];
    }
}

- (void)popoverDidRequestAccessibilityPrompt {
    [CBClipboardMonitor requestAccessibilityPrompt];
    NSURL *url = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"];
    if (url) [[NSWorkspace sharedWorkspace] openURL:url];
    [self refreshPopoverIfOpen];
}

- (void)popoverDidSetPopupPosition:(CBPopupPosition)pos {
    _popupPosition = pos;
    [self savePreferences];
    [self refreshPopoverIfOpen];
}

- (void)popoverDidSetPreviewMode:(CBPreviewMode)mode {
    _previewMode = mode;
    [self savePreferences];
    if (mode == CBPreviewModeOff) {
        [_previewController hideAndRelease];
        _previewController = nil;
    }
    [self refreshPopoverIfOpen];
}

- (CBPreviewController *)ensurePreviewController {
    if (!_previewController) {
        _previewController = [[CBPreviewController alloc] initWithDataDirectory:_dataDir];
        __weak typeof(self) weakSelf = self;
        _previewController.onPointerExited = ^{
            __strong typeof(weakSelf) s = weakSelf;
            if (!s || !s->_previewController) return;
            if (s->_previewTriggeredByHover && s->_previewController.isVisible) {
                [s->_previewController scheduleDismissAfterDelayMs:kCBPreviewHoverGraceMs];
            }
        };
    }
    return _previewController;
}

- (NSRect)visibleFrameForPanel {
    NSScreen *s = _panel.screen ?: [NSScreen mainScreen];
    return s ? s.visibleFrame : NSMakeRect(0, 0, 1440, 875);
}

- (void)popoverDidHighlightItemId:(uint64_t)itemId
                    rowScreenRect:(NSRect)rowScreenRect
                        fromHover:(BOOL)fromHover {
    if (!_panel) return;
    if (itemId == 0) {
        [_previewController hideAndRelease];
        return;
    }
    const CBItem *it = cb_store_find_by_id(&_store, itemId, NULL);
    if (!it) {
        [_previewController hideAndRelease];
        return;
    }

    BOOL alreadyVisible = (_previewController && _previewController.isVisible);
    if (_previewMode == CBPreviewModeOff) return;
    if (_previewMode == CBPreviewModeManual && !alreadyVisible) return;

    [_previewController cancelPendingDismiss];
    if (!(_previewMode == CBPreviewModeManual && alreadyVisible && !_previewTriggeredByHover)) {
        _previewTriggeredByHover = fromHover;
    }

    if (alreadyVisible && _previewController.currentItemId == itemId) {
        [_previewController showImmediatelyForItem:it
                                         autoPaste:_autoPasteEnabled
                                      popoverFrame:_panel.frame
                                     rowScreenRect:rowScreenRect
                                     screenVisible:[self visibleFrameForPanel]];
        return;
    }

    // Maccy behavior: 1500 ms initial dwell, 120 ms coalesced switch once already open
    uint64_t delayMs = alreadyVisible ? (uint64_t)kCBSwitchPreviewDelayMs : (uint64_t)_previewDelayMs;
    [[self ensurePreviewController] schedulePreviewForItem:it
                                                 autoPaste:_autoPasteEnabled
                                              popoverFrame:_panel.frame
                                             rowScreenRect:rowScreenRect
                                             screenVisible:[self visibleFrameForPanel]
                                                   delayMs:delayMs];
}

- (void)popoverDidClearHover {
    if (!_previewController) return;
    [_previewController cancelPendingDwell];
    if (_previewTriggeredByHover && _previewController.isVisible) {
        if ([_previewController isPointerInside]) return;
        [_previewController scheduleDismissAfterDelayMs:kCBPreviewHoverGraceMs];
    }
}

- (void)popoverDidRequestTogglePreviewForItemId:(uint64_t)itemId
                                  rowScreenRect:(NSRect)rowScreenRect {
    if (!_panel || _previewMode == CBPreviewModeOff) return;
    if (_previewController && _previewController.isVisible &&
        (_previewController.currentItemId == itemId || [_previewController isPointerInside])) {
        [_previewController hideAndRelease];
        _previewTriggeredByHover = NO;
        return;
    }
    const CBItem *it = cb_store_find_by_id(&_store, itemId, NULL);
    if (!it) return;
    _previewTriggeredByHover = NO;
    [[self ensurePreviewController] showImmediatelyForItem:it
                                                 autoPaste:_autoPasteEnabled
                                              popoverFrame:_panel.frame
                                             rowScreenRect:rowScreenRect
                                             screenVisible:[self visibleFrameForPanel]];
}

- (void)popoverDidScrollPreviewByLines:(int)delta {
    [_previewController scrollTextByLines:delta];
}

- (void)popoverDidEnterSettingsMode:(BOOL)inSettings {
    if (inSettings) {
        [_previewController hideAndRelease];
        _previewTriggeredByHover = NO;
    }
}

- (void)popoverDidSetHistoryLimit:(size_t)limit {
    _historyLimit = cb_clamp_history_limit(limit);
    cb_store_set_max_items(&_store, _historyLimit, cb_evict_file_trampoline, (__bridge void *)_monitor);
    _cachedDiskUsageBytes = [_monitor computeDiskUsageBytes];
    [self savePreferences];
    [self scheduleStoreSave];
    [self updateStatusTooltip];
    [self refreshPopoverIfOpen];
}

- (void)popoverDidToggleCaptureImages {
    _captureImages = !_captureImages;
    _monitor.captureImages = _captureImages;
    [self savePreferences];
    [self refreshPopoverIfOpen];
}

- (void)popoverDidToggleCaptureFiles {
    _captureFiles = !_captureFiles;
    _monitor.captureFiles = _captureFiles;
    [self savePreferences];
    [self refreshPopoverIfOpen];
}

- (void)popoverDidToggleLaunchAtLogin {
    if (@available(macOS 13.0, *)) {
        SMAppService *svc = [SMAppService mainAppService];
        SMAppServiceStatus st = svc.status;
        if (st == SMAppServiceStatusEnabled) {
            [svc unregisterAndReturnError:nil];
        } else if (st == SMAppServiceStatusRequiresApproval) {
            [SMAppService openSystemSettingsLoginItems];
        } else {
            NSError *err = nil;
            if (![svc registerAndReturnError:&err] && svc.status == SMAppServiceStatusRequiresApproval) {
                [SMAppService openSystemSettingsLoginItems];
            }
        }
        [self refreshLaunchAtLoginCache];
        [self refreshPopoverIfOpen];
    }
}

- (void)popoverDidClearUnpinned {
    if (cb_store_clear_unpinned(&_store, cb_evict_file_trampoline, (__bridge void *)_monitor) > 0) {
        if (_previewController.isVisible &&
            !cb_store_find_by_id(&_store, _previewController.currentItemId, NULL)) {
            [_previewController hideAndRelease];
        }
        _cachedDiskUsageBytes = [_monitor computeDiskUsageBytes];
        [self flushStoreToDiskNow];
        _dirtyStore = YES;
        [self flushStoreToDiskNow];
        [self updateStatusTooltip];
        [self refreshPopoverIfOpen];
        malloc_zone_pressure_relief(NULL, 0);
    }
}

- (void)popoverDidClearAll {
    if (cb_store_clear_all(&_store, cb_evict_file_trampoline, (__bridge void *)_monitor) > 0) {
        [_previewController hideAndRelease];
        _cachedDiskUsageBytes = [_monitor computeDiskUsageBytes];
        _dirtyStore = YES;
        [self flushStoreToDiskNow];
        [self updateStatusTooltip];
        [self refreshPopoverIfOpen];
        malloc_zone_pressure_relief(NULL, 0);
    }
}

- (void)checkForUpdatesInteractive:(BOOL)interactive {
    if (_updateState == CBUpdateStateChecking) return;
    if (interactive) {
        _updateState = CBUpdateStateChecking;
        [self refreshPopoverIfOpen];
    }
    NSString *curVerStr = [NSString stringWithUTF8String:_versionText];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        char tag[16] = {0};
        bool ok = cb_fetch_latest_version_sync(tag);
        NSString *tagStr = ok ? [NSString stringWithUTF8String:tag] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) s = weakSelf;
            if (!s) return;
            if (ok && tagStr.length > 0) {
                if (cb_is_version_newer(tagStr.UTF8String, curVerStr.UTF8String)) {
                    s->_updateState = CBUpdateStateAvailable;
                    strlcpy(s->_latestVersion, tagStr.UTF8String, sizeof(s->_latestVersion));
                } else {
                    s->_updateState = interactive ? CBUpdateStateUpToDate : CBUpdateStateIdle;
                    s->_latestVersion[0] = '\0';
                }
            } else {
                s->_updateState = interactive ? CBUpdateStateOffline : CBUpdateStateIdle;
            }
            [s refreshPopoverIfOpen];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(200 * NSEC_PER_MSEC)),
                           dispatch_get_main_queue(), ^{
                malloc_zone_pressure_relief(NULL, 0);
            });
        });
    });
}

- (void)popoverDidRequestUpdateAction {
    if (_updateState == CBUpdateStateAvailable) {
        [self closePopover];
        NSURL *url = [NSURL URLWithString:[NSString stringWithUTF8String:kCBReleasesLatestURL]];
        if (url) [[NSWorkspace sharedWorkspace] openURL:url];
    } else {
        [self checkForUpdatesInteractive:YES];
    }
}

- (void)popoverDidRequestClose {
    NSRunningApplication *prev = _previousFrontmostApp;
    [self closePopover];
    if (prev && !prev.terminated) {
        #pragma clang diagnostic push
        #pragma clang diagnostic ignored "-Wdeprecated-declarations"
        [prev activateWithOptions:NSApplicationActivateIgnoringOtherApps];
        #pragma clang diagnostic pop
    }
}

- (void)popoverDidRequestQuit {
    [self closePopover];
    [_hotKey unregister];
    [_monitor stop];
    [self flushStoreToDiskNow];
    [NSApp terminate:nil];
}

// -----------------------------------------------------------------------------
// clipbar:// URL Automation
// -----------------------------------------------------------------------------

- (void)handleGetURLEvent:(NSAppleEventDescriptor *)event withReplyEvent:(NSAppleEventDescriptor *)reply {
    (void)reply;
    NSString *urlStr = [[event paramDescriptorForKeyword:keyDirectObject] stringValue];
    if (urlStr.length == 0) return;

    CBURLAction act = CBURLActionNone;
    int val = 0;
    if (!cb_parse_url_command(urlStr.UTF8String, &act, &val)) return;

    switch (act) {
        case CBURLActionOpen:
            if (!_panel) {
                [self capturePreviousFrontmostApp];
                [_monitor pollNow];
                [self openPopoverAnchoredToMenuBar:(_popupPosition == CBPopupPosMenuBar)];
            }
            break;
        case CBURLActionPause:
            if (!_paused) [self popoverDidTogglePause];
            break;
        case CBURLActionResume:
            if (_paused) [self popoverDidTogglePause];
            break;
        case CBURLActionTogglePause:
            [self popoverDidTogglePause];
            break;
        case CBURLActionClearUnpinned:
            [self popoverDidClearUnpinned];
            break;
        case CBURLActionClearAll:
            [self popoverDidClearAll];
            break;
        case CBURLActionCopyIndex:
            if (val >= 1 && (size_t)(val - 1) < _store.count) {
                const CBItem *it = &_store.items[val - 1];
                if ([_monitor restoreItem:it autoPaste:NO targetApp:nil]) {
                    cb_store_promote_by_id(&_store, it->id, (int64_t)time(NULL));
                    [self scheduleStoreSave];
                    [_displayView flashCaptured];
                }
            }
            break;
        case CBURLActionSetAutoPaste:
            [self popoverDidSetAutoPaste:(val != 0)];
            break;
        default:
            break;
    }
}

@end
