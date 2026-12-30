#import "StdPatch/Web.h"
#import "StdPatch/CEF.h"
#import <dlfcn.h>

// Radian's pages are drawn by CEF. Radian calls sessionDidCreate for each new tab, before it loads a page. Right
// then, this attaches its scripts through CEF's DevTools messages.
//
// Runtime.enable is left out on purpose, and Radian doesn't send it either: sites can tell, and some captchas
// then turn people away. Without it Runtime.addBinding is lost when a tab goes to another site. So each page is
// asked for its next message, and answers when it has one.

@class RTTab, RTWebScript;

@interface RTWebPage () {
@public
    int tab;
    __weak RTWebScript *script;
    NSString *frameId;
    NSString *url;
    BOOL isTopFrame;
    NSInteger contextId;  // 0 for main world; > 0 for an isolated world
}
- (void)run:(NSString *)expression then:(void (^_Nullable)(id value))done;
@end

@interface RTWebScript () {
@public
    BOOL isolated;
    NSString *worldName;
    NSString *source;
    NSString *ask;
    NSString *channel;  // where isolated scripts are reached, in their own world
    BOOL (^frameFilter)(NSString *url, NSString *topURL, BOOL isTopFrame);
    void (^received)(RTWebPage *, NSString *);
    void (^failed)(void);
    BOOL on;
}
@end

/// Per-tab state for one registered script.
@interface RTScriptSlot : NSObject {
@public
    NSString *identifier;  // DevTools script identifier (main-world scripts only)
    NSMutableDictionary<NSString *, RTWebPage *> *pages;  // frameId -> page (top frame uses @"" for main world)
    NSMutableDictionary<NSString *, NSNumber *> *asked;   // frameId -> pending Runtime.evaluate message id
}
@end
@implementation RTScriptSlot
- (instancetype)init {
    if ((self = [super init])) {
        pages = [NSMutableDictionary dictionary];
        asked = [NSMutableDictionary dictionary];
    }
    return self;
}
@end

@interface RTTab : NSObject {
@public
    int number;
    RTCounted *registration;
    NSString *topFrameId;
    NSString *topURL;
    NSMutableDictionary<NSString *, NSString *> *frameURLs;  // frameId -> browser-verified URL
    NSMapTable<RTWebScript *, RTScriptSlot *> *slots;
    NSMutableDictionary<NSString *, NSDictionary *> *settings;  // by method
    NSMutableSet<NSString *> *sessions;  // of the frames they were sent to
}
@end
@implementation RTTab
- (instancetype)init {
    if ((self = [super init])) {
        frameURLs = [NSMutableDictionary dictionary];
        slots = [NSMapTable strongToStrongObjectsMapTable];
        settings = [NSMutableDictionary dictionary];
        sessions = [NSMutableSet set];
    }
    return self;
}
@end

static NSMutableDictionary<NSNumber *, RTTab *> *sTabs;
static NSMutableDictionary<NSNumber *, void (^)(NSDictionary *)> *sWaiting;
static NSMutableArray<RTWebScript *> *sScripts;
static NSMutableArray<void (^)(int, NSString *)> *sWatchers;
static IMP sDidCreate;
static BOOL sBroken;

/// done gets nil if it didn't work. If the tab closes first, it isn't called. A session is a frame that has its own process.
static int SendTo(int tab, NSString *session, NSString *method, NSDictionary *parameters, void (^done)(NSDictionary *result)) {
    static int last = 1 << 30;  // far from the numbers Radian and CEF use
    int number = ++last;
    if (done) sWaiting[@(number)] = done;
    NSMutableDictionary *message = [@{ @"id" : @(number), @"method" : method, @"params" : parameters } mutableCopy];
    message[@"sessionId"] = session;
    if (RTBrowserSend(tab, [NSJSONSerialization dataWithJSONObject:message options:0 error:nil])) return number;
    [sWaiting removeObjectForKey:@(number)];
    return 0;
}

static int Send(int tab, NSString *method, NSDictionary *parameters, void (^done)(NSDictionary *result)) { return SendTo(tab, nil, method, parameters, done); }

/// Frames from other sites have their own process, and are only told things once they're attached to. That isn't waited for
/// with loading them.
static void AttachFrames(int tab, NSString *session, BOOL on) {
    SendTo(tab, session, @"Target.setAutoAttach", @{ @"autoAttach" : @(on), @"waitForDebuggerOnStart" : @NO, @"flatten" : @YES, @"filter" : @[ @{ @"type" : @"iframe" } ] }, nil);
}

