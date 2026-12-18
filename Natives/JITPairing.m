#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import "JITPairing.h"
#import "ios_uikit_bridge.h"
#import "utils.h"

static NSString *pairingPath(void) {
    return [NSString stringWithFormat:@"%s/StikJIT/pairingFile.plist", getenv("AME_HOME")];
}

@interface JITPairingPicker : NSObject<UIDocumentPickerDelegate>
@end

@implementation JITPairingPicker
- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSData *data = [NSData dataWithContentsOfURL:urls.firstObject];
    NSDictionary *plist = data ? [NSPropertyListSerialization propertyListWithData:data options:0 format:nil error:nil] : nil;
    if (![plist isKindOfClass:NSDictionary.class] || !plist[@"public_key"] || !plist[@"private_key"] || !plist[@"identifier"]) {
        showDialog(localize(@"Error", nil), localize(@"jit.pairing.invalid", nil));
        return;
    }
    NSError *error;
    [NSFileManager.defaultManager createDirectoryAtPath:pairingPath().stringByDeletingLastPathComponent
        withIntermediateDirectories:YES attributes:nil error:nil];
    if (![data writeToFile:pairingPath() options:NSDataWritingAtomic error:&error]) {
        showDialog(localize(@"Error", nil), error.localizedDescription);
    }
}
@end

BOOL JITPairingExists(void) {
    return [NSFileManager.defaultManager fileExistsAtPath:pairingPath()];
}

NSData *JITPairingData(void) {
    return [NSData dataWithContentsOfFile:pairingPath()];
}

void JITPairingRemove(void) {
    [NSFileManager.defaultManager removeItemAtPath:pairingPath() error:nil];
}

void JITPairingPick(UIViewController *presenter) {
    static JITPairingPicker *delegate;
    if (!delegate) delegate = [JITPairingPicker new];
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initForOpeningContentTypes:@[UTTypeData] asCopy:YES];
    picker.delegate = delegate;
    picker.modalPresentationStyle = UIModalPresentationFormSheet;
    [presenter presentViewController:picker animated:YES completion:nil];
}

void JITPairingShowPrompt(UIViewController *presenter) {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:localize(@"jit.pairing.prompt.title", nil)
        message:localize(@"jit.pairing.prompt.message", nil) preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"jit.pairing.choose", nil) style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        JITPairingPick(presenter);
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"jit.pairing.not_now", nil) style:UIAlertActionStyleCancel handler:nil]];
    [presenter presentViewController:alert animated:YES completion:nil];
}
