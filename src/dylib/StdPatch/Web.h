#import "StdPatch/StdPatch.h"

NS_ASSUME_NONNULL_BEGIN

/// The web page (or frame) a message came from. If its tab or frame has moved on or closed, nothing here does anything.
@interface RTWebPage : NSObject
@property(nonatomic, readonly) int tabNumber;
/// Browser-verified URL of this frame when known (always set for isolated-world scripts).
@property(nonatomic, readonly, nullable) NSString *url;
@property(nonatomic, readonly) BOOL isTopFrame;
/// The URL of the page this frame is in, or of the page itself.
@property(nonatomic, readonly, nullable) NSString *topURL;
/// The site the page is on, like https://example.com. It's checked with the browser and not only the page.
/// Nil for a page people aren't typing or clicking in.
- (void)findOrigin:(void (^)(NSString *_Nullable origin))done;
/// Browser-verified current URL of this page or frame.
- (void)findURL:(void (^)(NSString *_Nullable url))done;
/// Where this frame starts, in CSS pixels. For one in a page that's from the top of the view, and for the page itself it's
/// 0, from the top of its shownPart. Not called if it's gone.
- (void)findPlace:(void (^)(CGPoint place))done;
/// The view its tab is drawn in.
@property(nonatomic, readonly, nullable) NSView *view;
/// The part of the view that shows the page, without what's under Radian's toolbar. Its y goes down from the top.
@property(nonatomic, readonly) CGRect shownPart;
/// Fires a CustomEvent in the page. An isolated script gets it from the function it was given, so the page can't hear it.
- (void)send:(NSString *)event detail:(NSDictionary *)detail;
@end

/// A registered page script that can be turned on and off independently of others.
@interface RTWebScript : NSObject
@property(nonatomic) BOOL on;
/// The top-frame page of the currently visible tab in the key window, if attached.
- (nullable RTWebPage *)activePage;
@end

BOOL RTHasWebPages(void);

/// Calls this each time a tab shows another page, before it's drawn, and when a new tab starts loading its first. The
/// browser says which, not the page.
void RTWatchPages(void (^shows)(int tab, NSString *url));
/// What the open tabs show, by number.
NSDictionary<NSNumber *, NSString *> *RTPageURLs(void);
/// Keeps a DevTools setting on for a tab, whatever it shows, and for the frames from other sites in it. Nil turns it off,
/// which has to be what the message does without parameters.
void RTKeepSetting(int tab, NSString *method, NSDictionary *_Nullable parameters);

/// Runs a script in every page's main world, before the page's own scripts, top frame only.
/// received gets nil when the page is gone. failed is called if Radian's browser engine turns out to be different.
RTWebScript *RTInstallPageScript(NSString *function, void (^received)(RTWebPage *page, NSString *_Nullable text), void (^failed)(void));

/// Runs a script in a dedicated isolated world, hidden from page JavaScript. It's called with send(text), onStop(function)
/// and on(name, function), which gets what send:detail: sends.
/// If frameFilter is non-nil, only frames for which it returns YES receive the script.
RTWebScript *RTInstallIsolatedScript(NSString *worldName,
                                     NSString *function,
                                     BOOL (^_Nullable frameFilter)(NSString *url, NSString *_Nullable topURL, BOOL isTopFrame),
                                     void (^received)(RTWebPage *page, NSString *_Nullable text),
                                     void (^failed)(void));

NS_ASSUME_NONNULL_END
