#import <UIKit/UIKit.h>

@interface ProfileArchive : NSObject <UIDocumentPickerDelegate>
- (void)exportProfile:(NSDictionary *)profile from:(UIViewController *)presenter;
@end
