#import <Foundation/Foundation.h>

// Status only, without reading the secret or presenting a Keychain dialog.
BOOL chatConnected(void);
NSString *chatAccountLabel(void);
// Reset cancellation on the UI thread before scheduling chatSignIn.
void chatPrepareSignIn(void);
void chatCancel(void);

// Synchronous. Call on a background queue. On successful local sign-out,
// *error may contain a warning if remote revocation couldn't be confirmed.
BOOL chatSignIn(NSString **error);
BOOL chatSignOut(NSString **error);
NSString *chatAccessToken(NSString **error);
