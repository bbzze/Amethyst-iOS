#import "AFNetworking.h"
#import "MinecraftResourceDownloadTask.h"
#import "ModpackAPI.h"
#import "utils.h"

@implementation ModpackAPI

#pragma mark Interface methods

- (instancetype)initWithURL:(NSString *)url {
    self = [super init];
    self.baseURL = url;
    return self;
}

- (void)loadDetailsOfMod:(NSMutableDictionary *)item {
    [self doesNotRecognizeSelector:_cmd];
}

- (NSMutableArray *)searchModWithFilters:(NSDictionary<NSString *, NSString *> *)searchFilters previousPageResult:(NSMutableArray *)prevResult {
    [self doesNotRecognizeSelector:_cmd];
    return nil;
}

- (void)downloader:(MinecraftResourceDownloadTask *)downloader submitDownloadTasksFromPackage:(NSString *)packagePath toPath:(NSString *)destPath {
    [self doesNotRecognizeSelector:_cmd];
}

- (id)getEndpoint:(NSString *)endpoint params:(NSDictionary *)params {
    return [self requestEndpoint:endpoint params:params post:NO];
}
- (NSDictionary *)requestHeaders { return @{}; }

- (id)postEndpoint:(NSString *)endpoint params:(NSDictionary *)params {
    return [self requestEndpoint:endpoint params:params post:YES];
}

// One shared session per server, so repeated requests reuse the connection instead of a new handshake each time
static AFHTTPSessionManager *SharedManager(NSString *baseURL, BOOL post) {
    static NSMutableDictionary *managers;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ managers = [NSMutableDictionary new]; });
    @synchronized (managers) {
        NSString *key = [NSString stringWithFormat:@"%d %@", post, baseURL];
        AFHTTPSessionManager *manager = managers[key];
        if (manager) return manager;
        manager = [AFHTTPSessionManager manager];
        if ([baseURL hasPrefix:@"https://api.curseforge.com/"]) {
            // Never forward the personal API key to a different host.
            [manager setTaskWillPerformHTTPRedirectionBlock:^NSURLRequest *(NSURLSession *session, NSURLSessionTask *task, NSURLResponse *response, NSURLRequest *request) {
                return [request.URL.host isEqual:@"api.curseforge.com"] && [request.URL.scheme isEqual:@"https"] ? request : nil;
            }];
        }
        if (post) manager.requestSerializer = [AFJSONRequestSerializer serializer];
        manager.requestSerializer.timeoutInterval = 30;
        if ([baseURL containsString:@"api.modrinth.com"]) {
            [manager.requestSerializer setValue:@"AngelAuraAmethyst/1.0 (https://github.com/AngelAuraMC/Amethyst-iOS)" forHTTPHeaderField:@"User-Agent"];
        }
        managers[key] = manager;
        return manager;
    }
}

- (id)requestEndpoint:(NSString *)endpoint params:(NSDictionary *)params post:(BOOL)post {
    self.lastError = nil;
    self.lastHTTPStatus = 0;
    __block id result;
    dispatch_group_t group = dispatch_group_create();
    dispatch_group_enter(group);
    NSString *url = [self.baseURL stringByAppendingPathComponent:endpoint];
    AFHTTPSessionManager *manager = SharedManager(self.baseURL, post);
    void (^success)(NSURLSessionDataTask *, id) = ^(NSURLSessionDataTask *task, id obj) {
        result = obj;
        dispatch_group_leave(group);
    };
    void (^failure)(NSURLSessionDataTask *, NSError *) = ^(NSURLSessionDataTask *operation, NSError *error) {
        NSHTTPURLResponse *response = (NSHTTPURLResponse *)operation.response;
        self.lastHTTPStatus = response.statusCode;
        self.lastError = error;
        if ([self.baseURL hasPrefix:@"https://api.curseforge.com/"]) {
            NSData *body = error.userInfo[AFNetworkingOperationFailingURLResponseDataErrorKey];
            NSString *bodyText = body ? [[NSString alloc] initWithData:body encoding:NSUTF8StringEncoding] : nil;
            NSString *sentKey = self.requestHeaders[@"x-api-key"] ?: @"";
            NSInteger oddCharacters = 0;
            for (NSUInteger i = 0; i < sentKey.length; i++) {
                unichar c = [sentKey characterAtIndex:i];
                if (c < 0x21 || c > 0x7E) oddCharacters++;
            }
            NSLog(@"[CurseForge] %@ failed with HTTP %ld, key length %lu, odd characters %ld, response: %@", endpoint, (long)response.statusCode, (unsigned long)sentKey.length, (long)oddCharacters, [bodyText substringToIndex:MIN(bodyText.length, 300)] ?: @"(none)");
            NSString *key = @{@401:@"pack.key", @403:@"pack.key", @429:@"pack.rate"}[@(response.statusCode)];
            if (key) self.lastError = [NSError errorWithDomain:@"CurseForge" code:response.statusCode
                userInfo:@{NSLocalizedDescriptionKey:localize(key, nil)}];
        }
        dispatch_group_leave(group);
    };
    if (post) [manager POST:url parameters:params headers:self.requestHeaders progress:nil success:success failure:failure];
    else [manager GET:url parameters:params headers:self.requestHeaders progress:nil success:success failure:failure];
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
    //NSLog(@"%@", result);
    return result;
}

- (void)installModpackFromDetail:(NSDictionary *)modDetail atIndex:(NSUInteger)selectedVersion {
    // Pass details to LauncherNavigationController
    NSDictionary* userInfo = @{
        @"detail": modDetail,
        @"index": @(selectedVersion)
    };
    [NSNotificationCenter.defaultCenter 
        postNotificationName:@"InstallModpack" 
        object:self userInfo:userInfo];
}

@end
