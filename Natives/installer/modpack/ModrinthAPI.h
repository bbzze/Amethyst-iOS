#import <Foundation/Foundation.h>
#import "ModpackAPI.h"

@interface ModrinthAPI : ModpackAPI
- (NSArray<NSString *> *)modCategories;
- (NSArray<NSDictionary *> *)versionsForProject:(NSString *)projectID filters:(NSDictionary *)filters;
- (NSDictionary<NSString *, NSDictionary *> *)versionsForFileHashes:(NSArray<NSString *> *)hashes;

// Bulk lookups, one request for up to 100 items. The single lookups answer from the same cache afterwards.
- (NSDictionary<NSString *, NSDictionary *> *)versionsForIDs:(NSArray<NSString *> *)ids;
- (NSDictionary<NSString *, NSDictionary *> *)projectsForIDs:(NSArray<NSString *> *)ids;
// Latest version for each installed file, nil when the filters are incomplete or the request fails
- (NSDictionary<NSString *, NSDictionary *> *)latestVersionsForFileHashes:(NSArray<NSString *> *)hashes filters:(NSDictionary *)filters;
@end
