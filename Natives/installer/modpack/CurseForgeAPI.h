#import <Foundation/Foundation.h>
#import "ModpackAPI.h"

@class UIViewController;
@interface CurseForgeAPI : ModpackAPI
+ (BOOL)isConfigured;
+ (void)promptForKeyFrom:(UIViewController *)presenter completion:(void (^)(BOOL saved))completion;
- (NSArray *)packRecords:(NSArray *)ids files:(BOOL)files;
- (NSString *)folderForClass:(NSNumber *)classID;
+ (NSString *)apiKey;
+ (BOOL)setAPIKey:(NSString *)key error:(NSError **)error;
+ (NSDictionary *)searchParameters:(NSDictionary *)filters classID:(NSNumber *)classID offset:(NSUInteger)offset;
+ (NSDictionary *)versionFromFile:(NSDictionary *)file;
@end