static NSDictionary *Parse(const void *json, size_t length) {
    id value = json ? [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytesNoCopy:(void *)json length:length freeWhenDone:NO] options:0 error:nil] : nil;
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}

static void Result(RTObserver *observer, RTCounted *browser, int message, int success, const void *json, size_t length) {
    void (^done)(NSDictionary *) = sWaiting[@(message)];
    if (done) {
        [sWaiting removeObjectForKey:@(message)];
        done(success ? Parse(json, length) : nil);
    }
    RTRelease(browser);
}

static RTScriptSlot *SlotFor(RTTab *tab, RTWebScript *script) {
    RTScriptSlot *slot = [tab->slots objectForKey:script];
    if (!slot) {
        slot = [RTScriptSlot new];
        [tab->slots setObject:slot forKey:script];
    }
    return slot;
}

/// Waits for the page's next message.
static void Ask(RTTab *tab, RTWebScript *script, RTWebPage *page) {
    RTScriptSlot *slot = SlotFor(tab, script);
    NSString *key = page->frameId ?: @"";
    NSMutableDictionary *params = [@{ @"expression" : script->ask, @"awaitPromise" : @YES, @"returnByValue" : @YES } mutableCopy];
    if (page->contextId > 0) params[@"contextId"] = @(page->contextId);
    int msg = Send(tab->number, @"Runtime.evaluate", params, ^(NSDictionary *result) {
        NSString *text = result[@"exceptionDetails"] ? nil : result[@"result"][@"value"];
        if (slot->pages[key] != page || (script->isolated && !script->on) || ![text isKindOfClass:NSString.class]) return;
        Ask(tab, script, page);
        script->received(page, text);
    });
    if (msg) slot->asked[key] = @(msg);
}

static void LoseFrame(RTTab *tab, RTWebScript *script, NSString *key) {
    RTScriptSlot *slot = [tab->slots objectForKey:script];
    if (!slot) return;
    NSNumber *pending = slot->asked[key];
    if (pending) {
        [sWaiting removeObjectForKey:pending];
        [slot->asked removeObjectForKey:key];
    }
    RTWebPage *page = slot->pages[key];
    if (page) {
        [slot->pages removeObjectForKey:key];
        script->received(page, nil);
    }
}

static void LoseAllForScript(RTTab *tab, RTWebScript *script, BOOL notifyStop) {
    RTScriptSlot *slot = [tab->slots objectForKey:script];
    if (!slot) return;
    for (NSString *key in slot->pages.allKeys) {
        RTWebPage *page = slot->pages[key];
        if (notifyStop && page && script->channel) [page run:[NSString stringWithFormat:@"globalThis['%@']?.stop()", script->channel] then:nil];
        LoseFrame(tab, script, key);
    }
}

static void LoseTab(RTTab *tab) {
    for (RTWebScript *script in sScripts) LoseAllForScript(tab, script, NO);
}

static void ShowsMainWorldPage(RTTab *tab, RTWebScript *script) {
    LoseFrame(tab, script, @"");
    RTWebPage *page = [RTWebPage new];
    page->tab = tab->number;
    page->script = script;
    page->frameId = @"";
    page->url = tab->topURL;
    page->isTopFrame = YES;
    page->contextId = 0;
    SlotFor(tab, script)->pages[@""] = page;
    if (script->on) Ask(tab, script, page);
}

static void AttachIsolatedFrame(RTTab *tab, RTWebScript *script, NSString *frameId, NSString *url, BOOL isTopFrame) {
    if (!script->on || !frameId.length || !url.length) return;
    if (script->frameFilter && !script->frameFilter(url, tab->topURL, isTopFrame)) {
        LoseFrame(tab, script, frameId);
        return;
    }
    LoseFrame(tab, script, frameId);
    RTWebPage *page = [RTWebPage new];
    page->tab = tab->number;
    page->script = script;
    page->frameId = frameId;
    page->url = url;
    page->isTopFrame = isTopFrame;
    RTScriptSlot *slot = SlotFor(tab, script);
    slot->pages[frameId] = page;

    Send(tab->number, @"Page.createIsolatedWorld", @{ @"frameId" : frameId, @"worldName" : script->worldName }, ^(NSDictionary *result) {
        NSNumber *ctx = result[@"executionContextId"];
        if (slot->pages[frameId] != page || !script->on || ![ctx isKindOfClass:NSNumber.class] || ctx.integerValue <= 0) {
            if (slot->pages[frameId] == page) LoseFrame(tab, script, frameId);
            return;
        }
        page->contextId = ctx.integerValue;
        Send(tab->number, @"Runtime.evaluate", @{ @"expression" : script->source, @"contextId" : ctx, @"returnByValue" : @YES }, ^(NSDictionary *evalResult) {
            if (slot->pages[frameId] != page || !script->on || evalResult[@"exceptionDetails"]) return;
            Ask(tab, script, page);
        });
    });
}

