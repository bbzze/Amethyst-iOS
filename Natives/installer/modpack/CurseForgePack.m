#import "CurseForgePack.h"
#import "CurseForgeAPI.h"
#import "LauncherPreferences.h"
#import "MinecraftResourceDownloadTask.h"
#import "ModrinthModInstallation.h"
#import "PLProfiles.h"
#import "utils.h"
#import <sys/stat.h>

static NSString *StringValue(id value) {
    return [value isKindOfClass:NSString.class] ? value : @"";
}

static BOOL ValidID(id value) {
    return [value isKindOfClass:NSNumber.class] && [value longLongValue] > 0 &&
        [value longLongValue] <= UINT32_MAX && [value doubleValue] == [value longLongValue] &&
        CFGetTypeID((__bridge CFTypeRef)value) != CFBooleanGetTypeID();
}

static BOOL SafeRelative(NSString *path) {
    if (!path.length || path.isAbsolutePath || [path containsString:@"\\"] ||
        [path rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound) return NO;
    for (NSString *part in [path componentsSeparatedByString:@"/"])
        if (!part.length || [part isEqual:@"."] || [part isEqual:@".."]) return NO;
    return YES;
}

static BOOL VersionToken(NSString *s) {
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
        @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._+-"];
    return SafeRelative(s) && [s rangeOfCharacterFromSet:allowed.invertedSet].location == NSNotFound;
}

@interface CurseForgePack ()
@property CurseForgeAPI *api;
@property MinecraftResourceDownloadTask *task;
@property NSString *root, *stage, *failure, *loaderID, *loaderURL, *minecraft, *loaderTemp, *installerURL;
@property NSURLSession *session;
@property PLProfiles *profiles;
@property int64_t plannedBytes;
@property NSMutableArray<NSString *> *skipped;
@property BOOL prompted;
@property BOOL aborted;
@end

// How many mods download at the same time, from the settings (1 to 10, 6 when it was never set)
static int ParallelDownloads(void) {
    NSInteger value = getPrefInt(@"general.parallel_downloads");
    return value <= 0 ? 6 : (int)MIN(value, 10);
}

@implementation CurseForgePack

+ (void)install:(NSString *)path api:(CurseForgeAPI *)api task:(MinecraftResourceDownloadTask *)task {
    [self run:path url:nil hash:nil size:0 api:api task:task];
}

+ (void)download:(NSDictionary *)detail index:(NSUInteger)i api:(CurseForgeAPI *)api task:(MinecraftResourceDownloadTask *)task {
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    [self run:path url:detail[@"versionUrls"][i] hash:detail[@"versionHashes"][i]
         size:[detail[@"versionSizes"][i] longLongValue] api:api task:task];
}

+ (void)run:(NSString *)path url:(NSString *)url hash:(NSString *)hash size:(int64_t)size
        api:(CurseForgeAPI *)api task:(MinecraftResourceDownloadTask *)task {
    NSAssert(!NSThread.isMainThread, @"Install on a worker queue");
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![task checkAccessWithDialog:YES]) {
        [fm removeItemAtPath:path error:nil];
        return;
    }
    CurseForgePack *pack = [self new];
    pack.api = api;
    pack.skipped = [NSMutableArray array];
    pack.task = task;
    pack.root = [@(getenv("GAME_DIR")) stringByResolvingSymlinksInPath];
    NSURLSessionConfiguration *configuration = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    configuration.HTTPMaximumConnectionsPerHost = ParallelDownloads() + 2;
    pack.session = [NSURLSession sessionWithConfiguration:configuration];
    dispatch_sync(dispatch_get_main_queue(), ^{
        task.canCancelPack = YES;
        // Keep a final unit open until overrides and profile persistence have succeeded.
        task.textProgress.totalUnitCount = task.progress.totalUnitCount;
    });
    NSError *error;
    BOOL ok = (!url || [pack fetch:url to:path hash:hash size:size item:nil]) && [pack unpack:path];
    [pack.session invalidateAndCancel];
    if (!ok) [pack discardIfEmpty];
    [fm removeItemAtPath:path error:nil]; // Files picker supplied a private copy.
    if (pack.loaderTemp) [fm removeItemAtPath:pack.loaderTemp error:nil];
    dispatch_async(dispatch_get_main_queue(), ^{
        NSLog(@"[CurseForge] Finishing import, success: %d", ok);
        task.canCancelPack = NO;
        if (ok) {
            if (pack.skipped.count) {
                task.skippedPackReport = [NSString stringWithFormat:localize(@"pack.skipped.summary", nil),
                    pack.profiles.selectedProfileName, (unsigned long)pack.skipped.count,
                    [pack.skipped componentsJoinedByString:@"\n\n"]];
            }
            task.progress.completedUnitCount = task.progress.totalUnitCount;
        }
        else if (task.progress.cancelled) task.handleError();
        else [task finishDownloadWithErrorString:pack.failure ?: error.localizedDescription ?: localize(@"pack.invalid", nil)];
    });
}

