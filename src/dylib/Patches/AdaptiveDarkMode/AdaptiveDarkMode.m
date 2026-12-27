#import "StdPatch/CEF.h"
#import "StdPatch/Web.h"
#import "RadianTweaks-Swift.h"
#import <dlfcn.h>
#import <mach-o/getsect.h>
#import <objc/runtime.h>

// Like Safari 27.3's Adaptive Dark Mode. Radian's browser engine can darken pages itself, as it draws them: it turns
// light colors dark, keeps their hue, and leaves photos alone. Nothing is added to the page, and its styles stay as they
// are. This says for which tabs it should.

static NSString *const kSites = @"adaptiveDarkModeSites";  // saved: the sites it was turned on or off for
static RTPatch *sPatch;
static NSMutableDictionary<NSString *, NSNumber *> *sPrivate;  // the same for private windows, until Radian quits
static NSMutableSet<NSNumber *> *sDark;                        // the tabs that are darkened
static NSMutableDictionary<NSNumber *, NSString *> *sOwn;      // tabs with a page that's left alone, and its site
static RTWebScript *sScript;

/// What the switch is for. Nil for Radian's own pages.
static NSString *Site(NSString *url) {
    NSURLComponents *parts = [NSURLComponents componentsWithString:url ?: @""];
    if (![@[ @"http", @"https" ] containsObject:parts.scheme.lowercaseString ?: @""] || !parts.host.length) return nil;
    NSString *host = parts.host.lowercaseString;
    return [host hasPrefix:@"www."] ? [host substringFromIndex:4] : host;
}

static BOOL IsOn(NSString *site) {
    if (!site) return NO;
    NSNumber *saved = sPrivate[site] ?: [RTDefaults() dictionaryForKey:kSites][site];
    return [saved isKindOfClass:NSNumber.class] ? saved.boolValue : RTPatchNamed(@"adaptiveDarkModeEverywhere")->on;
}

static BOOL MacIsDark(void) {
    return [[NSApp.effectiveAppearance bestMatchFromAppearancesWithNames:@[ NSAppearanceNameAqua, NSAppearanceNameDarkAqua ]] isEqual:NSAppearanceNameDarkAqua];
}

static BOOL IsPrivate(NSWindow *window) {
    for (RTBrowserWindow *browser in RTBrowserWindow.all) if (browser.window == window) return browser.isPrivate;
    return NO;
}

#pragma mark The toolbar

@interface NSObject (RTPageColors)
- (void)sessionDidChangePageColorsTopBand:(uint32_t)band theme:(uint32_t)theme;
@end

static void (*sColors)(id session, SEL selector, uint32_t band, uint32_t theme);
static NSMapTable<NSObject *, NSArray<NSNumber *> *> *sPageColors;  // what the pages say, by session

/// Radian gives the toolbar the colors a page asks for, which stay light. This does to them what the engine does to a
/// light background: it turns the lightness around, and makes dark grays the same one.
static uint32_t Darkened(uint32_t color) {
    int red = color >> 16 & 255, green = color >> 8 & 255, blue = color & 255;
    if ((red * 299 + green * 587 + blue * 114) / 1000 <= 205) return color;
    static CGColorSpaceRef lab, rgb;
    if (!lab) {
        lab = CGColorSpaceCreateLab((CGFloat[]){ 0.9642, 1, 0.8249 }, NULL, (CGFloat[]){ -128, 127, -128, 127 });
        rgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    }
    CGColorRef light = CGColorCreateSRGB(red / 255.0, green / 255.0, blue / 255.0, 1);
    CGColorRef inLab = CGColorCreateCopyByMatchingToColorSpace(lab, kCGRenderingIntentRelativeColorimetric, light, NULL);
    const CGFloat *parts = CGColorGetComponents(inLab);
    CGColorRef turned = CGColorCreate(lab, (CGFloat[]){ MIN(110 - parts[0], 100), parts[1], parts[2], 1 });
    CGColorRef dark = CGColorCreateCopyByMatchingToColorSpace(rgb, kCGRenderingIntentRelativeColorimetric, turned, NULL);
    uint32_t result = color >> 24;
    for (int i = 0; i < 3; i++) result = result << 8 | (uint32_t)lround(MAX(0, MIN(1, CGColorGetComponents(dark)[i])) * 255);
    for (CGColorRef *each = (CGColorRef[]){ light, inLab, turned, dark, NULL }; *each; each++) CGColorRelease(*each);
    int gray = result & 255;
    BOOL isGray = (result >> 8 & 255) == gray && (result >> 16 & 255) == gray;
    return isGray && gray > 18 && gray < 32 ? (result & 0xff000000) | 0x121212 : result;
}

