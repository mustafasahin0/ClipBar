#import "CBHotKey.h"
#import <Carbon/Carbon.h>

static const OSType kCBHotKeySignature = 'CLPB';
static const UInt32 kCBHotKeyID        = 1;

static OSStatus cb_hotkey_handler(EventHandlerCallRef nextHandler,
                                  EventRef event,
                                  void *userData) {
    (void)nextHandler;
    if (!userData || !event) return noErr;

    EventHotKeyID hkID;
    OSStatus err = GetEventParameter(event,
                                     kEventParamDirectObject,
                                     typeEventHotKeyID,
                                     NULL,
                                     sizeof(hkID),
                                     NULL,
                                     &hkID);
    if (err == noErr && hkID.signature == kCBHotKeySignature && hkID.id == kCBHotKeyID) {
        CBHotKey *hk = (__bridge CBHotKey *)userData;
        if (hk.onTriggered) {
            hk.onTriggered();
        }
    }
    return noErr;
}

@implementation CBHotKey {
    EventHotKeyRef _hotKeyRef;
    EventHandlerRef _handlerRef;
}

- (BOOL)isRegistered {
    return (_hotKeyRef != NULL);
}

- (BOOL)registerShiftCommandC {
    [self unregister];

    EventTypeSpec spec;
    spec.eventClass = kEventClassKeyboard;
    spec.eventKind  = kEventHotKeyPressed;

    OSStatus err = InstallApplicationEventHandler(&cb_hotkey_handler,
                                                  1,
                                                  &spec,
                                                  (__bridge void *)self,
                                                  &_handlerRef);
    if (err != noErr) {
        _handlerRef = NULL;
        return NO;
    }

    EventHotKeyID hkID;
    hkID.signature = kCBHotKeySignature;
    hkID.id        = kCBHotKeyID;

    // kVK_ANSI_C (8) + Shift + Command
    err = RegisterEventHotKey((UInt32)kVK_ANSI_C,
                              (UInt32)(cmdKey | shiftKey),
                              hkID,
                              GetApplicationEventTarget(),
                              0,
                              &_hotKeyRef);
    if (err != noErr) {
        if (_handlerRef) {
            RemoveEventHandler(_handlerRef);
            _handlerRef = NULL;
        }
        _hotKeyRef = NULL;
        return NO;
    }
    return YES;
}

- (void)unregister {
    if (_hotKeyRef) {
        UnregisterEventHotKey(_hotKeyRef);
        _hotKeyRef = NULL;
    }
    if (_handlerRef) {
        RemoveEventHandler(_handlerRef);
        _handlerRef = NULL;
    }
}

- (void)dealloc {
    [self unregister];
}

@end
