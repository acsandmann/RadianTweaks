#import "Passkeys.h"
#import "StdPatch/Web.h"
#import "RadianTweaks-Swift.h"
#import <dlfcn.h>
#import <mach-o/getsect.h>

// Apple only lets browsers it has approved use passkeys, and Radian isn't one yet. page.js sends a page's request
// here, bin/safari-passkey makes the same request on the same site in a small window of a browser that is, and the
// page gets its answer.

static RTPatch *sPatch;
static RTWebScript *sScript;
static NSString *sRequest;  // one at a time
static RTWebPage *sPage;    // that asked
static NSTask *sBrowser;    // closing its input cancels it
static NSMapTable<RTWebPage *, NSString *> *sWanted;  // requests that wait for someone to pick a suggestion

static NSString *Helper(void) { return RTSupport(@"bin/safari-passkey"); }

static BOOL Available(void) { return RTHasWebPages(); }

static NSDictionary *Error(NSString *name, NSString *message) { return @{ @"error" : @{ @"name" : name, @"message" : message } }; }

static void Cancel(void) {
    [[sBrowser.standardInput fileHandleForWriting] closeAndReturnError:nil];
    sBrowser = nil;
    sRequest = nil;
    sPage = nil;
}

/// Something people have to turn on once.
static void Explain(NSString *missing) {
    BOOL permission = [missing isEqual:@"automation"];
    NSAlert *alert = [NSAlert new];
    alert.messageText = permission ? @"Allow Passkeys to Use Safari" : @"Allow JavaScript in Safari";
    alert.informativeText = permission
        ? @"Passkeys go through Safari. In Privacy & Security > Automation, turn on Safari under safari-passkey. With Chrome, Edge, Vivaldi or Helium installed, there’s nothing to set up."
        : @"Passkeys go through Safari. In Safari’s settings, turn on Advanced > Show features for web developers, then Developer > Allow JavaScript from Apple Events. With Chrome, Edge, Vivaldi or Helium installed, there’s nothing to set up.";
    [alert addButtonWithTitle:permission ? @"Open System Settings" : @"Open Safari"];
    [alert addButtonWithTitle:@"Cancel"];
    void (^done)(NSModalResponse) = ^(NSModalResponse response) {
        if (response != NSAlertFirstButtonReturn) return;
        if (permission) return (void)[NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Automation"]];
        NSURL *safari = [NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:@"com.apple.Safari"];
        [NSWorkspace.sharedWorkspace openApplicationAtURL:safari configuration:[NSWorkspaceOpenConfiguration configuration] completionHandler:nil];
    };
    NSWindow *window = NSApp.mainWindow;
    if (window) [alert beginSheetModalForWindow:window completionHandler:done];
    else done([alert runModal]);
}

static void Ask(NSDictionary *request, void (^done)(NSDictionary *answer)) {
    NSTask *browser = [NSTask new];
    browser.executableURL = [NSURL fileURLWithPath:Helper()];
    NSPipe *input = [NSPipe pipe], *output = [NSPipe pipe];
    browser.standardInput = input;
    browser.standardOutput = output;
    if (![browser launchAndReturnError:nil]) return done(nil);
    sBrowser = browser;
    NSMutableData *line = [[NSJSONSerialization dataWithJSONObject:request options:0 error:nil] mutableCopy];
    [line appendBytes:"\n" length:1];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [input.fileHandleForWriting writeData:line error:nil];
        NSData *data = [output.fileHandleForReading readDataToEndOfFileAndReturnError:nil];
        NSDictionary *answer = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (sBrowser != browser) return;  // cancelled
            Cancel();
            done(answer);
        });
    });
}

BOOL RTPasskeyIsWanted(int tab) {
    // Nil if passkeys haven't been on since Radian opened.
    if (sPatch && sPatch->on)
        for (RTWebPage *page in sWanted) if (page.tabNumber == tab) return YES;
    return NO;
}

void RTPasskeyPicked(int tab) {
    for (RTWebPage *page in sWanted) if (page.tabNumber == tab) return [page send:[sWanted objectForKey:page] detail:@{}];
}