// Several downloads report at once, so the first failure wins and stops the rest
- (BOOL)fail:(NSString *)message {
    @synchronized (self) {
        if (!self.failure) self.failure = message;
        self.aborted = YES;
    }
    return NO;
}

- (void)addProgress:(int64_t)units {
    @synchronized (self) {
        self.task.progress.completedUnitCount += units;
    }
}

// The pack is installed straight into its final folder. A visible marker file (install-in-progress.txt) with the pack identity keeps an
// interrupted install resumable, and it is removed once the profile is saved.
- (BOOL)prepareFolder:(NSString *)name identity:(NSString *)identity {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *base = [self.root stringByAppendingPathComponent:@"custom_gamedir"];
    NSError *error;
    if (![fm createDirectoryAtPath:base withIntermediateDirectories:YES attributes:nil error:&error] ||
        ![base.stringByResolvingSymlinksInPath isEqual:base])
        return [self fail:error.localizedDescription ?: localize(@"pack.invalid", nil)];

    NSMutableString *safe = [NSMutableString string];
    for (NSUInteger i = 0; i < name.length && safe.length < 60; i++) {
        unichar c = [name characterAtIndex:i];
        BOOL plain = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '.';
        [safe appendString:plain ? [NSString stringWithCharacters:&c length:1] : @"_"];
    }
    while ([safe hasPrefix:@"."]) [safe deleteCharactersInRange:NSMakeRange(0, 1)];
    if (!safe.length) [safe setString:@"modpack"];

    for (NSUInteger n = 1; n < 1000; n++) {
        NSString *folder = n == 1 ? safe : [NSString stringWithFormat:@"%@-%lu", safe, (unsigned long)n];
        NSString *path = [base stringByAppendingPathComponent:folder];
        NSString *marker = [path stringByAppendingPathComponent:@"install-in-progress.txt"];
        NSString *hiddenMarker = [path stringByAppendingPathComponent:@".pack-install"];
        BOOL isDirectory = NO;
        if (![fm fileExistsAtPath:path isDirectory:&isDirectory]) {
            if (![fm createDirectoryAtPath:path withIntermediateDirectories:NO attributes:nil error:&error] ||
                ![identity writeToFile:marker atomically:YES encoding:NSUTF8StringEncoding error:&error])
                return [self fail:error.localizedDescription ?: localize(@"pack.invalid", nil)];
            self.stage = path;
            return YES;
        }
        NSString *existing = nil;
        if (isDirectory) {
            existing = [NSString stringWithContentsOfFile:marker encoding:NSUTF8StringEncoding error:nil] ?:
                [NSString stringWithContentsOfFile:hiddenMarker encoding:NSUTF8StringEncoding error:nil];
        }
        if ([existing isEqual:identity]) {
            NSLog(@"[CurseForge] Resuming an interrupted install in %@", folder);
            // Earlier builds used a hidden marker that the Files app can't show
            [identity writeToFile:marker atomically:YES encoding:NSUTF8StringEncoding error:nil];
            [fm removeItemAtPath:hiddenMarker error:nil];
            self.stage = path;
            return YES;
        }
    }
    return [self fail:localize(@"pack.invalid", nil)];
}

