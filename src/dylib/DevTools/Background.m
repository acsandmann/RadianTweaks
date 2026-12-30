// Only for tests. Keeps the test copy behind the desktop, so it never takes the screen or the keyboard from
// whoever is using this Mac, while Radian thinks it's in front. Turned on by RT_BACKGROUND=1. With
// RT_BACKGROUND=inactive Radian knows that another app is in front, and with RT_BACKGROUND=covered also that nobody
// can see its windows, like when another app is fullscreen.
#import "DevTools/DevTools.h"
#import <Carbon/Carbon.h>
#import <objc/runtime.h>

static __weak NSWindow *sKey, *sBefore;  // the one a panel took the keyboard from
static BOOL sLeft;

static void Replace(Class class, SEL selector, id block) {
    Method method = class_getInstanceMethod(class, selector);
    if (method) class_replaceMethod(class, selector, imp_implementationWithBlock(block), method_getTypeEncoding(method));
}

static void Hide(NSWindow *window) {
    window.level = CGWindowLevelForKey(kCGDesktopWindowLevelKey) - 1;
    window.collectionBehavior = NSWindowCollectionBehaviorStationary | NSWindowCollectionBehaviorIgnoresCycle | NSWindowCollectionBehaviorCanJoinAllSpaces;
}

static BOOL CanBeKey(NSWindow *window) { return window.canBecomeKeyWindow && !window.parentWindow; }

static void SetKey(NSWindow *window) {
    NSWindow *old = sKey;
    if (old == window || !CanBeKey(window)) return;
    if (![old isKindOfClass:NSPanel.class]) sBefore = old;
    sKey = window;
    if (old) [old resignKeyWindow], [old resignMainWindow];
    [window becomeKeyWindow];
    [window becomeMainWindow];
}

void RTLeaveApp(BOOL leave) {
    sLeft = leave;
    [NSNotificationCenter.defaultCenter postNotificationName:leave ? NSApplicationDidResignActiveNotification : NSApplicationDidBecomeActiveNotification object:NSApp];
}

__attribute__((constructor)) static void Background(void) {
    if (!getenv("RT_BACKGROUND")) return;
    // Now, or macOS brings it to the front once when it opens.
    TransformProcessType(&(ProcessSerialNumber){ 0, kCurrentProcess }, kProcessTransformToUIElementApplication);
    // macOS slows down apps nobody can see.
    __attribute__((unused)) static id awake;
    awake = [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityUserInitiated | NSActivityLatencyCritical reason:@"Testing"];
    Class app = NSApplication.class, window = NSWindow.class;
    Replace(app, @selector(activateIgnoringOtherApps:), ^(id self, BOOL others) {});
    Replace(app, @selector(activate), ^(id self) {});
    void (*policy)(id, SEL, NSInteger) = (void *)class_getMethodImplementation(app, @selector(setActivationPolicy:));
    Replace(app, @selector(setActivationPolicy:), ^BOOL(NSApplication *self, NSInteger wanted) { policy(self, @selector(setActivationPolicy:), NSApplicationActivationPolicyAccessory); return YES; });

    void (*order)(id, SEL, NSInteger, NSInteger) = (void *)class_getMethodImplementation(window, @selector(orderWindow:relativeTo:));
    Replace(window, @selector(orderWindow:relativeTo:), ^(NSWindow *self, NSInteger place, NSInteger other) {
        if (place != NSWindowOut) Hide(self);
        order(self, @selector(orderWindow:relativeTo:), place, other);
        if (place != NSWindowOut || sKey != self) return;
        sKey = nil;
        // macOS gives it back, and not to a window that's only open for a moment.
        NSWindow *before = sBefore;
        if ([self isKindOfClass:NSPanel.class] && before.visible) SetKey(before);
    });
    if (!strcmp(getenv("RT_BACKGROUND"), "covered")) return;
    // Radian stops drawing in a window nobody can see.
    Replace(window, @selector(occlusionState), ^NSWindowOcclusionState(NSWindow *self) { return NSWindowOcclusionStateVisible; });
    if (!strcmp(getenv("RT_BACKGROUND"), "inactive")) return;

    Replace(app, @selector(isActive), ^BOOL(id self) { return !sLeft; });
    Replace(app, @selector(keyWindow), ^NSWindow *(id self) { return sKey; });
    Replace(app, @selector(mainWindow), ^NSWindow *(id self) { return sKey; });
    Replace(window, @selector(orderFrontRegardless), ^(NSWindow *self) { [self orderWindow:NSWindowAbove relativeTo:0]; });
    Replace(window, @selector(orderFront:), ^(NSWindow *self, id sender) { [self orderWindow:NSWindowAbove relativeTo:0]; });
    Replace(window, @selector(makeKeyAndOrderFront:), ^(NSWindow *self, id sender) { [self orderWindow:NSWindowAbove relativeTo:0]; SetKey(self); });
    Replace(window, @selector(makeKeyWindow), ^(NSWindow *self) { SetKey(self); });
    Replace(window, @selector(makeMainWindow), ^(NSWindow *self) {});
    Replace(window, @selector(isKeyWindow), ^BOOL(NSWindow *self) { return self == sKey; });
    Replace(window, @selector(isMainWindow), ^BOOL(NSWindow *self) { return self == sKey; });
}