static BOOL Shows(NSObject *session, int tab) {
    NSView *container = RTObject(session, "container");
    return [container isKindOfClass:NSView.class] && [RTBrowserView(tab) isDescendantOf:container];
}

static void GiveColors(NSObject *session, BOOL dark) {
    NSArray<NSNumber *> *colors = [sPageColors objectForKey:session];
    if (!colors) return;
    uint32_t band = colors[0].unsignedIntValue, theme = colors[1].unsignedIntValue;
    sColors(session, @selector(sessionDidChangePageColorsTopBand:theme:), dark ? Darkened(band) : band, dark ? Darkened(theme) : theme);
}

static void PageColors(NSObject *session, SEL selector, uint32_t band, uint32_t theme) {
    [sPageColors setObject:@[ @(band), @(theme) ] forKey:session];
    BOOL dark = NO;
    for (NSNumber *tab in sDark) dark = dark || Shows(session, tab.intValue);
    GiveColors(session, dark);
}

/// The toolbar's color lets through some of what's below it, and that's where the engine continues the page in its own
/// light color. This goes in between while the page is darkened.
@interface RTToolbarBack : CALayer
@property(nonatomic, weak) NSView *toolbar;
@property(nonatomic, weak) CALayer *tint;
@end

@implementation RTToolbarBack
- (void)look {
    BOOL dark = NO;
    for (NSNumber *tab in sDark) {
        NSView *page = RTBrowserView(tab.intValue);
        dark = dark || (page && !page.hiddenOrHasHiddenAncestor && [page isDescendantOf:self.toolbar.superview]);
    }
    CGColorRef color = dark && self.tint.backgroundColor ? CGColorCreateCopyWithAlpha(self.tint.backgroundColor, 1) : NULL;
    [CATransaction begin];
    CATransaction.disableActions = YES;
    self.frame = self.tint.frame;
    self.backgroundColor = color;
    [CATransaction commit];
    CGColorRelease(color);
}

// The color also changes with the tab, a moment before or after the page does.
- (void)observeValueForKeyPath:(NSString *)key ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    dispatch_async(dispatch_get_main_queue(), ^{ [self look]; });
}

