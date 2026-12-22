#import "MinecraftResourceDownloadTask.h"
#import "ModrinthAPI.h"
#import "utils.h"
#import "ModrinthSearchFilters.h"
#import "PLProfiles.h"

static NSString *MRText(id value) {
    return [value isKindOfClass:NSString.class] ? value : @"";
}

static NSString *MRListJSON(NSArray *items) {
    return [[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:items options:0 error:nil] encoding:NSUTF8StringEncoding];
}

// Version and project details are kept for a few minutes, so a bulk lookup also answers the single lookups after it
static NSMutableDictionary *MRCache(NSString *name) {
    static NSMutableDictionary *caches;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ caches = [NSMutableDictionary new]; });
    @synchronized (caches) {
        NSMutableDictionary *cache = caches[name];
        if (!cache) caches[name] = cache = [NSMutableDictionary new];
        return cache;
    }
}

static NSDictionary *MRCached(NSString *name, NSString *key) {
    NSMutableDictionary *cache = MRCache(name);
    @synchronized (cache) {
        NSDictionary *hit = cache[key];
        if (!hit) return nil;
        if (-[hit[@"time"] timeIntervalSinceNow] > 600) {
            [cache removeObjectForKey:key];
            return nil;
        }
        return hit[@"value"];
    }
}

static void MRStore(NSString *name, NSString *key, NSDictionary *value) {
    NSMutableDictionary *cache = MRCache(name);
    @synchronized (cache) {
        cache[key] = @{@"value": value, @"time": NSDate.date};
    }
}

static NSDictionary *MRProject(NSDictionary *item, NSString *projectID) {
    return @{@"id": item[@"id"], @"provider": @"modrinth", @"contentType": @"mod", @"title": item[@"title"] ?: projectID, @"description": item[@"description"] ?: @"", @"imageUrl": [item[@"icon_url"] isKindOfClass:NSString.class] ? item[@"icon_url"] : @"", @"author": @"", @"websiteUrl": [@"https://modrinth.com/mod/" stringByAppendingString:projectID]};
}

@implementation ModrinthAPI

- (instancetype)init {
    return [super initWithURL:@"https://api.modrinth.com/v2"];
}

- (NSArray<NSString *> *)modCategories {
    NSArray *records = [self categoriesForContentType:@"mod"];
    return records ? [records valueForKey:@"id"] : nil;
}
- (NSArray<NSDictionary *> *)categoriesForContentType:(NSString *)type {
    id response = [self getEndpoint:@"tag/category" params:nil];
    if (!response) return nil;
    if (![response isKindOfClass:NSArray.class]) {
        self.lastError = [NSError errorWithDomain:@"Modrinth" code:4 userInfo:@{NSLocalizedDescriptionKey: localize(@"content.modrinth.invalid_categories", nil)}];
        return nil;
    }
    NSMutableArray *records = [NSMutableArray new];
    for (NSString *name in [ModrinthSearchFilters categoriesFromTags:response contentType:type]) [records addObject:@{@"id": name, @"slug": name}];
    return records;
}

- (NSMutableArray *)searchModWithFilters:(NSDictionary *)searchFilters previousPageResult:(NSMutableArray *)modrinthSearchResult {
    int limit = 50;

    NSDictionary *params = [ModrinthSearchFilters searchParameters:searchFilters offset:modrinthSearchResult.count limit:limit];
    NSDictionary *response = [self getEndpoint:@"search" params:params];
    if (!response) {
        return nil;
    }

    if (![response isKindOfClass:NSDictionary.class] || ![response[@"hits"] isKindOfClass:NSArray.class]) {
        self.lastError = [NSError errorWithDomain:@"Modrinth" code:1 userInfo:@{NSLocalizedDescriptionKey: localize(@"content.modrinth.invalid_search", nil)}];
        return nil;
    }
    NSMutableArray *result = modrinthSearchResult ? [modrinthSearchResult mutableCopy] : [NSMutableArray new];
    for (NSDictionary *hit in response[@"hits"]) {
        if (![hit isKindOfClass:NSDictionary.class] || ![hit[@"project_id"] isKindOfClass:NSString.class]) continue;
        BOOL isModpack = [hit[@"project_type"] isEqualToString:@"modpack"];
        [result addObject:@{
            @"apiSource": @(1), // Constant MODRINTH
            @"isModpack": @(isModpack),
            @"id": hit[@"project_id"],
            @"provider": @"modrinth",
            @"contentType": [ModrinthSearchFilters contentTypeForFilters:searchFilters],
            @"websiteUrl": [NSString stringWithFormat:@"https://modrinth.com/%@/%@", [ModrinthSearchFilters contentTypeForFilters:searchFilters], hit[@"project_id"]],
            @"title": [hit[@"title"] isKindOfClass:NSString.class] ? hit[@"title"] : @"",
            @"description": [hit[@"description"] isKindOfClass:NSString.class] ? hit[@"description"] : @"",
            @"imageUrl": [hit[@"icon_url"] isKindOfClass:NSString.class] ? hit[@"icon_url"] : @"",
            @"author": [hit[@"author"] isKindOfClass:NSString.class] ? hit[@"author"] : @""
        }.mutableCopy];
    }
    self.reachedLastPage = result.count >= [response[@"total_hits"] unsignedLongValue];
    return result;
}