// Keep whatever was downloaded so a retry can continue, only remove a folder with nothing in it
- (void)discardIfEmpty {
    if (!self.stage) return;
    NSFileManager *fm = NSFileManager.defaultManager;
    if ([fm contentsOfDirectoryAtPath:self.stage error:nil].count <= 1) [fm removeItemAtPath:self.stage error:nil];
}

// Only the background worker waits. UIKit and URL session callbacks remain free to run.
- (BOOL)requestKey {
    dispatch_semaphore_t answered = dispatch_semaphore_create(0);
    __block BOOL accepted = NO;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *vc = self.task.packPresenter;
        while (vc.presentedViewController && !vc.presentedViewController.isBeingDismissed) vc = vc.presentedViewController;
        void (^reply)(BOOL) = ^(BOOL yes) {
            accepted = yes;
            dispatch_semaphore_signal(answered);
        };
        if (!vc.view.window || self.task.progress.cancelled || [vc isKindOfClass:UIAlertController.class]) {
            reply(NO);
        } else {
            [CurseForgeAPI promptForKeyFrom:vc completion:reply];
        }
    });
    if (dispatch_semaphore_wait(answered, dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_SEC)) || !accepted)
        [self.task.progress cancel];
    return !self.task.progress.cancelled;
}

- (void)skip:(NSString *)item reason:(NSString *)reason {
    NSString *line = [NSString stringWithFormat:@"%@\n%@", item, reason];
    @synchronized (self.skipped) {
        [self.skipped addObject:line];
    }
    NSLog(@"[CurseForge] Skipped: %@", line);
}

- (BOOL)fetch:(NSString *)address to:(NSString *)path hash:(NSString *)hash size:(int64_t)size item:(NSString *)item {
    return [self fetch:address to:path hash:hash size:size item:item attempt:0];
}

