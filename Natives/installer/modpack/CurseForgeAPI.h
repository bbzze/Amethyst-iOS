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

// Bulk lookups, one request for up to 50 items. The single lookups answer from the same cache afterwards.
- (NSDictionary<NSString *, NSDictionary *> *)projectsForIDs:(NSArray<NSString *> *)ids;
- (NSDictionary<NSString *, NSDictionary *> *)versionsForFileIDs:(NSArray<NSString *> *)ids;
// Newest matching file of each project, nil when the Minecraft version is unknown or a request fails
- (NSDictionary<NSString *, NSDictionary *> *)latestVersionsForProjects:(NSArray<NSString *> *)ids filters:(NSDictionary *)filters;
@end