/// Finds the toolbar's color by the blur it's on top of.
+ (void)goBelow:(NSView *)toolbar {
    static const void *kBack = &kBack;
    RTToolbarBack *back = objc_getAssociatedObject(toolbar, kBack);
    if (back.tint) return [back look];
    for (NSView *part in toolbar.subviews) {
        if (![part.subviews.firstObject isKindOfClass:RTClass(RTRadianToolbarBlur)]) continue;
        CALayer *over = part.subviews.lastObject.layer, *tint = over.sublayers.firstObject;
        if (part.subviews.count < 2 || !tint) return;
        back = [RTToolbarBack layer];
        back.toolbar = toolbar;
        back.tint = tint;
        [over insertSublayer:back below:tint];
        [tint addObserver:back forKeyPath:@"backgroundColor" options:0 context:NULL];
        objc_setAssociatedObject(toolbar, kBack, back, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(tint, kBack, back, OBJC_ASSOCIATION_RETAIN_NONATOMIC);  // it can't go first
        return [back look];
    }
}
@end

static void LookBelowToolbars(void) {
    for (NSView *toolbar in RTViews(RTRadianToolbar)) [RTToolbarBack goBelow:toolbar];
}

#pragma mark Pages

static void Update(int tab, NSString *url) {
    NSNumber *number = @(tab);
    NSString *site = Site(url);
    if (sOwn[number] && ![sOwn[number] isEqual:site]) sOwn[number] = nil;
    BOOL dark = sPatch->on && MacIsDark() && !sOwn[number] && IsOn(site);
    if (dark == [sDark containsObject:number]) return;
    if (dark) [sDark addObject:number];
    else [sDark removeObject:number];
    RTKeepSetting(tab, @"Emulation.setAutoDarkModeOverride", dark ? @{ @"enabled" : @YES } : nil);
    for (NSObject *session in sPageColors.keyEnumerator.allObjects) if (Shows(session, tab)) GiveColors(session, dark);
    LookBelowToolbars();
}

static void UpdateAll(void) {
    NSDictionary<NSNumber *, NSString *> *urls = RTPageURLs();
    for (NSNumber *tab in urls) Update(tab.intValue, urls[tab]);
}

/// Like in Safari, pages that are dark by themselves are left alone, and those that say they have it covered.
static void PageSaid(RTWebPage *page, NSString *text) {
    if (!text) return;
    NSNumber *number = @(page.tabNumber);
    sOwn[number] = [text isEqual:@"own"] ? Site(page.topURL) : nil;
    Update(page.tabNumber, page.topURL);
}

/// After other sites are on.
static void Refresh(void) {
    sScript.on = NO;  // so it also starts in the pages that are already open
    sScript.on = sPatch->on;
    UpdateAll();
}

static void TurnSite(NSString *site, BOOL on, BOOL isPrivate) {
    if (isPrivate) sPrivate[site] = @(on);
    else {
        [sPrivate removeObjectForKey:site];
        NSMutableDictionary *sites = [[RTDefaults() dictionaryForKey:kSites] ?: @{} mutableCopy];
        sites[site] = @(on);
        [RTDefaults() setObject:sites forKey:kSites];
    }
    Refresh();
}

#pragma mark The switch in the page menu

static Class SwitchRow(void) { return RTClass(RTRadianSwitchRow); }

/// The menu's last switch, which the row goes below. Nil if there aren't any.
static NSView *LastSwitch(NSView *menu) {
    NSView *last = nil;
    for (NSView *row in menu.subviews) {
        if (row.hidden || ![row isKindOfClass:RTClass(RTRadianPageMenuRow)] || NSMinY(row.frame) < NSMinY(last.frame)) continue;
        for (NSView *part in row.subviews) if (!part.hidden && [part isKindOfClass:SwitchRow()]) last = row;
    }
    return last;
}

/// Looks like the menu's own rows, with Radian's own switch.
@interface RTDarkModeRow : NSView
@property(nonatomic) NSString *site;
@property(nonatomic, readonly) NSView *control;
@end

@implementation RTDarkModeRow {
    CALayer *_highlight, *_icon;
    CATextLayer *_title;
    BOOL _pointedAt;
}

- (instancetype)init {
    self = [super initWithFrame:NSZeroRect];
    self.wantsLayer = YES;
    self.toolTip = @"Darkens this website while your Mac is in dark mode";
    _highlight = [CALayer layer];
    _icon = [CALayer layer];
    CALayer *shape = _icon.mask = [CALayer layer];
    shape.frame = CGRectMake(0, 0, 24, 24);
    NSImage *moon = [[NSImage alloc] initWithData:[@"<svg xmlns='http://www.w3.org/2000/svg' width='24' height='24' viewBox='0 0 48 48'><path fill='none' stroke='white' stroke-width='3' stroke-linejoin='round' d='M38.5 27.5A15.5 15.5 0 1 1 20.5 9.5A12.5 12.5 0 0 0 38.5 27.5Z'/></svg>" dataUsingEncoding:NSUTF8StringEncoding]];
    shape.contents = [moon layerContentsForContentsScale:2];
    _title = [[RTClass(RTRadianText) ?: CATextLayer.class alloc] init];
    for (CALayer *layer in @[ _highlight, _icon, _title ]) [self.layer addSublayer:layer];
    _control = [[SwitchRow() alloc] init];
    [self addSubview:_control];
    self.knob.accessibilityLabel = @"Adaptive Dark Mode";
    [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect options:NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways | NSTrackingInVisibleRect owner:self userInfo:nil]];
    return self;
}

