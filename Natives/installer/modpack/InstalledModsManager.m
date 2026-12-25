#import "InstalledModsManager.h"
#import "ModrinthModInstallation.h"
#import "ModrinthAPI.h"
#import "CurseForgeAPI.h"
#import "ModrinthSearchFilters.h"
#import "LauncherPreferences.h"
#import <CommonCrypto/CommonDigest.h>

static NSString *IMString(id value) { return [value isKindOfClass:NSString.class] ? value : @""; }
static NSString *IMHash(NSData *data) {
    unsigned char digest[CC_SHA1_DIGEST_LENGTH]; CC_SHA1(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hash = [NSMutableString new]; for (NSUInteger i=0; i<sizeof(digest); i++) [hash appendFormat:@"%02x", digest[i]]; return hash;
}
static NSString *IMRoot(NSString *directory) { return [directory.stringByDeletingLastPathComponent stringByAppendingPathComponent:@".amethyst-modrinth"]; }
static BOOL IMName(NSString *name) {
    return IMString(name).length && [name isEqual:name.lastPathComponent] && ![name containsString:@"\\"] && ![name hasPrefix:@"."] && ([name.lowercaseString hasSuffix:@".jar"] || [name.lowercaseString hasSuffix:@".jar.disabled"]);
}
static NSData *IMPayload(id value) { return [value isKindOfClass:NSData.class] ? value : [value isKindOfClass:NSString.class] ? [NSData dataWithContentsOfFile:value options:NSDataReadingMappedIfSafe error:nil] : nil; }
static NSError *IMError(NSString *key, NSString *detail) {
    NSString *message = NSLocalizedString(key, nil);
    if (detail.length) message = [message stringByAppendingFormat:@"\n%@", detail];
    ModManagerLog(@"Error (%@): %@", key, detail.length ? detail : @"-");
    return [NSError errorWithDomain:@"InstalledMods" code:1 userInfo:@{NSLocalizedDescriptionKey:message}];
}
static ModpackAPI *IMAPI(NSString *provider) { return [provider isEqual:@"curseforge"] ? [CurseForgeAPI new] : [ModrinthAPI new]; }
// How many lookups run at the same time, from the settings (1 to 10, 6 when it was never set)
static int IMParallelLookups(void) {
    NSInteger value = getPrefInt(@"general.parallel_downloads");
    return value <= 0 ? 6 : (int)MIN(value, 10);
}
static NSString *IMID(NSString *provider, NSString *project) { return [NSString stringWithFormat:@"%@:%@", provider, project]; }
static BOOL IMValidEntry(NSDictionary *entry, NSString *directory, NSError **error) {
    NSString *name = entry[@"filename"];
    NSDictionary *attrs = IMName(name) ? [NSFileManager.defaultManager attributesOfItemAtPath:[directory stringByAppendingPathComponent:name] error:error] : nil;
    if (![attrs[NSFileType] isEqual:NSFileTypeRegular] || ![[ModrinthModInstallation sha1ForFile:[directory stringByAppendingPathComponent:name] error:error] isEqual:entry[@"sha1"]]) {
        if (error && !*error) *error = IMError(@"mods.install.changed_file", name);
        return NO;
    }
    return YES;
}

// A version counts as newer only when both dates are known, so an unknown date never triggers a swap.
static BOOL IMVersionNewer(NSDictionary *a, NSDictionary *b) {
    NSString *da = IMString(a[@"date_published"]), *db = IMString(b[@"date_published"]);
    return da.length && db.length && [da compare:db] == NSOrderedDescending;
}
// Newest version of a project that already sits in the mods folder (enabled or disabled).
static NSDictionary *IMInstalledVersion(NSArray *entries, NSString *provider, NSString *project) {
    NSDictionary *best;
    for (NSDictionary *entry in entries) {
        NSDictionary *version = entry[@"version"];
        if (![entry[@"provider"] isEqual:provider] || ![IMString(version[@"project_id"]) isEqual:project]) continue;
        if (!best || IMVersionNewer(version, best)) best = version;
    }
    if (best && !best[@"dependencies"]) best = [IMAPI(provider) versionForID:best[@"id"] projectID:project] ?: best;
    return best;
}
// YES only when the project has versions but none for this loader (e.g. a Forge-only mod listed as a
// requirement of a Fabric mod). Such a dependency can never be installed, so it must not block everything else.
static BOOL IMNeverSupportsLoader(ModpackAPI *api, NSString *project, NSString *loader) {
    if (!loader.length) return NO;
    NSArray *all = [api versionsForProject:project filters:@{}];
    if (!all.count) return NO;
    for (NSDictionary *version in all) for (id value in [version[@"loaders"] isKindOfClass:NSArray.class] ? version[@"loaders"] : @[]) if ([[IMString(value) lowercaseString] isEqual:loader.lowercaseString]) return NO;
    return YES;
}
static NSString *IMVersionLabel(NSDictionary *version) {
    NSString *number = IMString(version[@"version_number"]), *name = IMString(version[@"name"]);
    return number.length ? number : name.length ? name : IMString(version[@"id"]);
}
// Fills the update-related fields of a row from one cached or fresh per-project status.
static void IMApplyStatus(NSMutableDictionary *row, NSDictionary *status) {
    NSString *message = IMString(status[@"error"]);
    if (message.length) row[@"updateError"] = message;
    row[@"updatesChecked"] = status[@"checked"] ?: @NO;
    NSDictionary *latest = status[@"latest"], *current = row[@"version"];
    NSString *currentDate = IMString(current[@"date_published"]), *latestDate = IMString(latest[@"date_published"]);
    if (latest.count && ![latest[@"id"] isEqual:current[@"id"]] && currentDate.length && [latestDate compare:currentDate] == NSOrderedDescending) row[@"update"] = latest;
    if (!latest.count && [status[@"checked"] boolValue]) row[@"noCompatibleVersion"] = @YES;
}

@implementation InstalledModsManager
+ (id)persistentObject:(id)object {
    if ([object isKindOfClass:NSDictionary.class]) { NSMutableDictionary *result = [NSMutableDictionary new]; for (id key in object) { id value = [self persistentObject:object[key]]; if ([key isKindOfClass:NSString.class] && value) result[key] = value; } return result; }
    if ([object isKindOfClass:NSArray.class]) { NSMutableArray *result = [NSMutableArray new]; for (id item in object) { id value = [self persistentObject:item]; if (value) [result addObject:value]; } return result; }
    return [object isKindOfClass:NSString.class] || [object isKindOfClass:NSNumber.class] || [object isKindOfClass:NSData.class] || [object isKindOfClass:NSDate.class] ? object : nil;
}

+ (NSArray *)entriesInDirectory:(NSString *)directory identify:(BOOL)identify error:(NSError **)error {
    if (![ModrinthModInstallation isInstalling] && ![self recoverDirectory:directory error:error]) return nil;
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:directory]) return @[];
    NSArray *names = [fm contentsOfDirectoryAtPath:directory error:error];
    if (!names) return nil;
    NSMutableDictionary *index = [[NSDictionary dictionaryWithContentsOfFile:[IMRoot(directory) stringByAppendingPathComponent:@"index.plist"]] mutableCopy] ?: [NSMutableDictionary new];
    NSMutableDictionary *projects = [[NSDictionary dictionaryWithContentsOfFile:[IMRoot(directory) stringByAppendingPathComponent:@"projects.plist"]] mutableCopy] ?: [NSMutableDictionary new];
    NSMutableArray *entries = [NSMutableArray new], *unknown = [NSMutableArray new];
    for (NSString *name in [names sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)]) {
        if (!IMName(name)) continue;
        NSString *path = [directory stringByAppendingPathComponent:name];
        if (![[fm attributesOfItemAtPath:path error:nil][NSFileType] isEqual:NSFileTypeRegular]) continue;
        NSString *hash = [ModrinthModInstallation sha1ForFile:path error:error];
        if (!hash) return nil;
        NSString *provider = @"modrinth";
        NSDictionary *version = index[hash];
        if (!version && index[IMID(@"curseforge", hash)]) { provider = @"curseforge"; version = index[IMID(provider, hash)]; }
        NSMutableDictionary *entry = [@{@"filename": name, @"sha1": hash, @"enabled": @(![name.lowercaseString hasSuffix:@".disabled"]), @"provider": provider} mutableCopy];
        if (version) entry[@"version"] = version;
        else [unknown addObject:hash];
        [entries addObject:entry];
    }
    if (identify && unknown.count) {
        ModManagerLog(@"Identifying %lu unrecognised mod file(s) on Modrinth", (unsigned long)unknown.count);
        ModrinthAPI *api = [ModrinthAPI new];
        NSDictionary *resolved = [api versionsForFileHashes:unknown];
        ModManagerLog(@"Identified %lu of %lu unrecognised file(s)%@", (unsigned long)resolved.count, (unsigned long)unknown.count, api.lastError ? [@" - lookup error: " stringByAppendingString:api.lastError.localizedDescription] : @"");
        // Keep local management available while offline; never call unknown files up-to-date.
        for (NSMutableDictionary *entry in entries) if (resolved[entry[@"sha1"]]) {
            entry[@"version"] = resolved[entry[@"sha1"]]; index[entry[@"sha1"]] = entry[@"version"];
        }
        if (api.lastError) for (NSMutableDictionary *entry in entries) if (!entry[@"version"]) entry[@"lookupError"] = api.lastError.localizedDescription;
    }
    if (identify) {
        NSMutableArray *missingProjects = [NSMutableArray new], *missingCurseForge = [NSMutableArray new];
        for (NSDictionary *entry in entries) {
            NSString *project = IMString(entry[@"version"][@"project_id"]);
            if (!project.length || projects[IMID(entry[@"provider"], project)]) continue;
            NSMutableArray *list = [entry[@"provider"] isEqual:@"curseforge"] ? missingCurseForge : missingProjects;
            if (![list containsObject:project]) [list addObject:project];
        }
        // One request for all of them, the single lookups below are then answered from the cache
        if (missingProjects.count) [[ModrinthAPI new] projectsForIDs:missingProjects];
        if (missingCurseForge.count && CurseForgeAPI.isConfigured) [[CurseForgeAPI new] projectsForIDs:missingCurseForge];
    }
    for (NSMutableDictionary *entry in entries) {
        NSDictionary *version = entry[@"version"];
        NSString *project = IMString(version[@"project_id"]), *provider = entry[@"provider"];
        if (!project.length) continue;
        NSString *key = IMID(provider, project);
        NSDictionary *info = projects[key];
        if (identify && !info) { info = [IMAPI(provider) projectForID:project]; if (info) projects[key] = info; }
        entry[@"project"] = info ?: @{@"id": project, @"provider": provider, @"contentType": @"mod", @"title": IMString(version[@"name"]).length ? version[@"name"] : entry[@"filename"], @"description": @"", @"author": @"", @"imageUrl": @""};
    }
    if (identify) {
        @synchronized (self) {
        NSMutableDictionary *fresh = [[NSDictionary dictionaryWithContentsOfFile:[IMRoot(directory) stringByAppendingPathComponent:@"index.plist"]] mutableCopy] ?: [NSMutableDictionary new];
        [fresh addEntriesFromDictionary:index]; index = fresh;
        [fm createDirectoryAtPath:IMRoot(directory) withIntermediateDirectories:YES attributes:nil error:nil];
        [[self persistentObject:index] writeToFile:[IMRoot(directory) stringByAppendingPathComponent:@"index.plist"] atomically:YES];
        [[self persistentObject:projects] writeToFile:[IMRoot(directory) stringByAppendingPathComponent:@"projects.plist"] atomically:YES];
        }
    }
    return entries;
}
+ (NSArray *)checkUpdates:(NSArray *)entries filters:(NSDictionary *)filters {
    return [self checkUpdates:entries filters:filters catalog:NULL];
}
// Network check. The per-project result is also handed back in `catalog` so callers can cache it
// and re-apply it later (see applyUpdateCatalog:toEntries:) without asking the servers again.
+ (NSArray *)checkUpdates:(NSArray *)entries filters:(NSDictionary *)filters catalog:(NSDictionary **)outCatalog {
    ModManagerLog(@"Checking %lu mod file(s) for updates (Minecraft %@, loader %@)", (unsigned long)entries.count, filters[@"mcVersion"], filters[@"loader"]);
    NSMutableArray *result = [NSMutableArray new]; NSMutableDictionary *catalog = [NSMutableDictionary new];
    NSUInteger available = 0, failed = 0;

    // The servers are asked about several projects at the same time, one request per project and one
    // for every file that still lacks its version details. Waiting on them one by one is what was slow.
    NSMutableArray *lookups = [NSMutableArray new]; NSMutableSet *queued = [NSMutableSet new]; NSMutableDictionary *details = [NSMutableDictionary new];

    // Modrinth can answer for every installed file in one request. A project it can't answer for (no
    // matching version, an unusable file, a failed request) still goes through the per project lookup.
    NSMutableDictionary *bulkStatus = [NSMutableDictionary new];
    NSMutableArray *hashes = [NSMutableArray new], *detailIDs = [NSMutableArray new], *curseForgeProjects = [NSMutableArray new], *curseForgeDetailIDs = [NSMutableArray new];
    for (NSDictionary *entry in entries) {
        NSString *project = IMString(entry[@"version"][@"project_id"]);
        if (!project.length) continue;
        if ([entry[@"provider"] isEqual:@"curseforge"]) {
            [curseForgeProjects addObject:project];
            if (!entry[@"version"][@"dependencies"] && IMString(entry[@"version"][@"id"]).length) [curseForgeDetailIDs addObject:entry[@"version"][@"id"]];
            continue;
        }
        if (IMString(entry[@"sha1"]).length) [hashes addObject:entry[@"sha1"]];
        if (!entry[@"version"][@"dependencies"] && IMString(entry[@"version"][@"id"]).length) [detailIDs addObject:entry[@"version"][@"id"]];
    }
    NSDictionary *latestByHash = hashes.count ? [[ModrinthAPI new] latestVersionsForFileHashes:hashes filters:filters] : nil;
    for (NSDictionary *entry in latestByHash ? entries : @[]) {
        NSString *project = IMString(entry[@"version"][@"project_id"]), *provider = entry[@"provider"];
        NSDictionary *latest = latestByHash[IMString(entry[@"sha1"])];
        if (!project.length || [provider isEqual:@"curseforge"] || !latest) continue;
        NSString *key = IMID(provider, project);
        if (bulkStatus[key] || ![IMString(latest[@"project_id"]) isEqual:project] || [latest[@"downloadUnavailable"] boolValue] || ![ModrinthModInstallation jarFileForVersion:latest]) continue;
        bulkStatus[key] = @{@"latest": latest, @"error": @"", @"checked": @YES};
    }
    if (detailIDs.count) [[ModrinthAPI new] versionsForIDs:detailIDs];

    // CurseForge has the same kind of bulk lookup, for each project's newest matching file
    if (curseForgeProjects.count && CurseForgeAPI.isConfigured) {
        CurseForgeAPI *curseForge = [CurseForgeAPI new];
        NSDictionary *latestByProject = [curseForge latestVersionsForProjects:curseForgeProjects filters:filters];
        for (NSString *project in latestByProject) {
            NSDictionary *latest = latestByProject[project];
            NSString *key = IMID(@"curseforge", project);
            if (bulkStatus[key] || [latest[@"downloadUnavailable"] boolValue] || ![ModrinthModInstallation jarFileForVersion:latest]) continue;
            bulkStatus[key] = @{@"latest": latest, @"error": @"", @"checked": @YES};
        }
        if (curseForgeDetailIDs.count) [curseForge versionsForFileIDs:curseForgeDetailIDs];
    }

    for (NSUInteger index = 0; index < entries.count; index++) {
        NSDictionary *entry = entries[index];
        NSString *project = IMString(entry[@"version"][@"project_id"]), *provider = entry[@"provider"];
        if (!project.length) continue;
        NSString *key = IMID(provider, project);
        if (![queued containsObject:key] && bulkStatus[key]) {
            [queued addObject:key];
            catalog[key] = bulkStatus[key];
        } else if (![queued containsObject:key]) {
            [queued addObject:key];
            [lookups addObject:^{
                ModpackAPI *api = IMAPI(provider);
                NSArray *versions = [api versionsForProject:project filters:filters];
                if (versions) versions = [ModrinthSearchFilters versions:versions matchingFilters:filters];
                NSDictionary *latest;
                for (NSDictionary *version in [versions sortedArrayUsingDescriptors:@[[NSSortDescriptor sortDescriptorWithKey:@"date_published" ascending:NO]]]) if (![version[@"downloadUnavailable"] boolValue] && [ModrinthModInstallation jarFileForVersion:version]) { latest = version; break; }
                NSDictionary *status = @{@"latest": latest ?: @{}, @"error": api.lastError.localizedDescription ?: @"", @"checked": @(versions != nil)};
                @synchronized (catalog) { catalog[key] = status; }
                if (api.lastError) ModManagerLog(@"Update check failed for %@: %@", entry[@"project"][@"title"] ?: entry[@"filename"], api.lastError.localizedDescription);
            }];
        }
        if (!entry[@"version"][@"dependencies"]) {
            [lookups addObject:^{
                ModpackAPI *api = IMAPI(provider);
                NSDictionary *found = [api versionForID:entry[@"version"][@"id"] projectID:project];
                @synchronized (details) { details[@(index)] = @{@"version": found ?: NSNull.null, @"error": api.lastError.localizedDescription ?: @""}; }
            }];
        }
    }
    dispatch_semaphore_t slots = dispatch_semaphore_create(IMParallelLookups());
    dispatch_group_t group = dispatch_group_create();
    for (id item in lookups) {
        void (^lookup)(void) = item;
        dispatch_semaphore_wait(slots, DISPATCH_TIME_FOREVER);
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool { lookup(); }
            dispatch_semaphore_signal(slots);
        });
    }
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);

    for (NSUInteger index = 0; index < entries.count; index++) {
        NSDictionary *entry = entries[index];
        NSMutableDictionary *row = entry.mutableCopy;
        NSString *project = IMString(entry[@"version"][@"project_id"]), *provider = entry[@"provider"];
        if (project.length) {
            NSDictionary *status = catalog[IMID(provider, project)];
            NSDictionary *current = entry[@"version"];
            NSString *lookupError = @"";
            if (!current[@"dependencies"]) {
                NSDictionary *found = details[@(index)];
                if ([found[@"version"] isKindOfClass:NSDictionary.class]) current = found[@"version"];
                lookupError = found[@"error"] ?: @"";
            }
            row[@"version"] = current;
            IMApplyStatus(row, status);
            if (![row[@"updateError"] length] && lookupError.length) row[@"updateError"] = lookupError;
            if (row[@"update"]) { available++; ModManagerLog(@"Update available: %@ %@ -> %@", entry[@"project"][@"title"] ?: entry[@"filename"], IMVersionLabel(row[@"version"]), IMVersionLabel(row[@"update"])); }
            if ([row[@"updateError"] length]) failed++;
        }
        [result addObject:row];
    }
    ModManagerLog(@"Update check finished: %lu update(s) available, %lu file(s) could not be checked", (unsigned long)available, (unsigned long)failed);
    if (outCatalog) *outCatalog = [catalog copy];
    return result;
}
// Re-applies a previously fetched update status to freshly scanned files. Works offline.
// Files from projects that were never checked simply keep the "not checked" state.
+ (NSArray *)applyUpdateCatalog:(NSDictionary *)catalog toEntries:(NSArray *)entries {
    if (!catalog.count) return entries;
    NSMutableArray *result = [NSMutableArray new];
    for (NSDictionary *entry in entries) {
        NSMutableDictionary *row = entry.mutableCopy;
        NSString *project = IMString(entry[@"version"][@"project_id"]);
        NSDictionary *status = project.length ? catalog[IMID(entry[@"provider"], project)] : nil;
        if (status) IMApplyStatus(row, status);
        [result addObject:row];
    }
    return result;
}
+ (NSArray *)planForEntries:(NSArray *)entries requested:(NSArray *)requested filters:(NSDictionary *)filters error:(NSError **)error {
    if (!IMString(filters[@"mcVersion"]).length || !IMString(filters[@"loader"]).length) { if (error) *error = IMError(@"mods.installed.profile_required", nil); return nil; }
    // Error messages show the mod's name. The raw project ID is only a last resort if the name can't be looked up.
    NSMutableDictionary *nameCache = [NSMutableDictionary new];
    NSString *(^nameFor)(NSString *, NSString *) = ^NSString *(NSString *provider, NSString *project) {
        if (!IMString(project).length) return @"";
        NSString *key = IMID(provider, project), *name = nameCache[key];
        if (name) return name;
        for (NSDictionary *entry in entries) {
            if (![entry[@"provider"] isEqual:provider] || ![IMString(entry[@"version"][@"project_id"]) isEqual:project]) continue;
            name = IMString(entry[@"project"][@"title"]);
            if (name.length) break;
        }
        if (!name.length) name = IMString([IMAPI(provider) projectForID:project][@"title"]);
        if (!name.length) name = project;
        nameCache[key] = name;
        return name;
    };
    NSString *(^depLabel)(NSDictionary *, NSString *) = ^NSString *(NSDictionary *dep, NSString *provider) {
        NSString *project = IMString(dep[@"project_id"]), *file = IMString(dep[@"file_name"]);
        return project.length ? nameFor(provider, project) : file.length ? file : IMString(dep[@"version_id"]);
    };
    ModManagerLog(@"Planning changes for %lu installed file(s), %lu requested change(s)", (unsigned long)entries.count, (unsigned long)requested.count);
    // Version details that are missing are fetched in one request, the lookups below then come from the cache
    NSMutableArray *detailIDs = [NSMutableArray new], *curseForgeDetailIDs = [NSMutableArray new];
    for (NSDictionary *entry in entries) {
        if (![entry[@"enabled"] boolValue] || !IMString(entry[@"version"][@"project_id"]).length || entry[@"version"][@"dependencies"] || !IMString(entry[@"version"][@"id"]).length) continue;
        NSMutableArray *target = [entry[@"provider"] isEqual:@"curseforge"] ? curseForgeDetailIDs : detailIDs;
        [target addObject:entry[@"version"][@"id"]];
    }
    if (detailIDs.count) [[ModrinthAPI new] versionsForIDs:detailIDs];
    if (curseForgeDetailIDs.count && CurseForgeAPI.isConfigured) [[CurseForgeAPI new] versionsForFileIDs:curseForgeDetailIDs];
    NSMutableDictionary *selected = [NSMutableDictionary new], *providers = [NSMutableDictionary new], *explicit = [NSMutableDictionary new], *pins = [NSMutableDictionary new], *disabled = [NSMutableDictionary new];
    // Installed mods that aren't listed for this profile are kept as they are, since many still work
    NSMutableSet *unlisted = [NSMutableSet new];
    for (NSDictionary *entry in entries) {
        NSString *project = IMString(entry[@"version"][@"project_id"]), *provider = entry[@"provider"];
        if (!project.length || ![entry[@"enabled"] boolValue]) continue;
        NSString *key = IMID(provider, project);
        if (selected[key] && ![selected[key][@"id"] isEqual:entry[@"version"][@"id"]]) { if (error) *error = IMError(@"mods.installed.conflict", nameFor(provider, project)); return nil; }
        NSDictionary *version = entry[@"version"];
        if (!version[@"dependencies"]) { ModpackAPI *api = IMAPI(provider); version = [api versionForID:version[@"id"] projectID:project]; if (!version) { if (error) *error = api.lastError ?: IMError(@"mods.installed.unresolved", nameFor(provider, project)); return nil; } }
        if (![ModrinthSearchFilters versions:@[version] matchingFilters:filters].count && version[@"id"]) {
            ModManagerLog(@"Keeping %@: not listed for this Minecraft version and loader", nameFor(provider, project));
            [unlisted addObject:version[@"id"]];
        }
        selected[key] = version; providers[key] = provider;
    }
    for (NSDictionary *request in requested) {
        NSDictionary *version = request[@"version"]; NSString *provider = request[@"provider"] ?: @"modrinth", *project = IMString(version[@"project_id"]);
        if (!project.length || ![ModrinthSearchFilters versions:@[version] matchingFilters:filters].count) { if (error) *error = IMError(@"mods.installed.unlisted", nameFor(provider, project)); return nil; }
        NSString *key = IMID(provider, project); selected[key] = version; explicit[key] = version[@"id"]; providers[key] = provider; disabled[key] = request[@"disabled"] ?: @NO;
        ModManagerLog(@"Requested: %@ %@ (%@)", nameFor(provider, project), IMVersionLabel(version), provider);
    }
    // Versions that dependencies pin are fetched together as well
    NSMutableArray *pinnedIDs = [NSMutableArray new];
    for (NSString *key in selected) {
        if ([providers[key] isEqual:@"curseforge"]) continue;
        for (id dep in [selected[key][@"dependencies"] isKindOfClass:NSArray.class] ? selected[key][@"dependencies"] : @[]) {
            if ([dep isKindOfClass:NSDictionary.class] && [dep[@"dependency_type"] isEqual:@"required"] && IMString(dep[@"version_id"]).length) [pinnedIDs addObject:dep[@"version_id"]];
        }
    }
    if (pinnedIDs.count) [[ModrinthAPI new] versionsForIDs:pinnedIDs];
    // Revisit dependencies after pinned versions replace a candidate. Detect cycles by version ID.
    NSMutableSet *visited = [NSMutableSet new]; NSMutableArray *queue = selected.allKeys.mutableCopy;
    NSUInteger steps = 0;
    while (queue.count) {
        if (++steps > 512 || selected.count > 128) { if (error) *error = IMError(@"mods.installed.conflict", nil); return nil; }
        NSString *key = queue.firstObject; [queue removeObjectAtIndex:0];
        NSDictionary *version = selected[key]; NSString *provider = providers[key];
        if ([disabled[key] boolValue] || [unlisted containsObject:version[@"id"]]) continue;
        NSString *visit = [key stringByAppendingFormat:@":%@", version[@"id"]];
        if ([visited containsObject:visit]) continue; [visited addObject:visit];
        for (id dep in [version[@"dependencies"] isKindOfClass:NSArray.class] ? version[@"dependencies"] : @[]) {
            if (![dep isKindOfClass:NSDictionary.class] || ![dep[@"dependency_type"] isEqual:@"required"]) continue;
            NSString *project = IMString(dep[@"project_id"]), *pin = IMString(dep[@"version_id"]);
            ModpackAPI *api = IMAPI(provider); NSDictionary *candidate;
            if (pin.length) { candidate = [api versionForID:pin projectID:project]; if (!candidate) { if (error) *error = api.lastError ?: IMError(@"mods.installed.unresolved", depLabel(dep, provider)); return nil; } project = IMString(candidate[@"project_id"]); }
            if (!project.length) { if (error) *error = IMError(@"mods.installed.unresolved", depLabel(dep, provider)); return nil; }
            NSString *depKey = IMID(provider, project);
            if (pin.length) {
                // Never downgrade: a pinned dependency version is treated as a minimum. If a newer version of the
                // same project is already chosen or installed (enabled or not), keep it instead of the older pin.
                NSDictionary *current = selected[depKey] ?: IMInstalledVersion(entries, provider, project);
                if (current && ![current[@"id"] isEqual:candidate[@"id"]] && IMVersionNewer(current, candidate) && ([unlisted containsObject:current[@"id"]] || [ModrinthSearchFilters versions:@[current] matchingFilters:filters].count)) {
                    ModManagerLog(@"Not downgrading %@: keeping %@ because %@ asks for older %@", nameFor(provider, project), IMVersionLabel(current), nameFor(provider, IMString(version[@"project_id"])), IMVersionLabel(candidate));
                    candidate = current; pin = @"";
                }
            }
            // An explicitly requested version that is older than a required pin is still a real conflict.
            if (pin.length && explicit[depKey] && ![explicit[depKey] isEqual:pin]) { if (error) *error = IMError(@"mods.installed.conflict", nameFor(provider, project)); return nil; }
            if (pin.length) pins[depKey] = pin;
            if (!candidate) {
                candidate = selected[depKey] ?: IMInstalledVersion(entries, provider, project);
                if (candidate && ![ModrinthSearchFilters versions:@[candidate] matchingFilters:filters].count) candidate = nil;
                if (!candidate) {
                    NSArray *versions = [[ModrinthSearchFilters versions:[api versionsForProject:project filters:filters] matchingFilters:filters] sortedArrayUsingDescriptors:@[[NSSortDescriptor sortDescriptorWithKey:@"date_published" ascending:NO]]];
                    for (NSDictionary *value in versions) if (![value[@"downloadUnavailable"] boolValue] && [ModrinthModInstallation jarFileForVersion:value]) { candidate = value; break; }
                }
            }
            // No listed version exists, so rely on the one that's already installed
            if (!candidate && [unlisted containsObject:selected[depKey][@"id"]]) candidate = selected[depKey];
            if (!candidate && IMNeverSupportsLoader(api, project, IMString(filters[@"loader"]))) {
                ModManagerLog(@"Skipping dependency %@: %@ lists it as required, but it has no %@ version at all, so it can't apply to this profile", nameFor(provider, project), nameFor(provider, IMString(version[@"project_id"])), filters[@"loader"]);
                continue;
            }
            if (!candidate || ![candidate[@"project_id"] isEqual:project] || (![unlisted containsObject:candidate[@"id"]] && ![ModrinthSearchFilters versions:@[candidate] matchingFilters:filters].count)) { if (error) *error = api.lastError ?: IMError(@"mods.installed.unresolved", nameFor(provider, project)); return nil; }
            if (pins[depKey] && ![pins[depKey] isEqual:candidate[@"id"]]) { if (error) *error = IMError(@"mods.installed.conflict", nameFor(provider, project)); return nil; }
            if (!selected[depKey] || ![selected[depKey][@"id"] isEqual:candidate[@"id"]]) { selected[depKey] = candidate; providers[depKey] = provider; [queue addObject:depKey]; }
            // Required dependencies are enabled, including previously disabled files.
            disabled[depKey] = @NO;
        }
    }
    // Check incompatibilities against the final enabled set, including existing dependents.
    for (NSString *key in selected) {
        if ([disabled[key] boolValue]) continue;
        for (NSDictionary *dep in selected[key][@"dependencies"] ?: @[]) {
            if (![dep[@"dependency_type"] isEqual:@"incompatible"]) continue;
            NSString *project = IMString(dep[@"project_id"]), *pin = IMString(dep[@"version_id"]);
            if (!project.length && pin.length) project = IMString([IMAPI(providers[key]) versionForID:pin projectID:@""][@"project_id"]);
            NSString *depKey = IMID(providers[key], project);
            if (selected[depKey] && ![disabled[depKey] boolValue] && (!pin.length || [pin isEqual:selected[depKey][@"id"]])) { if (error) *error = IMError(@"mods.installed.conflict", nameFor(providers[key], project)); return nil; }
        }
    }
    NSMutableArray *plan = [NSMutableArray new];
    for (NSString *key in [selected.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        NSDictionary *version = selected[key]; NSString *provider = providers[key];
        NSMutableArray *previous = [NSMutableArray new];
        for (NSDictionary *entry in entries) if ([entry[@"provider"] isEqual:provider] && [entry[@"version"][@"project_id"] isEqual:version[@"project_id"]]) [previous addObject:entry];
        BOOL same = previous.count == 1 && [previous[0][@"version"][@"id"] isEqual:version[@"id"]] && [previous[0][@"enabled"] boolValue] == ![disabled[key] boolValue];
        if (!same) {
            [plan addObject:@{@"version":version, @"provider":provider, @"previous":previous, @"disabled":disabled[key] ?: @NO}];
            NSString *action = !previous.count ? @"Install" : [previous[0][@"version"][@"id"] isEqual:version[@"id"]] ? ([disabled[key] boolValue] ? @"Disable" : @"Enable") : @"Replace";
            ModManagerLog(@"Plan: %@ %@ %@%@", action, nameFor(provider, version[@"project_id"]), IMVersionLabel(version), previous.count ? [NSString stringWithFormat:@" (current file: %@)", [[previous valueForKeyPath:@"filename"] componentsJoinedByString:@", "]] : @"");
        }
    }
    ModManagerLog(@"Plan ready: %lu change(s)", (unsigned long)plan.count);
    return plan;
}
+ (BOOL)setEntry:(NSDictionary *)entry enabled:(BOOL)enabled directory:(NSString *)directory error:(NSError **)error {
    if ([ModrinthModInstallation isInstalling]) { if (error) *error = IMError(@"mods.install.busy", nil); return NO; }
    if (!IMValidEntry(entry, directory, error)) { ModManagerLog(@"Refused to change %@: the file no longer matches what was scanned", entry[@"filename"]); return NO; }
    NSString *name = entry[@"filename"], *target = enabled ? [name stringByDeletingPathExtension] : [name stringByAppendingString:@".disabled"];
    if ([entry[@"enabled"] boolValue] == enabled) return YES;
    BOOL moved = [NSFileManager.defaultManager moveItemAtPath:[directory stringByAppendingPathComponent:name] toPath:[directory stringByAppendingPathComponent:target] error:error];
    if (moved) ModManagerLog(@"%@ %@ (%@ -> %@)", enabled ? @"Enabled" : @"Disabled", entry[@"project"][@"title"] ?: name, name, target);
    else ModManagerLog(@"Failed to %@ %@: %@", enabled ? @"enable" : @"disable", name, error ? (*error).localizedDescription : @"unknown error");
    return moved;
}
+ (BOOL)removeEntry:(NSDictionary *)entry directory:(NSString *)directory error:(NSError **)error {
    if ([ModrinthModInstallation isInstalling]) { if (error) *error = IMError(@"mods.install.busy", nil); return NO; }
    if (!IMValidEntry(entry, directory, error)) return NO;
    NSString *trash = [[IMRoot(directory) stringByAppendingPathComponent:@"trash"] stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    if (![NSFileManager.defaultManager createDirectoryAtPath:trash withIntermediateDirectories:YES attributes:nil error:error]) return NO;
    BOOL removed = [NSFileManager.defaultManager moveItemAtPath:[directory stringByAppendingPathComponent:entry[@"filename"]] toPath:[trash stringByAppendingPathComponent:entry[@"filename"]] error:error];
    if (removed) ModManagerLog(@"Removed %@ (%@), moved to the mod manager trash folder", entry[@"project"][@"title"] ?: entry[@"filename"], entry[@"filename"]);
    else ModManagerLog(@"Failed to remove %@: %@", entry[@"filename"], error ? (*error).localizedDescription : @"unknown error");
    if (removed && [@[@"amethyst-mcopt-default.jar", @"amethyst-mcopt-default.jar.disabled"] containsObject:entry[@"filename"]]) {
        [@{@"amethyst-mcopt-default.jar":@YES} writeToFile:[IMRoot(directory) stringByAppendingPathComponent:@"removed-default-mods.plist"] atomically:YES];
    }
    return removed;
}
+ (BOOL)recoverDirectory:(NSString *)directory error:(NSError **)error {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *root = [IMRoot(directory) stringByAppendingPathComponent:@"mod-batches"];
    for (NSString *name in [fm contentsOfDirectoryAtPath:root error:nil]) {
        NSString *batch = [root stringByAppendingPathComponent:name];
        NSDictionary *journal = [NSDictionary dictionaryWithContentsOfFile:[batch stringByAppendingPathComponent:@"journal.plist"]];
        if (!journal) continue;
        if (![journal[@"complete"] boolValue]) {
            ModManagerLog(@"Found an unfinished mod change from an earlier session - rolling it back");
            if (![journal[@"previous"] isKindOfClass:NSArray.class] || ![journal[@"targets"] isKindOfClass:NSArray.class]) { if (error) *error = IMError(@"mods.install.recovery_error", nil); return NO; }
            for (NSString *filename in [journal[@"targets"] arrayByAddingObjectsFromArray:journal[@"previous"]]) if (!IMName(filename)) { if (error) *error = IMError(@"mods.install.recovery_error", nil); return NO; }
            for (NSString *filename in journal[@"previous"]) {
                NSData *data = [NSData dataWithContentsOfFile:[[batch stringByAppendingPathComponent:@"backup"] stringByAppendingPathComponent:filename] options:0 error:error];
                if (!data || ![data writeToFile:[directory stringByAppendingPathComponent:filename] options:NSDataWritingAtomic error:error]) return NO;
            }
            for (NSString *filename in journal[@"targets"]) if (![journal[@"previous"] containsObject:filename]) {
                NSString *path = [directory stringByAppendingPathComponent:filename];
                if ([fm fileExistsAtPath:path] && ![fm removeItemAtPath:path error:error]) return NO;
            }
        }
        if (![fm removeItemAtPath:batch error:error]) return NO;
    }
    return YES;
}
+ (BOOL)commitPlan:(NSArray *)plan payloads:(NSDictionary *)payloads directory:(NSString *)directory error:(NSError **)error {
    NSFileManager *fm = NSFileManager.defaultManager;
    ModManagerLog(@"Applying %lu mod change(s) to %@", (unsigned long)plan.count, directory);
    if (![fm createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:error] || ![self recoverDirectory:directory error:error]) return NO;
    NSMutableOrderedSet *previous = [NSMutableOrderedSet new], *targets = [NSMutableOrderedSet new];
    for (NSDictionary *item in plan) {
        NSDictionary *file = [ModrinthModInstallation jarFileForVersion:item[@"version"]];
        NSString *target = [file[@"filename"] stringByAppendingString:[item[@"disabled"] boolValue] ? @".disabled" : @""];
        NSData *data = IMPayload(payloads[file[@"hashes"][@"sha1"]]);
        if (!IMName(target) || !data || data.length != [file[@"size"] unsignedLongLongValue] || ![IMHash(data) isEqual:[file[@"hashes"][@"sha1"] lowercaseString]] || [targets containsObject:target]) { if (error) *error = IMError(@"mods.install.name_conflict", target); return NO; }
        [targets addObject:target];
        for (NSDictionary *entry in item[@"previous"]) { if (!IMValidEntry(entry, directory, error)) return NO; [previous addObject:entry[@"filename"]]; }
    }
    for (NSString *target in targets) if ([fm fileExistsAtPath:[directory stringByAppendingPathComponent:target]] && ![previous containsObject:target]) { if (error) *error = IMError(@"mods.install.name_conflict", target); return NO; }
    NSString *batch = [[IMRoot(directory) stringByAppendingPathComponent:@"mod-batches"] stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    NSString *backup = [batch stringByAppendingPathComponent:@"backup"];
    if (![fm createDirectoryAtPath:backup withIntermediateDirectories:YES attributes:nil error:error]) return NO;
    for (NSString *name in previous) if (![fm copyItemAtPath:[directory stringByAppendingPathComponent:name] toPath:[backup stringByAppendingPathComponent:name] error:error]) { [fm removeItemAtPath:batch error:nil]; return NO; }
    NSMutableDictionary *journal = [@{@"previous":previous.array, @"targets":targets.array, @"complete":@NO} mutableCopy];
    NSString *journalPath = [batch stringByAppendingPathComponent:@"journal.plist"];
    if (![journal writeToFile:journalPath atomically:YES]) { if (error) *error = IMError(@"mods.install.recovery_error", nil); [fm removeItemAtPath:batch error:nil]; return NO; }
    BOOL ok = YES;
    for (NSDictionary *item in plan) {
        NSDictionary *file = [ModrinthModInstallation jarFileForVersion:item[@"version"]];
        NSString *name = [file[@"filename"] stringByAppendingString:[item[@"disabled"] boolValue] ? @".disabled" : @""];
        if (![IMPayload(payloads[file[@"hashes"][@"sha1"]]) writeToFile:[directory stringByAppendingPathComponent:name] options:NSDataWritingAtomic error:error]) { ok = NO; ModManagerLog(@"Failed to write %@", name); break; }
        ModManagerLog(@"Wrote %@", name);
    }
    for (NSString *name in previous) if (ok && ![targets containsObject:name]) { ok = [fm removeItemAtPath:[directory stringByAppendingPathComponent:name] error:error]; if (ok) ModManagerLog(@"Removed replaced file %@", name); }
    if (ok) { journal[@"complete"] = @YES; ok = [journal writeToFile:journalPath atomically:YES]; }
    if (!ok && error && !*error) *error = IMError(@"mods.install.recovery_error", nil);
    NSError *recoveryError;
    if (![self recoverDirectory:directory error:&recoveryError]) { if (error) *error = recoveryError; return NO; }
    if (ok) ModManagerLog(@"Mod changes applied successfully");
    else ModManagerLog(@"Mod changes failed and were rolled back: %@", error ? (*error).localizedDescription : @"unknown error");
    if (ok) {
        NSMutableDictionary *index = [[NSDictionary dictionaryWithContentsOfFile:[IMRoot(directory) stringByAppendingPathComponent:@"index.plist"]] mutableCopy] ?: [NSMutableDictionary new];
        for (NSDictionary *item in plan) { NSDictionary *file = [ModrinthModInstallation jarFileForVersion:item[@"version"]]; NSString *hash = file[@"hashes"][@"sha1"]; index[[item[@"provider"] isEqual:@"curseforge"] ? IMID(@"curseforge", hash) : hash] = item[@"version"]; }
        [[self persistentObject:index] writeToFile:[IMRoot(directory) stringByAppendingPathComponent:@"index.plist"] atomically:YES];
    }
    return ok;
}
@end
