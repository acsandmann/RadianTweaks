#import <Foundation/Foundation.h>

// Sites can ask for a passkey without showing anything, and leave it to the browser to suggest one in the login
// field. The list of Apple Passwords does that, because it's already there.

/// Whether the page in a tab is waiting for someone to pick that.
BOOL RTPasskeyIsWanted(int tab);

/// Someone did.
void RTPasskeyPicked(int tab);
