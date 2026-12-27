#import "StdPatch/StdPatch.h"

NS_ASSUME_NONNULL_BEGIN

/// Radian's Add Tab button is above the tabs and has its own space there. Either of these closes that space.
/// The first leaves the button to .hides, and the second puts it below the last tab.
void RTHideAddTab(BOOL on);
void RTLowerAddTab(BOOL on);

/// What a tweak that uses these needs, for its .classes.
#define RTTabListClasses RTClasses(RTRadianAddTabRow, RTRadianTabList, RTRadianTabListContent, RTRadianTabRow, RTRadianFolderRow, RTRadianTabArtwork, RTRadianSelectedTab)
NSString *_Nullable RTVerifyAddTab(void);

#pragma mark Hiding and indenting tabs

/// `look` is called whenever something in a list changed, before it's drawn, and says with RTSetTabLook how each tab
/// has to look. Nil shows them all like Radian does again.
void RTLookAfterTabs(void (^_Nullable look)(NSView *list));
/// How far a tab is from the left, and which other tab it's hidden under, if it is. Its highlight stays as wide as the list.
void RTSetTabLook(NSView *tab, CGFloat inset, NSView *_Nullable under);
/// How far the button is from the left.
void RTSetAddTabInset(NSView *list, CGFloat inset);
/// Calls `look` before the next time the list is drawn, or right now.
void RTTabsChanged(NSView *list);
void RTArrangeTabs(NSView *list);

/// The views of a list's tabs, in no order. Some can be on their way out.
NSArray<NSView *> *RTTabsIn(NSView *list);
/// Where a tab's highlight is on screen, in the list.
NSRect RTTabFrame(NSView *tab);
/// Radian hides the tab that's being dragged.
BOOL RTTabIsLifted(NSView *tab);
/// The list in a RTRadianTabList.
NSView *_Nullable RTListIn(NSView *sidebar);

/// While someone presses and drags, `steer` can say Radian that the pointer is somewhere else. Both are in the list, on screen.
void RTSteerTabs(NSPoint (^_Nullable steer)(NSView *list, NSPoint point));

NS_ASSUME_NONNULL_END