static void TellWatchers(RTTab *tab, NSString *url) {
    if (url.length) for (void (^shows)(int, NSString *) in sWatchers) shows(tab->number, url);
}

static void WalkFrameTree(RTTab *tab, NSDictionary *node, BOOL isTop, RTWebScript *onlyScript) {
    NSDictionary *frame = node[@"frame"];
    NSString *frameId = [frame[@"id"] isKindOfClass:NSString.class] ? frame[@"id"] : nil;
    NSString *url = [frame[@"url"] isKindOfClass:NSString.class] ? frame[@"url"] : nil;
    if (frameId.length && url.length) {
        tab->frameURLs[frameId] = url;
        if (isTop) {
            tab->topFrameId = frameId;
            tab->topURL = url;
            TellWatchers(tab, url);
        }
        for (RTWebScript *script in sScripts) {
            if (!script->isolated || !script->on) continue;
            if (onlyScript && script != onlyScript) continue;
            AttachIsolatedFrame(tab, script, frameId, url, isTop);
        }
    }
    NSArray *children = [node[@"childFrames"] isKindOfClass:NSArray.class] ? node[@"childFrames"] : nil;
    for (NSDictionary *child in children) {
        if ([child isKindOfClass:NSDictionary.class]) WalkFrameTree(tab, child, NO, onlyScript);
    }
}

static void RefreshFrameTree(RTTab *tab, RTWebScript *onlyScript) {
    Send(tab->number, @"Page.getFrameTree", @{}, ^(NSDictionary *result) {
        if (sTabs[@(tab->number)] != tab) return;
        NSDictionary *tree = result[@"frameTree"];
        if ([tree isKindOfClass:NSDictionary.class]) WalkFrameTree(tab, tree, YES, onlyScript);
    });
}

static void UpdateTabForScript(RTTab *tab, RTWebScript *script) {
    RTScriptSlot *slot = SlotFor(tab, script);
    if (!script->isolated) {
        if (script->on && !slot->identifier) {
            slot->identifier = @"";
            Send(tab->number, @"Page.addScriptToEvaluateOnNewDocument", @{ @"source" : script->source, @"runImmediately" : @YES }, ^(NSDictionary *result) {
                slot->identifier = [result[@"identifier"] isKindOfClass:NSString.class] ? result[@"identifier"] : nil;
                if (!script->on) return UpdateTabForScript(tab, script);
                if (slot->pages[@""]) Ask(tab, script, slot->pages[@""]);
                else ShowsMainWorldPage(tab, script);
            });
        } else if (!script->on && slot->identifier.length) {
            Send(tab->number, @"Page.removeScriptToEvaluateOnNewDocument", @{ @"identifier" : slot->identifier }, nil);
            slot->identifier = nil;
        }
        return;
    }

    if (script->on) {
        if (tab->topFrameId.length && tab->frameURLs.count) {
            for (NSString *fid in tab->frameURLs.allKeys) {
                if (!slot->pages[fid]) AttachIsolatedFrame(tab, script, fid, tab->frameURLs[fid], [fid isEqual:tab->topFrameId]);
            }
        } else {
            RefreshFrameTree(tab, script);
        }
    } else {
        LoseAllForScript(tab, script, YES);
    }
}

static BOOL IsNamed(const RTCEFString *name, const char *text) {
    size_t length = strlen(text);
    if (name->length != length) return NO;
    for (size_t i = 0; i < length; i++) if (name->text[i] != text[i]) return NO;
    return YES;
}

