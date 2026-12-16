#import <UIKit/UIKit.h>
#import "utils.h"
#import "ios_uikit_bridge.h"
#import "CurseForgePack.h"
#import "CurseForgeAPI.h"
#import "ModrinthSearchFilters.h"
#import <Security/Security.h>

static NSString *CFString(id value) { return [value isKindOfClass:NSString.class] ? value : @""; }
static NSString *CFIdentifier(id value) { return [value isKindOfClass:NSNumber.class] ? [value stringValue] : CFString(value); }
static NSString *CFKey(void) {
    return [CurseForgeAPI apiKey];
}
static NSNumber *CFLoader(NSDictionary *filters) {
    if (![[ModrinthSearchFilters contentTypeForFilters:filters] isEqual:@"mod"]) return nil;
    return @{@"forge": @1, @"liteloader": @3, @"fabric": @4, @"quilt": @5, @"neoforge": @6}[filters[@"loader"] ?: @""];
}

// Version and project details are kept for a few minutes, so a bulk lookup also answers the single lookups after it
static NSMutableDictionary *CFCache(NSString *name) {
    static NSMutableDictionary *caches;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ caches = [NSMutableDictionary new]; });
    @synchronized (caches) {
        NSMutableDictionary *cache = caches[name];
        if (!cache) caches[name] = cache = [NSMutableDictionary new];
        return cache;
    }
}
static NSDictionary *CFCached(NSString *name, NSString *key) {
    NSMutableDictionary *cache = CFCache(name);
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
static void CFStore(NSString *name, NSString *key, NSDictionary *value) {
    NSMutableDictionary *cache = CFCache(name);
    @synchronized (cache) {
        cache[key] = @{@"value": value, @"time": NSDate.date};
    }
}
static NSDictionary *CFProject(NSDictionary *item) {
    NSDictionary *logo = [item[@"logo"] isKindOfClass:NSDictionary.class] ? item[@"logo"] : @{};
    NSDictionary *links = [item[@"links"] isKindOfClass:NSDictionary.class] ? item[@"links"] : @{};
    return @{@"id": CFIdentifier(item[@"id"]), @"provider": @"curseforge", @"contentType": @"mod", @"title": CFString(item[@"name"]), @"description": CFString(item[@"summary"]), @"imageUrl": CFString(logo[@"thumbnailUrl"]), @"author": @"", @"websiteUrl": CFString(links[@"websiteUrl"])};
}
// The API wants numbers, not strings, in its ID lists
static NSArray *CFNumbers(NSArray<NSString *> *ids) {
    NSMutableArray *numbers = [NSMutableArray new];
    for (NSString *item in ids) [numbers addObject:@(item.longLongValue)];
    return numbers;
}

@implementation CurseForgeAPI
+ (NSDictionary *)keyQuery {
    return @{(__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: @"Amethyst.CurseForge", (__bridge id)kSecAttrAccount: @"api-key"};
}
+ (NSString *)apiKey {
    NSMutableDictionary *query = [self.keyQuery mutableCopy];
    query[(__bridge id)kSecReturnData] = @YES;
    CFTypeRef result = NULL;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    NSData *data = CFBridgingRelease(result);
    return status == errSecSuccess ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"" : @"";
}
+ (BOOL)setAPIKey:(NSString *)key error:(NSError **)error {
    // Keys are plain ASCII, drop anything else a copy and paste can bring along
    NSCharacterSet *printableASCII = [NSCharacterSet characterSetWithRange:NSMakeRange(0x21, 0x5E)];
    key = [[key componentsSeparatedByCharactersInSet:printableASCII.invertedSet] componentsJoinedByString:@""];
    NSDictionary *query = self.keyQuery;
    OSStatus status;
    if (!key.length) {
        status = SecItemDelete((__bridge CFDictionaryRef)query);
        if (status == errSecItemNotFound) status = errSecSuccess;
    } else {
        NSDictionary *values = @{(__bridge id)kSecValueData: [key dataUsingEncoding:NSUTF8StringEncoding]};
        status = SecItemUpdate((__bridge CFDictionaryRef)query, (__bridge CFDictionaryRef)values);
        if (status == errSecItemNotFound) {
            NSMutableDictionary *item = [query mutableCopy];
            [item addEntriesFromDictionary:values];
            item[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly;
            status = SecItemAdd((__bridge CFDictionaryRef)item, NULL);
        }
    }
    if (status != errSecSuccess) {
        if (error) *error = [NSError errorWithDomain:NSOSStatusErrorDomain code:status userInfo:@{NSLocalizedDescriptionKey: NSLocalizedString(@"content.curseforge.key_error", nil)}];
        return NO;
    }
    [NSNotificationCenter.defaultCenter postNotificationName:@"CurseForgeConfigurationDidChange" object:nil];
    return YES;
}
- (instancetype)init { return [super initWithURL:@"https://api.curseforge.com/v1"]; }
+ (BOOL)isConfigured { return CFKey().length > 0; }
- (NSDictionary *)requestHeaders { return self.class.isConfigured ? @{@"x-api-key": CFKey()} : @{}; }
- (BOOL)checkConfiguration {
    if (self.class.isConfigured) return YES;
    self.lastError = [NSError errorWithDomain:@"CurseForge" code:100 userInfo:@{NSLocalizedDescriptionKey: NSLocalizedString(@"content.curseforge.unconfigured", nil)}];
    return NO;
}
- (id)getEndpoint:(NSString *)endpoint params:(NSDictionary *)params {
    return [self checkConfiguration] ? [super getEndpoint:endpoint params:params] : nil;
}
- (id)postEndpoint:(NSString *)endpoint params:(NSDictionary *)params {
    return [self checkConfiguration] ? [super postEndpoint:endpoint params:params] : nil;
}
- (NSArray *)listFromResponse:(id)response {
    if (!response) return nil;
    if ([response isKindOfClass:NSDictionary.class] && [response[@"data"] isKindOfClass:NSArray.class]) return response[@"data"];
    self.lastError = [NSError errorWithDomain:@"CurseForge" code:1 userInfo:@{NSLocalizedDescriptionKey: NSLocalizedString(@"content.invalid_response", nil)}];
    return nil;
}
- (NSNumber *)classIDForType:(NSString *)type {
    // Discover section IDs instead of embedding IDs that may change on CurseForge.
    static NSDictionary *classIDs;
    @synchronized (CurseForgeAPI.class) { if (classIDs[type]) return classIDs[type]; }
    NSArray *classes = [self listFromResponse:[self getEndpoint:@"categories" params:@{@"gameId": @432, @"classesOnly": @YES}]];
    if (!classes) return nil;
    NSMutableDictionary *ids = [NSMutableDictionary new];
    NSDictionary *types = @{@"mc-mods": @"mod", @"mods": @"mod", @"texture-packs": @"resourcepack", @"resource-packs": @"resourcepack", @"shaders": @"shader", @"modpacks": @"modpack"};
    for (id item in classes) {
        if (![item isKindOfClass:NSDictionary.class] || ![item[@"id"] isKindOfClass:NSNumber.class]) continue;
        NSString *kind = types[CFString(item[@"slug"])];
        if (kind) ids[kind] = item[@"id"];
    }
    @synchronized (CurseForgeAPI.class) { classIDs = ids.copy; }
    if (!ids[type]) self.lastError = [NSError errorWithDomain:@"CurseForge" code:2 userInfo:@{NSLocalizedDescriptionKey: NSLocalizedString(@"content.section_unavailable", nil)}];
    return ids[type];
}
- (NSArray<NSDictionary *> *)categoriesForContentType:(NSString *)type {
    NSNumber *classID = [self classIDForType:type];
    if (!classID) return nil;
    NSArray *categories = [self listFromResponse:[self getEndpoint:@"categories" params:@{@"gameId": @432, @"classId": classID}]];
    if (!categories) return nil;
    NSMutableArray *records = [NSMutableArray new];
    for (id item in categories) {
        if (![item isKindOfClass:NSDictionary.class] || ![item[@"id"] isKindOfClass:NSNumber.class] || [item[@"isClass"] boolValue]) continue;
        if (![item[@"classId"] isEqual:classID]) continue;
        [records addObject:@{@"id": CFIdentifier(item[@"id"]), @"name": CFString(item[@"name"]), @"slug": CFString(item[@"slug"])}];
    }
    return [records sortedArrayUsingDescriptors:@[[NSSortDescriptor sortDescriptorWithKey:@"name" ascending:YES selector:@selector(localizedCaseInsensitiveCompare:)]]];
}
+ (NSDictionary *)searchParameters:(NSDictionary *)filters classID:(NSNumber *)classID offset:(NSUInteger)offset {
    NSNumber *sort = @{@"relevance": @2, @"downloads": @6, @"newest": @11, @"updated": @3}[filters[@"index"]] ?: @2;
    NSMutableDictionary *params = [@{@"gameId": @432, @"classId": classID, @"searchFilter": CFString(filters[@"name"]), @"index": @(offset), @"pageSize": @50, @"sortField": sort, @"sortOrder": @"desc"} mutableCopy];
    NSString *game = CFString(filters[@"mcVersion"]);
    if (game.length) params[@"gameVersion"] = game;
    NSNumber *loader = CFLoader(filters);
    // CurseForge requires a game version together with the search loader parameter.
    if (loader && game.length) params[@"modLoaderType"] = loader;
    NSArray *categories = [filters[@"categories"] isKindOfClass:NSArray.class] ? filters[@"categories"] : @[];
    NSMutableOrderedSet *ids = [NSMutableOrderedSet new];
    for (id category in categories) if (CFString(category).integerValue > 0 && ids.count < 10) [ids addObject:@([category integerValue])];
    if (ids.count) params[@"categoryIds"] = [[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:ids.array options:0 error:nil] encoding:NSUTF8StringEncoding];
    return params;
}
- (NSMutableArray *)searchModWithFilters:(NSDictionary *)filters previousPageResult:(NSMutableArray *)previous {
    NSNumber *classID = [self classIDForType:[ModrinthSearchFilters contentTypeForFilters:filters]];
    if (!classID) return nil;
    if (previous.count >= 10000) { self.reachedLastPage = YES; return previous.mutableCopy; }
    id response = [self getEndpoint:@"mods/search" params:[self.class searchParameters:filters classID:classID offset:previous.count]];
    NSArray *hits = [self listFromResponse:response];
    if (!hits) return nil;
    NSMutableArray *result = previous.mutableCopy ?: [NSMutableArray new];
    for (id item in hits) {
        if (![item isKindOfClass:NSDictionary.class] || ![item[@"id"] isKindOfClass:NSNumber.class] || ![item[@"classId"] isEqual:classID]) continue;
        NSMutableArray *authors = [NSMutableArray new];
        if ([item[@"authors"] isKindOfClass:NSArray.class]) for (id author in item[@"authors"]) if ([author isKindOfClass:NSDictionary.class] && CFString(author[@"name"]).length) [authors addObject:author[@"name"]];
        NSDictionary *logo = [item[@"logo"] isKindOfClass:NSDictionary.class] ? item[@"logo"] : @{};
        NSDictionary *links = [item[@"links"] isKindOfClass:NSDictionary.class] ? item[@"links"] : @{};
        [result addObject:@{@"id": CFIdentifier(item[@"id"]), @"provider": @"curseforge", @"contentType": [ModrinthSearchFilters contentTypeForFilters:filters], @"title": CFString(item[@"name"]), @"description": CFString(item[@"summary"]), @"author": [authors componentsJoinedByString:@", "], @"imageUrl": CFString(logo[@"thumbnailUrl"]), @"websiteUrl": CFString(links[@"websiteUrl"])}];
    }
    NSDictionary *pagination = [response[@"pagination"] isKindOfClass:NSDictionary.class] ? response[@"pagination"] : @{};
    self.reachedLastPage = !hits.count || previous.count + hits.count >= MIN(10000, [pagination[@"totalCount"] unsignedIntegerValue]);
    return result;
}
+ (NSDictionary *)versionFromFile:(NSDictionary *)file {
    if (![file isKindOfClass:NSDictionary.class] || ![file[@"id"] isKindOfClass:NSNumber.class] || ![file[@"modId"] isKindOfClass:NSNumber.class]) return nil;
    NSString *sha1 = @"";
    if ([file[@"hashes"] isKindOfClass:NSArray.class]) for (id hash in file[@"hashes"]) if ([hash isKindOfClass:NSDictionary.class] && [hash[@"algo"] isEqual:@1]) sha1 = CFString(hash[@"value"]);
    NSArray *games = [file[@"gameVersions"] isKindOfClass:NSArray.class] ? file[@"gameVersions"] : @[];
    NSMutableArray *loaders = [NSMutableArray new], *versions = [NSMutableArray new];
    for (id game in games) {
        if (![game isKindOfClass:NSString.class]) continue;
        if ([@[@"forge", @"fabric", @"quilt", @"neoforge", @"liteloader"] containsObject:[game lowercaseString]]) [loaders addObject:[game lowercaseString]];
        else [versions addObject:game];
    }
    NSDictionary *download = @{@"filename": CFString(file[@"fileName"]), @"url": CFString(file[@"downloadUrl"]), @"size": [file[@"fileLength"] isKindOfClass:NSNumber.class] ? file[@"fileLength"] : @0, @"hashes": @{@"sha1": sha1}, @"primary": @YES};
    BOOL available = [file[@"isAvailable"] isEqual:@YES] && ![file[@"isServerPack"] isEqual:@YES] && ![file[@"isEarlyAccessContent"] isEqual:@YES] && CFString(file[@"downloadUrl"]).length;
    NSMutableArray *dependencies = [NSMutableArray new];
    for (id dep in [file[@"dependencies"] isKindOfClass:NSArray.class] ? file[@"dependencies"] : @[]) {
        if (![dep isKindOfClass:NSDictionary.class]) continue;
        NSString *type = @{@3: @"required", @5: @"incompatible"}[dep[@"relationType"]];
        if (type && CFIdentifier(dep[@"modId"]).length) [dependencies addObject:@{@"project_id": CFIdentifier(dep[@"modId"]), @"dependency_type": type}];
    }
    return @{@"id": CFIdentifier(file[@"id"]), @"project_id": CFIdentifier(file[@"modId"]), @"provider": @"curseforge", @"name": CFString(file[@"displayName"]), @"version_number": CFString(file[@"displayName"]), @"date_published": CFString(file[@"fileDate"]), @"game_versions": versions, @"loaders": loaders, @"version_type": (@{@1: @"release", @2: @"beta", @3: @"alpha"}[file[@"releaseType"]] ?: @""), @"files": @[download], @"downloadUnavailable": @(!available), @"dependencies": dependencies};
}
- (NSArray<NSDictionary *> *)versionsForProject:(NSString *)projectID filters:(NSDictionary *)filters {
    NSMutableArray *versions = [NSMutableArray new];
    NSMutableDictionary *params = [@{@"pageSize": @50} mutableCopy];
    if (CFString(filters[@"mcVersion"]).length) params[@"gameVersion"] = filters[@"mcVersion"];
    if (CFLoader(filters)) params[@"modLoaderType"] = CFLoader(filters);
    for (NSUInteger offset = 0; offset < 10000; offset += 50) {
        params[@"index"] = @(offset);
        id response = [self getEndpoint:[NSString stringWithFormat:@"mods/%@/files", projectID] params:params];
        NSArray *files = [self listFromResponse:response];
        if (!files) return nil;
        for (id file in files) { NSDictionary *version = [self.class versionFromFile:file]; if (version) [versions addObject:version]; }
        NSDictionary *pagination = [response[@"pagination"] isKindOfClass:NSDictionary.class] ? response[@"pagination"] : @{};
        if (!files.count || offset + files.count >= [pagination[@"totalCount"] unsignedIntegerValue]) break;
    }
    return [[ModrinthSearchFilters versions:versions matchingFilters:filters] sortedArrayUsingDescriptors:@[[NSSortDescriptor sortDescriptorWithKey:@"date_published" ascending:NO]]];
}
- (NSDictionary *)projectForID:(NSString *)projectID {
    NSDictionary *cached = CFCached(@"project", projectID);
    if (cached) return cached;
    id response = [self getEndpoint:[@"mods/" stringByAppendingString:projectID] params:nil];
    id item = [response isKindOfClass:NSDictionary.class] ? response[@"data"] : nil;
    if (![item isKindOfClass:NSDictionary.class] || ![item[@"id"] isKindOfClass:NSNumber.class]) return nil;
    NSDictionary *project = CFProject(item);
    CFStore(@"project", projectID, project);
    return project;
}
- (NSDictionary *)versionForID:(NSString *)versionID projectID:(NSString *)projectID {
    NSDictionary *cached = CFCached(@"version", versionID);
    if (cached) return cached;
    id response = [self getEndpoint:[NSString stringWithFormat:@"mods/%@/files/%@", projectID, versionID] params:nil];
    NSDictionary *version = [response isKindOfClass:NSDictionary.class] ? [self.class versionFromFile:response[@"data"]] : nil;
    if (version) CFStore(@"version", versionID, version);
    return version;
}

- (NSDictionary<NSString *, NSDictionary *> *)projectsForIDs:(NSArray<NSString *> *)ids {
    NSMutableDictionary *result = [NSMutableDictionary new];
    NSMutableArray *missing = [NSMutableArray new];
    for (NSString *projectID in ids) {
        if (!CFString(projectID).length || result[projectID] || [missing containsObject:projectID]) continue;
        NSDictionary *cached = CFCached(@"project", projectID);
        if (cached) result[projectID] = cached; else [missing addObject:projectID];
    }
    for (NSUInteger start = 0; start < missing.count; start += 50) {
        NSArray *chunk = [missing subarrayWithRange:NSMakeRange(start, MIN(50, missing.count - start))];
        // On a failure the single lookups still work, so hand back what was found
        NSArray *mods = [self listFromResponse:[self postEndpoint:@"mods" params:@{@"modIds": CFNumbers(chunk)}]];
        if (!mods) break;
        for (id item in mods) {
            if (![item isKindOfClass:NSDictionary.class] || ![item[@"id"] isKindOfClass:NSNumber.class]) continue;
            NSDictionary *project = CFProject(item);
            CFStore(@"project", project[@"id"], project);
            result[project[@"id"]] = project;
        }
    }
    return result;
}

- (NSDictionary<NSString *, NSDictionary *> *)versionsForFileIDs:(NSArray<NSString *> *)ids {
    NSMutableDictionary *result = [NSMutableDictionary new];
    NSMutableArray *missing = [NSMutableArray new];
    for (NSString *fileID in ids) {
        if (!CFString(fileID).length || result[fileID] || [missing containsObject:fileID]) continue;
        NSDictionary *cached = CFCached(@"version", fileID);
        if (cached) result[fileID] = cached; else [missing addObject:fileID];
    }
    for (NSUInteger start = 0; start < missing.count; start += 50) {
        NSArray *chunk = [missing subarrayWithRange:NSMakeRange(start, MIN(50, missing.count - start))];
        NSArray *files = [self listFromResponse:[self postEndpoint:@"mods/files" params:@{@"fileIds": CFNumbers(chunk)}]];
        if (!files) break;
        for (id file in files) {
            NSDictionary *version = [self.class versionFromFile:file];
            if (!version) continue;
            CFStore(@"version", version[@"id"], version);
            result[version[@"id"]] = version;
        }
    }
    return result;
}

- (NSDictionary<NSString *, NSDictionary *> *)latestVersionsForProjects:(NSArray<NSString *> *)ids filters:(NSDictionary *)filters {
    NSString *game = CFString(filters[@"mcVersion"]);
    NSNumber *loader = CFLoader(filters);
    // The file indexes are listed per Minecraft version, so without one the per project lookup has to answer
    if (!game.length) return nil;
    NSMutableArray *unique = [NSMutableArray new];
    for (NSString *item in ids) if (CFString(item).length && ![unique containsObject:item]) [unique addObject:item];

    // The newest files of every project come back in one request, with an index of the latest file per Minecraft version and loader
    NSMutableDictionary *candidates = [NSMutableDictionary new], *known = [NSMutableDictionary new];
    NSMutableArray *wanted = [NSMutableArray new];
    for (NSUInteger start = 0; start < unique.count; start += 50) {
        NSArray *chunk = [unique subarrayWithRange:NSMakeRange(start, MIN(50, unique.count - start))];
        NSArray *mods = [self listFromResponse:[self postEndpoint:@"mods" params:@{@"modIds": CFNumbers(chunk)}]];
        if (!mods) return nil;
        for (id mod in mods) {
            if (![mod isKindOfClass:NSDictionary.class] || ![mod[@"id"] isKindOfClass:NSNumber.class]) continue;
            for (id file in [mod[@"latestFiles"] isKindOfClass:NSArray.class] ? mod[@"latestFiles"] : @[]) {
                NSDictionary *version = [self.class versionFromFile:file];
                if (version) known[version[@"id"]] = version;
            }
            NSMutableArray *fileIDs = [NSMutableArray new];
            for (id index in [mod[@"latestFilesIndexes"] isKindOfClass:NSArray.class] ? mod[@"latestFilesIndexes"] : @[]) {
                if (![index isKindOfClass:NSDictionary.class] || ![CFString(index[@"gameVersion"]) isEqual:game]) continue;
                if (loader && ![index[@"modLoader"] isEqual:loader]) continue;
                NSString *fileID = CFIdentifier(index[@"fileId"]);
                if (!fileID.length) continue;
                [fileIDs addObject:fileID];
                if (!known[fileID] && ![wanted containsObject:fileID]) [wanted addObject:fileID];
            }
            candidates[CFIdentifier(mod[@"id"])] = fileIDs;
        }
    }
    // Files that are not among the latest ones are fetched together as well
    NSDictionary *fetched = wanted.count ? [self versionsForFileIDs:wanted] : @{};
    NSMutableDictionary *result = [NSMutableDictionary new];
    for (NSString *projectID in candidates) {
        NSMutableArray *versions = [NSMutableArray new];
        for (NSString *fileID in candidates[projectID]) {
            NSDictionary *version = known[fileID] ?: fetched[fileID];
            if (version) [versions addObject:version];
        }
        versions = [[ModrinthSearchFilters versions:versions matchingFilters:filters] mutableCopy];
        NSDictionary *latest = [[versions sortedArrayUsingDescriptors:@[[NSSortDescriptor sortDescriptorWithKey:@"date_published" ascending:NO]]] firstObject];
        if (latest) {
            CFStore(@"version", latest[@"id"], latest);
            result[projectID] = latest;
        }
    }
    return result;
}

+ (void)promptForKeyFrom:(UIViewController *)presenter completion:(void (^)(BOOL))completion {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:localize(@"preference.title.curseforge_api_key", nil) message:localize(@"preference.description.curseforge_api_key", nil) preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.secureTextEntry = YES; field.autocorrectionType = UITextAutocorrectionTypeNo;
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.textContentType = @"";
        field.placeholder = [CurseForgeAPI isConfigured] ? localize(@"content.curseforge.key_present", nil) : localize(@"content.curseforge.key_placeholder", nil);
    }];
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"Cancel", nil) style:UIAlertActionStyleCancel handler:^(UIAlertAction *action) { if (completion) completion(NO); }]];
    __weak UIAlertController *weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:localize(@"Save", nil) style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *key = [weakAlert.textFields.firstObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!key.length) { if (completion) completion(NO); return; }
        NSError *error;
        BOOL saved = [CurseForgeAPI setAPIKey:key error:&error] && self.isConfigured;
        if (error) showDialog(localize(@"Error", nil), error.localizedDescription);
        if (completion) completion(saved);
    }]];
    if (!completion && [CurseForgeAPI isConfigured]) [alert addAction:[UIAlertAction actionWithTitle:localize(@"content.curseforge.remove_key", nil) style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        NSError *error;
        if (![CurseForgeAPI setAPIKey:@"" error:&error]) showDialog(localize(@"Error", nil), error.localizedDescription);
    }]];
    [presenter presentViewController:alert animated:YES completion:nil];
}

