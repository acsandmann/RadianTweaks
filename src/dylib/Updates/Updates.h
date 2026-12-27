#import "StdPatch/StdPatch.h"

/// Checks for a new RadianTweaks when Radian opens and once a day, downloads it, and installs it when Radian quits.
/// Builds from source are left alone.
void RTInstallUpdates(void);

/// The installed release, like "v1.2.0". Nil for a build from source.
NSString *RTInstalledVersion(void);
/// The release that's downloaded and waiting, or nil.
NSString *RTWaitingVersion(void);
typedef NS_ENUM(NSInteger, RTUpdateStep) { RTUpdateStepNone, RTUpdateStepChecking, RTUpdateStepDownloading };
/// Looks for a new release now, and downloads it even if that isn't automatic.
void RTCheckForUpdate(void);
RTUpdateStep RTCurrentUpdateStep(void);

/// Lets Radian update itself with tweaks in it. Call it before Radian finishes opening.
void RTLetRadianUpdate(void);
/// NO if this Radian can't. Then the original has to be opened to update it.
BOOL RTRadianUpdatesItself(void);
/// Whether Radian has an update to install when it quits, and whether it's meant to open again after.
BOOL RTRadianIsUpdating(void);
BOOL RTShouldRelaunchRadian(void);

/// A newer Radian, or nil. It's known from Radian's last answer about updates, or because RadianTweaks
/// has been tested with it.
NSString *RTNewerRadian(void);
/// When Radian last got an answer about updates, or nil if that's too long ago to count.
NSDate *RTRadianChecked(void);

BOOL RTAutoUpdate(void);
void RTSetAutoUpdate(BOOL on);

/// Quits Radian, installs the waiting release and opens Radian again.
void RTRelaunchToUpdate(void);
/// Quits Radian and opens the original, which checks for updates. The tweaks come back once it's the newest.
void RTUpdateRadian(void);
/// Quits Radian, puts the original back, deletes RadianTweaks and opens Radian again.
void RTRemoveTweaks(void);
