#import <Foundation/Foundation.h>
@class CurseForgeAPI, MinecraftResourceDownloadTask;

// Both entry points run on the launcher's background install queue.
@interface CurseForgePack : NSObject
+ (void)install:(NSString *)path api:(CurseForgeAPI *)api task:(MinecraftResourceDownloadTask *)task;
+ (void)download:(NSDictionary *)detail index:(NSUInteger)index api:(CurseForgeAPI *)api task:(MinecraftResourceDownloadTask *)task;
@end
