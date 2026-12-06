#import <Foundation/Foundation.h>

// Writes to the launcher log (latestlog.txt)
#define ModManagerLog(fmt, ...) do { NSLog(@"[ModManager] " fmt, ##__VA_ARGS__); } while (0)

@interface InstalledModsManager : NSObject
+ (id)persistentObject:(id)object;
// Synchronous filesystem/API work; call on a worker queue.
+ (NSArray<NSDictionary *> *)entriesInDirectory:(NSString *)directory identify:(BOOL)identify error:(NSError **)error;
+ (NSArray<NSDictionary *> *)checkUpdates:(NSArray<NSDictionary *> *)entries filters:(NSDictionary *)filters;
// Same, but also returns the per-project result so it can be cached and re-applied without network access.
+ (NSArray<NSDictionary *> *)checkUpdates:(NSArray<NSDictionary *> *)entries filters:(NSDictionary *)filters catalog:(NSDictionary **)catalog;
+ (NSArray<NSDictionary *> *)applyUpdateCatalog:(NSDictionary *)catalog toEntries:(NSArray<NSDictionary *> *)entries;
+ (NSArray<NSDictionary *> *)planForEntries:(NSArray<NSDictionary *> *)entries requested:(NSArray<NSDictionary *> *)requested filters:(NSDictionary *)filters error:(NSError **)error;
+ (BOOL)setEntry:(NSDictionary *)entry enabled:(BOOL)enabled directory:(NSString *)directory error:(NSError **)error;
+ (BOOL)removeEntry:(NSDictionary *)entry directory:(NSString *)directory error:(NSError **)error;
+ (BOOL)commitPlan:(NSArray<NSDictionary *> *)plan payloads:(NSDictionary<NSString *, id> *)payloads directory:(NSString *)directory error:(NSError **)error;
+ (BOOL)recoverDirectory:(NSString *)directory error:(NSError **)error;
@end