- (BOOL)fetch:(NSString *)address to:(NSString *)path hash:(NSString *)hash size:(int64_t)size item:(NSString *)item attempt:(int)attempt {
    NSURL *url = [NSURL URLWithString:address];
    if (self.task.progress.cancelled || self.aborted || ![url.scheme isEqual:@"https"] || !url.host.length ||
        (hash && hash.length != 40)) return NO;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSError *error;
    if (![fm createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:&error])
        return [self fail:error.localizedDescription];
    if ([fm fileExistsAtPath:path]) {
        // Left over from an interrupted install, keep it when it is intact
        if (hash && [[ModrinthModInstallation sha1ForFile:path error:nil] isEqual:hash.lowercaseString]) {
            [self addProgress:MAX(size, 1)];
            return !self.task.progress.cancelled;
        }
        [fm removeItemAtPath:path error:nil];
    }
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block NSError *networkError;
    __block BOOL saved = NO;
    __block NSInteger status = 0;
    NSURLSessionDownloadTask *download = [self.session downloadTaskWithURL:url completionHandler:^(NSURL *temp, NSURLResponse *response, NSError *err) {
        networkError = err;
        status = [(NSHTTPURLResponse *)response statusCode];
        if (!err && temp && status == 200 && [response.URL.scheme isEqual:@"https"])
            saved = [fm moveItemAtURL:temp toURL:[NSURL fileURLWithPath:path] error:&networkError];
        dispatch_semaphore_signal(done);
    }];
    int64_t units = MAX(size, 1);
    if (units > INT64_MAX - self.task.progress.totalUnitCount) return NO;
    dispatch_sync(dispatch_get_main_queue(), ^{
        [self.task.fileList addObject:path.lastPathComponent];
        [self.task.progressList addObject:download.progress];
        if (!self.plannedBytes) {
            self.task.textProgress.totalUnitCount += units;
            self.task.progress.totalUnitCount += units;
        }
    });
    [download resume];
    int64_t previous = 0;
    while (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC))) {
        if (self.task.progress.cancelled || self.aborted) [download cancel];
        int64_t bytes = MIN(units, download.countOfBytesReceived);
        if (bytes > previous) {
            [self addProgress:bytes - previous];
            previous = bytes;
        }
    }
    if (self.task.progress.cancelled || self.aborted) return NO;
    NSString *actual = saved && hash ? [ModrinthModInstallation sha1ForFile:path error:&error] : nil;
    if (!saved || (hash && ![actual isEqual:hash.lowercaseString])) {
        NSString *reason = networkError.localizedDescription ?: error.localizedDescription ?: localize(@"pack.integrity", nil);
        if (status && status != 200) reason = [NSString stringWithFormat:@"HTTP %ld", (long)status];
        // Many downloads at once can hit a busy or rate limiting server, try those again before giving up
        NSInteger code = networkError.code;
        BOOL transient = status == 429 || status >= 500 || ([networkError.domain isEqual:NSURLErrorDomain] &&
            (code == NSURLErrorTimedOut || code == NSURLErrorNetworkConnectionLost || code == NSURLErrorCannotConnectToHost));
        if (item && transient && attempt < 2) {
            [fm removeItemAtPath:path error:nil];
            [self addProgress:-previous];
            [NSThread sleepForTimeInterval:1.5 * (attempt + 1)];
            return [self fetch:address to:path hash:hash size:size item:item attempt:attempt + 1];
        }
        // The archive, loader and local storage must succeed. Only individual content is optional here.
        BOOL storageFailure = error || (networkError && (![networkError.domain isEqual:NSURLErrorDomain] ||
            networkError.code == NSURLErrorCannotWriteToFile || networkError.code == NSURLErrorCannotCreateFile));
        if (!item || storageFailure)
            return [self fail:[NSString stringWithFormat:@"%@ — %@", path.lastPathComponent, reason]];
        if (saved && ![fm removeItemAtPath:path error:&error]) return [self fail:error.localizedDescription];
        [self skip:item reason:reason];
    }
    // Account for skipped bytes too. The final unit stays reserved until profile commit.
    [self addProgress:units - previous];
    return !self.task.progress.cancelled;
}

- (BOOL)resolveLoader:(NSDictionary *)mc {
    if (![mc isKindOfClass:NSDictionary.class] || !VersionToken(StringValue(mc[@"version"])) ||
        ![mc[@"modLoaders"] isKindOfClass:NSArray.class]) return NO;
    self.minecraft = mc[@"version"];
    NSString *primary = nil;
    for (id loader in mc[@"modLoaders"]) {
        if (![loader isKindOfClass:NSDictionary.class] || !VersionToken(StringValue(loader[@"id"]))) return NO;
        if ([loader[@"primary"] isEqual:@YES] || [mc[@"modLoaders"] count] == 1) {
            if (primary) return NO;
            primary = loader[@"id"];
        }
    }
    if (![mc[@"modLoaders"] count]) {
        self.loaderID = self.minecraft;
        return YES;
    }
    NSRange dash = [primary rangeOfString:@"-"];
    if (!primary || dash.location == NSNotFound) return NO;
    NSString *kind = [primary substringToIndex:dash.location].lowercaseString;
    NSString *version = [primary substringFromIndex:NSMaxRange(dash)];
    if (!VersionToken(version)) return NO;
    if ([kind isEqual:@"fabric"] || [kind isEqual:@"quilt"]) {
        NSDictionary *dep = [ModpackUtils infoForDependencies:@{@"minecraft":self.minecraft, [kind stringByAppendingString:@"-loader"]:version}];
        self.loaderID = dep[@"id"];
        self.loaderURL = dep[@"json"];
        return self.loaderID.length && self.loaderURL.length;
    }
    if ([kind isEqual:@"forge"] || [kind isEqual:@"neoforge"]) {
        NSDictionary *dep = [ModpackUtils infoForDependencies:@{@"minecraft":self.minecraft, kind:version}];
        NSString *versions = [self.root stringByAppendingPathComponent:@"versions"];
        for (NSString *candidate in [NSFileManager.defaultManager contentsOfDirectoryAtPath:versions error:nil]) {
            if (![candidate isEqual:dep[@"id"]] && ![candidate isEqual:primary] && ![candidate isEqual:[NSString stringWithFormat:@"%@-%@", self.minecraft, primary]]) continue;
            NSString *json = [NSString stringWithFormat:@"%@/%@/%@.json", versions, candidate, candidate];
            NSDictionary *profile = parseJSONFromFile(json);
            if ([profile isKindOfClass:NSDictionary.class] && [profile[@"id"] isEqual:candidate] && [profile[@"inheritsFrom"] isEqual:self.minecraft]) {
                self.loaderID = candidate;
                return YES;
            }
        }
        // Not installed yet, so install it after the pack is saved
        self.loaderID = dep[@"id"];
        self.installerURL = dep[@"installer"];
        return YES;
    }
    return [self fail:[NSString stringWithFormat:localize(@"pack.loader", nil), primary, self.minecraft]];
}