- (NSArray<NSDictionary *> *)versionsForProject:(NSString *)projectID filters:(NSDictionary *)filters {
    id response = [self getEndpoint:[NSString stringWithFormat:@"project/%@/version", projectID] params:[ModrinthSearchFilters versionParameters:filters]];
    if (!response) return nil;
    if (![response isKindOfClass:NSArray.class]) {
        self.lastError = [NSError errorWithDomain:@"Modrinth" code:2 userInfo:@{NSLocalizedDescriptionKey: localize(@"content.modrinth.invalid_versions", nil)}];
        return nil;
    }
    // Search facets describe projects; only version tags prove this particular version matches both filters.
    return [ModrinthSearchFilters versions:response matchingFilters:filters];
}

- (NSDictionary<NSString *, NSDictionary *> *)versionsForFileHashes:(NSArray<NSString *> *)hashes {
    if (!hashes.count) return @{};
    id response = [self postEndpoint:@"version_files" params:@{@"hashes": hashes, @"algorithm": @"sha1"}];
    if (!response) return nil;
    if (![response isKindOfClass:NSDictionary.class]) {
        self.lastError = [NSError errorWithDomain:@"Modrinth" code:3 userInfo:@{NSLocalizedDescriptionKey: localize(@"content.modrinth.invalid_files", nil)}];
        return nil;
    }
    return response;
}

- (NSDictionary *)projectForID:(NSString *)projectID {
    NSDictionary *cached = MRCached(@"project", projectID);
    if (cached) return cached;
    id item = [self getEndpoint:[@"project/" stringByAppendingString:projectID] params:nil];
    if (![item isKindOfClass:NSDictionary.class] || ![item[@"id"] isKindOfClass:NSString.class]) return nil;
    NSDictionary *project = MRProject(item, projectID);
    MRStore(@"project", projectID, project);
    return project;
}
- (NSDictionary *)versionForID:(NSString *)versionID projectID:(NSString *)projectID {
    NSDictionary *cached = MRCached(@"version", versionID);
    if (cached) return cached;
    id item = [self getEndpoint:[@"version/" stringByAppendingString:versionID] params:nil];
    if (![item isKindOfClass:NSDictionary.class] || ![item[@"id"] isKindOfClass:NSString.class]) return nil;
    MRStore(@"version", versionID, item);
    return item;
}

- (NSDictionary<NSString *, NSDictionary *> *)versionsForIDs:(NSArray<NSString *> *)ids {
    NSMutableDictionary *result = [NSMutableDictionary new];
    NSMutableArray *missing = [NSMutableArray new];
    for (NSString *versionID in ids) {
        if (!MRText(versionID).length || result[versionID] || [missing containsObject:versionID]) continue;
        NSDictionary *cached = MRCached(@"version", versionID);
        if (cached) result[versionID] = cached; else [missing addObject:versionID];
    }
    for (NSUInteger start = 0; start < missing.count; start += 100) {
        NSArray *chunk = [missing subarrayWithRange:NSMakeRange(start, MIN(100, missing.count - start))];
        id response = [self getEndpoint:@"versions" params:@{@"ids": MRListJSON(chunk)}];
        // On a failure the single lookups still work, so hand back what was found
        if (![response isKindOfClass:NSArray.class]) break;
        for (id item in response) {
            if (![item isKindOfClass:NSDictionary.class] || !MRText(item[@"id"]).length) continue;
            MRStore(@"version", item[@"id"], item);
            result[item[@"id"]] = item;
        }
    }
    return result;
}

