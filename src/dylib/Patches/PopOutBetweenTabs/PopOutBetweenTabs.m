#import "StdPatch/StdPatch.h"
#import <objc/runtime.h>

@interface NSObject (RTVideoPopOut)
- (void)appLeft;
@end

static BOOL Available(void) { return class_getInstanceMethod(RTClass(RTRadianVideoPopOut), @selector(appLeft)); }

/// Radian pops the video out itself when you go to another app. Changing tabs is up to its browser engine, so that still does.
static void Install(RTPatch *patch) {
    __block void (*appLeft)(id, SEL);
    appLeft = (void *)RTHook(RTRadianVideoPopOut, @selector(appLeft), imp_implementationWithBlock(^(id popOut) {
        if (!patch->on) appLeft(popOut, @selector(appLeft));
    }));
}

RT_PATCH(PopOutBetweenTabs) {
    .key = @"popOutBetweenTabs",
    .order = 120,
    .title = @"Pop Out Videos Only Between Tabs",
    .section = @"Websites",
    .color = RTColorGreen,
    .glyph = @"<path opacity='0.6' d='M37 18V15C37 12.2 34.8 10 32 10H12C9.2 10 7 12.2 7 15V29C7 31.8 9.2 34 12 34H16'/>"
              "<rect x='21' y='23' width='17' height='12' rx='3.5' fill='white' stroke='none'/>",
    .classes = RTClasses(RTRadianVideoPopOut),
    .available = Available,
    .install = Install,
};