- (NSDictionary *)records:(NSArray *)ids files:(BOOL)files {
    NSMutableDictionary *found = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < ids.count; i += 50) {
        if (self.task.progress.cancelled) return nil;
        NSArray *batch = [ids subarrayWithRange:NSMakeRange(i, MIN(50, ids.count-i))];
        NSArray *records = [self.api packRecords:batch files:files];
        if (!records) {
            NSInteger code = self.api.lastHTTPStatus;
            if ((code == 401 || code == 403) && !self.prompted) {
                self.prompted = YES;
                if ([self requestKey]) records = [self.api packRecords:batch files:files];
            }
            if (!records) {
                self.failure = self.api.lastError.localizedDescription;
                return nil;
            }
        }
        for (id row in records) {
            if (![row isKindOfClass:NSDictionary.class] || !ValidID(row[@"id"]) || ![batch containsObject:row[@"id"]]) return nil;
            found[row[@"id"]] = row;
        }
    }
    return found;
}

- (BOOL)installFiles:(NSArray *)files {
    if (![files isKindOfClass:NSArray.class] || files.count > 10000) return NO;
    if (!files.count) return YES;
    NSMutableOrderedSet *projects = [NSMutableOrderedSet orderedSet], *ids = [NSMutableOrderedSet orderedSet];
    for (id entry in files) {
        if (![entry isKindOfClass:NSDictionary.class] || !ValidID(entry[@"projectID"]) || !ValidID(entry[@"fileID"]) ||
            [ids containsObject:entry[@"fileID"]] || (entry[@"required"] && ![entry[@"required"] isKindOfClass:NSNumber.class])) return NO;
        [projects addObject:entry[@"projectID"]];
        [ids addObject:entry[@"fileID"]];
    }
    if (!CurseForgeAPI.isConfigured) {
        self.prompted = YES;
        if (![self requestKey]) return NO;
    }
    NSDictionary *metadata = [self records:ids.array files:YES];
    if (!metadata) return NO;
    NSDictionary *mods = [self records:projects.array files:NO];
    if (!mods) return NO;
    NSMutableArray *jobs = [NSMutableArray array];
    NSMutableSet *paths = [NSMutableSet set];
    for (NSDictionary *entry in files) {
        NSNumber *pid = entry[@"projectID"], *fid = entry[@"fileID"];
        NSDictionary *mod = mods[pid], *raw = metadata[fid];
        NSDictionary *version = [CurseForgeAPI versionFromFile:raw];
        NSDictionary *file = [version[@"files"] firstObject];
        NSString *name = StringValue(file[@"filename"]);
        NSString *folder = mod ? [self.api folderForClass:mod[@"classId"]] : nil;
        NSString *ext = [folder isEqual:@"mods"] ? @"jar" : @"zip";
        NSString *project = StringValue(mod[@"name"]);
        NSString *website = [mod[@"links"] isKindOfClass:NSDictionary.class] ? StringValue(mod[@"links"][@"websiteUrl"]) : @"";
        NSURL *site = [NSURL URLWithString:website];
        BOOL knownSite = [site.scheme isEqual:@"https"] && ([site.host isEqual:@"www.curseforge.com"] || [site.host isEqual:@"curseforge.com"]);
        NSString *link = knownSite ? [[site URLByAppendingPathComponent:@"files"] URLByAppendingPathComponent:fid.stringValue].absoluteString :
            [NSString stringWithFormat:@"https://www.curseforge.com/projects/%@", pid];
        NSString *destination = folder && SafeRelative(name) && ![name containsString:@"/"] ?
            [folder stringByAppendingPathComponent:name] : (folder ?: @"");
        NSString *kind = localize([entry[@"required"] isEqual:@NO] ? @"pack.skipped.optional" : @"pack.skipped.required", nil);
        NSString *item = [NSString stringWithFormat:@"%@ · %@ (%@ / %@)\n%@%@%@", kind,
            project.length ? project : (name.length ? name : @"CurseForge"), pid, fid,
            destination, destination.length ? @"\n" : @"", link];
        NSURL *url = [NSURL URLWithString:StringValue(file[@"url"])];
        if (![mod[@"gameId"] isEqual:@432] || ![raw[@"modId"] isEqual:pid] || !folder ||
            [version[@"downloadUnavailable"] boolValue] || !SafeRelative(name) || [name containsString:@"/"] ||
            ![url.scheme isEqual:@"https"] || !url.host.length ||
            ![name.pathExtension.lowercaseString isEqual:ext] || [file[@"hashes"][@"sha1"] length] != 40) {
            [self skip:item reason:localize(@"pack.skipped.unavailable", nil)];
            continue;
        }
        NSString *relative = [folder stringByAppendingPathComponent:name];
        if ([paths containsObject:relative.lowercaseString]) return NO;
        [paths addObject:relative.lowercaseString];
        [jobs addObject:@{@"file":file, @"path":relative, @"item":item}];
    }
    for (NSDictionary *job in jobs) {
        int64_t size = MAX(1, [job[@"file"][@"size"] longLongValue]);
        if (size >= INT64_MAX - self.plannedBytes - self.task.progress.totalUnitCount) return NO;
        self.plannedBytes += size;
    }
    if (self.plannedBytes) {
        self.task.textProgress.totalUnitCount += self.plannedBytes;
        self.task.progress.totalUnitCount += self.plannedBytes;
    }
    // Start the biggest files first so they don't hold up the end
    NSArray *ordered = [jobs sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        int64_t first = [a[@"file"][@"size"] longLongValue], second = [b[@"file"][@"size"] longLongValue];
        return first < second ? NSOrderedDescending : first > second ? NSOrderedAscending : NSOrderedSame;
    }];
    dispatch_semaphore_t slots = dispatch_semaphore_create(ParallelDownloads());
    dispatch_group_t group = dispatch_group_create();
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    for (NSDictionary *job in ordered) {
        dispatch_semaphore_wait(slots, DISPATCH_TIME_FOREVER);
        if (self.aborted || self.task.progress.cancelled) {
            dispatch_semaphore_signal(slots);
            break;
        }
        dispatch_group_async(group, queue, ^{
            @autoreleasepool {
                NSDictionary *file = job[@"file"];
                if (![self fetch:file[@"url"] to:[self.stage stringByAppendingPathComponent:job[@"path"]]
                           hash:file[@"hashes"][@"sha1"] size:[file[@"size"] longLongValue] item:job[@"item"]])
                    self.aborted = YES;
            }
            dispatch_semaphore_signal(slots);
        });
    }
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
    if (self.aborted || self.task.progress.cancelled) return NO;
    self.plannedBytes = 0;
    return YES;
}