- (void)loadDetailsOfMod:(NSMutableDictionary *)item {
    NSArray *versions = [self versionsForProject:item[@"id"] filters:@{@"contentType": @"modpack"}];
    if (!versions) return;
    NSMutableDictionary *fields = [NSMutableDictionary dictionary];
    for (NSString *key in @[@"versionNames", @"mcVersionNames", @"versionUrls", @"versionSizes", @"versionHashes", @"fileIDs"])
        fields[key] = [NSMutableArray array];
    for (NSDictionary *version in versions) {
        NSDictionary *file = [version[@"files"] firstObject];
        NSString *hash = file[@"hashes"][@"sha1"];
        if ([version[@"downloadUnavailable"] boolValue] || ![version[@"project_id"] isEqual:item[@"id"]] ||
            ![[file[@"filename"] pathExtension].lowercaseString isEqual:@"zip"] ||
            ![file[@"url"] hasPrefix:@"https://"] || hash.length != 40) continue;
        [fields[@"versionNames"] addObject:version[@"name"]];
        [fields[@"mcVersionNames"] addObject:[version[@"game_versions"] componentsJoinedByString:@", "]];
        [fields[@"versionUrls"] addObject:file[@"url"]];
        [fields[@"versionSizes"] addObject:file[@"size"]];
        [fields[@"versionHashes"] addObject:hash.lowercaseString];
        [fields[@"fileIDs"] addObject:version[@"id"]];
    }
    if (![fields[@"fileIDs"] count]) {
        self.lastError = [NSError errorWithDomain:@"CurseForge" code:3 userInfo:@{NSLocalizedDescriptionKey:localize(@"pack.no_versions", nil)}];
        return;
    }
    [item addEntriesFromDictionary:fields];
    item[@"versionDetailsLoaded"] = @YES;
}

- (NSArray *)packRecords:(NSArray *)ids files:(BOOL)files {
    return [self listFromResponse:[self postEndpoint:files ? @"mods/files" : @"mods"
                                            params:@{(files ? @"fileIds" : @"modIds"):ids}]];
}

- (NSString *)folderForClass:(NSNumber *)classID {
    for (NSString *type in @[@"mod", @"resourcepack", @"shader"]) {
        if ([[self classIDForType:type] isEqual:classID])
            return @{@"mod":@"mods", @"resourcepack":@"resourcepacks", @"shader":@"shaderpacks"}[type];
    }
    return nil;
}

- (void)downloader:(MinecraftResourceDownloadTask *)task submitDownloadTasksFromPackage:(NSString *)path toPath:(NSString *)unused {
    [CurseForgePack install:path api:self task:task];
}
@end
