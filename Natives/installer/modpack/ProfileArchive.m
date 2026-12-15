#import "ProfileArchive.h"
#import "PLProfiles.h"
#import "UnzipKit.h"
#import "utils.h"
#import "ios_uikit_bridge.h"
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/stat.h>

@interface ProfileArchive ()
@property(nonatomic, weak) UIViewController *presenter;
@property NSString *source, *temporary, *filename;
@property NSDictionary *inventory;
@property NSProgress *progress;
@property BOOL shared;
@property NSUInteger fileCount;
@property int64_t bytes;
@end

@implementation ProfileArchive

static NSError *ArchiveError(NSString *key) {
    return [NSError errorWithDomain:@"ProfileArchive" code:1 userInfo:@{NSLocalizedDescriptionKey:localize(key, nil)}];
}

- (void)cleanup {
    if (self.temporary) [NSFileManager.defaultManager removeItemAtPath:self.temporary error:nil];
    self.temporary = nil;
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller { [self cleanup]; }
- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls { [self cleanup]; }

- (void)exportProfile:(NSDictionary *)profile from:(UIViewController *)presenter {
    self.presenter = presenter;
    NSString *root = [@(getenv("GAME_DIR")) stringByResolvingSymlinksInPath];
    NSString *game = [profile[@"gameDir"] length] ? profile[@"gameDir"] : @".";
    self.source = [[[root stringByAppendingPathComponent:game] stringByStandardizingPath] stringByResolvingSymlinksInPath];
    self.shared = [self.source isEqual:root];
    if (!self.source.length || (!self.shared && ![self.source hasPrefix:[root stringByAppendingString:@"/"]]) || game.isAbsolutePath) {
        showDialog(localize(@"Error", nil), localize(@"backup.outside", nil));
        return;
    }
    for (NSDictionary *other in PLProfiles.current.profiles.allValues) {
        if (other == profile) continue;
        NSString *dir = [[[root stringByAppendingPathComponent:other[@"gameDir"] ?: @"."] stringByStandardizingPath] stringByResolvingSymlinksInPath];
        if ([dir isEqual:self.source] || [dir hasPrefix:[self.source stringByAppendingString:@"/"]]) self.shared = YES;
    }
    NSString *stem = [[profile[@"name"] componentsSeparatedByCharactersInSet:
        [NSCharacterSet characterSetWithCharactersInString:@"/\\:"]] componentsJoinedByString:@"_"];
    if (!stem.length || [stem hasPrefix:@"."] || [stem lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 200) stem = @"Amethyst";
    self.filename = [stem stringByAppendingString:@".zip"];
    self.progress = [NSProgress progressWithTotalUnitCount:1];
    [self runStep:NO];
}

// Record directories as well as files. Reject links and special entries rather than
// copying data outside this instance or silently dropping part of the backup.
- (NSDictionary *)scan:(NSError **)error {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableDictionary *snapshot = [NSMutableDictionary dictionary];
    NSMutableArray *pending = [NSMutableArray arrayWithObject:@""];
    int64_t total = 0;
    NSUInteger count = 0;
    while (pending.count) @autoreleasepool {
        NSString *folder = pending.lastObject;
        [pending removeLastObject];
        NSString *dir = [self.source stringByAppendingPathComponent:folder];
        NSArray *children = [fm contentsOfDirectoryAtPath:dir error:error];
        if (!children) return nil;
        for (NSString *name in children) @autoreleasepool {
            if (self.progress.cancelled) return nil;
            NSString *key = folder.length ? [folder stringByAppendingPathComponent:name] : name;
            NSString *path = [self.source stringByAppendingPathComponent:key];
            NSDictionary *attrs = [fm attributesOfItemAtPath:path error:error];
            if (!attrs) return nil;
            BOOL directory = [attrs[NSFileType] isEqual:NSFileTypeDirectory];
            if ((!directory && ![attrs[NSFileType] isEqual:NSFileTypeRegular]) || [key containsString:@"\\"] ||
                ![path.stringByResolvingSymlinksInPath hasPrefix:[self.source stringByAppendingString:@"/"]]) {
                *error = [NSError errorWithDomain:@"ProfileArchive" code:2 userInfo:@{NSLocalizedDescriptionKey:
                    [NSString stringWithFormat:localize(@"backup.unsupported", nil), key]}];
                return nil;
            }
            if (directory) {
                [pending addObject:key];
                key = [key stringByAppendingString:@"/"];
            } else {
                total += [attrs[NSFileSize] longLongValue];
                count++;
            }
            snapshot[key] = @[directory ? @0 : attrs[NSFileSize], attrs[NSFileModificationDate], attrs[NSFileSystemFileNumber] ?: @0];
        }
    }
    if (!self.inventory) {
        self.bytes = total;
        self.fileCount = count;
        self.progress.totalUnitCount = total + snapshot.count + 1;
    }
    return snapshot;
}

- (BOOL)writeEntry:(NSString *)key zip:(UZKArchive *)zip error:(NSError **)error {
    NSArray *info = self.inventory[key];
    if ([key hasSuffix:@"/"]) return [zip writeData:[NSData data] filePath:key error:error];
    NSString *path = [self.source stringByAppendingPathComponent:key];
    return [zip writeIntoBuffer:key fileDate:info[1] error:error block:^BOOL(BOOL (^writeChunk)(const void *, unsigned int), NSError **failure) {
        int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
        if (fd < 0) {
            *failure = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:@{NSFilePathErrorKey:path}];
            return NO;
        }
        struct stat st;
        BOOL ok = fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_size == [info[0] longLongValue] &&
            st.st_ino == [info[2] unsignedLongLongValue];
        uint8_t buffer[32768];
        int64_t remaining = [info[0] longLongValue];
        while (ok && remaining > 0 && !self.progress.cancelled) {
            ssize_t n = read(fd, buffer, sizeof(buffer));
            if (n < 0 && errno == EINTR) continue;
            ok = n > 0 && n <= remaining && writeChunk(buffer, (unsigned int)n);
            if (ok) {
                remaining -= n;
                self.progress.completedUnitCount += n;
            }
        }
        close(fd);
        if (!ok || remaining || self.progress.cancelled) {
            *failure = ArchiveError(@"backup.changed");
            return NO;
        }
        return YES;
    }];
}

- (BOOL)writeZip:(NSString *)path error:(NSError **)error {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSDictionary *space = [fm attributesOfFileSystemForPath:self.temporary error:error];
    if (!space) return NO;
    if ([space[NSFileSystemFreeSize] longLongValue] < self.bytes + self.bytes/100 + 1024*self.inventory.count + (1<<20)) {
        *error = ArchiveError(@"backup.space");
        return NO;
    }
    UZKArchive *zip = [[UZKArchive alloc] initWithPath:path error:error];
    if (!zip) return NO;
    for (NSString *key in [self.inventory.allKeys sortedArrayUsingSelector:@selector(compare:)]) @autoreleasepool {
        if (self.progress.cancelled || ![self writeEntry:key zip:zip error:error]) return NO;
        self.progress.completedUnitCount++;
    }
    zip = [[UZKArchive alloc] initWithPath:path error:error];
    NSArray *entries = [zip listFileInfo:error];
    if (!entries || entries.count != self.inventory.count) return NO;
    NSMutableSet *expected = [NSMutableSet setWithArray:self.inventory.allKeys];
    for (UZKFileInfo *entry in entries) {
        if (self.progress.cancelled || ![expected containsObject:entry.filename] ||
            entry.uncompressedSize != [self.inventory[entry.filename][0] unsignedLongLongValue]) return NO;
        [expected removeObject:entry.filename];
    }
    if (![self.inventory isEqual:[self scan:error]]) {
        if (!*error) *error = ArchiveError(@"backup.changed");
        return NO;
    }
    self.progress.completedUnitCount++;
    return YES;
}

- (void)runStep:(BOOL)writing {
    UIAlertController *busy = [UIAlertController alertControllerWithTitle:localize(@"backup.title", nil)
        message:localize(writing ? @"backup.writing" : @"backup.scan", nil) preferredStyle:UIAlertControllerStyleAlert];
    [busy addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil) style:UIAlertActionStyleCancel handler:^(UIAlertAction *a) {
        [self.progress cancel];
    }]];
    [self.presenter presentViewController:busy animated:YES completion:^{
        NSTimer *timer = [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *t) {
            if (writing) busy.message = [NSString stringWithFormat:@"%@ %.0f%%", localize(@"backup.writing", nil), 100*self.progress.fractionCompleted];
        }];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSError *error;
            BOOL ok;
            NSString *output;
            if (writing) {
                self.temporary = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
                output = [self.temporary stringByAppendingPathComponent:self.filename];
                ok = [NSFileManager.defaultManager createDirectoryAtPath:self.temporary withIntermediateDirectories:NO attributes:nil error:&error] &&
                    [self writeZip:output error:&error];
            } else {
                self.inventory = [self scan:&error];
                ok = self.inventory.count > 0;
                if (!ok && !error) error = ArchiveError(@"backup.empty");
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                [timer invalidate];
                if (self.progress.cancelled || !self.presenter) { [self cleanup]; return; }
                [busy dismissViewControllerAnimated:YES completion:^{
                    if (!ok) {
                        [self cleanup];
                        showDialog(localize(@"Error", nil), error.localizedDescription ?: localize(@"pack.integrity", nil));
                    } else if (writing) {
                        UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
                            initForExportingURLs:@[[NSURL fileURLWithPath:output]] asCopy:YES];
                        picker.delegate = self;
                        [self.presenter presentViewController:picker animated:YES completion:nil];
                    } else {
                        [self confirm];
                    }
                }];
            });
        });
    }];
}

- (void)confirm {
    NSString *message = [NSString stringWithFormat:localize(@"backup.preview", nil), self.source, (unsigned long)self.fileCount,
        [NSByteCountFormatter stringFromByteCount:self.bytes countStyle:NSByteCountFormatterCountStyleFile],
        self.shared ? localize(@"backup.shared", nil) : @""];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:localize(@"backup.title", nil) message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil) style:UIAlertActionStyleCancel handler:nil]];
    __weak UIAlertController *weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"backup.title", nil) style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        id<UIViewControllerTransitionCoordinator> transition = weakAlert.transitionCoordinator;
        if (![transition animateAlongsideTransition:nil completion:^(id<UIViewControllerTransitionCoordinatorContext> context) {
            [self runStep:YES];
        }]) dispatch_async(dispatch_get_main_queue(), ^{ [self runStep:YES]; });
    }]];
    [self.presenter presentViewController:alert animated:YES completion:nil];
}
@end