- (BOOL)extract:(UZKArchive *)zip entries:(NSArray *)entries folder:(NSString *)folder {
    if (!SafeRelative(folder)) return NO;
    NSString *prefix = [folder stringByAppendingString:@"/"];
    NSFileManager *fm = NSFileManager.defaultManager;
    for (UZKFileInfo *entry in entries) @autoreleasepool {
        if (self.task.progress.cancelled) return NO;
        if (![entry.filename hasPrefix:prefix] || [entry.filename isEqual:prefix]) continue;
        NSString *relative = [entry.filename substringFromIndex:prefix.length];
        NSString *target = [self.stage stringByAppendingPathComponent:relative];
        NSError *error;
        if (![fm createDirectoryAtPath:entry.isDirectory ? target : target.stringByDeletingLastPathComponent
           withIntermediateDirectories:YES attributes:nil error:&error]) return [self fail:error.localizedDescription];
        if (entry.isDirectory) continue;
        NSOutputStream *out = [NSOutputStream outputStreamToFileAtPath:target append:NO];
        [out open];
        __block uint64_t written = 0;
        __block BOOL failed = NO;
        BOOL ok = [zip extractBufferedDataFromFile:entry.filename error:&error action:^(NSData *chunk, CGFloat fraction) {
            if (failed || self.task.progress.cancelled || chunk.length > entry.uncompressedSize-written) { failed = YES; return; }
            const uint8_t *bytes = chunk.bytes;
            for (NSUInteger offset = 0; offset < chunk.length;) {
                NSInteger n = [out write:bytes+offset maxLength:chunk.length-offset];
                if (n <= 0) { failed = YES; return; }
                offset += n;
                written += n;
            }
        }];
        NSError *streamError = out.streamError;
        [out close];
        if (!ok || failed || streamError || written != entry.uncompressedSize || ![fm fileExistsAtPath:target])
            return [self fail:error.localizedDescription ?: streamError.localizedDescription ?: localize(@"pack.integrity", nil)];
    }
    return YES;
}