static void Event(RTObserver *observer, RTCounted *browser, const RTCEFString *name, const void *json, size_t length) {
    RTTab *tab = sTabs[@(RTBrowserNumber(browser))];
    if (tab && name) {
        if (IsNamed(name, "Page.frameNavigated")) {
            NSDictionary *frame = Parse(json, length)[@"frame"];
            NSString *frameId = [frame[@"id"] isKindOfClass:NSString.class] ? frame[@"id"] : nil;
            NSString *url = [frame[@"url"] isKindOfClass:NSString.class] ? frame[@"url"] : nil;
            BOOL isTop = frame && !frame[@"parentId"];
            if (isTop) {
                [tab->frameURLs removeAllObjects];
                tab->topFrameId = frameId;
                tab->topURL = url;
                if (frameId.length && url.length) tab->frameURLs[frameId] = url;
                TellWatchers(tab, url);
                for (RTWebScript *script in sScripts) {
                    if (!script->isolated) {
                        ShowsMainWorldPage(tab, script);
                    } else {
                        LoseAllForScript(tab, script, NO);
                        if (script->on && frameId.length && url.length) AttachIsolatedFrame(tab, script, frameId, url, YES);
                    }
                }
            } else if (frameId.length && url.length) {
                tab->frameURLs[frameId] = url;
                for (RTWebScript *script in sScripts) {
                    if (script->isolated && script->on) AttachIsolatedFrame(tab, script, frameId, url, NO);
                }
            }
        } else if (IsNamed(name, "Page.frameDetached")) {
            NSString *frameId = Parse(json, length)[@"frameId"];
            if ([frameId isKindOfClass:NSString.class] && frameId.length) {
                [tab->frameURLs removeObjectForKey:frameId];
                for (RTWebScript *script in sScripts) if (script->isolated) LoseFrame(tab, script, frameId);
            }
        } else if ((!tab->topURL.length || [tab->topURL isEqual:@"about:blank"]) && IsNamed(name, "Page.frameStartedNavigating")) {
            // A new tab, with nothing to see yet.
            NSString *url = Parse(json, length)[@"url"];
            if ([url isKindOfClass:NSString.class]) TellWatchers(tab, url);
        } else if (tab->settings.count && IsNamed(name, "Target.attachedToTarget")) {
            NSString *session = Parse(json, length)[@"sessionId"];
            if ([session isKindOfClass:NSString.class]) {
                [tab->sessions addObject:session];
                for (NSString *method in tab->settings) SendTo(tab->number, session, method, tab->settings[method], nil);
                AttachFrames(tab->number, session, YES);  // and those in it
            }
        } else if (tab->sessions.count && IsNamed(name, "Target.detachedFromTarget")) {
            NSString *session = Parse(json, length)[@"sessionId"];
            if ([session isKindOfClass:NSString.class]) [tab->sessions removeObject:session];
        }
    }
    RTRelease(browser);
}

static void Closed(RTObserver *observer, RTCounted *browser) {
    RTTab *tab = sTabs[@(RTBrowserNumber(browser))];
    if (tab) LoseTab(tab);
    RTRelease(browser);
}

// One observer, which is never freed, listens to every tab.
static RTObserver sObserver = { .result = Result, .event = Event, .detached = Closed };

static void FindTabs(void) {
    if (sBroken) return;
    NSIndexSet *open = RTBrowsers();
    if (!open) {
        sBroken = YES;
        for (RTWebScript *script in sScripts) if (script->failed) script->failed();
        return;
    }
    for (NSNumber *number in sTabs.allKeys) {
        if ([open containsIndex:number.intValue]) continue;
        RTTab *tab = sTabs[number];
        RTRelease(tab->registration);
        [sTabs removeObjectForKey:number];
        LoseTab(tab);
    }
    [open enumerateIndexesUsingBlock:^(NSUInteger index, BOOL *stop) {
        int number = (int)index;
        if (sTabs[@(number)]) return;
        RTTab *tab = [RTTab new];
        tab->number = number;
        sObserver.base = RTObserverBase;
        tab->registration = RTBrowserObserve(number, &sObserver);
        sTabs[@(number)] = tab;
        Send(number, @"Page.enable", @{}, nil);  // scripts and frame events only run with this on
    }];
}

static void DidCreate(id session, SEL selector) {
    // Before Radian's own, which can start loading the page.
    FindTabs();
    for (RTTab *tab in sTabs.allValues) for (RTWebScript *script in sScripts) UpdateTabForScript(tab, script);
    ((void (*)(id, SEL))sDidCreate)(session, selector);
    // Catch any browser created inside sessionDidCreate itself.
    FindTabs();
    for (RTTab *tab in sTabs.allValues) for (RTWebScript *script in sScripts) UpdateTabForScript(tab, script);
}

