#import "Updates/Updates.h"
#import "RadianTweaks-Swift.h"
#import "StdPatch/Environment.h"

static NSString *const kAutoUpdate = @"autoUpdate";
static BOOL sHandedOff;
static NSString *sNewerRadian;
static NSDate *sRadianChecked;
static RTUpdateStep sUpdateStep;

static NSString *TagIn(NSString *file) { return [NSDictionary dictionaryWithContentsOfFile:RTSupport(file)][@"tag"]; }
NSString *RTInstalledVersion(void) { return TagIn(@"release.plist"); }
NSString *RTWaitingVersion(void) { return TagIn(@"staged/RadianTweaks/release.plist"); }

RTUpdateStep RTCurrentUpdateStep(void) { return sUpdateStep; }

NSString *RTNewerRadian(void) { return sNewerRadian; }
NSDate *RTRadianChecked(void) { return sRadianChecked; }

BOOL RTAutoUpdate(void) { return ![RTDefaults() objectForKey:kAutoUpdate] || [RTDefaults() boolForKey:kAutoUpdate]; }

static BOOL Run(NSArray<NSString *> *arguments, void (^ended)(NSData *output)) {
    NSTask *task = [NSTask new];
    NSError *error;
    task.executableURL = [NSURL fileURLWithPath:RTSupport(@"bin/radianpatch")];
    task.arguments = arguments;
    NSPipe *pipe = ended ? [NSPipe pipe] : nil;
    task.standardInput = task.standardError = NSFileHandle.fileHandleWithNullDevice;
    task.standardOutput = pipe ?: (id)NSFileHandle.fileHandleWithNullDevice;
    if ([task launchAndReturnError:&error]) {
        if (ended) dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            NSData *output = [pipe.fileHandleForReading readDataToEndOfFile];
            [task waitUntilExit];
            dispatch_async(dispatch_get_main_queue(), ^{ ended(output); });
        });
        return YES;
    }
    RTLog(@"couldn't run radianpatch: %@", error);
    return NO;
}

static NSString *RadianVersion(void) { return [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"]; }

/// Radian has a button for updates in its toolbar, and shows it when there's something for it to do. If it can't
/// install the update with tweaks in it, that's opening the original, which can.
static void ShowUpdateButton(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        RTChangeEnvironment(RTRadianInstallUpdate, ^(void *action) { if (sNewerRadian) [RTAction put:^{ RTUpdateRadian(); } at:action]; });
    });
    RTRefreshEnvironment();
}

/// "check" also looks for a new RadianTweaks online. "status" only reads what's on this Mac.
static BOOL Check(NSString *command, void (^done)(NSDictionary *found)) {
    return Run(@[ command ], ^(NSData *output) {
        NSDictionary *found = [NSJSONSerialization JSONObjectWithData:output options:0 error:nil];
        if (![found isKindOfClass:NSDictionary.class]) found = nil;
        if (done) done(found);
        if (!found) return;
        NSString *before = sNewerRadian;
        NSNumber *checked = found[@"radianChecked"];
        NSString *update = found[@"radianUpdate"], *tested = found[@"testedWith"];
        sRadianChecked = [checked isKindOfClass:NSNumber.class] ? [NSDate dateWithTimeIntervalSince1970:checked.doubleValue] : nil;
        sNewerRadian = [update isKindOfClass:NSString.class] ? update : nil;
        if (!sNewerRadian && [tested isKindOfClass:NSString.class] && [tested compare:RadianVersion() options:NSNumericSearch] == NSOrderedDescending) sNewerRadian = tested;
        if (sNewerRadian != before && ![sNewerRadian isEqual:before] && !RTRadianUpdatesItself()) ShowUpdateButton();
        RTPostStateChanged();
    });
}

static void Download(void) {
    if (RTInstalledVersion() && RTAutoUpdate()) Run(@[ @"self-update" ], ^(NSData *output) { RTPostStateChanged(); });
}

static void SetUpdateStep(RTUpdateStep step) {
    sUpdateStep = step;
    RTPostStateChanged();
}

/// Opens like Radian's popups about its own updates: by itself, and without holding up anything else.
static void ShowResult(NSString *title, NSString *text) {
    static NSAlert *alert;
    [alert.window close];
    alert = [NSAlert new];
    alert.messageText = title;
    alert.informativeText = text;
    NSButton *ok = [alert addButtonWithTitle:@"OK"];
    ok.target = alert.window;
    ok.action = @selector(close);
    [alert layout];
    [alert.window center];
    [alert.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

void RTCheckForUpdate(void) {
    if (sUpdateStep != RTUpdateStepNone) return;
    void (^fail)(void) = ^{
        SetUpdateStep(RTUpdateStepNone);
        ShowResult(@"Update Error!", @"An error occurred in retrieving update information. Please try again later.");
    };
    SetUpdateStep(RTUpdateStepChecking);
    BOOL runs = Check(@"check", ^(NSDictionary *found) {
        if (![found[@"latest"] isKindOfClass:NSString.class]) return fail();
        if (![found[@"available"] boolValue]) {
            SetUpdateStep(RTUpdateStepNone);
            return ShowResult(@"You’re up to date!", [NSString stringWithFormat:@"RadianTweaks %@ is currently the newest version available.", RTInstalledVersion()]);
        }
        SetUpdateStep(RTUpdateStepDownloading);
        // Once it's downloaded, the button relaunches.
        if (!Run(@[ @"self-update" ], ^(NSData *output) { RTWaitingVersion() ? SetUpdateStep(RTUpdateStepNone) : fail(); })) fail();
    });
    if (!runs) fail();
}

void RTSetAutoUpdate(BOOL on) {
    [RTDefaults() setBool:on forKey:kAutoUpdate];
    RTPostStateChanged();
    Download();
}

/// radianpatch does the rest once Radian has quit. If the quit is cancelled, it changes nothing.
static void HandOff(NSArray<NSString *> *arguments) {
    if (sHandedOff) return;
    sHandedOff = Run([arguments arrayByAddingObjectsFromArray:@[ @"--wait", @(getpid()).stringValue, @"--relaunch" ]], ^(NSData *output) { sHandedOff = NO; });
    if (sHandedOff) [NSApp terminate:nil];
}

void RTRelaunchToUpdate(void) { HandOff(@[ @"apply" ]); }
void RTUpdateRadian(void) { HandOff(@[ @"update-radian" ]); }
void RTRemoveTweaks(void) { HandOff(@[ @"uninstall", @"--purge" ]); }

void RTInstallUpdates(void) {
    RTLetRadianUpdate();
    Check(@"status", nil);
    // Radian asks for its own updates about a second after it opens.
    [NSTimer scheduledTimerWithTimeInterval:8 repeats:NO block:^(NSTimer *timer) { Check(@"check", nil); }];
    Download();
    [NSTimer scheduledTimerWithTimeInterval:24 * 60 * 60 repeats:YES block:^(NSTimer *timer) { Check(@"check", nil); Download(); }];
    [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationWillTerminateNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        if (sHandedOff) return;
        NSArray *wait = @[ @"--wait", @(getpid()).stringValue ];
        if (RTRadianIsUpdating()) Run([[@[ @"finish-update" ] arrayByAddingObjectsFromArray:wait] arrayByAddingObjectsFromArray:RTShouldRelaunchRadian() ? @[ @"--relaunch" ] : @[]], nil);
        else if (RTAutoUpdate() && RTWaitingVersion()) Run([@[ @"apply" ] arrayByAddingObjectsFromArray:wait], nil);
    }];
}