- (NSDictionary<NSString *, NSDictionary *> *)projectsForIDs:(NSArray<NSString *> *)ids {
    NSMutableDictionary *result = [NSMutableDictionary new];
    NSMutableArray *missing = [NSMutableArray new];
    for (NSString *projectID in ids) {
        if (!MRText(projectID).length || result[projectID] || [missing containsObject:projectID]) continue;
        NSDictionary *cached = MRCached(@"project", projectID);
        if (cached) result[projectID] = cached; else [missing addObject:projectID];
    }
    for (NSUInteger start = 0; start < missing.count; start += 100) {
        NSArray *chunk = [missing subarrayWithRange:NSMakeRange(start, MIN(100, missing.count - start))];
        id response = [self getEndpoint:@"projects" params:@{@"ids": MRListJSON(chunk)}];
        if (![response isKindOfClass:NSArray.class]) break;
        for (id item in response) {
            if (![item isKindOfClass:NSDictionary.class] || !MRText(item[@"id"]).length) continue;
            NSDictionary *project = MRProject(item, item[@"id"]);
            MRStore(@"project", item[@"id"], project);
            result[item[@"id"]] = project;
        }
    }
    return result;
}

- (NSDictionary<NSString *, NSDictionary *> *)latestVersionsForFileHashes:(NSArray<NSString *> *)hashes filters:(NSDictionary *)filters {
    NSString *game = MRText(filters[@"mcVersion"]), *loader = MRText(filters[@"loader"]);
    if (![[ModrinthSearchFilters contentTypeForFilters:filters] isEqual:@"mod"]) loader = @"";
    // The bulk endpoint needs both, otherwise the per project lookup has to answer
    if (!game.length || !loader.length) return nil;
    NSMutableArray *unique = [NSMutableArray new];
    for (NSString *hash in hashes) if (MRText(hash).length && ![unique containsObject:hash]) [unique addObject:hash];
    NSMutableDictionary *result = [NSMutableDictionary new];
    for (NSUInteger start = 0; start < unique.count; start += 200) {
        NSArray *chunk = [unique subarrayWithRange:NSMakeRange(start, MIN(200, unique.count - start))];
        id response = [self postEndpoint:@"version_files/update" params:@{@"hashes": chunk, @"algorithm": @"sha1", @"loaders": @[loader], @"game_versions": @[game]}];
        if (![response isKindOfClass:NSDictionary.class]) return nil;
        for (NSString *hash in response) {
            NSDictionary *version = response[hash];
            if (![version isKindOfClass:NSDictionary.class] || !MRText(version[@"id"]).length) continue;
            MRStore(@"version", version[@"id"], version);
            result[hash] = version;
        }
    }
    return result;
}

- (void)loadDetailsOfMod:(NSMutableDictionary *)item {
    NSArray *response = [self getEndpoint:[NSString stringWithFormat:@"project/%@/version", item[@"id"]] params:nil];
    if (!response) {
        return;
    }
    NSArray<NSString *> *names = [response valueForKey:@"name"];
    NSMutableArray<NSString *> *mcNames = [NSMutableArray new];
    NSMutableArray<NSString *> *urls = [NSMutableArray new];
    NSMutableArray<NSString *> *hashes = [NSMutableArray new];
    NSMutableArray<NSString *> *sizes = [NSMutableArray new];
    [response enumerateObjectsUsingBlock:
  ^(NSDictionary *version, NSUInteger i, BOOL *stop) {
        NSDictionary *file = [version[@"files"] firstObject];
        mcNames[i] = [version[@"game_versions"] firstObject];
        sizes[i] = file[@"size"];
        urls[i] = file[@"url"];
        NSDictionary *hashesMap = file[@"hashes"];
        hashes[i] = hashesMap[@"sha1"] ?: [NSNull null];
    }];
    item[@"versionNames"] = names;
    item[@"mcVersionNames"] = mcNames;
    item[@"versionSizes"] = sizes;
    item[@"versionUrls"] = urls;
    item[@"versionHashes"] = hashes;
    item[@"versionDetailsLoaded"] = @(YES);
}