- (BOOL)isFlipped { return YES; }
- (BOOL)mouseDownCanMoveWindow { return NO; }

- (NSSwitch *)knob {
    for (NSView *view in _control.subviews) if ([view isKindOfClass:NSSwitch.class]) return (NSSwitch *)view;
    return nil;
}

- (void)setSite:(NSString *)site {
    _site = site;
    self.knob.enabled = site != nil;
    self.knob.state = IsOn(site) ? NSControlStateValueOn : NSControlStateValueOff;
}

- (void)changed {
    if (_site) TurnSite(_site, self.knob.state == NSControlStateValueOn, IsPrivate(self.window.parentWindow));
}

/// Radian has other colors for a light and a dark window, and may change them, so they're taken from one of its rows.
- (void)matchRow:(NSView *)row {
    NSArray<CALayer *> *theirs = row.layer.sublayers;
    if (theirs.count < 3) return;
    [CATransaction begin];
    CATransaction.disableActions = YES;
    NSArray *mine = @[ _highlight, _icon, _title ];
    for (NSUInteger i = 0; i < 3; i++) {
        CALayer *from = theirs[i], *to = mine[i];
        to.compositingFilter = from.compositingFilter;
        to.contentsScale = from.contentsScale;
        to.frame = from.frame;
        to.cornerRadius = from.cornerRadius;
        to.cornerCurve = from.cornerCurve;
    }
    CATextLayer *title = (CATextLayer *)theirs[2];
    if ([title isKindOfClass:CATextLayer.class]) {
        NSFont *font = [NSFont systemFontOfSize:title.fontSize weight:NSFontWeightMedium];
        _title.string = @"Adaptive Dark Mode";
        _title.font = (__bridge CFTypeRef)font;
        _title.fontSize = title.fontSize;
        _title.foregroundColor = _icon.backgroundColor = title.foregroundColor;
        CGRect frame = title.frame;
        frame.size.width = ceil([_title.string sizeWithAttributes:@{ NSFontAttributeName : font }].width);
        _title.frame = frame;
    }
    [self showHighlight];
    [CATransaction commit];
}

- (void)showHighlight {
    [CATransaction begin];
    CATransaction.disableActions = YES;
    BOOL dark = [[self.effectiveAppearance bestMatchFromAppearancesWithNames:@[ NSAppearanceNameAqua, NSAppearanceNameDarkAqua ]] isEqual:NSAppearanceNameDarkAqua];
    CGColorRef color = CGColorCreateGenericGray(dark ? 1 : 0, !_pointedAt ? 0 : dark ? 0.05 : 0.07);
    _highlight.backgroundColor = color;
    CGColorRelease(color);
    [CATransaction commit];
}

- (void)mouseEntered:(NSEvent *)event { _pointedAt = YES; [self showHighlight]; }
- (void)mouseExited:(NSEvent *)event { _pointedAt = NO; [self showHighlight]; }

/// The menu goes light and dark with the page below it, so also with this switch.
- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    [self matchRow:LastSwitch(self.superview)];
}

- (void)layout {
    [super layout];
    _control.frame = self.bounds;
}

@end

static const CGFloat kRowHeight = 35;  // with the space between two

static RTDarkModeRow *RowIn(NSView *menu) {
    for (NSView *view in menu.subviews) if ([view isKindOfClass:RTDarkModeRow.class]) return (RTDarkModeRow *)view;
    return nil;
}

/// The page a menu is for. In Split View that's the one it's over.
static NSString *SiteOf(NSView *menu) {
    NSWindow *window = menu.window.parentWindow ?: NSApp.mainWindow;
    NSDictionary<NSNumber *, NSString *> *urls = RTPageURLs();
    CGFloat middle = NSMidX([window convertRectFromScreen:menu.window.frame]), nearest = CGFLOAT_MAX;
    NSString *site = nil;
    for (NSNumber *tab in urls) {
        NSView *page = RTBrowserView(tab.intValue);
        if (!page || page.window != window || page.hiddenOrHasHiddenAncestor) continue;
        NSRect frame = [page convertRect:page.bounds toView:nil];
        CGFloat away = MAX(0, MAX(NSMinX(frame) - middle, middle - NSMaxX(frame)));
        if (away >= nearest) continue;
        nearest = away;
        site = Site(urls[tab]);
    }
    return site;
}