- (BOOL)unpack:(NSString *)path {
    NSError *error;
    UZKArchive *zip = [[UZKArchive alloc] initWithPath:path error:&error];
    NSArray *entries = [zip listFileInfo:&error];
    if (!entries || entries.count > 100000) return [self fail:error.localizedDescription];
    NSMutableSet *seen = [NSMutableSet set];
    uint64_t remaining = 8ULL << 30;
    for (UZKFileInfo *entry in entries) {
        NSString *name = entry.filename;
        if (entry.isDirectory && [name hasSuffix:@"/"]) name = [name substringToIndex:name.length-1];
        NSString *key = name.precomposedStringWithCanonicalMapping.lowercaseString;
        if (!SafeRelative(name) || [seen containsObject:key] || entry.isEncryptedWithPassword ||
            S_ISLNK(entry.posixPermissions) || entry.uncompressedSize > remaining ||
            ([key isEqual:@"manifest.json"] && entry.uncompressedSize > (4 << 20))) return NO;
        remaining -= entry.uncompressedSize;
        [seen addObject:key];
    }
    if (![seen containsObject:@"manifest.json"] || [seen containsObject:@"modrinth.index.json"]) return NO;
    NSData *data = [zip extractDataFromFile:@"manifest.json" error:&error];
    id manifest = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:&error] : nil;
    if (![manifest isKindOfClass:NSDictionary.class] || ![manifest[@"manifestType"] isEqual:@"minecraftModpack"] ||
        ![manifest[@"manifestVersion"] isEqual:@1]) return NO;
    NSString *name = [StringValue(manifest[@"name"]) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSString *folder = StringValue(manifest[@"overrides"] ?: @"overrides");
    if (!name.length || !SafeRelative(folder) || ![self resolveLoader:manifest[@"minecraft"]]) return NO;
    NSString *identity = [NSString stringWithFormat:@"%@\n%@\n%@", name, StringValue(manifest[@"version"]), self.loaderID];
    if (![self prepareFolder:name identity:identity]) return NO;
    if (![self installFiles:manifest[@"files"]]) return NO;
    NSLog(@"[CurseForge] Content downloaded");
    if (![self extract:zip entries:entries folder:folder]) return NO;
    NSLog(@"[CurseForge] Overrides extracted");
    NSString *loaderPath = [NSString stringWithFormat:@"%@/versions/%@/%@.json", self.root, self.loaderID, self.loaderID];
    if (self.loaderURL) {
        NSString *source = loaderPath;
        if (![NSFileManager.defaultManager fileExistsAtPath:loaderPath]) {
            self.loaderTemp = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
            if (![self fetch:self.loaderURL to:self.loaderTemp hash:nil size:0 item:nil]) return NO;
            source = self.loaderTemp;
        }
        NSDictionary *loader = parseJSONFromFile(source);
        if (![loader isKindOfClass:NSDictionary.class] || ![loader[@"id"] isEqual:self.loaderID] ||
            ![loader[@"inheritsFrom"] isEqual:self.minecraft]) return [self fail:localize(@"pack.integrity", nil)];
    }
    if (self.task.progress.cancelled) return NO;
    __block BOOL saved = NO;
    dispatch_sync(dispatch_get_main_queue(), ^{
        if (self.task.progress.cancelled) return;
        self.profiles = PLProfiles.current;
        if (![[self.profiles.profilePath.stringByDeletingLastPathComponent stringByResolvingSymlinksInPath] isEqual:self.root]) {
            self.failure = localize(@"pack.instance", nil);
            return;
        }
        self.task.canCancelPack = NO;
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *base = [self.root stringByAppendingPathComponent:@"custom_gamedir"];
        NSError *failure;
        if (![fm createDirectoryAtPath:base withIntermediateDirectories:YES attributes:nil error:&failure] ||
            ![base.stringByResolvingSymlinksInPath isEqual:base]) { self.failure = failure.localizedDescription; return; }
        NSString *title = name;
        for (NSUInteger n = 2; self.profiles.profiles[title]; n++) title = [NSString stringWithFormat:@"%@ (%lu)", name, (unsigned long)n];
        NSString *relative = [@"./custom_gamedir/" stringByAppendingString:self.stage.lastPathComponent];
        NSString *destination = self.stage;
        NSLog(@"[CurseForge] Saving profile");
        BOOL addedLoader = NO;
        if (self.loaderTemp) {
            NSString *dir = loaderPath.stringByDeletingLastPathComponent;
            addedLoader = [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:&failure] &&
                [dir.stringByResolvingSymlinksInPath isEqual:dir] && [fm moveItemAtPath:self.loaderTemp toPath:loaderPath error:&failure];
            if (!addedLoader) {
                self.failure = failure.localizedDescription;
                return;
            }
        }
        NSMutableDictionary *updated = self.profiles.profileDict.mutableCopy;
        NSMutableDictionary *profiles = self.profiles.profiles.mutableCopy;
        profiles[title] = [@{@"name":title, @"gameDir":relative, @"lastVersionId":self.loaderID, @"icon":@""} mutableCopy];
        updated[@"profiles"] = profiles;
        updated[@"selectedProfile"] = title;
        failure = saveJSONToFile(updated, self.profiles.profilePath);
        if (failure) {
            if (addedLoader) [fm removeItemAtPath:loaderPath error:nil];
            self.failure = failure.localizedDescription;
            return;
        }
        [fm removeItemAtPath:[destination stringByAppendingPathComponent:@"install-in-progress.txt"] error:nil];
        [fm removeItemAtPath:[destination stringByAppendingPathComponent:@".pack-install"] error:nil];
        NSLog(@"[CurseForge] Profile saved");
        self.profiles.profileDict = updated;
        self.task.loaderVersionID = self.loaderID;
        self.task.loaderInstallerURL = self.installerURL;
        [NSNotificationCenter.defaultCenter postNotificationName:PLProfilesDidChangeNotification object:self.profiles];
        saved = YES;
    });
    return saved;
}
@end
