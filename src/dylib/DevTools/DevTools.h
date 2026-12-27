#import "StdPatch/StdPatch.h"

/// With `defaults write com.radiantweaks devTools -bool YES`, adds Help > RadianTweaks: Copy View Tree.
void RTInstallDevTools(void);
/// Only in tests: makes Radian think you went to another app, or came back.
void RTLeaveApp(BOOL leave);
/// Every visible window's views, with their classes, frames, text and layers.
NSString *RTViewTree(void);