static BOOL HasRow(NSView *menu) { return menu && sPatch->on && LastSwitch(menu); }

static NSView *MenuIn(NSView *view) {
    if ([view isKindOfClass:RTClass(RTRadianPageMenu)]) return view;
    for (NSView *sub in view.subviews) {
        NSView *menu = MenuIn(sub);
        if (menu) return menu;
    }
    return nil;
}

/// Makes the menu taller. Radian works its height out from its own rows, and the popover asks the view around it all for
/// that. Swift makes the classes of both views around the menu for this menu alone, once it opens.
static void MakeRoom(NSView *menu) {
    static Class frame, popover;
    NSView *around = menu.superview, *outer = around;
    while (outer && ![NSStringFromClass(outer.class) containsString:@RTRadianPopoverContent]) outer = outer.superview;
    if (!outer || outer == around) return;
    if (popover != outer.class) {
        popover = outer.class;
        SEL fitting = @selector(fittingSize);
        NSSize (*fits)(id, SEL) = (void *)class_getMethodImplementation(popover, fitting);
        class_replaceMethod(popover, fitting, imp_implementationWithBlock(^NSSize(NSView *view) {
            NSSize size = fits(view, fitting);
            if (HasRow(MenuIn(view))) size.height += kRowHeight;
            return size;
        }), "{CGSize=dd}@:");
        outer.needsLayout = YES;
    }
    if (frame == around.class) return;
    frame = around.class;
    SEL resize = @selector(setFrameSize:), move = @selector(setFrameOrigin:);
    void (*resized)(id, SEL, NSSize) = (void *)class_getMethodImplementation(frame, resize);
    class_replaceMethod(frame, resize, imp_implementationWithBlock(^(NSView *view, NSSize size) {
        if (HasRow(MenuIn(view))) size.height += kRowHeight;
        resized(view, resize, size);
    }), "v@:{CGSize=dd}");
    // SwiftUI puts what it thinks is a smaller menu in the middle.
    void (*moved)(id, SEL, NSPoint) = (void *)class_getMethodImplementation(frame, move);
    class_replaceMethod(frame, move, imp_implementationWithBlock(^(NSView *view, NSPoint origin) {
        if (HasRow(MenuIn(view))) origin.y -= kRowHeight / 2;
        moved(view, move, origin);
    }), "v@:{CGPoint=dd}");
    [around setFrame:around.frame];
}

static void LayOut(NSView *menu) {
    RTDarkModeRow *row = RowIn(menu);
    NSView *above = sPatch->on ? LastSwitch(menu) : nil;
    if (!above) return [row removeFromSuperview];
    if (!row) [menu addSubview:row = [RTDarkModeRow new]];
    MakeRoom(menu);
    [CATransaction begin];
    CATransaction.disableActions = YES;
    CGFloat edge = NSMaxY(above.frame);
    for (NSView *view in menu.subviews)
        if (view != row && NSMinY(view.frame) >= edge) [view setFrameOrigin:NSMakePoint(NSMinX(view.frame), NSMinY(view.frame) + kRowHeight)];
    for (CALayer *line in menu.layer.sublayers)
        if (![line.delegate isKindOfClass:NSView.class] && CGRectGetMinY(line.frame) >= edge) line.position = CGPointMake(line.position.x, line.position.y + kRowHeight);
    [CATransaction commit];
    row.frame = NSOffsetRect(above.frame, 0, kRowHeight);
    [row matchRow:above];
    row.site = SiteOf(menu);
}

@interface RTAppearance : NSObject
@end

@implementation RTAppearance
- (void)observeValueForKeyPath:(NSString *)key ofObject:(id)object change:(NSDictionary *)change context:(void *)context { UpdateAll(); }
@end

