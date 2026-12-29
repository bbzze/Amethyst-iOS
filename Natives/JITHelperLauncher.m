#import "JITHelperLauncher.h"
#import "JITPairing.h"
#import "LauncherPreferences.h"
#import "UIKit+hook.h"
#import "utils.h"

@interface NSExtension : NSObject
+ (instancetype)extensionWithIdentifier:(NSString *)identifier error:(NSError **)error;
- (void)beginExtensionRequestWithInputItems:(NSArray *)items completion:(void (^)(NSUUID *))completion;
- (void)cancelExtensionRequestWithIdentifier:(NSUUID *)identifier;
- (void)setRequestCancellationBlock:(void (^)(NSUUID *, NSError *))block;
- (void)setRequestInterruptionBlock:(void (^)(NSUUID *))block;
- (void)setRequestCompletionBlock:(void (^)(NSUUID *, NSArray *))block;
@end

static NSExtension *helper;
static NSUUID *request;
static NSUInteger attempt;

static NSExtension *findHelper(NSError **error) {
    NSString *path = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"PlugIns/AmethystJITHelper.appex/Info.plist"];
    NSString *identifier = [NSDictionary dictionaryWithContentsOfFile:path][@"CFBundleIdentifier"];
    if (!identifier) return nil;
    return [NSClassFromString(@"NSExtension") extensionWithIdentifier:identifier error:error];
}

BOOL JITBuiltinSupported(void) {
    if (@available(iOS 17.4, *)) {
        if (NSProcessInfo.processInfo.isMacCatalystApp ||
            (realUIIdiom != UIUserInterfaceIdiomPhone && realUIIdiom != UIUserInterfaceIdiomPad)) return NO;
        return !getenv("LC_HOME_PATH") || findHelper(nil) != nil;
    }
    return NO;
}

BOOL JITBuiltinActive(void) {
    return JITBuiltinSupported() && getPrefBool(@"debug.jit_builtin");
}

void JITHelperSettle(void) {
    attempt++;
}

void JITHelperStop(void) {
    attempt++;
    if (request) [helper cancelExtensionRequestWithIdentifier:request];
    request = nil;
}

void JITHelperStart(void (^failed)(NSString *)) {
    JITHelperStop();
    NSUInteger current = attempt;
    void (^fail)(NSString *) = ^(NSString *message) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (current == attempt) failed(message);
        });
    };

    if (!getEntitlementValue(@"get-task-allow")) return fail(localize(@"jit.error.task_allow", nil));
    NSData *pairing = JITPairingData();
    if (!pairing) return fail(localize(@"jit.error.no_pairing", nil));
    NSError *error;
    helper = findHelper(&error);
    if (!helper) return fail(error.localizedDescription ?: localize(@"jit.error.no_helper", nil));

    NSData *script;
    if (DeviceHasJITFlags(JIT_FLAG_FORCE_MIRRORED | JIT_FLAG_HAS_TXM)) {
        script = [NSData dataWithContentsOfFile:[NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"UniversalJIT26.js"]];
        if (!script) return fail(localize(@"jit.error.no_script", nil));
    }
    NSExtensionItem *item = [NSExtensionItem new];
    item.userInfo = @{
        @"pid": @(getpid()),
        @"pairing": pairing,
        @"script": [script base64EncodedStringWithOptions:0] ?: @""
    };

    [helper setRequestCancellationBlock:^(NSUUID *uuid, NSError *reason) {
        NSLog(@"[JITHelper] failed: %@", reason.localizedDescription);
        fail(reason.localizedDescription);
    }];
    [helper setRequestInterruptionBlock:^(NSUUID *uuid) {
        NSLog(@"[JITHelper] interrupted");
        fail(localize(@"jit.error.stopped", nil));
    }];
    [helper setRequestCompletionBlock:^(NSUUID *uuid, NSArray *items) {
        for (NSExtensionItem *result in items) {
            NSLog(@"[JITHelper] finished: %@", [result.userInfo[@"log"] componentsJoinedByString:@" | "]);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!isJITEnabled(false)) fail(localize(@"jit.error.stopped", nil));
        });
    }];
    NSExtension *started = helper;
    [helper beginExtensionRequestWithInputItems:@[item] completion:^(NSUUID *uuid) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!uuid) fail(localize(@"jit.error.stopped", nil));
            else if (current == attempt) request = uuid;
            else [started cancelExtensionRequestWithIdentifier:uuid];
        });
    }];
}