static void EnsureInitialized(void) {
    if (sTabs) return;
    sTabs = [NSMutableDictionary dictionary];
    sWaiting = [NSMutableDictionary dictionary];
    sScripts = [NSMutableArray array];
    sWatchers = [NSMutableArray array];
    sDidCreate = RTHook("CEFSession", @selector(sessionDidCreate), (IMP)DidCreate);
}

#pragma mark Pages

@implementation RTWebPage

- (int)tabNumber { return tab; }
- (NSString *)url { return url; }
- (BOOL)isTopFrame { return isTopFrame; }
- (NSString *)topURL {
    RTTab *current = sTabs[@(tab)];
    return current ? current->topURL : nil;
}

- (void)run:(NSString *)expression then:(void (^)(id value))done {
    RTTab *current = sTabs[@(tab)];
    RTWebScript *owner = script;
    NSString *key = frameId ?: @"";
    if (!current || !owner || SlotFor(current, owner)->pages[key] != self) return done ? done(nil) : (void)0;
    NSMutableDictionary *params = [@{ @"expression" : expression, @"returnByValue" : @YES } mutableCopy];
    if (contextId > 0) params[@"contextId"] = @(contextId);
    Send(tab, @"Runtime.evaluate", params,
         done ? ^(NSDictionary *result) { done(result[@"exceptionDetails"] ? nil : result[@"result"][@"value"]); } : nil);
}

- (void)findURL:(void (^)(NSString *))done {
    if (!done) return;
    if (url.length && !isTopFrame) return done(url);
    Send(self->tab, @"Page.getNavigationHistory", @{}, ^(NSDictionary *history) {
        NSArray<NSDictionary *> *entries = history[@"entries"];
        NSUInteger current = [history[@"currentIndex"] unsignedIntegerValue];
        NSString *address = current < entries.count ? entries[current][@"url"] : nil;
        done([address isKindOfClass:NSString.class] && address.length ? address : self->url);
    });
}

- (void)findOrigin:(void (^)(NSString *))done {
    [self run:@"document.hasFocus() ? location.origin : ''" then:^(NSString *origin) {
        if (![origin isKindOfClass:NSString.class] || !origin.length) return done(nil);
        // The page's own process said that, so ask the browser too.
        [self findURL:^(NSString *address) {
            done([address hasPrefix:[origin stringByAppendingString:@"/"]] || [address isEqual:origin] ? origin : nil);
        }];
    }];
}

- (void)send:(NSString *)event detail:(NSDictionary *)detail {
    RTWebScript *owner = script;
    // A window's events reach the page too, whichever world they're from.
    NSString *channel = owner ? owner->channel : nil;
    NSData *json = [NSJSONSerialization dataWithJSONObject:@[ event, channel ? detail : @{ @"detail" : detail } ] options:0 error:nil];
    NSString *arguments = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
    [self run:channel ? [NSString stringWithFormat:@"globalThis['%@']?.hear(...%@)", channel, arguments] : [NSString stringWithFormat:@"dispatchEvent(new CustomEvent(...%@))", arguments] then:nil];
}

- (NSView *)view { return RTBrowserView(tab); }

- (CGRect)shownPart {
    NSView *view = self.view, *container = view;
    while (container && ![container isKindOfClass:RTClass("BrowserViewContainer")]) container = container.superview;
    double top = RTDouble(container, "contentInsets", 0), bottom = RTDouble(container, "contentInsets", 1);
    return CGRectMake(0, top, view.bounds.size.width, MAX(view.bounds.size.height - top - bottom, 0));
}

- (void)findPlace:(void (^)(CGPoint))done {
    if (isTopFrame || !frameId.length) return done(CGPointZero);
    Send(tab, @"DOM.getFrameOwner", @{ @"frameId" : frameId }, ^(NSDictionary *owner) {
        NSNumber *node = owner[@"backendNodeId"];
        if (!node) return;
        Send(self->tab, @"DOM.getBoxModel", @{ @"backendNodeId" : node }, ^(NSDictionary *result) {
            NSArray<NSNumber *> *corners = result[@"model"][@"content"];
            if (corners.count == 8) done(CGPointMake(corners[0].doubleValue, corners[1].doubleValue));
        });
    });
}

@end

@implementation RTWebScript

- (BOOL)on { return on; }

- (void)setOn:(BOOL)value {
    if (on == value) return;
    on = value;
    FindTabs();
    for (RTTab *tab in sTabs.allValues) UpdateTabForScript(tab, self);
}