static void Received(RTWebPage *page, NSString *text) {
    if (!text) {
        [sWanted removeObjectForKey:page];
        return page == sPage ? Cancel() : (void)0;
    }
    NSDictionary *message = [NSJSONSerialization JSONObjectWithData:[text dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    if (![message isKindOfClass:NSDictionary.class]) return;
    NSString *request = message[@"id"], *kind = message[@"kind"];
    if (![request isKindOfClass:NSString.class]) return;
    if ([kind isEqual:@"cancel"]) return [sRequest isEqual:request] ? Cancel() : (void)0;
    void (^answer)(NSDictionary *) = ^(NSDictionary *detail) { [page send:request detail:detail]; };
    if (!sPatch->on) return answer(@{});  // Radian handles it itself
    if ([kind isEqual:@"canSuggest"]) return answer(@{ @"yes" : @(RTApplePasswords.isTurnedOn) });
    if ([kind isEqual:@"suggest"]) {
        [sWanted setObject:request forKey:page];
        return [RTApplePasswords lookAgainInTab:page.tabNumber];
    }
    if ([kind isEqual:@"forget"]) return [[sWanted objectForKey:page] isEqual:request] ? [sWanted removeObjectForKey:page] : (void)0;
    if (sBrowser) return answer(Error(@"NotAllowedError", @"Another passkey request is open."));
    if (![@[ @"get", @"create" ] containsObject:kind] || ![message[@"publicKey"] isKindOfClass:NSDictionary.class]) return;
    sRequest = request;
    sPage = page;
    [page findOrigin:^(NSString *origin) {
        if (![sRequest isEqual:request] || sBrowser) return;
        BOOL allowed = [origin hasPrefix:@"https://"] || [[NSURL URLWithString:origin ?: @""].host isEqual:@"localhost"];
        if (!allowed || !NSApp.active) {
            Cancel();
            return answer(Error(@"NotAllowedError", @"The page isn't in front."));
        }
        // Other apps count from the top of the main screen.
        NSRect window = NSApp.keyWindow.frame;
        NSArray *center = @[ @(NSMidX(window)), @(NSMaxY(NSScreen.screens.firstObject.frame) - NSMidY(window)) ];
        Ask(@{ @"kind" : kind, @"origin" : origin, @"publicKey" : message[@"publicKey"], @"center" : center }, ^(NSDictionary *result) {
            if (result[@"missing"]) Explain(result[@"missing"]);
            answer(result[@"credential"] || result[@"error"] ? result : Error(@"NotAllowedError", @"The passkey request didn't finish."));
        });
    }];
}

static void Install(RTPatch *patch) {
    sPatch = patch;
    sWanted = [NSMapTable strongToStrongObjectsMapTable];
    Dl_info here;
    unsigned long size = 0;
    dladdr(&sPatch, &here);
    const uint8_t *script = getsectiondata(here.dli_fbase, "__TEXT", "__passkeys_js", &size);
    sScript = RTInstallPageScript([[NSString alloc] initWithBytes:script length:size encoding:NSUTF8StringEncoding], ^(RTWebPage *page, NSString *text) { Received(page, text); }, ^{
        sPatch->unavailable = YES;
        RTSetPatch(sPatch, NO);
        RTPostStateChanged();
    });
}

static void Apply(RTPatch *patch) {
    if (!patch->on) Cancel();
    sScript.on = patch->on;
}

RT_PATCH(Passkeys) {
    .key = @"passkeys",
    .order = 110,
    .title = @"Passkeys",
    .detail = @"Sign in with passkeys from Apple Passwords. A small window of another browser asks for them.",
    .section = @"Websites",
    .color = RTColorGreen,
    .glyph = @"<g fill='white' stroke='none'><circle cx='17' cy='14.5' r='6.5'/>"
              "<path d='M17 23.5C23 23.5 26 26.5 27 30.5V33C27 34.7 25.7 36 24 36H9C7.3 36 6 34.7 6 33V32C6 27.5 10.5 23.5 17 23.5Z'/></g>"
              "<circle cx='33' cy='17.5' r='4'/><path d='M33 21.5V34.5M33 28.5H36.5M33 34.5H36.5'/>",
    .available = Available,
    .install = Install,
    .apply = Apply,
};
