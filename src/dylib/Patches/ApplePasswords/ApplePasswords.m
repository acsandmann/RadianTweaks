#import "StdPatch/Web.h"
#import "RadianTweaks-Swift.h"
#import <dlfcn.h>
#import <mach-o/getsect.h>

// Built-in Apple Passwords autofill, strong password generator, and save prompts while Radian awaits
// Apple's web-browser entitlement. Connects to macOS's PasswordManagerBrowserExtensionHelper over
// bin/apple-passwords, running all SRP-6a crypto and the 6-digit unlock panel natively inside Radian.

static RTPatch *sPatch;

// Radian has its own button for macOS's password picker. It opens over the same field, and takes the Return key from
// the whole window while it shows. It only shows in the key window, so it's told that it isn't in one.
static NSWindow *(*sWindow)(id, SEL);
static void (*sDidMove)(id, SEL);
static BOOL sMoving;  // it's asking which window to follow

static NSWindow *Window(NSView *button, SEL selector) {
    return sPatch->on && !sMoving && RT_CALLED_BY_RADIAN ? nil : sWindow(button, selector);
}

/// It looks again at whether to show when its size is set, even to the same one.
static void LookAgain(NSView *button) { [button setFrameSize:button.frame.size]; }

static void DidMove(NSView *button, SEL selector) {
    sMoving = YES;
    sDidMove(button, selector);
    sMoving = NO;
    if (sPatch->on) LookAgain(button);
}

static BOOL Available(void) { return RTApplePasswords.isSupported; }

static void Install(RTPatch *patch) {
    sPatch = patch;
    sWindow = (void *)RTHook(RTRadianPasswordButton, @selector(window), (IMP)Window);
    sDidMove = (void *)RTHook(RTRadianPasswordButton, @selector(viewDidMoveToWindow), (IMP)DidMove);
    Dl_info here;
    unsigned long size = 0;
    dladdr(&sPatch, &here);
    const uint8_t *script = getsectiondata(here.dli_fbase, "__TEXT", "__passwords_js", &size);
    NSString *source = script && size ? [[NSString alloc] initWithBytes:script length:size encoding:NSUTF8StringEncoding] : @"";
    [RTApplePasswords installWithScriptSource:source onFailed:^{
        sPatch->unavailable = YES;
        RTSetPatch(sPatch, NO);
        RTPostStateChanged();
    }];
}

static void Apply(RTPatch *patch) {
    [RTApplePasswords turn:patch->on];
    for (NSView *button in RTViews(RTRadianPasswordButton)) LookAgain(button);
}

static NSString *Verify(RTPatch *patch) {
    if (patch->on)
        for (NSView *button in RTViews(RTRadianPasswordButton))
            if (!button.hidden) return @"Radian's own password button is showing";
    return nil;
}

RT_PATCH(ApplePasswords) {
    .key = @"applePasswords",
    .order = 109,
    .title = @"Apple Passwords",
    .detail = @"Autofill, generate, and save logins with Apple Passwords directly in Radian.",
    .section = @"Websites",
    .color = RTColorGreen,
    .glyph = @"<circle cx='16.5' cy='18' r='6.5'/>"
              "<path d='M22 22.5L34.5 35M29.5 30L33 26.5M32.5 33L36 29.5'/>",
    .available = Available,
    .install = Install,
    .apply = Apply,
    .verify = Verify,
};