- (RTWebPage *)activePage {
    FindTabs();
    NSWindow *key = NSApp.keyWindow ?: NSApp.mainWindow;
    for (RTTab *tab in sTabs.allValues) {
        UpdateTabForScript(tab, self);
        NSView *view = RTBrowserView(tab->number);
        if (!view || view.window != key || view.hiddenOrHasHiddenAncestor) continue;
        RTScriptSlot *slot = [tab->slots objectForKey:self];
        if (!slot) continue;
        RTWebPage *top = tab->topFrameId.length ? slot->pages[tab->topFrameId] : slot->pages[@""];
        if (top) return top;
    }
    return nil;
}

@end

BOOL RTHasWebPages(void) { return dlsym(RTLD_DEFAULT, "cef_browser_host_get_browser_by_identifier") && [RTClass("CEFSession") instancesRespondToSelector:@selector(sessionDidCreate)]; }

void RTWatchPages(void (^shows)(int, NSString *)) {
    EnsureInitialized();
    [sWatchers addObject:[shows copy]];
}

NSDictionary<NSNumber *, NSString *> *RTPageURLs(void) {
    NSMutableDictionary *urls = [NSMutableDictionary dictionary];
    for (NSNumber *number in sTabs) urls[number] = sTabs[number]->topURL;
    return urls;
}

void RTKeepSetting(int number, NSString *method, NSDictionary *parameters) {
    RTTab *tab = sTabs[@(number)];
    if (!tab) return;
    NSUInteger before = tab->settings.count;
    tab->settings[method] = parameters;
    Send(number, method, parameters ?: @{}, nil);
    for (NSString *session in tab->sessions) SendTo(number, session, method, parameters ?: @{}, nil);
    if (!before != !tab->settings.count) AttachFrames(number, nil, !before);
}

static RTWebScript *RegisterScript(BOOL isolated, NSString *worldName, NSString *function,
                                   BOOL (^frameFilter)(NSString *, NSString *, BOOL),
                                   void (^received)(RTWebPage *, NSString *), void (^failed)(void)) {
    EnsureInitialized();
    RTWebScript *script = [RTWebScript new];
    script->isolated = isolated;
    script->worldName = worldName;
    script->frameFilter = [frameFilter copy];
    script->received = [received copy];
    script->failed = [failed copy];
    NSString *event = NSUUID.UUID.UUIDString;
    script->ask = [NSString stringWithFormat:@"new Promise(take => dispatchEvent(new CustomEvent('%@', { detail: take })))", event];
    if (isolated) {
        script->channel = event;
        script->ask = [NSString stringWithFormat:@"new Promise(take => globalThis['%@'].take(take))", event];
        script->source = [NSString stringWithFormat:
            @"(() => {"
             "  const messages = []; let take; let stopped = false;"
             "  const next = () => { if (!stopped && take && messages.length) { take(messages.shift()); take = null; } };"
             "  const onStop = [], hears = new Map();"
             "  globalThis['%@'] = {"
             "    take: (asked) => { take = asked; next(); },"
             "    hear: (name, detail) => hears.get(name)?.(detail),"
             "    stop: () => { stopped = true; while (onStop.length) try { onStop.pop()(); } catch {} },"
             "  };"
             "  (%@)((text) => { if (!stopped) { messages.push(text); next(); } }, (fn) => onStop.push(fn), (name, fn) => hears.set(name, fn));"
             "})()", event, function];
    } else {
        script->source = [NSString stringWithFormat:
            @"if (top === window) (() => {"
             "  const messages = []; let take;"
             "  const next = () => { if (take && messages.length) { take(messages.shift()); take = null; } };"
             "  addEventListener('%@', (event) => { event.stopImmediatePropagation(); take = event.detail; next(); });"
             "  (%@)((text) => { messages.push(text); next(); });"
             "})()", event, function];
    }
    [sScripts addObject:script];
    return script;
}

RTWebScript *RTInstallPageScript(NSString *function, void (^received)(RTWebPage *, NSString *), void (^failed)(void)) {
    return RegisterScript(NO, nil, function, nil, received, failed);
}

RTWebScript *RTInstallIsolatedScript(NSString *worldName, NSString *function,
                                     BOOL (^frameFilter)(NSString *, NSString *, BOOL),
                                     void (^received)(RTWebPage *, NSString *), void (^failed)(void)) {
    return RegisterScript(YES, worldName, function, frameFilter, received, failed);
}
