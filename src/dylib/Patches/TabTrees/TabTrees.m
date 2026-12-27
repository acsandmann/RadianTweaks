#import "StdPatch/TabList.h"
#import "StdPatch/Sidebar.h"
#import "Patches/CommandLine/Tabs.h"
#import "RadianTweaks-Swift.h"
#import <objc/runtime.h>

@interface NSObject (RTSession)
- (void)sessionOpenURL:(id)url disposition:(NSInteger)disposition;
- (id)sessionWillOpenPopupWithRequest:(id)request;
@end

static BOOL Available(void) {
    return RTTrees.isSupported && [RTClass(RTRadianSession) instancesRespondToSelector:@selector(sessionOpenURL:disposition:)]
        && [RTClass(RTRadianSession) instancesRespondToSelector:@selector(sessionWillOpenPopupWithRequest:)];
}

static void Install(RTPatch *patch) {
    [RTTrees restore];
    RTTrees.moveTab = ^BOOL(RTRadianTab *tab, NSInteger index) { return RTMoveTab(tab, index); };

    // Links that open in a new tab.
    __block void (*open)(id, SEL, id, NSInteger);
    open = (void *)RTHook(RTRadianSession, @selector(sessionOpenURL:disposition:), imp_implementationWithBlock(^(NSObject *session, id url, NSInteger disposition) {
        [RTTrees openFrom:session with:^{ open(session, @selector(sessionOpenURL:disposition:), url, disposition); }];
    }));
    __block id (*popup)(id, SEL, id);
    popup = (void *)RTHook(RTRadianSession, @selector(sessionWillOpenPopupWithRequest:), imp_implementationWithBlock(^id(NSObject *session, id request) {
        __block id opened;
        [RTTrees openFrom:session with:^{ opened = popup(session, @selector(sessionWillOpenPopupWithRequest:), request); }];
        return opened;
    }));

    // Radian follows the pointer in there until the tab is let go.
    __block void (*dragged)(id, SEL, NSEvent *);
    dragged = (void *)RTHook(RTRadianTabInput, @selector(mouseDragged:), imp_implementationWithBlock(^(NSView *input, NSEvent *event) {
        [RTTrees drag:input with:^{ dragged(input, @selector(mouseDragged:), event); }];
    }));

    // The arrow is left of its tab, and so is a part of the tab's highlight.
    __block NSView *(*hitTest)(id, SEL, NSPoint);
    hitTest = (void *)RTHook(RTRadianTabList, @selector(hitTest:), imp_implementationWithBlock(^NSView *(NSView *sidebar, NSPoint point) {
        NSView *hit = hitTest(sidebar, @selector(hitTest:), point);
        return patch->on && hit ? [RTTrees hitTest:point in:sidebar] ?: hit : hit;
    }));

    Method menu = class_getClassMethod(NSMenu.class, @selector(popUpContextMenu:withEvent:forView:));
    void (*show)(id, SEL, NSMenu *, NSEvent *, NSView *) = (void *)method_getImplementation(menu);
    method_setImplementation(menu, imp_implementationWithBlock(^(id type, NSMenu *menu, NSEvent *event, NSView *view) {
        if (patch->on && [view isKindOfClass:RTClass(RTRadianTabInput)]) [RTTrees addTo:menu for:view];
        show(type, @selector(popUpContextMenu:withEvent:forView:), menu, event, view);
    }));
}

static void Apply(RTPatch *patch) { [RTTrees turn:patch->on]; }
static NSString *Verify(RTPatch *patch) { return [RTTrees problem]; }
static void ApplyFirst(RTPatch *patch) { RTTrees.firstTakesOver = patch->on; }

RT_PATCH(TabTrees) {
    .key = @"tabTrees",
    .order = 17,
    .title = @"Tab Trees",
    .detail = @"Tabs opened from a tab go in a tree below it.",
    .section = @"Sidebar",
    .color = RTColorBlue,
    .glyph = @"<path d='M9 11H31M13 18V33H17.5M13 23.5H17.5'/><path opacity='0.6' d='M24 23.5H35M24 33H35'/>",
    .classes = RTClasses(RTRadianAddTabRow, RTRadianTabList, RTRadianTabListContent, RTRadianTabRow, RTRadianFolderRow, RTRadianTabArtwork, RTRadianSelectedTab, RTRadianSession, RTRadianWindowModel, RTRadianTabInput),
    .available = Available,
    .install = Install,
    .apply = Apply,
    .verify = Verify,
};

RT_PATCH(TabTreesFirst) {
    .key = @"tabTreesFirst",
    .order = 18,
    .title = @"First Tab Replaces a Closed Parent",
    .detail = @"The rest of the tree stays below it. Otherwise all of them move up a level.",
    .section = @"Sidebar",
    .partOf = @"tabTrees",
    .apply = ApplyFirst,
};
