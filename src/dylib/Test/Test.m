#import "Test/Test.h"
#import "RadianTweaks-Swift.h"
#import "SafeMode/SafeMode.h"
#import "StdPatch/Hide.h"

static NSArray<NSSet<NSNumber *> *> *Scenarios(void) {
    NSMutableArray *all = [NSMutableArray arrayWithObject:NSSet.set];
    for (NSInteger i = 0; i < RTPatchCount; i++) [all addObject:[NSSet setWithObject:@(i)]];
    for (NSInteger i = 0; i < RTPatchCount; i++) for (NSInteger j = i + 1; j < RTPatchCount; j++) [all addObject:[NSSet setWithObjects:@(i), @(j), nil]];
    NSMutableSet *every = [NSMutableSet set];
    for (NSInteger i = 0; i < RTPatchCount; i++) [every addObject:@(i)];
    [all addObjectsFromArray:@[ every, NSSet.set ]];
    return all;
}

static void Check(NSMutableArray<NSString *> *problems) {
    for (NSInteger i = 0; i < RTPatchCount; i++) {
        RTPatch *patch = RTPatches[i];
        if (patch->unavailable) continue;
        NSString *problem = patch->hides ? RTVerifyHide(patch) : nil;
        if (!problem && patch->verify) problem = patch->verify(patch);
        if (!problem) continue;
        NSMutableArray *on = [NSMutableArray array];
        for (NSInteger j = 0; j < RTPatchCount; j++) if (RTPatches[j]->on) [on addObject:RTPatches[j]->key];
        [problems addObject:[NSString stringWithFormat:@"%@: %@, with %@ on", patch->key, problem, on.count ? [on componentsJoinedByString:@" and "] : @"nothing"]];
    }
}

static void Finish(NSString *path, NSMutableArray *problems, NSUInteger scenarios) {
    NSMutableArray *unseen = [NSMutableArray array];
    for (NSInteger i = 0; i < RTPatchCount; i++) {
        if (RTPatches[i]->unavailable) [problems addObject:[NSString stringWithFormat:@"%@ needs something this Radian doesn't have", RTPatches[i]->key]];
        else if (RTPatches[i]->hides && !RTViews(RTPatches[i]->hides).count) [unseen addObject:RTPatches[i]->key];
    }
    if (!RTTrees.hasTrees) [problems addObject:@"the tabs aren't in a tree anymore, so this didn't test that"];
    if (!RTPage.isSupported) [problems addObject:@"the Tweaks page doesn't work with this Radian's settings"];
    if (RTSafeMode) [problems addObject:@"safe mode is on"];
    BOOL compact = NO;
    for (NSView *spaces in RTViews(RTRadianSpaces)) compact |= RTBool(RTObject(spaces, "state"), "_compact");
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    NSDictionary *report = @{ @"radian" : [NSString stringWithFormat:@"%@ (%@)", info[@"CFBundleShortVersionString"], info[@"CFBundleVersion"]],
                              @"compact" : @(compact), @"tweaks" : @(RTPatchCount), @"scenarios" : @(scenarios), @"problems" : problems, @"unseen" : unseen };
    [[NSJSONSerialization dataWithJSONObject:report options:0 error:nil] writeToFile:path atomically:YES];
}

/// Opens tabs and a second window, and closes the window, with every tweak on. Tweaks mustn't hold on to views that Radian is deleting.
static void CloseWindow(NSMutableArray *problems, void (^then)(void)) {
    NSArray<NSWindow *> *before = NSApp.windows;
    for (NSInteger i = 0; i < RTPatchCount; i++) RTSetPatch(RTPatches[i], YES);
    for (int i = 0; i < 2; i++) [NSApp.delegate application:NSApp openURLs:@[ [NSURL URLWithString:@"about:blank"] ]];
    for (NSMenuItem *top in NSApp.mainMenu.itemArray)
        for (NSMenuItem *item in top.submenu.itemArray)
            if ([item.keyEquivalent isEqual:@"n"] && item.keyEquivalentModifierMask == NSEventModifierFlagCommand) [NSApp sendAction:item.action to:item.target from:item];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        __weak NSView *list;
        @autoreleasepool {
            for (NSView *view in RTViews(RTRadianTabListContent)) if (![before containsObject:view.window]) list = view;
            // Radian puts a tab's highlight behind it again when the tab's size is set.
            for (NSView *tab in RTViews(RTRadianTabRow)) [tab setFrameSize:tab.frame.size];
            if (!list) [problems addObject:@"couldn't open a second window"];
            Check(problems);
            [list.window close];
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            if (list) [problems addObject:@"a closed window's tabs are still in memory"];
            then();
        });
    });
}

static void Next(NSArray<NSSet<NSNumber *> *> *scenarios, NSUInteger index, NSMutableArray *problems, NSString *path) {
    if (index == scenarios.count) return CloseWindow(problems, ^{ Finish(path, problems, scenarios.count); });
    for (NSInteger i = 0; i < RTPatchCount; i++) RTSetPatch(RTPatches[i], [scenarios[index] containsObject:@(i)]);
    for (NSWindow *window in NSApp.windows) window.contentView.needsLayout = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        Check(problems);
        Next(scenarios, index + 1, problems, path);
    });
}

void RTInstallTest(void) {
    const char *file = getenv("RADIANTWEAKS_TEST");
    if (!file) return;
    NSString *path = @(file);
    [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidFinishLaunchingNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        // Gives Radian time to open its window.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            // Enough tabs for a tree with another in it.
            for (int i = 0; i < 4; i++) [NSApp.delegate application:NSApp openURLs:@[ [NSURL URLWithString:@"about:blank"] ]];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                RTSetPatch(RTPatchNamed(@"tabTrees"), YES);  // or its own would replace them
                [RTTrees plant];
                Next(Scenarios(), 0, [NSMutableArray array], path);
            });
        });
    }];
}