static void Install(RTPatch *patch) {
    sPatch = patch;
    sPrivate = [NSMutableDictionary dictionary];
    sDark = [NSMutableSet set];
    sOwn = [NSMutableDictionary dictionary];

    __block void (*layout)(id, SEL);
    layout = (void *)RTHook(RTRadianPageMenu, @selector(layout), imp_implementationWithBlock(^(NSView *menu) {
        layout(menu, @selector(layout));
        LayOut(menu);
    }));
    sPageColors = [NSMapTable weakToStrongObjectsMapTable];
    sColors = (void *)RTHook(RTRadianSession, @selector(sessionDidChangePageColorsTopBand:theme:), (IMP)PageColors);

    __block void (*layToolbar)(id, SEL);
    layToolbar = (void *)RTHook(RTRadianToolbar, @selector(layout), imp_implementationWithBlock(^(NSView *toolbar) {
        layToolbar(toolbar, @selector(layout));
        [RTToolbarBack goBelow:toolbar];
    }));

    __block void (*changed)(id, SEL);
    changed = (void *)RTHook(RTRadianSwitchRow, @selector(valueChanged), imp_implementationWithBlock(^(NSView *control) {
        if ([control.superview isKindOfClass:RTDarkModeRow.class]) [(RTDarkModeRow *)control.superview changed];
        else changed(control, @selector(valueChanged));
    }));

    RTWatchPages(^(int tab, NSString *url) { Update(tab, url); });
    Dl_info here;
    unsigned long length = 0;
    dladdr(&sPatch, &here);
    const uint8_t *bytes = getsectiondata(here.dli_fbase, "__TEXT", "__darkmode_js", &length);
    NSString *source = [[NSString alloc] initWithBytes:bytes length:length encoding:NSUTF8StringEncoding];
    sScript = RTInstallIsolatedScript(@"RadianTweaksDarkMode", source, ^BOOL(NSString *url, NSString *topURL, BOOL isTopFrame) {
        return isTopFrame && IsOn(Site(url));
    }, ^(RTWebPage *page, NSString *text) { PageSaid(page, text); }, ^{
        patch->unavailable = YES;
        RTSetPatch(patch, NO);
        RTPostStateChanged();
    });
    static RTAppearance *appearance;
    [NSApp addObserver:appearance = [RTAppearance new] forKeyPath:@"effectiveAppearance" options:0 context:NULL];
}

static void Apply(RTPatch *patch) {
    sScript.on = patch->on;
    UpdateAll();
    for (NSView *menu in RTViews(RTRadianPageMenu)) menu.needsLayout = YES;
}

static void ApplyEverywhere(RTPatch *patch) {
    if (sPatch) Refresh();
}

static BOOL Available(void) {
    return RTHasWebPages() && [RTClass(RTRadianSession) instancesRespondToSelector:@selector(sessionDidChangePageColorsTopBand:theme:)]
        && [SwitchRow() instancesRespondToSelector:@selector(valueChanged)];
}

static NSString *Verify(RTPatch *patch) {
    for (NSView *menu in RTViews(RTRadianPageMenu))
        if ((RowIn(menu) != nil) != (patch->on && LastSwitch(menu))) return @"the switch in the page menu is wrong";
    return nil;
}

RT_PATCH(AdaptiveDarkMode) {
    .key = @"adaptiveDarkMode",
    .order = 121,
    .title = @"Adaptive Dark Mode",
    .detail = @"Darkens light websites while your Mac is in dark mode. Turn it on for each in the menu by the address.",
    .section = @"Websites",
    .color = RTColorGreen,
    .glyph = @"<path d='M35.5 25.5A14.5 14.5 0 1 1 18.5 8.5A11.5 11.5 0 0 0 35.5 25.5Z'/>",
    .classes = RTClasses(RTRadianSession, RTRadianPageMenu, RTRadianPageMenuRow, RTRadianSwitchRow, RTRadianToolbar, RTRadianToolbarBlur),
    .available = Available,
    .install = Install,
    .apply = Apply,
    .verify = Verify,
};

RT_PATCH(AdaptiveDarkModeEverywhere) {
    .key = @"adaptiveDarkModeEverywhere",
    .order = 122,
    .title = @"Darken Every Website",
    .detail = @"Except those you turn it off for.",
    .section = @"Websites",
    .partOf = @"adaptiveDarkMode",
    .apply = ApplyEverywhere,
};
