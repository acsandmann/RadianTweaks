#import "StdPatch/TabList.h"
#import "StdPatch/Hide.h"
#import <mach-o/getsect.h>
#import <mach-o/dyld.h>
#import <objc/runtime.h>

// Radian works out where everything in the tab list goes in code that can't be changed: saved tabs, a divider,
// the Add Tab button, then the other tabs. So the space of what isn't shown there, the button or tabs in a closed tree,
// is folded away instead. Radian keeps counting with it, and whenever it gives macOS a place in the list or asks for
// one, this takes the space out or puts it back. That way clicking, dragging and scrolling still agree with what's on
// screen.

static BOOL sHidden, sLowered;
static void (^sLook)(NSView *list);
static BOOL FoldsButton(void) { return sHidden || sLowered; }
static BOOL Folds(void) { return FoldsButton() || sLook; }

/// The button is as high as a tab looks, and they're this far apart. Its space goes from half of that above it.
static const CGFloat kBetween = 4;

typedef struct { CGFloat top, height; } RTSpace;

/// The spaces a list has folded away, where Radian has them.
@interface RTFold : NSObject {
@public
    RTSpace button;  // has no height if it isn't folded
    BOOL lowered;    // the button has been put below the tabs before
    CGFloat inset;   // of the button
    RTSpace *tabs;   // each a run of hidden ones, from the top
    NSInteger count, room;
}
@end
@implementation RTFold
- (void)dealloc { free(tabs); }
@end

/// Where Radian thinks a view in the list is, and how it's shown.
@interface RTPlace : NSObject {
@public
    NSRect rect;
    CGFloat inset;         // from the left
    __weak NSView *under;  // the tab whose tree it's hidden in
    CGFloat below;         // how far below the top of that
    BOOL isTab, tucked;    // hidden because of that
    BOOL drawn;            // it has been at...
    NSRect last;           // ...on screen
    CGFloat moved;         // how far up Radian has moved it since
    NSUInteger tucks;
    BOOL fades;            // on its way out of sight
}
@end
@implementation RTPlace
@end

static const void *kFold = &kFold, *kPlace = &kPlace;

/// Nil when there's nothing to fold.
static RTFold *FoldIn(NSView *list) { return Folds() && list ? objc_getAssociatedObject(list, kFold) : nil; }

