// What the Swift files can use.
#import "StdPatch/StdPatch.h"
#import "SafeMode/SafeMode.h"
#import "Updates/Updates.h"
#import "Patches/SwipeSpaces/SpaceDots.h"
#import "StdPatch/Sidebar.h"
#import "StdPatch/TabList.h"
#import "StdPatch/Web.h"

// Swift can't see inside structs that hold Objective-C strings.
static inline NSString *RTPatchKey(RTPatch *patch) { return patch->key; }
static inline NSString *RTPatchTitle(RTPatch *patch) { return patch->title; }
static inline NSString *_Nullable RTPatchDetail(RTPatch *patch) { return patch->detail; }
static inline NSString *RTPatchSection(RTPatch *patch) { return patch->section; }
static inline RTColor RTPatchColor(RTPatch *patch) { return patch->color; }
static inline NSString *_Nullable RTPatchGlyph(RTPatch *patch) { return patch->glyph; }
static inline BOOL RTPatchUnavailable(RTPatch *patch) { return patch->unavailable; }
#import "Patches/Passkeys/Passkeys.h"
