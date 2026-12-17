#import <Foundation/Foundation.h>

BOOL JITBuiltinSupported(void);
BOOL JITBuiltinActive(void);
void JITHelperStart(void (^failed)(NSString *message));
void JITHelperStop(void);
// Keeps the helper running but ignores anything it reports later
void JITHelperSettle(void);