static RTFold *MakeFold(NSView *list) {
    RTFold *fold = objc_getAssociatedObject(list, kFold);
    if (!fold) objc_setAssociatedObject(list, kFold, fold = [RTFold new], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return fold;
}

static BOOL IsBelowButton(RTFold *fold, CGFloat middle) { return middle >= fold->button.top + fold->button.height / 2; }

/// From where Radian puts something to where it is on screen. Tabs that are being dragged can be anywhere.
static CGFloat ToScreen(RTFold *fold, CGFloat middle) {
    if (!fold) return 0;
    CGFloat folded = IsBelowButton(fold, middle) ? fold->button.height : 0;
    for (NSInteger i = 0; i < fold->count && middle >= fold->tabs[i].top + fold->tabs[i].height / 2; i++) folded += fold->tabs[i].height;
    return -folded;
}

static CGFloat ToRadian(RTFold *fold, CGFloat y) {
    if (!fold) return 0;
    CGFloat folded = y >= fold->button.top ? fold->button.height : 0;
    for (NSInteger i = 0; i < fold->count && y + folded >= fold->tabs[i].top; i++) folded += fold->tabs[i].height;
    return folded;
}

/// macOS asks views the same questions as Radian does, and needs the real answer.
#define CALLED_BY_RADIAN RT_CALLED_BY_RADIAN

#pragma mark Tabs

static RTPlace *Known(NSView *view) { return view ? objc_getAssociatedObject(view, kPlace) : nil; }
static void Forget(NSView *view) {
    RTPlace *place = Known(view);
    if (place && place->isTab) {
        NSView *artwork = RTObject(view, "surface");
        if ([artwork isKindOfClass:NSView.class]) objc_setAssociatedObject(artwork, kPlace, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    objc_setAssociatedObject(view, kPlace, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

/// Where Radian thinks a view is.
static NSRect Place(NSView *view) {
    RTPlace *place = Known(view);
    return place ? place->rect : view.frame;
}

static RTPlace *SetPlace(NSView *view, NSRect rect) {
    RTPlace *place = Known(view);
    if (!place) {
        place = [RTPlace new];
        place->isTab = [view isKindOfClass:RTClass(RTRadianTabRow)];
        objc_setAssociatedObject(view, kPlace, place, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    place->rect = rect;
    return place;
}

static NSRect OnScreen(NSView *view, NSRect rect) {
    RTPlace *place = Known(view);
    NSView *under = place ? place->under : nil;
    if (under) rect.origin.y = NSMinY(OnScreen(under, Place(under))) + place->below;
    else rect.origin.y += ToScreen(FoldIn(view.superview), NSMidY(rect));
    if (place) {
        rect.origin.x += place->inset;
        rect.size.width -= place->inset;
    }
    return rect;
}

// A tab that moves also moves the views behind it, to where the tab is on screen. Its highlight (RTRadianTabArtwork)
// always goes exactly there, so it isn't hooked.
static BOOL sMoving;
static CGFloat sMoved, sInset;

static void Move(CGFloat moved, CGFloat inset, void (^move)(void)) {
    BOOL moving = sMoving;
    CGFloat before = sMoved, insetBefore = sInset;
    sMoving = YES;
    sMoved = moved;
    sInset = inset;
    move();
    sMoving = moving;
    sMoved = before;
    sInset = insetBefore;
}

static void WidenLayers(NSView *artwork, CGFloat width) {
    [CATransaction begin];
    CATransaction.disableActions = YES;
    for (CALayer *layer in artwork.layer.sublayers) {
        CGRect frame = layer.frame;
        if (frame.size.width <= 0 || frame.size.width == width || frame.origin.x) continue;
        frame.size.width = width;
        layer.frame = frame;
    }
    [CATransaction commit];
}

/// The highlight is as wide as the list, also when the tab isn't. It shares the tab's place.
static void Widen(NSView *tab) {
    RTPlace *place = Known(tab);
    if (!place || !place->isTab || !sLook) return;
    NSView *artwork = RTObject(tab, "surface");
    if (![artwork isKindOfClass:NSView.class] || artwork.superview != tab.superview) return;
    NSRect wide = tab.frame;
    wide.origin.x -= place->inset;
    wide.size.width += place->inset;
    if (Known(artwork) != place) objc_setAssociatedObject(artwork, kPlace, place, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (!NSEqualRects(artwork.frame, wide)) artwork.frame = wide;
    WidenLayers(artwork, wide.size.width);
}

/// Radian puts the highlight where the tab is in more ways than can be hooked, so it's kept in the list's full width itself.
static void HookArtwork(void) {
    __block void (*setOrigin)(id, SEL, NSPoint);
    setOrigin = (void *)RTHook(RTRadianTabArtwork, @selector(setFrameOrigin:), imp_implementationWithBlock(^(NSView *artwork, NSPoint origin) {
        RTPlace *place = sLook ? Known(artwork) : nil;
        if (place) origin.x = NSMinX(place->rect);
        setOrigin(artwork, @selector(setFrameOrigin:), origin);
    }));
    __block void (*setSize)(id, SEL, NSSize);
    setSize = (void *)RTHook(RTRadianTabArtwork, @selector(setFrameSize:), imp_implementationWithBlock(^(NSView *artwork, NSSize size) {
        RTPlace *place = sLook ? Known(artwork) : nil;
        if (place) size.width = NSWidth(place->rect);
        setSize(artwork, @selector(setFrameSize:), size);
        if (place) WidenLayers(artwork, NSWidth(place->rect));
    }));
    __block void (*setFrame)(id, SEL, NSRect);
    setFrame = (void *)RTHook(RTRadianTabArtwork, @selector(setFrame:), imp_implementationWithBlock(^(NSView *artwork, NSRect rect) {
        RTPlace *place = sLook ? Known(artwork) : nil;
        if (place) {
            rect.origin.x = NSMinX(place->rect);
            rect.size.width = NSWidth(place->rect);
        }
        setFrame(artwork, @selector(setFrame:), rect);
        if (place) WidenLayers(artwork, NSWidth(place->rect));
    }));
    __block void (*layout)(id, SEL);
    layout = (void *)RTHook(RTRadianTabArtwork, @selector(layout), imp_implementationWithBlock(^(NSView *artwork) {
        layout(artwork, @selector(layout));
        RTPlace *place = sLook ? Known(artwork) : nil;
        if (place) WidenLayers(artwork, NSWidth(place->rect));
    }));
}

static void ChangedSoon(NSView *list);

static void HookPlaces(const char *name) {
    __block NSRect (*frame)(id, SEL);
    frame = (void *)RTHook(name, @selector(frame), imp_implementationWithBlock(^NSRect(NSView *view) {
        RTPlace *place = Folds() && !sMoving && CALLED_BY_RADIAN ? Known(view) : nil;
        return place ? place->rect : frame(view, @selector(frame));
    }));
    __block void (*setFrame)(id, SEL, NSRect);
    setFrame = (void *)RTHook(name, @selector(setFrame:), imp_implementationWithBlock(^(NSView *view, NSRect rect) {
        if (Folds() && CALLED_BY_RADIAN) {
            CGFloat before = NSMinY(Place(view));
            NSRect asked = rect;
            if (sMoving) asked = NSMakeRect(NSMinX(rect) - sInset, NSMinY(rect) - sMoved, NSWidth(rect) + sInset, NSHeight(rect));
            RTPlace *place = SetPlace(view, asked);
            place->moved += before - NSMinY(asked);
            if (!sMoving) rect = OnScreen(view, asked);
        }
        RTPlace *place = Known(view);
        Move(NSMinY(rect) - NSMinY(Place(view)), place ? place->inset : 0, ^{ setFrame(view, @selector(setFrame:), rect); });
        Widen(view);
        if (FoldIn(view.superview)) ChangedSoon(view.superview);
    }));
    __block void (*setOrigin)(id, SEL, NSPoint);
    setOrigin = (void *)RTHook(name, @selector(setFrameOrigin:), imp_implementationWithBlock(^(NSView *view, NSPoint origin) {
        if (!sMoving && Folds() && CALLED_BY_RADIAN) {
            NSRect before = Place(view);
            RTPlace *place = SetPlace(view, (NSRect){ origin, before.size });
            place->moved += NSMinY(before) - origin.y;
            origin = OnScreen(view, place->rect).origin;
        }
        RTPlace *place = Known(view);
        Move(origin.y - NSMinY(Place(view)), place ? place->inset : 0, ^{ setOrigin(view, @selector(setFrameOrigin:), origin); });
        Widen(view);
        if (FoldIn(view.superview)) ChangedSoon(view.superview);
    }));
}

static void HookTabs(void) {
    HookArtwork();
    // The pointer is also on the tab when it's left of it, on the highlight.
    __block NSPoint (*from)(id, SEL, NSPoint, id);
    from = (void *)RTHook(RTRadianTabRow, @selector(convertPoint:fromView:), imp_implementationWithBlock(^NSPoint(NSView *tab, NSPoint point, NSView *view) {
        BOOL asked = sLook && CALLED_BY_RADIAN;
        point = from(tab, @selector(convertPoint:fromView:), point, view);
        RTPlace *place = asked ? Known(tab) : nil;
        if (place && point.x < 0 && point.x >= -place->inset) point.x = 0;
        return point;
    }));
    // Radian shows every tab again whenever the list changes, in a way that can't be hooked itself.
    __block void (*shown)(id, SEL);
    shown = (void *)RTHook(RTRadianTabRow, @selector(viewDidUnhide), imp_implementationWithBlock(^(NSView *tab) {
        shown(tab, @selector(viewDidUnhide));
        RTPlace *place = Known(tab);
        if (place && place->tucked && !place->fades && !tab.hidden) tab.hidden = YES;
    }));
    __block void (*setSize)(id, SEL, NSSize);
    setSize = (void *)RTHook(RTRadianTabRow, @selector(setFrameSize:), imp_implementationWithBlock(^(NSView *tab, NSSize size) {
        if (!sMoving && Folds() && CALLED_BY_RADIAN) {
            NSRect before = Place(tab);
            RTPlace *place = SetPlace(tab, (NSRect){ before.origin, size });
            size.width -= place->inset;
        }
        RTPlace *place = Known(tab);
        Move(NSMinY(tab.frame) - NSMinY(Place(tab)), place ? place->inset : 0, ^{ setSize(tab, @selector(setFrameSize:), size); });
        Widen(tab);
        if (FoldIn(tab.superview)) ChangedSoon(tab.superview);
    }));
    __block void (*layout)(id, SEL);
    layout = (void *)RTHook(RTRadianTabRow, @selector(layout), imp_implementationWithBlock(^(NSView *tab) {
        layout(tab, @selector(layout));
        Widen(tab);
    }));
}

#pragma mark List

static NSView *AddTabRow(NSView *list) {
    for (NSView *view in list.subviews) if ([view isKindOfClass:RTClass(RTRadianAddTabRow)]) return view;
    return nil;
}

NSArray<NSView *> *RTTabsIn(NSView *list) {
    NSMutableArray *tabs = [NSMutableArray array];
    Class class = RTClass(RTRadianTabRow);
    for (NSView *view in list.subviews) if ([view isKindOfClass:class]) [tabs addObject:view];
    return tabs;
}

static BOOL IsPlaced(NSView *view) {
    return [view isKindOfClass:RTClass(RTRadianTabRow)] || [view isKindOfClass:RTClass(RTRadianFolderRow)] || [view isKindOfClass:RTClass(RTRadianSelectedTab)];
}

static BOOL IsStill(NSView *list) { return !list.window.visible || NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion; }

/// The springs Radian moves its tabs with. The one for when a tab closes is softer.
static void SlideLayer(CALayer *layer, NSPoint from, BOOL closes) {
    CASpringAnimation *move = [CASpringAnimation animationWithKeyPath:@"position"];
    move.stiffness = closes ? 438.65 : 1093.58;
    move.damping = closes ? 41.89 : 66.14;
    move.duration = closes ? 0.5 : 0.3;
    move.additive = YES;
    move.fromValue = @(from);
    move.toValue = @(NSZeroPoint);
    [layer addAnimation:move forKey:nil];
}

static void Slide(NSView *view, CGFloat moved, BOOL closes) { SlideLayer(view.layer, NSMakePoint(0, moved), closes); }

/// Puts everything in the list where it belongs now. The button isn't part of that.
static void Arrange(NSView *list, BOOL animated) {
    NSArray<NSView *> *views = [list.subviews filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSView *view, id _) { return ![view isKindOfClass:RTClass(RTRadianAddTabRow)]; }]];
    NSMutableArray<NSNumber *> *before = [NSMutableArray array];  // moving a tab also moves what's behind it
    for (NSView *view in views) [before addObject:@(NSMinY(view.frame))];
    for (NSView *view in views) {
        if ([view isKindOfClass:RTClass(RTRadianTabArtwork)]) continue;
        NSRect place = Place(view);
        if (Folds()) SetPlace(view, place);
        else Forget(view);
        view.frame = Folds() ? OnScreen(view, place) : place;
        RTPlace *known = Known(view);
        if (known) known->last = view.frame;
    }
    [views enumerateObjectsUsingBlock:^(NSView *view, NSUInteger i, BOOL *stop) {
        CGFloat moved = before[i].doubleValue - NSMinY(view.frame);
        if (!animated || !moved) return;
        Slide(view, moved, NO);
    }];
}

static void SetButton(NSView *list, NSRect button) {
    RTFold *fold = MakeFold(list);
    fold->button = (RTSpace){ NSMinY(button) - kBetween / 2, FoldsButton() ? NSHeight(button) + kBetween : 0 };
}

/// Below the button, the list is as long as before.
static CGFloat Shorter(RTFold *fold) {
    if (!fold) return 0;
    CGFloat shorter = sLowered && !sHidden ? 0 : fold->button.height;
    for (NSInteger i = 0; i < fold->count; i++) shorter += fold->tabs[i].height;
    return shorter;
}

static void SetHeight(NSView *list) {
    NSRect place = Place(list);
    if (Folds()) SetPlace(list, place);
    else Forget(list);
    CGFloat visible = NSHeight(list.superview.bounds);
    [list setFrameSize:NSMakeSize(NSWidth(place), MAX(visible, NSHeight(place) - Shorter(FoldIn(list))))];
}

#pragma mark Hidden tabs

/// Radian started a spring for how far it thinks this moved. This adds one for the difference, and they add up.
static void Correct(CALayer *layer, CGFloat thought, NSPoint moved) {
    NSPoint rest = NSMakePoint(moved.x, moved.y - thought);
    if (fabs(rest.x) < 0.5 && fabs(rest.y) < 0.5) return;
    if (fabs(thought) < 0.5) return SlideLayer(layer, rest, NO);
    for (NSString *key in layer.animationKeys.reverseObjectEnumerator) {
        CABasicAnimation *move = (CABasicAnimation *)[layer animationForKey:key];
        if (![move isKindOfClass:CABasicAnimation.class] || !move.additive || ![move.keyPath isEqual:@"position"] || ![move.fromValue isKindOfClass:NSValue.class]) continue;
        if (fabs([move.fromValue pointValue].y - thought) > 0.5) continue;
        move = [move copy];
        move.fromValue = @(rest);
        move.toValue = @(NSZeroPoint);
        [layer addAnimation:move forKey:nil];
        return;
    }
}

static void Fade(NSView *tab, BOOL out) {
    CABasicAnimation *fade = [CABasicAnimation animationWithKeyPath:@"opacity"];
    CALayer *now = tab.layer.presentationLayer;
    fade.fromValue = @(out ? (now ? now.opacity : 1) : 0);
    fade.toValue = @(out ? 0 : 1);
    fade.duration = out ? 0.13 : 0.22;
    fade.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
    if (out) {
        fade.fillMode = kCAFillModeForwards;
        fade.removedOnCompletion = NO;
    }
    [tab.layer addAnimation:fade forKey:@"RTTuck"];
}

/// Hides a tab in a closed tree, or shows it again. It fades out first.
static void Tuck(NSView *tab, RTPlace *place, BOOL still) {
    BOOL tuck = place->under != nil;
    if (tuck && place->tucked && !place->fades && !tab.hidden) tab.hidden = YES;
    if (place->tucked == tuck) return;
    place->tucked = tuck;
    NSUInteger tucks = ++place->tucks;
    if (!tuck) {
        [tab.layer removeAnimationForKey:@"RTTuck"];
        place->fades = NO;
        tab.hidden = NO;
        if (!still) Fade(tab, NO);
    } else if (still || tab.hidden) {
        tab.hidden = YES;
    } else {
        place->fades = YES;
        Fade(tab, YES);
        __weak NSView *weak = tab;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 140 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            NSView *tab = weak;
            if (!tab || place->tucks != tucks) return;
            place->fades = NO;
            tab.hidden = YES;
            [tab.layer removeAnimationForKey:@"RTTuck"];
        });
    }
}

static void FindSpaces(RTFold *fold, NSArray<NSView *> *tabs) {
    fold->count = 0;
    for (NSView *tab in tabs) {
        RTPlace *place = Known(tab);
        if (!place->under) continue;
        CGFloat top = NSMinY(place->rect), bottom = NSMaxY(place->rect);
        RTSpace *last = fold->count ? &fold->tabs[fold->count - 1] : NULL;
        if (last && top <= last->top + last->height + 0.5) {
            last->height = MAX(last->height, bottom - last->top);
            continue;
        }
        if (fold->count == fold->room) fold->tabs = realloc(fold->tabs, (size_t)(fold->room = MAX(8, fold->room * 2)) * sizeof(RTSpace));
        fold->tabs[fold->count++] = (RTSpace){ top, bottom - top };
    }
}

static void Put(NSView *view, BOOL still) {
    RTPlace *place = Known(view);
    NSRect target = OnScreen(view, place->rect), last = place->last;
    BOOL narrower = NSWidth(target) != NSWidth(view.frame);
    if (!NSEqualRects(view.frame, target)) view.frame = target;
    if (narrower && place->isTab) [view layoutSubtreeIfNeeded];
    Widen(view);
    CGFloat thought = place->moved;
    place->moved = 0;
    place->last = target;
    if (place->drawn && !still) {
        NSPoint moved = NSMakePoint(NSMinX(last) - NSMinX(target), NSMinY(last) - NSMinY(target));
        Correct(view.layer, thought, moved);
        NSView *artwork = place->isTab ? RTObject(view, "surface") : nil;
        if ([artwork isKindOfClass:NSView.class]) Correct(artwork.layer, thought, NSMakePoint(0, moved.y));
    }
    place->drawn = YES;
    if (place->isTab) Tuck(view, place, still);
}

/// Everything in the list goes where it belongs, with the tabs hidden that have to be.
static void Settle(NSView *list) {
    RTFold *fold = FoldIn(list);
    if (!fold || !sLook) return;
    NSMutableArray<NSView *> *views = [NSMutableArray array], *others = [NSMutableArray array];
    for (NSView *view in list.subviews) {
        if (!IsPlaced(view)) continue;
        if (!Known(view)) SetPlace(view, view.frame);
        [Known(view)->isTab ? views : others addObject:view];
    }
    sLook(list);
    [views sortUsingComparator:^NSComparisonResult(NSView *a, NSView *b) {
        CGFloat above = NSMinY(Known(a)->rect), below = NSMinY(Known(b)->rect);
        return above < below ? NSOrderedAscending : above > below ? NSOrderedDescending : NSOrderedSame;
    }];
    FindSpaces(fold, views);
    SetHeight(list);
    BOOL still = IsStill(list);
    for (NSView *view in views) Put(view, still);
    for (NSView *view in others) {
        // The highlight of a hidden tab goes to the one it's hidden under, and behind it.
        RTPlace *place = Known(view);
        place->under = nil;
        BOOL selects = [view isKindOfClass:RTClass(RTRadianSelectedTab)];
        if (fold->count && selects) for (NSView *tab in views) {
            RTPlace *hidden = Known(tab);
            if (!hidden->under || !NSPointInRect(NSMakePoint(NSMidX(place->rect), NSMidY(place->rect)), hidden->rect)) continue;
            place->under = hidden->under;
            place->below = NSMinY(place->rect) - NSMinY(hidden->rect);
            break;
        }
        NSView *under = place->under;
        if (selects) for (NSView *tab in views) if (tab.layer.zPosition != (tab == under)) tab.layer.zPosition = tab == under;
        Put(view, still);
    }
}

void RTSetTabLook(NSView *tab, CGFloat inset, NSView *under) {
    RTPlace *place = Known(tab);
    if (!place) return;
    place->inset = inset;
    place->under = under;
    place->below = 0;
}

void RTSetAddTabInset(NSView *list, CGFloat inset) {
    RTFold *fold = FoldIn(list);
    if (fold) fold->inset = inset;
}

NSRect RTTabFrame(NSView *tab) {
    RTPlace *place = Known(tab);
    NSRect frame = tab.frame;
    return place ? NSMakeRect(NSMinX(frame) - place->inset, NSMinY(frame), NSWidth(frame) + place->inset, NSHeight(frame)) : frame;
}

BOOL RTTabIsLifted(NSView *tab) {
    RTPlace *place = Known(tab);
    return tab.hidden && !(place && place->tucked);
}

#pragma mark Button

/// Right below the last tab. A tab that's being dragged further down doesn't push it.
static CGFloat Bottom(NSView *list, NSView **last) {
    RTFold *fold = FoldIn(list);
    CGFloat end = fold->button.top, all = 0;
    for (NSView *view in list.subviews) {
        if (![view isKindOfClass:RTClass(RTRadianTabRow)]) continue;
        RTPlace *known = Known(view);
        NSRect place = Place(view);
        if (!IsBelowButton(fold, NSMidY(place)) || (known && known->under)) continue;  // a saved one, or a hidden one
        if (NSMaxY(view.frame) > end) {
            end = NSMaxY(view.frame);
            if (last) *last = view;
        }
        all += NSHeight(place);
    }
    return MIN(end, fold->button.top + all) + kBetween / 2;
}

static void PutButton(NSView *button, CGFloat y) {
    RTFold *fold = FoldIn(button.superview);
    NSRect place = Place(button);
    CGFloat inset = fold ? fold->inset : 0;
    button.frame = NSMakeRect(NSMinX(place) + inset, y, NSWidth(place) - inset, NSHeight(place));
}

/// Fades out where it was, and back in where it is now, instead of going past every tab.
static void Reappear(NSView *button, CGFloat moved) {
    NSArray *times = @[ @0, @0.375, @1 ];
    CAKeyframeAnimation *place = [CAKeyframeAnimation animationWithKeyPath:@"position"], *fade = [CAKeyframeAnimation animationWithKeyPath:@"opacity"], *scale = [CAKeyframeAnimation animationWithKeyPath:@"transform"];
    place.additive = YES;
    place.calculationMode = kCAAnimationDiscrete;
    place.values = @[ @(NSMakePoint(0, moved)), @(NSZeroPoint) ];
    fade.values = @[ @1, @0, @1 ];
    NSValue *full = [NSValue valueWithCATransform3D:CATransform3DIdentity];
    scale.values = @[ full, [NSValue valueWithCATransform3D:RTShrunk(button.layer)], full ];
    place.keyTimes = fade.keyTimes = scale.keyTimes = times;
    CAMediaTimingFunction *out = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
    fade.timingFunctions = scale.timingFunctions = @[ out, out ];
    CAAnimationGroup *all = [CAAnimationGroup animation];
    all.animations = NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion ? @[ place, fade ] : @[ place, fade, scale ];
    all.duration = 0.32;
    [button.layer addAnimation:all forKey:@"RTFade"];
}

/// Radian has several ways to move a tab. If the last one just moved this far, the button does the same.
static BOOL MoveAlong(NSView *button, NSView *tab, CGFloat moved) {
    for (NSString *key in tab.layer.animationKeys.reverseObjectEnumerator) {
        CABasicAnimation *move = (CABasicAnimation *)[tab.layer animationForKey:key];
        if (![move isKindOfClass:CABasicAnimation.class] || !move.additive || ![move.keyPath isEqual:@"position"] || ![move.fromValue isKindOfClass:NSValue.class]) continue;
        if (fabs([move.fromValue pointValue].y - moved) > 0.5) continue;
        [button.layer addAnimation:[move copy] forKey:nil];
        return YES;
    }
    return NO;
}

/// Follows the last tab.
static void Follow(NSView *list) {
    NSView *button = AddTabRow(list);
    RTFold *fold = FoldIn(list);
    if (!button || !fold || sHidden) return;
    NSView *last = nil;
    CGFloat before = NSMinY(button.frame), left = NSMinX(button.frame), y = sLowered ? Bottom(list, &last) : NSMinY(Place(button));
    if (fold->lowered == sLowered && before == y && left == NSMinX(Place(button)) + fold->inset) return;
    PutButton(button, y);
    if (fold->lowered == sLowered && !IsStill(list)) {
        if (left != NSMinX(button.frame)) SlideLayer(button.layer, NSMakePoint(left - NSMinX(button.frame), 0), NO);
        if (before != y && !MoveAlong(button, last, before - y)) Slide(button, before - y, y < before && !sLook);
    }
    fold->lowered = sLowered;
}

/// Once Radian is done moving tabs, but in time to be drawn together with them.
static void ChangedSoon(NSView *list) {
    static NSHashTable *lists;
    static CFRunLoopObserverRef observer;
    // Radian also takes the tabs out of a list while deleting it, and a weak reference to it then would crash.
    if ((!sLowered && !sLook) || !list.superview) return;
    if (!observer) {
        lists = [NSHashTable weakObjectsHashTable];
        // Core Animation draws at 2000000.
        observer = CFRunLoopObserverCreateWithHandler(NULL, kCFRunLoopBeforeWaiting | kCFRunLoopExit, true, 1999000, ^(CFRunLoopObserverRef _, CFRunLoopActivity activity) {
            // Hiding tabs can change the list again.
            for (int i = 0; i < 3 && lists.count; i++) {
                NSArray *changed = lists.allObjects;
                [lists removeAllObjects];
                for (NSView *list in changed) {
                    Settle(list);
                    Follow(list);
                }
            }
        });
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, kCFRunLoopCommonModes);
    }
    [lists addObject:list];
}

void RTTabsChanged(NSView *list) { ChangedSoon(list); }

void RTArrangeTabs(NSView *list) {
    Settle(list);
    Follow(list);
}

#pragma mark Hooks

static void HookList(void) {
    __block void (*setSize)(id, SEL, NSSize);
    setSize = (void *)RTHook(RTRadianTabListContent, @selector(setFrameSize:), imp_implementationWithBlock(^(NSView *list, NSSize size) {
        RTFold *fold = CALLED_BY_RADIAN ? FoldIn(list) : nil;
        if (fold) {
            SetPlace(list, (NSRect){ list.frame.origin, size });
            size.height = MAX(NSHeight(list.superview.bounds), size.height - Shorter(fold));
        }
        setSize(list, @selector(setFrameSize:), size);
    }));
    __block NSRect (*frame)(id, SEL);
    frame = (void *)RTHook(RTRadianTabListContent, @selector(frame), imp_implementationWithBlock(^NSRect(NSView *list) {
        RTPlace *place = Folds() && CALLED_BY_RADIAN ? Known(list) : nil;
        return place ? place->rect : frame(list, @selector(frame));
    }));
    // A tab can get its place before it's in the list, or come from the pinned ones.
    __block void (*added)(id, SEL, NSView *);
    added = (void *)RTHook(RTRadianTabListContent, @selector(didAddSubview:), imp_implementationWithBlock(^(NSView *list, NSView *view) {
        added(list, @selector(didAddSubview:), view);
        if (![view isKindOfClass:RTClass(RTRadianAddTabRow)] && FoldIn(list) && Known(view)) view.frame = OnScreen(view, Place(view));
        ChangedSoon(list);
    }));
    __block void (*removes)(id, SEL, NSView *);
    removes = (void *)RTHook(RTRadianTabListContent, @selector(willRemoveSubview:), imp_implementationWithBlock(^(NSView *list, NSView *view) {
        removes(list, @selector(willRemoveSubview:), view);
        ChangedSoon(list);
    }));
    // Radian places the button before the tabs. Once it's below them, or hidden, it stays where it is.
    __block void (*setButton)(id, SEL, NSRect);
    setButton = (void *)RTHook(RTRadianAddTabRow, @selector(setFrame:), imp_implementationWithBlock(^(NSView *button, NSRect rect) {
        NSView *list = button.superview;
        if (!Folds() || !CALLED_BY_RADIAN || ![list isKindOfClass:RTClass(RTRadianTabListContent)]) return setButton(button, @selector(setFrame:), rect);
        RTFold *fold = FoldIn(list);
        CGFloat top = fold ? fold->button.top : -1;
        SetPlace(button, rect);
        SetButton(list, rect);
        if (fold) {
            if (fold->lowered) rect.origin.y = NSMinY(button.frame);
            rect.origin.x += fold->inset;
            rect.size.width -= fold->inset;
        }
        setButton(button, @selector(setFrame:), rect);
        if (!fold) SetHeight(list);
        if (!fold || fold->button.top != top) Arrange(list, NO);
        ChangedSoon(list);
    }));
    // Radian checks whether it's on screen.
    __block NSRect (*buttonFrame)(id, SEL);
    buttonFrame = (void *)RTHook(RTRadianAddTabRow, @selector(frame), imp_implementationWithBlock(^NSRect(NSView *button) {
        RTFold *fold = Folds() && CALLED_BY_RADIAN ? FoldIn(button.superview) : nil;
        NSRect rect = buttonFrame(button, @selector(frame));
        if (!fold) return rect;
        rect = NSMakeRect(NSMinX(rect) - fold->inset, NSMinY(rect), NSWidth(rect) + fold->inset, NSHeight(rect));
        return fold->lowered ? NSOffsetRect(rect, 0, ToRadian(fold, NSMidY(rect))) : rect;
    }));
}

#pragma mark Scrolling and dragging

/// How far down the list is scrolled, on screen.
static CGFloat Scrolled(NSScrollView *scroll) { return NSMinY(scroll.contentView.bounds); }

/// The same for Radian. At the very top nothing is ever scrolled away, or it draws a line there.
static CGFloat RadianScrolled(RTFold *fold, CGFloat scrolled) { return scrolled > 0 ? scrolled + ToRadian(fold, scrolled) : scrolled; }

static NSScrollView *ScrollIn(NSView *sidebar) {
    for (NSView *view in sidebar.subviews) if ([view isKindOfClass:NSScrollView.class]) return (NSScrollView *)view;
    return nil;
}

NSView *RTListIn(NSView *sidebar) { return ScrollIn(sidebar).documentView; }

static NSPoint (^sSteer)(NSView *list, NSPoint point);
void RTSteerTabs(NSPoint (^steer)(NSView *, NSPoint)) { sSteer = [steer copy]; }

/// Radian finds the tab under the pointer from the pointer's place in the sidebar and how far it's scrolled.
/// If folded spaces are on screen, everything below them is further down for Radian.
static NSPoint InSidebar(NSView *sidebar, NSPoint point, BOOL toRadian) {
    NSScrollView *scroll = ScrollIn(sidebar);
    RTFold *fold = FoldIn(scroll.documentView);
    if (!fold || point.y < NSMinY(scroll.frame)) return point;
    CGFloat scrolled = Scrolled(scroll), forRadian = RadianScrolled(fold, scrolled), top = NSMinY(scroll.frame);
    if (toRadian) {
        CGFloat inList = point.y - top + scrolled;
        point.y = inList + ToRadian(fold, inList) - forRadian + top;
    } else {
        CGFloat inList = point.y - top + forRadian;
        point.y = inList + ToScreen(fold, inList) - scrolled + top;
    }
    return point;
}

static BOOL IsPressing(void) {
    NSEventType type = NSApp.currentEvent.type;
    return type == NSEventTypeLeftMouseDown || type == NSEventTypeLeftMouseDragged || type == NSEventTypeLeftMouseUp;
}

static void HookSidebar(void) {
    __block NSPoint (*from)(id, SEL, NSPoint, id);
    from = (void *)RTHook(RTRadianTabList, @selector(convertPoint:fromView:), imp_implementationWithBlock(^NSPoint(NSView *sidebar, NSPoint point, NSView *view) {
        // When the pointer only hovers, Radian compares it with the views themselves.
        BOOL folds = Folds() && CALLED_BY_RADIAN && IsPressing();
        point = from(sidebar, @selector(convertPoint:fromView:), point, view);
        if (!folds) return point;
        NSScrollView *scroll = ScrollIn(sidebar);
        if (sSteer && scroll) {
            NSPoint off = NSMakePoint(NSMinX(scroll.frame), Scrolled(scroll) - NSMinY(scroll.frame));
            NSPoint steered = sSteer(scroll.documentView, NSMakePoint(point.x - off.x, point.y + off.y));
            point = NSMakePoint(steered.x + off.x, steered.y - off.y);
        }
        return InSidebar(sidebar, point, YES);
    }));
    __block NSPoint (*to)(id, SEL, NSPoint, id);
    to = (void *)RTHook(RTRadianTabList, @selector(convertPoint:toView:), imp_implementationWithBlock(^NSPoint(NSView *sidebar, NSPoint point, NSView *view) {
        if (Folds() && CALLED_BY_RADIAN) point = InSidebar(sidebar, point, NO);
        return to(sidebar, @selector(convertPoint:toView:), point, view);
    }));
    __block NSRect (*rectTo)(id, SEL, NSRect, id);
    rectTo = (void *)RTHook(RTRadianTabList, @selector(convertRect:toView:), imp_implementationWithBlock(^NSRect(NSView *sidebar, NSRect rect, NSView *view) {
        if (Folds() && CALLED_BY_RADIAN) rect.origin.y += InSidebar(sidebar, NSMakePoint(0, NSMidY(rect)), NO).y - NSMidY(rect);
        return rectTo(sidebar, @selector(convertRect:toView:), rect, view);
    }));
}

/// Gives a class its own copy of a method first, so it isn't changed for every view.
static void Replace(Class class, SEL selector, IMP (^make)(IMP original)) {
    Method method = class_getInstanceMethod(class, selector);
    IMP replacement = make(method_getImplementation(method));
    if (!class_addMethod(class, selector, replacement, method_getTypeEncoding(method))) method_setImplementation(method, replacement);
}

/// Which part of the list Radian thinks is visible. It doesn't draw tabs outside that.
static void HookClip(NSView *clip) {
    static BOOL hooked;
    if (hooked || !clip) return;
    hooked = YES;
    Replace(clip.class, @selector(bounds), ^(IMP original) {
        NSRect (*bounds)(id, SEL) = (void *)original;
        return imp_implementationWithBlock(^NSRect(NSClipView *clip) {
            NSRect visible = bounds(clip, @selector(bounds));
            RTFold *fold = Folds() && CALLED_BY_RADIAN ? FoldIn(clip.subviews.firstObject) : nil;
            if (!fold) return visible;
            CGFloat end = NSMaxY(visible) + ToRadian(fold, NSMaxY(visible) - 0.001);
            visible.origin.y = RadianScrolled(fold, NSMinY(visible));
            visible.size.height = end - NSMinY(visible);
            return visible;
        });
    });
    // Where it scrolls to itself.
    Replace(clip.class, @selector(scrollToPoint:), ^(IMP original) {
        void (*scroll)(id, SEL, NSPoint) = (void *)original;
        return imp_implementationWithBlock(^(NSClipView *clip, NSPoint point) {
            RTFold *fold = Folds() && CALLED_BY_RADIAN ? FoldIn(clip.subviews.firstObject) : nil;
            if (fold && point.y > 0) point.y += ToScreen(fold, point.y);
            scroll(clip, @selector(scrollToPoint:), point);
        });
    });
}

#pragma mark Tweaks

static void Install(void) {
    static BOOL hooked;
    if (hooked) return;
    hooked = YES;
    for (const char *const *name = RTClasses(RTRadianTabRow, RTRadianFolderRow, RTRadianSelectedTab); *name; name++) HookPlaces(*name);
    HookList();
    HookSidebar();
}

static void Update(void) {
    if (Folds()) Install();
    BOOL animated = !NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion;
    for (NSView *list in RTViews(RTRadianTabListContent)) {
        HookClip(list.superview);
        NSView *button = AddTabRow(list);
        if (!button) continue;
        CGFloat before = NSMinY(button.frame);
        if (Folds()) {
            SetPlace(button, Place(button));
            SetButton(list, Place(button));
        }
        Arrange(list, animated && list.window.visible);
        SetHeight(list);
        if (!sHidden) {
            // Below the tabs, or back above them.
            PutButton(button, sLowered ? Bottom(list, NULL) : NSMinY(Place(button)));
            RTFold *fold = FoldIn(list);
            if (fold) fold->lowered = sLowered;
            // If it's fading in already, it was hidden before.
            if (list.window.visible && before != NSMinY(button.frame) && ![button.layer animationForKey:@"RTFade"]) Reappear(button, before - NSMinY(button.frame));
        }
        if (!Folds()) {
            Forget(button);
            objc_setAssociatedObject(list, kFold, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        list.superview.superview.superview.needsLayout = YES;
    }
}

void RTHideAddTab(BOOL on) { if (sHidden != on) sHidden = on, Update(); }
void RTLowerAddTab(BOOL on) { if (sLowered != on) sLowered = on, Update(); }

void RTLookAfterTabs(void (^look)(NSView *list)) {
    static BOOL hooked;
    if (!look && !sLook) return;
    void (^before)(NSView *) = sLook;
    if (look) {
        sLook = [look copy];
        Install();
        if (!hooked) HookTabs();
        hooked = YES;
        if (!before) Update();
        for (NSView *list in RTViews(RTRadianTabListContent)) RTArrangeTabs(list);
        return;
    }
    // Everything is shown first, while it can still move there.
    sLook = ^(NSView *list) { for (NSView *tab in RTTabsIn(list)) RTSetTabLook(tab, 0, nil); };
    for (NSView *list in RTViews(RTRadianTabListContent)) {
        RTSetAddTabInset(list, 0);
        RTArrangeTabs(list);
    }
    sLook = nil;
    Update();
}

NSString *RTVerifyAddTab(void) {
    for (NSView *list in RTViews(RTRadianTabListContent)) {
        NSView *button = AddTabRow(list);
        if (!button) continue;
        NSRect place = Place(button);
        CGFloat first = CGFLOAT_MAX;  // the tab closest to the button's own place
        for (NSView *view in list.subviews)
            if ([view isKindOfClass:RTClass(RTRadianTabRow)] && NSMidY(view.frame) > NSMinY(place)) first = MIN(first, NSMinY(view.frame));
        if (first != CGFLOAT_MAX && (first < NSMidY(place)) != FoldsButton()) return FoldsButton() ? @"the button's space is still there" : @"a tab is on top of the button";
        NSMutableSet *rows = [NSMutableSet set];
        for (NSView *view in list.subviews) if (![view isKindOfClass:RTClass(RTRadianTabArtwork)]) [rows addObject:@(NSMinY(view.frame))];
        for (NSView *view in list.subviews)
            if ([view isKindOfClass:RTClass(RTRadianTabArtwork)] && ![rows containsObject:@(NSMinY(view.frame))]) return @"a tab's highlight isn't behind it";
        if (!sHidden && NSMinY(button.frame) != (sLowered ? Bottom(list, NULL) : NSMinY(place))) return @"the button is in the wrong place";
    }
    return nil;
}