- (void)downloader:(MinecraftResourceDownloadTask *)downloader submitDownloadTasksFromPackage:(NSString *)packagePath toPath:(NSString *)destPath {
    NSError *error;
    UZKArchive *archive = [[UZKArchive alloc] initWithPath:packagePath error:&error];
    if (error) {
        [downloader finishDownloadWithErrorString:[NSString stringWithFormat:localize(@"content.modpack.error_open", nil), error.localizedDescription]];
        return;
    }

    NSData *indexData = [archive extractDataFromFile:@"modrinth.index.json" error:&error];
    NSDictionary* indexDict = [NSJSONSerialization JSONObjectWithData:indexData options:kNilOptions error:&error];
    if (error) {
        [downloader finishDownloadWithErrorString:[NSString stringWithFormat:localize(@"content.modpack.error_index", nil), error.localizedDescription]];
        return;
    }

    PLProfiles *profiles = PLProfiles.current;

    NSDictionary<NSString *, NSString *> *depInfo = [ModpackUtils infoForDependencies:indexDict[@"dependencies"]];
    if (!depInfo[@"id"]) {
        [downloader finishDownloadWithErrorString:localize(@"content.modpack.error_loader", nil)];
        return;
    }

    for (NSDictionary *indexFile in indexDict[@"files"]) {
        NSString *relativePath = indexFile[@"path"];
        if (![relativePath isKindOfClass:NSString.class] || relativePath.isAbsolutePath || [relativePath.pathComponents containsObject:@".."]) {
            [downloader finishDownloadWithErrorString:[NSString stringWithFormat:localize(@"content.modpack.error_unsafe_path", nil), relativePath]];
            return;
        }
/*
        if ([indexFile[@"downloads"] count] > 1) {
            [downloader finishDownloadWithErrorString:[NSString stringWithFormat:@"Unhandled multiple files download %@", indexFile[@"downloads"]]];
            return;
        }
*/
        NSString *url = [indexFile[@"downloads"] firstObject];
        NSString *sha = indexFile[@"hashes"][@"sha1"];
        NSString *path = [destPath stringByAppendingPathComponent:indexFile[@"path"]];
        NSUInteger size = [indexFile[@"fileSize"] unsignedLongLongValue];
        NSURLSessionDownloadTask *task = [downloader createDownloadTask:url size:size sha:sha altName:indexFile[@"path"] toPath:path];
        if (task) {
            [task resume];
        } else if (downloader.progress.cancelled) {
            return; // cancelled
        }
    }

    [ModpackUtils archive:archive extractDirectory:@"overrides" toPath:destPath error:&error];
    if (error) {
        [downloader finishDownloadWithErrorString:[NSString stringWithFormat:localize(@"content.modpack.error_overrides", nil), error.localizedDescription]];
        return;
    }

    [ModpackUtils archive:archive extractDirectory:@"client-overrides" toPath:destPath error:&error];
    if (error) {
        [downloader finishDownloadWithErrorString:[NSString stringWithFormat:localize(@"content.modpack.error_client_overrides", nil), error.localizedDescription]];
        return;
    }

    // Delete package cache
    [NSFileManager.defaultManager removeItemAtPath:packagePath error:nil];

    // Download dependency client json (if available)
    if (depInfo[@"json"]) {
        NSString *jsonPath = [NSString stringWithFormat:@"%1$s/versions/%2$@/%2$@.json", getenv("GAME_DIR"), depInfo[@"id"]];
        NSURLSessionDownloadTask *task = [downloader createDownloadTask:depInfo[@"json"] size:0 sha:nil altName:nil toPath:jsonPath];
        [task resume];
    }
    // TODO: automation for Forge

    downloader.loaderVersionID = depInfo[@"id"];
    downloader.loaderInstallerURL = depInfo[@"installer"];

    // Create profile
    NSString *tmpIconPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"icon.png"];
    NSData *iconData = [NSData dataWithContentsOfFile:tmpIconPath];
    NSString *icon = iconData ? [NSString stringWithFormat:@"data:image/png;base64,%@", [iconData base64EncodedStringWithOptions:0]] : @"";
    profiles.profiles[indexDict[@"name"]] = @{
        @"gameDir": [NSString stringWithFormat:@"./custom_gamedir/%@", destPath.lastPathComponent],
        @"name": indexDict[@"name"],
        @"lastVersionId": depInfo[@"id"],
        @"icon": icon
    }.mutableCopy;
    profiles.selectedProfileName = indexDict[@"name"];

    // Drop the 1 byte set at the start, so the download can finish now that everything is set up
    downloader.progress.totalUnitCount--;
    downloader.textProgress.totalUnitCount--;
    if (downloader.progress.totalUnitCount == 0) {
        // Nothing needed downloading, invoke the completion observer
        downloader.progress.totalUnitCount = 1;
        downloader.progress.completedUnitCount = 1;
        downloader.textProgress.totalUnitCount = 1;
        downloader.textProgress.completedUnitCount = 1;
    }
}

@end
