//
//  LCSourceGrid.m
//  LCSourceGrid - LiveContainer Sources UI Enhancer (iOS 15+, arm64)
//
//  Features:
//  - Removes LiveContainer's "too many apps in repo" truncation limit via UIKit UICollectionView
//  - Mode A (Flat): Top source pills ("All" + each repo) -> full IPA grid/cards
//  - Mode B (Two-Level): Styled Source cards/grid -> tap into repo -> full IPA grid/cards
//  - Switchable IPA layout: 3-col Grid / 4-col Grid / App Store-style List Cards
//  - Search, Sort (Default / Latest / A-Z), App Detail + Version Picker Sheet
//  - Native LiveContainer installation via livecontainer://install?url=...
//  - Floating toggle button on Sources tab (coexists cleanly with LCGridLayout on Apps tab)
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

#pragma mark - Constants & Keys

static NSString *const kLCSGEnabledKey       = @"LCSourceGrid.enabled";
static NSString *const kLCSGNavModeKey       = @"LCSourceGrid.navMode";      // 0 = Mode A (Flat), 1 = Mode B (Two-Level)
static NSString *const kLCSGLayoutModeKey    = @"LCSourceGrid.layoutMode";   // 0 = 3-col Grid, 1 = 4-col Grid, 2 = Card List
static NSString *const kLCSGSortModeKey      = @"LCSourceGrid.sortMode";     // 0 = Default, 1 = Date Desc, 2 = Name A-Z
static NSString *const kLCSGCustomSourcesKey = @"LCSourceGrid.customSources";
static NSString *const kLCSGLogFileName      = @"LCSourceGrid.log";
static BOOL gLCSGGridHookInstalled = NO;
static NSString *gLCSGLastDetectedSortRaw = @"(未检测到)";

typedef NS_ENUM(NSInteger, LCSGNavMode) {
    LCSGNavModeFlat = 0,      // 方案 A：顶部胶囊切换源，直接看全部 IPA
    LCSGNavModeTwoLevel = 1   // 方案 B：两级结构（源卡片列表 -> 点进看全部 IPA）
};

typedef NS_ENUM(NSInteger, LCSGLayoutMode) {
    LCSGLayoutModeGrid3 = 0,  // 3 列网格
    LCSGLayoutModeGrid4 = 1,  // 4 列网格
    LCSGLayoutModeCards = 2   // 精致横排卡片
};

typedef NS_ENUM(NSInteger, LCSGSortMode) {
    LCSGSortModeDefault = 0,
    LCSGSortModeDateDesc = 1,
    LCSGSortModeNameAsc = 2,
    LCSGSortModeNameDesc = 3
};

#pragma mark - Safe JSON & Color Helpers

static NSString *LCSGString(id obj) {
    if ([obj isKindOfClass:[NSString class]]) return (NSString *)obj;
    if ([obj isKindOfClass:[NSNumber class]]) return [(NSNumber *)obj stringValue];
    return nil;
}

static NSArray *LCSGArray(id obj) {
    return [obj isKindOfClass:[NSArray class]] ? (NSArray *)obj : nil;
}

static NSDictionary *LCSGDict(id obj) {
    return [obj isKindOfClass:[NSDictionary class]] ? (NSDictionary *)obj : nil;
}

static long long LCSGInt64(id obj) {
    if ([obj isKindOfClass:[NSNumber class]]) return [(NSNumber *)obj longLongValue];
    if ([obj isKindOfClass:[NSString class]]) return [(NSString *)obj longLongValue];
    return 0;
}

static UIColor *LCSGColorFromHex(NSString *hexString) {
    if (!hexString || hexString.length == 0) return nil;
    NSString *clean = [[hexString stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
                       stringByReplacingOccurrencesOfString:@"#" withString:@""];
    if (clean.length == 6) {
        unsigned int rgb = 0;
        if ([[NSScanner scannerWithString:clean] scanHexInt:&rgb]) {
            return [UIColor colorWithRed:((rgb >> 16) & 0xFF) / 255.0
                                   green:((rgb >> 8) & 0xFF) / 255.0
                                    blue:(rgb & 0xFF) / 255.0
                                   alpha:1.0];
        }
    }
    return nil;
}

static NSString *LCSGFormatByteSize(long long bytes) {
    if (bytes <= 0) return @"";
    double mb = (double)bytes / (1024.0 * 1024.0);
    if (mb >= 1024.0) {
        return [NSString stringWithFormat:@"%.2f GB", mb / 1024.0];
    } else if (mb >= 1.0) {
        return [NSString stringWithFormat:@"%.1f MB", mb];
    } else {
        return [NSString stringWithFormat:@"%.0f KB", (double)bytes / 1024.0];
    }
}

static NSString *LCSGNormalizeURL(NSString *urlStr) {
    if (!urlStr) return nil;
    NSString *trimmed = [urlStr stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length < 8) return nil;
    if (![trimmed hasPrefix:@"http://"] && ![trimmed hasPrefix:@"https://"]) return nil;
    return trimmed;
}

static NSString *LCSGHashString(NSString *str) {
    NSUInteger h = 5381;
    const char *cstr = [str UTF8String];
    if (!cstr) return @"0";
    while (*cstr) {
        h = ((h << 5) + h) + (unsigned char)(*cstr++);
    }
    return [NSString stringWithFormat:@"%016lx", (unsigned long)h];
}

#pragma mark - Logger

static void LCSGLog(NSString *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    NSLog(@"[LCSourceGrid] %@", msg);

    static dispatch_queue_t logQueue;
    static NSString *logPath;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        logQueue = dispatch_queue_create("com.lcsourcegrid.log", DISPATCH_QUEUE_SERIAL);
        NSArray *paths = NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES);
        NSString *logsDir = [paths.firstObject stringByAppendingPathComponent:@"Logs"];
        [[NSFileManager defaultManager] createDirectoryAtPath:logsDir withIntermediateDirectories:YES attributes:nil error:nil];
        logPath = [logsDir stringByAppendingPathComponent:kLCSGLogFileName];
    });

    dispatch_async(logQueue, ^{
        NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [NSDate date], msg];
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        if ([[NSFileManager defaultManager] fileExistsAtPath:logPath]) {
            NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:logPath];
            [fh seekToEndOfFile];
            [fh writeData:data];
            [fh closeFile];
        } else {
            [data writeToFile:logPath atomically:YES];
        }
    });
}

#pragma mark - Data Models

@interface LCSGAppVersion : NSObject
@property (nonatomic, copy) NSString *version;
@property (nonatomic, copy) NSString *date;
@property (nonatomic, copy) NSString *downloadURL;
@property (nonatomic, copy) NSString *localizedDescription;
@property (nonatomic, assign) long long size;
@end

@implementation LCSGAppVersion
@end

@interface LCSGAppItem : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *bundleIdentifier;
@property (nonatomic, copy) NSString *developerName;
@property (nonatomic, copy) NSString *subtitle;
@property (nonatomic, copy) NSString *localizedDescription;
@property (nonatomic, copy) NSString *iconURL;
@property (nonatomic, copy) NSString *tintColorHex;
@property (nonatomic, copy) NSString *version;
@property (nonatomic, copy) NSString *versionDate;
@property (nonatomic, copy) NSString *versionDescription;
@property (nonatomic, copy) NSString *downloadURL;
@property (nonatomic, assign) long long size;
@property (nonatomic, copy) NSString *sourceName;
@property (nonatomic, copy) NSString *sourceURL;
@property (nonatomic, strong) NSArray<LCSGAppVersion *> *versions;
@end

@implementation LCSGAppItem
@end

@interface LCSGSourceRepo : NSObject
@property (nonatomic, copy) NSString *url;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *subtitle;
@property (nonatomic, copy) NSString *iconURL;
@property (nonatomic, copy) NSString *tintColorHex;
@property (nonatomic, strong) NSArray<LCSGAppItem *> *apps;
@property (nonatomic, assign) BOOL isLoading;
@property (nonatomic, copy) NSString *errorMessage;
@end

@implementation LCSGSourceRepo
@end

#pragma mark - Image Loader & Cache

@interface LCSGImageLoader : NSObject
+ (instancetype)shared;
- (void)loadImageURL:(NSString *)urlString completion:(void (^)(UIImage * _Nullable image, NSString *urlString))completion;
@end

@implementation LCSGImageLoader {
    NSCache<NSString *, UIImage *> *_memCache;
    NSString *_diskDir;
    NSURLSession *_session;
    NSMutableDictionary<NSString *, NSMutableArray *> *_inflight;
    dispatch_queue_t _syncQueue;
}

+ (instancetype)shared {
    static LCSGImageLoader *inst;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[LCSGImageLoader alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _memCache = [[NSCache alloc] init];
        _memCache.countLimit = 400;
        _inflight = [NSMutableDictionary dictionary];
        _syncQueue = dispatch_queue_create("com.lcsourcegrid.imgcache", DISPATCH_QUEUE_SERIAL);

        NSArray *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
        _diskDir = [caches.firstObject stringByAppendingPathComponent:@"LCSourceGridIcons"];
        [[NSFileManager defaultManager] createDirectoryAtPath:_diskDir withIntermediateDirectories:YES attributes:nil error:nil];

        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
        cfg.timeoutIntervalForRequest = 15.0;
        cfg.HTTPMaximumConnectionsPerHost = 6;
        _session = [NSURLSession sessionWithConfiguration:cfg];
    }
    return self;
}

- (void)loadImageURL:(NSString *)urlString completion:(void (^)(UIImage *, NSString *))completion {
    if (!urlString || urlString.length == 0) {
        if (completion) completion(nil, urlString);
        return;
    }

    UIImage *cached = [_memCache objectForKey:urlString];
    if (cached) {
        if (completion) completion(cached, urlString);
        return;
    }

    NSString *diskPath = [_diskDir stringByAppendingPathComponent:[LCSGHashString(urlString) stringByAppendingPathExtension:@"img"]];

    dispatch_async(_syncQueue, ^{
        if ([[NSFileManager defaultManager] fileExistsAtPath:diskPath]) {
            NSData *data = [NSData dataWithContentsOfFile:diskPath];
            UIImage *img = data ? [UIImage imageWithData:data] : nil;
            if (img) {
                [self->_memCache setObject:img forKey:urlString];
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (completion) completion(img, urlString);
                });
                return;
            }
        }

        NSMutableArray *callbacks = self->_inflight[urlString];
        if (callbacks) {
            if (completion) [callbacks addObject:[completion copy]];
            return;
        }
        callbacks = [NSMutableArray array];
        if (completion) [callbacks addObject:[completion copy]];
        self->_inflight[urlString] = callbacks;

        NSURL *url = [NSURL URLWithString:urlString];
        if (!url) {
            NSArray *cbs = [self->_inflight[urlString] copy];
            [self->_inflight removeObjectForKey:urlString];
            dispatch_async(dispatch_get_main_queue(), ^{
                for (void (^cb)(UIImage *, NSString *) in cbs) cb(nil, urlString);
            });
            return;
        }

        NSURLSessionDataTask *task = [self->_session dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            UIImage *img = nil;
            if (data.length > 0 && !error) {
                img = [UIImage imageWithData:data];
                if (img) {
                    [self->_memCache setObject:img forKey:urlString];
                    [data writeToFile:diskPath atomically:YES];
                }
            }
            dispatch_async(self->_syncQueue, ^{
                NSArray *cbs = [self->_inflight[urlString] copy];
                [self->_inflight removeObjectForKey:urlString];
                dispatch_async(dispatch_get_main_queue(), ^{
                    for (void (^cb)(UIImage *, NSString *) in cbs) cb(img, urlString);
                });
            });
        }];
        [task resume];
    });
}

@end

#pragma mark - LiveContainer Source Discovery & Parser

@interface LCSGSourceManager : NSObject
@property (nonatomic, strong) NSMutableArray<LCSGSourceRepo *> *repos;
@property (nonatomic, strong) NSMutableArray<NSString *> *diagnosticNotes;
+ (instancetype)shared;
- (NSArray<NSString *> *)discoverAllSourceURLs;
- (void)reloadAllSourcesForceNetwork:(BOOL)forceNetwork onUpdate:(void (^)(void))onUpdate;
- (void)addCustomSourceURL:(NSString *)urlString;
- (void)removeCustomSourceURL:(NSString *)urlString;
- (void)installAppWithDownloadURL:(NSString *)downloadURL fromVC:(UIViewController *)vc;
@end

@implementation LCSGSourceManager {
    NSURLSession *_session;
    NSString *_repoCacheDir;
}

+ (instancetype)shared {
    static LCSGSourceManager *inst;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[LCSGSourceManager alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _repos = [NSMutableArray array];
        _diagnosticNotes = [NSMutableArray array];
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
        cfg.timeoutIntervalForRequest = 20.0;
        cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        _session = [NSURLSession sessionWithConfiguration:cfg];

        NSArray *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
        _repoCacheDir = [caches.firstObject stringByAppendingPathComponent:@"LCSourceGridRepos"];
        [[NSFileManager defaultManager] createDirectoryAtPath:_repoCacheDir withIntermediateDirectories:YES attributes:nil error:nil];
    }
    return self;
}

- (void)extractURLsFromObject:(id)obj intoSet:(NSMutableOrderedSet<NSString *> *)urls depth:(NSInteger)depth {
    if (!obj || depth > 5) return;

    if ([obj isKindOfClass:[NSString class]]) {
        NSString *s = (NSString *)obj;
        NSString *norm = LCSGNormalizeURL(s);
        if (norm) {
            [urls addObject:norm];
            return;
        }
        // Maybe JSON string
        if ([s hasPrefix:@"["] || [s hasPrefix:@"{"]) {
            NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
            id parsed = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
            if (parsed) {
                [self extractURLsFromObject:parsed intoSet:urls depth:depth + 1];
            }
        }
    } else if ([obj isKindOfClass:[NSURL class]]) {
        NSString *norm = LCSGNormalizeURL([(NSURL *)obj absoluteString]);
        if (norm) [urls addObject:norm];
    } else if ([obj isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)obj) {
            [self extractURLsFromObject:item intoSet:urls depth:depth + 1];
        }
    } else if ([obj isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dict = (NSDictionary *)obj;
        NSArray *preferredKeys = @[@"sourceURL", @"sourceUrl", @"url", @"repoURL", @"repoUrl", @"feedURL", @"link"];
        BOOL foundPreferred = NO;
        for (NSString *k in preferredKeys) {
            id val = dict[k];
            if (val) {
                [self extractURLsFromObject:val intoSet:urls depth:depth + 1];
                foundPreferred = YES;
            }
        }
        if (!foundPreferred) {
            for (NSString *k in dict) {
                NSString *lk = k.lowercaseString;
                if ([lk containsString:@"source"] || [lk containsString:@"repo"] || [lk containsString:@"url"]) {
                    [self extractURLsFromObject:dict[k] intoSet:urls depth:depth + 1];
                }
            }
        }
    } else if ([obj isKindOfClass:[NSData class]]) {
        NSData *data = (NSData *)obj;
        if (data.length == 0 || data.length > 5 * 1024 * 1024) return;
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (json) {
            [self extractURLsFromObject:json intoSet:urls depth:depth + 1];
            return;
        }
        id plist = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:nil error:nil];
        if (plist) {
            [self extractURLsFromObject:plist intoSet:urls depth:depth + 1];
            return;
        }
        // Fallback: scan UTF-8 text inside encoded blobs for https:// URLs
        NSString *utf8 = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (!utf8) utf8 = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
        if (utf8.length > 0) {
            NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"https?://[A-Za-z0-9._~:/?#\\[\\]@!$&'()*+,;=%-]+" options:0 error:nil];
            NSArray<NSTextCheckingResult *> *matches = [re matchesInString:utf8 options:0 range:NSMakeRange(0, utf8.length)];
            for (NSTextCheckingResult *m in matches) {
                NSString *candidate = LCSGNormalizeURL([utf8 substringWithRange:m.range]);
                if (candidate && ![candidate hasSuffix:@".png"] && ![candidate hasSuffix:@".jpg"] && ![candidate hasSuffix:@".jpeg"] && ![candidate hasSuffix:@".ipa"]) {
                    [urls addObject:candidate];
                }
            }
        }
    }
}

- (void)scanUserDefaults:(NSUserDefaults *)defaults label:(NSString *)label intoSet:(NSMutableOrderedSet<NSString *> *)urls {
    if (!defaults) return;
    NSDictionary *rep = [defaults dictionaryRepresentation];
    for (NSString *key in rep) {
        if ([key hasPrefix:@"LCSourceGrid."]) continue;
        NSString *lk = key.lowercaseString;
        if ([lk containsString:@"source"] || [lk containsString:@"repo"] || [lk containsString:@"altsource"]) {
            NSUInteger before = urls.count;
            [self extractURLsFromObject:rep[key] intoSet:urls depth:0];
            NSUInteger added = urls.count - before;
            [self.diagnosticNotes addObject:[NSString stringWithFormat:@"[%@] key=%@ (%@) -> +%lu URLs",
                                             label, key, NSStringFromClass([rep[key] class]), (unsigned long)added]];
        }
    }
}

- (void)scanDirectory:(NSString *)dirPath label:(NSString *)label intoSet:(NSMutableOrderedSet<NSString *> *)urls {
    if (!dirPath) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:dirPath error:nil];
    for (NSString *name in items) {
        NSString *lname = name.lowercaseString;
        if (!([lname containsString:@"source"] || [lname containsString:@"repo"])) continue;
        if (!([lname hasSuffix:@".json"] || [lname hasSuffix:@".plist"])) continue;
        NSString *full = [dirPath stringByAppendingPathComponent:name];
        NSData *data = [NSData dataWithContentsOfFile:full];
        if (!data) continue;
        NSUInteger before = urls.count;
        [self extractURLsFromObject:data intoSet:urls depth:0];
        NSUInteger added = urls.count - before;
        [self.diagnosticNotes addObject:[NSString stringWithFormat:@"[File:%@] %@ -> +%lu URLs",
                                         label, name, (unsigned long)added]];
    }
}

- (NSArray<NSString *> *)discoverAllSourceURLs {
    [self.diagnosticNotes removeAllObjects];
    NSMutableOrderedSet<NSString *> *urls = [NSMutableOrderedSet orderedSet];

    // 1. Standard UserDefaults
    [self scanUserDefaults:[NSUserDefaults standardUserDefaults] label:@"StandardUD" intoSet:urls];

    // 2. LiveContainer AppGroup UserDefaults (via LCSharedUtils if available)
    Class sharedUtils = NSClassFromString(@"LCSharedUtils");
    if (sharedUtils) {
        SEL udSel = NSSelectorFromString(@"appGroupUserDefault");
        if ([sharedUtils respondsToSelector:udSel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            id groupUD = [sharedUtils performSelector:udSel];
#pragma clang diagnostic pop
            if ([groupUD isKindOfClass:[NSUserDefaults class]]) {
                [self scanUserDefaults:(NSUserDefaults *)groupUD label:@"AppGroupUD" intoSet:urls];
            }
        }
        SEL pathSel = NSSelectorFromString(@"appGroupPath");
        if ([sharedUtils respondsToSelector:pathSel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            id gp = [sharedUtils performSelector:pathSel];
#pragma clang diagnostic pop
            if ([gp isKindOfClass:[NSString class]]) {
                [self scanDirectory:(NSString *)gp label:@"AppGroup" intoSet:urls];
                [self scanDirectory:[(NSString *)gp stringByAppendingPathComponent:@"LiveContainer"] label:@"AppGroup/LC" intoSet:urls];
            }
        }
    }

    // 3. Sandbox Documents & Application Support
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *appSup = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    [self scanDirectory:docs label:@"Documents" intoSet:urls];
    [self scanDirectory:appSup label:@"AppSupport" intoSet:urls];

    // 4. User custom added URLs inside LCSourceGrid
    NSArray *custom = [[NSUserDefaults standardUserDefaults] arrayForKey:kLCSGCustomSourcesKey];
    for (id item in custom) {
        NSString *norm = LCSGNormalizeURL(LCSGString(item));
        if (norm) [urls addObject:norm];
    }

    LCSGLog(@"Discovered %lu source URLs", (unsigned long)urls.count);
    return [urls array];
}

- (void)addCustomSourceURL:(NSString *)urlString {
    NSString *norm = LCSGNormalizeURL(urlString);
    if (!norm) return;
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    // 1. Write directly to LiveContainer's native LCAltStoreSourceURLs so both native and enhanced views stay in sync
    NSMutableArray *lcList = [NSMutableArray arrayWithArray:[ud arrayForKey:@"LCAltStoreSourceURLs"] ?: @[]];
    if (![lcList containsObject:norm]) {
        [lcList addObject:norm];
        [ud setObject:lcList forKey:@"LCAltStoreSourceURLs"];
    }
    // 2. Also keep in LCSourceGrid.customSources as fallback
    NSMutableArray *list = [NSMutableArray arrayWithArray:[ud arrayForKey:kLCSGCustomSourcesKey] ?: @[]];
    if (![list containsObject:norm]) {
        [list addObject:norm];
        [ud setObject:list forKey:kLCSGCustomSourcesKey];
    }
    [ud synchronize];
}

- (void)removeCustomSourceURL:(NSString *)urlString {
    if (!urlString) return;
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSMutableArray *lcList = [NSMutableArray arrayWithArray:[ud arrayForKey:@"LCAltStoreSourceURLs"] ?: @[]];
    [lcList removeObject:urlString];
    [ud setObject:lcList forKey:@"LCAltStoreSourceURLs"];

    NSMutableArray *list = [NSMutableArray arrayWithArray:[ud arrayForKey:kLCSGCustomSourcesKey] ?: @[]];
    [list removeObject:urlString];
    [ud setObject:list forKey:kLCSGCustomSourcesKey];
    [ud synchronize];
}

- (BOOL)parseJSONData:(NSData *)data intoRepo:(LCSGSourceRepo *)repo {
    if (data.length == 0) return NO;
    NSError *err = nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
    NSDictionary *root = LCSGDict(obj);
    if (!root || err) return NO;

    repo.name = LCSGString(root[@"name"]) ?: [NSURL URLWithString:repo.url].host ?: repo.url;
    repo.subtitle = LCSGString(root[@"subtitle"]) ?: LCSGString(root[@"description"]) ?: @"";
    repo.iconURL = LCSGString(root[@"iconURL"]) ?: LCSGString(root[@"sourceicon"]) ?: LCSGString(root[@"icon"]);
    repo.tintColorHex = LCSGString(root[@"tintColor"]);

    NSArray *rawApps = LCSGArray(root[@"apps"]);
    NSMutableArray<LCSGAppItem *> *parsedApps = [NSMutableArray arrayWithCapacity:rawApps.count];

    for (id entry in rawApps) {
        NSDictionary *d = LCSGDict(entry);
        if (!d) continue;

        LCSGAppItem *item = [[LCSGAppItem alloc] init];
        item.name = LCSGString(d[@"name"]) ?: @"Unknown App";
        item.bundleIdentifier = LCSGString(d[@"bundleIdentifier"]) ?: LCSGString(d[@"bundleID"]) ?: @"";
        item.developerName = LCSGString(d[@"developerName"]) ?: @"";
        item.subtitle = LCSGString(d[@"subtitle"]) ?: @"";
        item.localizedDescription = LCSGString(d[@"localizedDescription"]) ?: LCSGString(d[@"description"]) ?: @"";
        item.iconURL = LCSGString(d[@"iconURL"]) ?: LCSGString(d[@"icon"]);
        item.tintColorHex = LCSGString(d[@"tintColor"]) ?: repo.tintColorHex;
        item.sourceName = repo.name;
        item.sourceURL = repo.url;

        // Parse versions array (AltSource v2)
        NSArray *rawVersions = LCSGArray(d[@"versions"]);
        NSMutableArray<LCSGAppVersion *> *vers = [NSMutableArray array];
        for (id vEntry in rawVersions) {
            NSDictionary *vd = LCSGDict(vEntry);
            if (!vd) continue;
            LCSGAppVersion *v = [[LCSGAppVersion alloc] init];
            v.version = LCSGString(vd[@"version"]) ?: @"";
            v.date = LCSGString(vd[@"date"]) ?: @"";
            v.downloadURL = LCSGString(vd[@"downloadURL"]);
            v.localizedDescription = LCSGString(vd[@"localizedDescription"]) ?: @"";
            v.size = LCSGInt64(vd[@"size"]);
            if (v.downloadURL.length > 0) {
                [vers addObject:v];
            }
        }

        // Top-level fields (AltSource v1 / fallback)
        NSString *topVer = LCSGString(d[@"version"]);
        NSString *topDate = LCSGString(d[@"versionDate"]);
        NSString *topDesc = LCSGString(d[@"versionDescription"]);
        NSString *topDL = LCSGString(d[@"downloadURL"]);
        long long topSize = LCSGInt64(d[@"size"]);

        if (vers.count > 0) {
            item.versions = vers;
            LCSGAppVersion *latest = vers.firstObject;
            item.version = topVer.length > 0 ? topVer : latest.version;
            item.versionDate = topDate.length > 0 ? topDate : latest.date;
            item.versionDescription = topDesc.length > 0 ? topDesc : latest.localizedDescription;
            item.downloadURL = latest.downloadURL.length > 0 ? latest.downloadURL : topDL;
            item.size = latest.size > 0 ? latest.size : topSize;
        } else {
            item.version = topVer ?: @"";
            item.versionDate = topDate ?: @"";
            item.versionDescription = topDesc ?: @"";
            item.downloadURL = topDL ?: @"";
            item.size = topSize;
            if (item.downloadURL.length > 0) {
                LCSGAppVersion *single = [[LCSGAppVersion alloc] init];
                single.version = item.version.length > 0 ? item.version : @"Latest";
                single.date = item.versionDate;
                single.downloadURL = item.downloadURL;
                single.localizedDescription = item.versionDescription;
                single.size = item.size;
                item.versions = @[single];
            } else {
                item.versions = @[];
            }
        }

        if (item.downloadURL.length > 0) {
            [parsedApps addObject:item];
        }
    }

    repo.apps = parsedApps;
    repo.errorMessage = nil;
    return YES;
}

- (void)reloadAllSourcesForceNetwork:(BOOL)forceNetwork onUpdate:(void (^)(void))onUpdate {
    NSArray<NSString *> *urls = [self discoverAllSourceURLs];
    [self.repos removeAllObjects];

    for (NSString *urlStr in urls) {
        LCSGSourceRepo *repo = [[LCSGSourceRepo alloc] init];
        repo.url = urlStr;
        repo.name = [NSURL URLWithString:urlStr].host ?: urlStr;
        repo.apps = @[];
        repo.isLoading = YES;
        [self.repos addObject:repo];

        NSString *cachePath = [_repoCacheDir stringByAppendingPathComponent:[LCSGHashString(urlStr) stringByAppendingPathExtension:@"json"]];
        if (!forceNetwork && [[NSFileManager defaultManager] fileExistsAtPath:cachePath]) {
            NSData *cachedData = [NSData dataWithContentsOfFile:cachePath];
            if ([self parseJSONData:cachedData intoRepo:repo]) {
                repo.isLoading = NO;
            }
        }
    }

    if (onUpdate) {
        dispatch_async(dispatch_get_main_queue(), onUpdate);
    }

    for (LCSGSourceRepo *repo in [self.repos copy]) {
        if (!forceNetwork && !repo.isLoading && repo.apps.count > 0) continue;
        NSURL *url = [NSURL URLWithString:repo.url];
        if (!url) {
            repo.isLoading = NO;
            repo.errorMessage = @"无效链接";
            continue;
        }
        NSString *cachePath = [_repoCacheDir stringByAppendingPathComponent:[LCSGHashString(repo.url) stringByAppendingPathExtension:@"json"]];
        NSURLSessionDataTask *task = [_session dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            BOOL ok = NO;
            if (data.length > 0 && !error) {
                ok = [self parseJSONData:data intoRepo:repo];
                if (ok) {
                    [data writeToFile:cachePath atomically:YES];
                }
            }
            if (!ok) {
                repo.errorMessage = error ? error.localizedDescription : @"JSON 解析失败";
            }
            repo.isLoading = NO;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (onUpdate) onUpdate();
            });
        }];
        [task resume];
    }
}

- (void)installAppWithDownloadURL:(NSString *)downloadURL fromVC:(UIViewController *)vc {
    if (downloadURL.length == 0) return;

    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
    NSString *encoded = [downloadURL stringByAddingPercentEncodingWithAllowedCharacters:allowed];
    NSString *schemeStr = [NSString stringWithFormat:@"livecontainer://install?url=%@", encoded ?: @""];
    NSURL *installURL = [NSURL URLWithString:schemeStr];

    LCSGLog(@"Triggering install URL: %@", schemeStr);
    if (installURL) {
        [[UIApplication sharedApplication] openURL:installURL options:@{} completionHandler:^(BOOL success) {
            if (!success && vc) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"无法唤起原生安装"
                                                                                   message:@"已为你准备好直链，可复制后在 LiveContainer 中手动安装。"
                                                                            preferredStyle:UIAlertControllerStyleAlert];
                    [alert addAction:[UIAlertAction actionWithTitle:@"复制 IPA 链接" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
                        [UIPasteboard generalPasteboard].string = downloadURL;
                    }]];
                    [alert addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
                    [vc presentViewController:alert animated:YES completion:nil];
                });
            }
        }];
    }
}

@end

#pragma mark - UI Cells

// 1. Top Source Filter Pill Cell (Mode A)
@interface LCSGPillCell : UICollectionViewCell
@property (nonatomic, strong) UILabel *titleLabel;
- (void)configureWithTitle:(NSString *)title selected:(BOOL)selected;
@end

@implementation LCSGPillCell
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.contentView.layer.cornerRadius = 16;
        self.contentView.layer.masksToBounds = YES;
        _titleLabel = [[UILabel alloc] init];
        _titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        _titleLabel.textAlignment = NSTextAlignmentCenter;
        _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
        [self.contentView addSubview:_titleLabel];
        [NSLayoutConstraint activateConstraints:@[
            [_titleLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:12],
            [_titleLabel.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-12],
            [_titleLabel.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:6],
            [_titleLabel.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-6]
        ]];
    }
    return self;
}

- (void)configureWithTitle:(NSString *)title selected:(BOOL)selected {
    _titleLabel.text = title;
    if (selected) {
        self.contentView.backgroundColor = [UIColor systemBlueColor];
        _titleLabel.textColor = [UIColor whiteColor];
    } else {
        self.contentView.backgroundColor = [UIColor secondarySystemBackgroundColor];
        _titleLabel.textColor = [UIColor labelColor];
    }
}
@end

// 2. Source Repo Card Cell (Mode B Level 1)
@interface LCSGSourceCardCell : UICollectionViewCell
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *subtitleLabel;
@property (nonatomic, strong) UILabel *countBadge;
@property (nonatomic, copy) NSString *currentIconURL;
- (void)configureWithRepo:(LCSGSourceRepo *)repo;
@end

@implementation LCSGSourceCardCell
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.contentView.backgroundColor = [UIColor secondarySystemBackgroundColor];
        self.contentView.layer.cornerRadius = 18;
        self.contentView.layer.masksToBounds = YES;
        self.contentView.layer.borderWidth = 0.5;
        self.contentView.layer.borderColor = [[UIColor separatorColor] colorWithAlphaComponent:0.18].CGColor;
        self.contentView.layer.borderWidth = 0.5;
        self.contentView.layer.borderColor = [[UIColor separatorColor] colorWithAlphaComponent:0.2].CGColor;

        _iconView = [[UIImageView alloc] init];
        _iconView.contentMode = UIViewContentModeScaleAspectFill;
        _iconView.layer.cornerRadius = 12;
        _iconView.layer.masksToBounds = YES;
        _iconView.backgroundColor = [UIColor tertiarySystemFillColor];
        _iconView.translatesAutoresizingMaskIntoConstraints = NO;

        _nameLabel = [[UILabel alloc] init];
        _nameLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
        _nameLabel.textColor = [UIColor labelColor];
        _nameLabel.translatesAutoresizingMaskIntoConstraints = NO;

        _subtitleLabel = [[UILabel alloc] init];
        _subtitleLabel.font = [UIFont systemFontOfSize:12];
        _subtitleLabel.textColor = [UIColor secondaryLabelColor];
        _subtitleLabel.numberOfLines = 2;
        _subtitleLabel.translatesAutoresizingMaskIntoConstraints = NO;

        _countBadge = [[UILabel alloc] init];
        _countBadge.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
        _countBadge.textColor = [UIColor systemBlueColor];
        _countBadge.backgroundColor = [[UIColor systemBlueColor] colorWithAlphaComponent:0.12];
        _countBadge.textAlignment = NSTextAlignmentCenter;
        _countBadge.layer.cornerRadius = 11;
        _countBadge.layer.masksToBounds = YES;
        _countBadge.translatesAutoresizingMaskIntoConstraints = NO;

        [self.contentView addSubview:_iconView];
        [self.contentView addSubview:_nameLabel];
        [self.contentView addSubview:_subtitleLabel];
        [self.contentView addSubview:_countBadge];

        [NSLayoutConstraint activateConstraints:@[
            [_iconView.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:14],
            [_iconView.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
            [_iconView.widthAnchor constraintEqualToConstant:48],
            [_iconView.heightAnchor constraintEqualToConstant:48],

            [_countBadge.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-14],
            [_countBadge.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
            [_countBadge.heightAnchor constraintEqualToConstant:24],
            [_countBadge.widthAnchor constraintGreaterThanOrEqualToConstant:58],

            [_nameLabel.leadingAnchor constraintEqualToAnchor:_iconView.trailingAnchor constant:12],
            [_nameLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_countBadge.leadingAnchor constant:-10],
            [_nameLabel.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:14],

            [_subtitleLabel.leadingAnchor constraintEqualToAnchor:_nameLabel.leadingAnchor],
            [_subtitleLabel.trailingAnchor constraintEqualToAnchor:_countBadge.leadingAnchor constant:-10],
            [_subtitleLabel.topAnchor constraintEqualToAnchor:_nameLabel.bottomAnchor constant:3],
            [_subtitleLabel.bottomAnchor constraintLessThanOrEqualToAnchor:self.contentView.bottomAnchor constant:-10]
        ]];
    }
    return self;
}

- (void)configureWithRepo:(LCSGSourceRepo *)repo {
    _nameLabel.text = repo.name ?: repo.url;
    if (repo.errorMessage.length > 0) {
        _subtitleLabel.text = [NSString stringWithFormat:@"加载失败: %@", repo.errorMessage];
    } else {
        _subtitleLabel.text = repo.subtitle.length > 0 ? repo.subtitle : repo.url;
    }

    if (repo.isLoading) {
        _countBadge.text = @" 加载中 ";
    } else {
        _countBadge.text = [NSString stringWithFormat:@" %lu 个 ", (unsigned long)repo.apps.count];
    }

    self.currentIconURL = repo.iconURL;
    _iconView.image = [UIImage systemImageNamed:@"books.vertical.fill"];
    _iconView.tintColor = [UIColor systemBlueColor];

    if (repo.iconURL.length > 0) {
        NSString *targetURL = repo.iconURL;
        __weak typeof(self) weakSelf = self;
        [[LCSGImageLoader shared] loadImageURL:targetURL completion:^(UIImage *image, NSString *u) {
            if (image && [weakSelf.currentIconURL isEqualToString:u]) {
                weakSelf.iconView.image = image;
            }
        }];
    }
}
@end

// 3. App Grid Cell (3-col / 4-col)
@interface LCSGAppGridCell : UICollectionViewCell
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *versionLabel;
@property (nonatomic, copy) NSString *currentIconURL;
- (void)configureWithApp:(LCSGAppItem *)app;
@end

@implementation LCSGAppGridCell
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _iconView = [[UIImageView alloc] init];
        _iconView.contentMode = UIViewContentModeScaleAspectFill;
        _iconView.layer.cornerRadius = 16;
        _iconView.layer.masksToBounds = YES;
        _iconView.backgroundColor = [UIColor secondarySystemBackgroundColor];
        _iconView.layer.borderWidth = 0.5;
        _iconView.layer.borderColor = [[UIColor separatorColor] colorWithAlphaComponent:0.3].CGColor;
        _iconView.translatesAutoresizingMaskIntoConstraints = NO;

        _nameLabel = [[UILabel alloc] init];
        _nameLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
        _nameLabel.textColor = [UIColor labelColor];
        _nameLabel.textAlignment = NSTextAlignmentCenter;
        _nameLabel.numberOfLines = 1;
        _nameLabel.translatesAutoresizingMaskIntoConstraints = NO;

        _versionLabel = [[UILabel alloc] init];
        _versionLabel.font = [UIFont systemFontOfSize:10];
        _versionLabel.textColor = [UIColor secondaryLabelColor];
        _versionLabel.textAlignment = NSTextAlignmentCenter;
        _versionLabel.numberOfLines = 1;
        _versionLabel.translatesAutoresizingMaskIntoConstraints = NO;

        [self.contentView addSubview:_iconView];
        [self.contentView addSubview:_nameLabel];
        [self.contentView addSubview:_versionLabel];

        [NSLayoutConstraint activateConstraints:@[
            [_iconView.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:4],
            [_iconView.centerXAnchor constraintEqualToAnchor:self.contentView.centerXAnchor],
            [_iconView.widthAnchor constraintEqualToAnchor:self.contentView.widthAnchor multiplier:0.78],
            [_iconView.heightAnchor constraintEqualToAnchor:_iconView.widthAnchor],

            [_nameLabel.topAnchor constraintEqualToAnchor:_iconView.bottomAnchor constant:5],
            [_nameLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:2],
            [_nameLabel.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-2],

            [_versionLabel.topAnchor constraintEqualToAnchor:_nameLabel.bottomAnchor constant:1],
            [_versionLabel.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:2],
            [_versionLabel.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-2]
        ]];
    }
    return self;
}

- (void)configureWithApp:(LCSGAppItem *)app {
    _nameLabel.text = app.name;
    _versionLabel.text = app.version.length > 0 ? [NSString stringWithFormat:@"v%@", app.version] : app.sourceName;

    self.currentIconURL = app.iconURL;
    _iconView.image = [UIImage systemImageNamed:@"app.fill"];
    _iconView.tintColor = LCSGColorFromHex(app.tintColorHex) ?: [UIColor systemGray3Color];

    if (app.iconURL.length > 0) {
        NSString *targetURL = app.iconURL;
        __weak typeof(self) weakSelf = self;
        [[LCSGImageLoader shared] loadImageURL:targetURL completion:^(UIImage *image, NSString *u) {
            if (image && [weakSelf.currentIconURL isEqualToString:u]) {
                weakSelf.iconView.image = image;
            }
        }];
    }
}
@end

// 4. App Horizontal Card Cell
@interface LCSGAppCardCell : UICollectionViewCell
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *metaLabel;
@property (nonatomic, strong) UILabel *descLabel;
@property (nonatomic, strong) UIButton *installButton;
@property (nonatomic, copy) NSString *currentIconURL;
@property (nonatomic, copy) void (^onInstallTap)(void);
- (void)configureWithApp:(LCSGAppItem *)app;
@end

@implementation LCSGAppCardCell
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.contentView.backgroundColor = [UIColor secondarySystemBackgroundColor];
        self.contentView.layer.cornerRadius = 18;
        self.contentView.layer.masksToBounds = YES;

        _iconView = [[UIImageView alloc] init];
        _iconView.contentMode = UIViewContentModeScaleAspectFill;
        _iconView.layer.cornerRadius = 13;
        _iconView.layer.masksToBounds = YES;
        _iconView.backgroundColor = [UIColor tertiarySystemFillColor];
        _iconView.translatesAutoresizingMaskIntoConstraints = NO;

        _nameLabel = [[UILabel alloc] init];
        _nameLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
        _nameLabel.textColor = [UIColor labelColor];
        _nameLabel.translatesAutoresizingMaskIntoConstraints = NO;

        _metaLabel = [[UILabel alloc] init];
        _metaLabel.font = [UIFont systemFontOfSize:11];
        _metaLabel.textColor = [UIColor secondaryLabelColor];
        _metaLabel.translatesAutoresizingMaskIntoConstraints = NO;

        _descLabel = [[UILabel alloc] init];
        _descLabel.font = [UIFont systemFontOfSize:12];
        _descLabel.textColor = [UIColor secondaryLabelColor];
        _descLabel.numberOfLines = 1;
        _descLabel.translatesAutoresizingMaskIntoConstraints = NO;

        _installButton = [UIButton buttonWithType:UIButtonTypeSystem];
        [_installButton setTitle:@"安装" forState:UIControlStateNormal];
        _installButton.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBold];
        [_installButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        _installButton.backgroundColor = [UIColor systemBlueColor];
        _installButton.layer.cornerRadius = 15;
        _installButton.translatesAutoresizingMaskIntoConstraints = NO;
        [_installButton addTarget:self action:@selector(handleInstallTap) forControlEvents:UIControlEventTouchUpInside];

        [self.contentView addSubview:_iconView];
        [self.contentView addSubview:_nameLabel];
        [self.contentView addSubview:_metaLabel];
        [self.contentView addSubview:_descLabel];
        [self.contentView addSubview:_installButton];

        [NSLayoutConstraint activateConstraints:@[
            [_iconView.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:12],
            [_iconView.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
            [_iconView.widthAnchor constraintEqualToConstant:52],
            [_iconView.heightAnchor constraintEqualToConstant:52],

            [_installButton.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-12],
            [_installButton.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
            [_installButton.widthAnchor constraintEqualToConstant:62],
            [_installButton.heightAnchor constraintEqualToConstant:30],

            [_nameLabel.leadingAnchor constraintEqualToAnchor:_iconView.trailingAnchor constant:10],
            [_nameLabel.trailingAnchor constraintEqualToAnchor:_installButton.leadingAnchor constant:-8],
            [_nameLabel.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:12],

            [_metaLabel.leadingAnchor constraintEqualToAnchor:_nameLabel.leadingAnchor],
            [_metaLabel.trailingAnchor constraintEqualToAnchor:_nameLabel.trailingAnchor],
            [_metaLabel.topAnchor constraintEqualToAnchor:_nameLabel.bottomAnchor constant:2],

            [_descLabel.leadingAnchor constraintEqualToAnchor:_nameLabel.leadingAnchor],
            [_descLabel.trailingAnchor constraintEqualToAnchor:_nameLabel.trailingAnchor],
            [_descLabel.topAnchor constraintEqualToAnchor:_metaLabel.bottomAnchor constant:2]
        ]];
    }
    return self;
}

- (void)handleInstallTap {
    if (self.onInstallTap) self.onInstallTap();
}

- (void)configureWithApp:(LCSGAppItem *)app {
    _nameLabel.text = app.name;
    NSMutableArray *parts = [NSMutableArray array];
    if (app.version.length > 0) [parts addObject:app.version];
    if (app.size > 0) [parts addObject:LCSGFormatByteSize(app.size)];
    if (app.bundleIdentifier.length > 0) [parts addObject:app.bundleIdentifier];
    _metaLabel.text = [parts componentsJoinedByString:@" · "];
    _descLabel.text = app.subtitle.length > 0 ? app.subtitle : (app.localizedDescription.length > 0 ? app.localizedDescription : app.sourceName);

    UIColor *accent = LCSGColorFromHex(app.tintColorHex);
    _installButton.backgroundColor = accent ?: [UIColor systemBlueColor];
    self.contentView.backgroundColor = accent ? [accent colorWithAlphaComponent:0.12] : [UIColor secondarySystemBackgroundColor];

    self.currentIconURL = app.iconURL;
    _iconView.image = [UIImage systemImageNamed:@"app.fill"];
    _iconView.tintColor = accent ?: [UIColor systemGray3Color];

    if (app.iconURL.length > 0) {
        NSString *targetURL = app.iconURL;
        __weak typeof(self) weakSelf = self;
        [[LCSGImageLoader shared] loadImageURL:targetURL completion:^(UIImage *image, NSString *u) {
            if (image && [weakSelf.currentIconURL isEqualToString:u]) {
                weakSelf.iconView.image = image;
            }
        }];
    }
}
@end

#pragma mark - App Detail & Version Picker Sheet

@interface LCSGAppDetailViewController : UIViewController
@property (nonatomic, strong) LCSGAppItem *app;
@end

@implementation LCSGAppDetailViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemBackgroundColor];

    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:scroll];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 14;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:stack];

    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],

        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:20],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.leadingAnchor constant:20],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.trailingAnchor constant:-20],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-30]
    ]];

    // Header Row
    UIStackView *header = [[UIStackView alloc] init];
    header.axis = UILayoutConstraintAxisHorizontal;
    header.spacing = 14;
    header.alignment = UIStackViewAlignmentCenter;

    UIImageView *iconView = [[UIImageView alloc] init];
    iconView.contentMode = UIViewContentModeScaleAspectFill;
    iconView.layer.cornerRadius = 16;
    iconView.layer.masksToBounds = YES;
    iconView.backgroundColor = [UIColor secondarySystemBackgroundColor];
    iconView.image = [UIImage systemImageNamed:@"app.fill"];
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    [iconView.widthAnchor constraintEqualToConstant:68].active = YES;
    [iconView.heightAnchor constraintEqualToConstant:68].active = YES;
    if (self.app.iconURL.length > 0) {
        [[LCSGImageLoader shared] loadImageURL:self.app.iconURL completion:^(UIImage *image, NSString *u) {
            if (image) iconView.image = image;
        }];
    }

    UIStackView *titleCol = [[UIStackView alloc] init];
    titleCol.axis = UILayoutConstraintAxisVertical;
    titleCol.spacing = 4;

    UILabel *nameLbl = [[UILabel alloc] init];
    nameLbl.text = self.app.name;
    nameLbl.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];
    nameLbl.numberOfLines = 2;

    UILabel *subLbl = [[UILabel alloc] init];
    subLbl.text = [NSString stringWithFormat:@"%@ · %@", self.app.developerName.length > 0 ? self.app.developerName : self.app.sourceName, self.app.bundleIdentifier];
    subLbl.font = [UIFont systemFontOfSize:12];
    subLbl.textColor = [UIColor secondaryLabelColor];
    subLbl.numberOfLines = 2;

    [titleCol addArrangedSubview:nameLbl];
    [titleCol addArrangedSubview:subLbl];

    [header addArrangedSubview:iconView];
    [header addArrangedSubview:titleCol];
    [stack addArrangedSubview:header];

    // Primary Install Button + Copy Link Button
    UIStackView *btnRow = [[UIStackView alloc] init];
    btnRow.axis = UILayoutConstraintAxisHorizontal;
    btnRow.spacing = 10;
    btnRow.distribution = UIStackViewDistributionFillEqually;

    UIButton *installBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    NSString *btnTitle = self.app.version.length > 0 ? [NSString stringWithFormat:@"安装 v%@", self.app.version] : @"立即安装";
    [installBtn setTitle:btnTitle forState:UIControlStateNormal];
    [installBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    installBtn.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
    installBtn.backgroundColor = LCSGColorFromHex(self.app.tintColorHex) ?: [UIColor systemBlueColor];
    installBtn.layer.cornerRadius = 12;
    [installBtn.heightAnchor constraintEqualToConstant:44].active = YES;
    [installBtn addTarget:self action:@selector(tapInstallLatest) forControlEvents:UIControlEventTouchUpInside];

    UIButton *copyBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [copyBtn setTitle:@"复制 IPA 直链" forState:UIControlStateNormal];
    copyBtn.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    copyBtn.backgroundColor = [UIColor secondarySystemBackgroundColor];
    copyBtn.layer.cornerRadius = 12;
    [copyBtn.heightAnchor constraintEqualToConstant:44].active = YES;
    [copyBtn addTarget:self action:@selector(tapCopyURL) forControlEvents:UIControlEventTouchUpInside];

    [btnRow addArrangedSubview:installBtn];
    [btnRow addArrangedSubview:copyBtn];
    [stack addArrangedSubview:btnRow];

    // Description
    NSString *descText = self.app.localizedDescription.length > 0 ? self.app.localizedDescription : self.app.subtitle;
    if (descText.length > 0) {
        UILabel *descTitle = [[UILabel alloc] init];
        descTitle.text = @"应用简介";
        descTitle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
        [stack addArrangedSubview:descTitle];

        UILabel *descLbl = [[UILabel alloc] init];
        descLbl.text = descText;
        descLbl.font = [UIFont systemFontOfSize:14];
        descLbl.textColor = [UIColor secondaryLabelColor];
        descLbl.numberOfLines = 0;
        [stack addArrangedSubview:descLbl];
    }

    // Version History
    if (self.app.versions.count > 0) {
        UILabel *verTitle = [[UILabel alloc] init];
        verTitle.text = [NSString stringWithFormat:@"可用版本 (%lu)", (unsigned long)self.app.versions.count];
        verTitle.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
        [stack addArrangedSubview:verTitle];

        NSUInteger maxShow = MIN(self.app.versions.count, (NSUInteger)30);
        for (NSUInteger i = 0; i < maxShow; i++) {
            LCSGAppVersion *v = self.app.versions[i];
            UIView *row = [[UIView alloc] init];
            row.backgroundColor = [UIColor secondarySystemBackgroundColor];
            row.layer.cornerRadius = 12;
            row.translatesAutoresizingMaskIntoConstraints = NO;

            UILabel *vLbl = [[UILabel alloc] init];
            NSString *sizeStr = LCSGFormatByteSize(v.size);
            NSString *dateShort = v.date.length >= 10 ? [v.date substringToIndex:10] : (v.date ?: @"");
            vLbl.text = [NSString stringWithFormat:@"v%@  %@  %@", v.version ?: @"?", dateShort, sizeStr];
            vLbl.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
            vLbl.translatesAutoresizingMaskIntoConstraints = NO;

            UIButton *vBtn = [UIButton buttonWithType:UIButtonTypeSystem];
            [vBtn setTitle:@"安装" forState:UIControlStateNormal];
            vBtn.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightBold];
            vBtn.tag = (NSInteger)i;
            [vBtn addTarget:self action:@selector(tapInstallVersion:) forControlEvents:UIControlEventTouchUpInside];
            vBtn.translatesAutoresizingMaskIntoConstraints = NO;

            [row addSubview:vLbl];
            [row addSubview:vBtn];
            [NSLayoutConstraint activateConstraints:@[
                [row.heightAnchor constraintEqualToConstant:44],
                [vLbl.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:12],
                [vLbl.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
                [vBtn.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-12],
                [vBtn.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
                [vLbl.trailingAnchor constraintLessThanOrEqualToAnchor:vBtn.leadingAnchor constant:-8]
            ]];
            [stack addArrangedSubview:row];
        }
    }
}

- (void)tapInstallLatest {
    [self dismissViewControllerAnimated:YES completion:^{
        [[LCSGSourceManager shared] installAppWithDownloadURL:self.app.downloadURL fromVC:nil];
    }];
}

- (void)tapInstallVersion:(UIButton *)sender {
    NSInteger idx = sender.tag;
    if (idx >= 0 && (NSUInteger)idx < self.app.versions.count) {
        NSString *dl = self.app.versions[(NSUInteger)idx].downloadURL;
        [self dismissViewControllerAnimated:YES completion:^{
            [[LCSGSourceManager shared] installAppWithDownloadURL:dl fromVC:nil];
        }];
    }
}

- (void)tapCopyURL {
    [UIPasteboard generalPasteboard].string = self.app.downloadURL ?: @"";
    UIAlertController *ok = [UIAlertController alertControllerWithTitle:@"已复制" message:self.app.downloadURL preferredStyle:UIAlertControllerStyleAlert];
    [ok addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:ok animated:YES completion:nil];
}

@end

#pragma mark - Main Overlay Controller

static UIButton *LCSGMakeGlassCircleButton(NSString *symbolName, CGFloat size) {
    UIButtonConfiguration *bcfg = [UIButtonConfiguration plainButtonConfiguration];
    UIImageSymbolConfiguration *symCfg = [UIImageSymbolConfiguration configurationWithPointSize:(size >= 42.0 ? 17.0 : 15.0) weight:UIImageSymbolWeightSemibold];
    bcfg.image = [UIImage systemImageNamed:symbolName withConfiguration:symCfg];
    bcfg.baseForegroundColor = [UIColor labelColor];
    bcfg.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    bcfg.contentInsets = NSDirectionalEdgeInsetsZero;
    bcfg.background.visualEffect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterial];
    bcfg.background.strokeColor = [[UIColor separatorColor] colorWithAlphaComponent:0.28];
    bcfg.background.strokeWidth = 0.5;

    UIButton *btn = [UIButton buttonWithConfiguration:bcfg primaryAction:nil];
    btn.translatesAutoresizingMaskIntoConstraints = NO;
    btn.layer.shadowColor = [UIColor blackColor].CGColor;
    btn.layer.shadowOpacity = 0.08;
    btn.layer.shadowRadius = 6.0;
    btn.layer.shadowOffset = CGSizeMake(0, 2);
    return btn;
}

@interface LCSGOverlayViewController : UIViewController <UICollectionViewDataSource, UICollectionViewDelegateFlowLayout, UISearchBarDelegate>
@property (nonatomic, assign) LCSGNavMode navMode;
@property (nonatomic, assign) LCSGLayoutMode layoutMode;
@property (nonatomic, assign) LCSGSortMode sortMode;
@property (nonatomic, assign) NSInteger selectedPillIndex;
@property (nonatomic, strong, nullable) LCSGSourceRepo *activeRepo;
@property (nonatomic, copy) NSString *searchQuery;
@property (nonatomic, copy, nullable) void (^onRequestNativeSwitch)(void);

@property (nonatomic, strong) UIView *topBar;
@property (nonatomic, strong) UIButton *backButton;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UIButton *addSourceButton;
@property (nonatomic, strong) NSLayoutConstraint *addBtnWidthConstraint;
@property (nonatomic, strong) UIButton *layoutButton;
@property (nonatomic, strong) NSLayoutConstraint *layoutBtnWidthConstraint;
@property (nonatomic, strong) UIButton *menuButton;
@property (nonatomic, strong) UISearchBar *searchBar;
@property (nonatomic, strong) UICollectionView *pillCollectionView;
@property (nonatomic, strong) NSLayoutConstraint *pillHeightConstraint;
@property (nonatomic, strong) UICollectionView *mainCollectionView;
@property (nonatomic, strong) UILabel *emptyLabel;
@property (nonatomic, strong) UIRefreshControl *refreshControl;

@property (nonatomic, strong) NSArray<LCSGAppItem *> *displayedApps;
@end

@implementation LCSGOverlayViewController

- (instancetype)init {
    self = [super init];
    if (self) {
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        _navMode = [ud integerForKey:kLCSGNavModeKey];
        _layoutMode = [ud integerForKey:kLCSGLayoutModeKey];
        _sortMode = [ud integerForKey:kLCSGSortModeKey];
        _selectedPillIndex = 0;
        _searchQuery = @"";
        _displayedApps = @[];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemBackgroundColor];

    [self setupUI];
    [self reloadSourcesForce:NO];
}

- (void)setupUI {
    _topBar = [[UIView alloc] init];
    _topBar.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_topBar];

    _backButton = [UIButton buttonWithType:UIButtonTypeSystem];
    UIImageSymbolConfiguration *backCfg = [UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIImageSymbolWeightSemibold];
    [_backButton setImage:[UIImage systemImageNamed:@"chevron.left" withConfiguration:backCfg] forState:UIControlStateNormal];
    [_backButton setTitle:@" 源" forState:UIControlStateNormal];
    _backButton.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    _backButton.tintColor = [UIColor labelColor];
    [_backButton addTarget:self action:@selector(tapBack) forControlEvents:UIControlEventTouchUpInside];
    _backButton.hidden = YES;
    _backButton.translatesAutoresizingMaskIntoConstraints = NO;

    _titleLabel = [[UILabel alloc] init];
    _titleLabel.text = @"订阅源";
    _titleLabel.font = [UIFont systemFontOfSize:26 weight:UIFontWeightBold];
    _titleLabel.textColor = [UIColor labelColor];
    _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;

    // Glass circular buttons matching iOS 26 Liquid Glass aesthetic
    _addSourceButton = LCSGMakeGlassCircleButton(@"plus", 36.0);
    [_addSourceButton addTarget:self action:@selector(presentAddSourceAlert) forControlEvents:UIControlEventTouchUpInside];

    _layoutButton = LCSGMakeGlassCircleButton(@"square.grid.2x2", 36.0);
    _layoutButton.showsMenuAsPrimaryAction = YES;

    _menuButton = LCSGMakeGlassCircleButton(@"ellipsis", 36.0);
    _menuButton.showsMenuAsPrimaryAction = YES;

    [_topBar addSubview:_backButton];
    [_topBar addSubview:_titleLabel];
    [_topBar addSubview:_addSourceButton];
    [_topBar addSubview:_layoutButton];
    [_topBar addSubview:_menuButton];

    // Search Bar
    _searchBar = [[UISearchBar alloc] init];
    _searchBar.placeholder = @"搜索全部源中的 IPA 名称 / Bundle ID";
    _searchBar.searchBarStyle = UISearchBarStyleMinimal;
    _searchBar.delegate = self;
    _searchBar.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_searchBar];

    // Top Source Pills (Mode A)
    UICollectionViewFlowLayout *pillLayout = [[UICollectionViewFlowLayout alloc] init];
    pillLayout.scrollDirection = UICollectionViewScrollDirectionHorizontal;
    pillLayout.minimumInteritemSpacing = 8;
    pillLayout.sectionInset = UIEdgeInsetsMake(0, 14, 0, 14);

    _pillCollectionView = [[UICollectionView alloc] initWithFrame:CGRectZero collectionViewLayout:pillLayout];
    _pillCollectionView.backgroundColor = [UIColor clearColor];
    _pillCollectionView.showsHorizontalScrollIndicator = NO;
    _pillCollectionView.dataSource = self;
    _pillCollectionView.delegate = self;
    [_pillCollectionView registerClass:[LCSGPillCell class] forCellWithReuseIdentifier:@"PillCell"];
    _pillCollectionView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_pillCollectionView];

    // Main Collection View
    UICollectionViewFlowLayout *mainLayout = [[UICollectionViewFlowLayout alloc] init];
    mainLayout.scrollDirection = UICollectionViewScrollDirectionVertical;
    mainLayout.minimumInteritemSpacing = 10;
    mainLayout.minimumLineSpacing = 12;
    mainLayout.sectionInset = UIEdgeInsetsMake(10, 14, 100, 14);

    _mainCollectionView = [[UICollectionView alloc] initWithFrame:CGRectZero collectionViewLayout:mainLayout];
    _mainCollectionView.backgroundColor = [UIColor clearColor];
    _mainCollectionView.alwaysBounceVertical = YES;
    _mainCollectionView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    _mainCollectionView.dataSource = self;
    _mainCollectionView.delegate = self;
    [_mainCollectionView registerClass:[LCSGSourceCardCell class] forCellWithReuseIdentifier:@"SourceCardCell"];
    [_mainCollectionView registerClass:[LCSGAppGridCell class] forCellWithReuseIdentifier:@"AppGridCell"];
    [_mainCollectionView registerClass:[LCSGAppCardCell class] forCellWithReuseIdentifier:@"AppCardCell"];
    _mainCollectionView.translatesAutoresizingMaskIntoConstraints = NO;

    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleLongPress:)];
    lp.minimumPressDuration = 0.5;
    [_mainCollectionView addGestureRecognizer:lp];

    _refreshControl = [[UIRefreshControl alloc] init];
    [_refreshControl addTarget:self action:@selector(tapRefresh) forControlEvents:UIControlEventValueChanged];
    _mainCollectionView.refreshControl = _refreshControl;

    [self.view addSubview:_mainCollectionView];

    _emptyLabel = [[UILabel alloc] init];
    _emptyLabel.textAlignment = NSTextAlignmentCenter;
    _emptyLabel.numberOfLines = 0;
    _emptyLabel.font = [UIFont systemFontOfSize:14];
    _emptyLabel.textColor = [UIColor secondaryLabelColor];
    _emptyLabel.hidden = YES;
    _emptyLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_emptyLabel];

    _pillHeightConstraint = [_pillCollectionView.heightAnchor constraintEqualToConstant:40];
    _addBtnWidthConstraint = [_addSourceButton.widthAnchor constraintEqualToConstant:36];
    _layoutBtnWidthConstraint = [_layoutButton.widthAnchor constraintEqualToConstant:36];

    [NSLayoutConstraint activateConstraints:@[
        [_topBar.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:6],
        [_topBar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16],
        [_topBar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16],
        [_topBar.heightAnchor constraintEqualToConstant:42],

        [_backButton.leadingAnchor constraintEqualToAnchor:_topBar.leadingAnchor],
        [_backButton.centerYAnchor constraintEqualToAnchor:_topBar.centerYAnchor],

        [_titleLabel.leadingAnchor constraintEqualToAnchor:_topBar.leadingAnchor],
        [_titleLabel.centerYAnchor constraintEqualToAnchor:_topBar.centerYAnchor],
        [_titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_layoutButton.leadingAnchor constant:-10],

        [_menuButton.trailingAnchor constraintEqualToAnchor:_topBar.trailingAnchor],
        [_menuButton.centerYAnchor constraintEqualToAnchor:_topBar.centerYAnchor],
        [_menuButton.widthAnchor constraintEqualToConstant:36],
        [_menuButton.heightAnchor constraintEqualToConstant:36],

        [_layoutButton.trailingAnchor constraintEqualToAnchor:_menuButton.leadingAnchor constant:-8],
        [_layoutButton.centerYAnchor constraintEqualToAnchor:_topBar.centerYAnchor],
        _layoutBtnWidthConstraint,
        [_layoutButton.heightAnchor constraintEqualToConstant:36],

        [_addSourceButton.trailingAnchor constraintEqualToAnchor:_layoutButton.leadingAnchor constant:-8],
        [_addSourceButton.centerYAnchor constraintEqualToAnchor:_topBar.centerYAnchor],
        _addBtnWidthConstraint,
        [_addSourceButton.heightAnchor constraintEqualToConstant:36],

        [_searchBar.topAnchor constraintEqualToAnchor:_topBar.bottomAnchor constant:2],
        [_searchBar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:6],
        [_searchBar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-6],
        [_searchBar.heightAnchor constraintEqualToConstant:44],

        [_pillCollectionView.topAnchor constraintEqualToAnchor:_searchBar.bottomAnchor constant:2],
        [_pillCollectionView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_pillCollectionView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        _pillHeightConstraint,

        [_mainCollectionView.topAnchor constraintEqualToAnchor:_pillCollectionView.bottomAnchor constant:4],
        [_mainCollectionView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_mainCollectionView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_mainCollectionView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],

        [_emptyLabel.centerXAnchor constraintEqualToAnchor:_mainCollectionView.centerXAnchor],
        [_emptyLabel.centerYAnchor constraintEqualToAnchor:_mainCollectionView.centerYAnchor constant:-30],
        [_emptyLabel.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:32],
        [_emptyLabel.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-32]
    ]];

    [self updateChromeState];
}

- (BOOL)isShowingSourceList {
    return (self.navMode == LCSGNavModeTwoLevel && self.activeRepo == nil && self.searchQuery.length == 0);
}

- (NSString *)currentSortModeTitle {
    switch (self.sortMode) {
        case LCSGSortModeDateDesc: return @"最近更新";
        case LCSGSortModeNameAsc:  return @"名称升序";
        case LCSGSortModeNameDesc: return @"名称降序";
        default:                   return @"默认顺序";
    }
}

- (void)rebuildMenus {
    __weak typeof(self) weakSelf = self;

    // 1. Layout Picker Native UIMenu
    UIAction *grid3 = [UIAction actionWithTitle:@"3 列网格"
                                          image:[UIImage systemImageNamed:@"square.grid.2x2"]
                                     identifier:nil
                                        handler:^(UIAction *a) {
        weakSelf.layoutMode = LCSGLayoutModeGrid3;
        [[NSUserDefaults standardUserDefaults] setInteger:weakSelf.layoutMode forKey:kLCSGLayoutModeKey];
        [weakSelf updateChromeState];
        [weakSelf.mainCollectionView reloadData];
    }];
    grid3.state = (self.layoutMode == LCSGLayoutModeGrid3) ? UIMenuElementStateOn : UIMenuElementStateOff;

    UIAction *grid4 = [UIAction actionWithTitle:@"4 列网格"
                                          image:[UIImage systemImageNamed:@"square.grid.3x3"]
                                     identifier:nil
                                        handler:^(UIAction *a) {
        weakSelf.layoutMode = LCSGLayoutModeGrid4;
        [[NSUserDefaults standardUserDefaults] setInteger:weakSelf.layoutMode forKey:kLCSGLayoutModeKey];
        [weakSelf updateChromeState];
        [weakSelf.mainCollectionView reloadData];
    }];
    grid4.state = (self.layoutMode == LCSGLayoutModeGrid4) ? UIMenuElementStateOn : UIMenuElementStateOff;

    UIAction *cards = [UIAction actionWithTitle:@"精致卡片"
                                          image:[UIImage systemImageNamed:@"rectangle.grid.1x2"]
                                     identifier:nil
                                        handler:^(UIAction *a) {
        weakSelf.layoutMode = LCSGLayoutModeCards;
        [[NSUserDefaults standardUserDefaults] setInteger:weakSelf.layoutMode forKey:kLCSGLayoutModeKey];
        [weakSelf updateChromeState];
        [weakSelf.mainCollectionView reloadData];
    }];
    cards.state = (self.layoutMode == LCSGLayoutModeCards) ? UIMenuElementStateOn : UIMenuElementStateOff;

    _layoutButton.menu = [UIMenu menuWithTitle:@"展示布局" children:@[grid3, grid4, cards]];

    // 2. Main Ellipsis Native UIMenu (with inline secondary Sort submenu!)
    UIAction *modeA = [UIAction actionWithTitle:@"顶部胶囊平铺"
                                          image:[UIImage systemImageNamed:@"rectangle.topthird.inset.filled"]
                                     identifier:nil
                                        handler:^(UIAction *a) {
        weakSelf.navMode = LCSGNavModeFlat;
        weakSelf.activeRepo = nil;
        [[NSUserDefaults standardUserDefaults] setInteger:weakSelf.navMode forKey:kLCSGNavModeKey];
        [weakSelf rebuildDisplayedApps];
    }];
    modeA.state = (self.navMode == LCSGNavModeFlat) ? UIMenuElementStateOn : UIMenuElementStateOff;

    UIAction *modeB = [UIAction actionWithTitle:@"两级源卡片"
                                          image:[UIImage systemImageNamed:@"rectangle.stack"]
                                     identifier:nil
                                        handler:^(UIAction *a) {
        weakSelf.navMode = LCSGNavModeTwoLevel;
        weakSelf.activeRepo = nil;
        [[NSUserDefaults standardUserDefaults] setInteger:weakSelf.navMode forKey:kLCSGNavModeKey];
        [weakSelf rebuildDisplayedApps];
    }];
    modeB.state = (self.navMode == LCSGNavModeTwoLevel) ? UIMenuElementStateOn : UIMenuElementStateOff;

    UIMenu *browseSection = [UIMenu menuWithTitle:@""
                                            image:nil
                                       identifier:nil
                                          options:UIMenuOptionsDisplayInline
                                         children:@[modeA, modeB]];

    // Native Secondary Submenu for Sort
    NSArray<NSString *> *sortTitles = @[@"默认顺序", @"最近更新优先", @"名称升序 (A-Z)", @"名称降序 (Z-A)"];
    NSArray<NSString *> *sortIcons  = @[@"ellipsis", @"clock", @"arrow.down", @"arrow.up"];
    NSMutableArray<UIAction *> *sortActions = [NSMutableArray array];
    for (NSInteger i = 0; i < (NSInteger)sortTitles.count; i++) {
        UIAction *sa = [UIAction actionWithTitle:sortTitles[(NSUInteger)i]
                                           image:[UIImage systemImageNamed:sortIcons[(NSUInteger)i]]
                                      identifier:nil
                                         handler:^(UIAction *a) {
            weakSelf.sortMode = (LCSGSortMode)i;
            [[NSUserDefaults standardUserDefaults] setInteger:weakSelf.sortMode forKey:kLCSGSortModeKey];
            [[NSUserDefaults standardUserDefaults] synchronize];
            [weakSelf rebuildDisplayedApps];
        }];
        sa.state = (self.sortMode == i) ? UIMenuElementStateOn : UIMenuElementStateOff;
        [sortActions addObject:sa];
    }

    UIMenu *sortSubmenu = [UIMenu menuWithTitle:@"排序方式"
                                          image:[UIImage systemImageNamed:@"arrow.up.arrow.down"]
                                     identifier:nil
                                        options:0
                                       children:sortActions];
    if (@available(iOS 16.0, *)) {
        sortSubmenu.subtitle = [self currentSortModeTitle];
    }

    // Source Management & Native Switch Section
    UIAction *addAction = [UIAction actionWithTitle:@"添加订阅源"
                                              image:[UIImage systemImageNamed:@"plus.circle"]
                                         identifier:nil
                                            handler:^(UIAction *a) {
        [weakSelf presentAddSourceAlert];
    }];

    UIAction *refreshAction = [UIAction actionWithTitle:@"刷新全部订阅源"
                                                  image:[UIImage systemImageNamed:@"arrow.clockwise"]
                                             identifier:nil
                                                handler:^(UIAction *a) {
        [weakSelf tapRefresh];
    }];

    UIAction *nativeSwitch = [UIAction actionWithTitle:@"切回 LC 原生源视图"
                                                 image:[UIImage systemImageNamed:@"arrow.uturn.backward"]
                                            identifier:nil
                                               handler:^(UIAction *a) {
        if (weakSelf.onRequestNativeSwitch) weakSelf.onRequestNativeSwitch();
    }];

    UIAction *diagAction = [UIAction actionWithTitle:@"诊断信息"
                                               image:[UIImage systemImageNamed:@"info.circle"]
                                          identifier:nil
                                             handler:^(UIAction *a) {
        [weakSelf presentDiagnosticsAlert];
    }];

    UIMenu *toolsSection = [UIMenu menuWithTitle:@""
                                           image:nil
                                      identifier:nil
                                         options:UIMenuOptionsDisplayInline
                                        children:@[addAction, refreshAction, nativeSwitch, diagAction]];

    NSMutableArray<UIMenuElement *> *menuSections = [NSMutableArray arrayWithObject:browseSection];
    if (![self isShowingSourceList]) {
        [menuSections addObject:sortSubmenu];
    }
    [menuSections addObject:toolsSection];
    _menuButton.menu = [UIMenu menuWithTitle:@"" children:menuSections];
}

- (void)updateChromeState {
    BOOL showPills = (self.navMode == LCSGNavModeFlat);
    _pillHeightConstraint.constant = showPills ? 40 : 0;
    _pillCollectionView.hidden = !showPills;

    BOOL showBack = (self.navMode == LCSGNavModeTwoLevel && self.activeRepo != nil);
    _backButton.hidden = !showBack;
    _titleLabel.hidden = showBack;

    BOOL showingRepos = [self isShowingSourceList];

    // On Level 1 Source List: show [+] and [...], HIDE layout button completely!
    // On IPA views (Level 2 or Mode A): show [Layout] and [...], hide [+] (still accessible in [...] menu)
    _layoutButton.hidden = showingRepos;
    _layoutBtnWidthConstraint.constant = showingRepos ? 0 : 36;

    _addSourceButton.hidden = !showingRepos;
    _addBtnWidthConstraint.constant = showingRepos ? 36 : 0;

    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:15 weight:UIImageSymbolWeightSemibold];
    NSString *layoutIcon = @"square.grid.2x2";
    if (self.layoutMode == LCSGLayoutModeGrid4) layoutIcon = @"square.grid.3x3";
    else if (self.layoutMode == LCSGLayoutModeCards) layoutIcon = @"rectangle.grid.1x2";
    UIButtonConfiguration *lcfg = _layoutButton.configuration;
    lcfg.image = [UIImage systemImageNamed:layoutIcon withConfiguration:cfg];
    _layoutButton.configuration = lcfg;

    if (showBack) {
        [_backButton setTitle:[NSString stringWithFormat:@" %@ (%lu)", self.activeRepo.name, (unsigned long)self.displayedApps.count] forState:UIControlStateNormal];
    } else if (showingRepos) {
        _titleLabel.text = [NSString stringWithFormat:@"订阅源 (%lu)", (unsigned long)[LCSGSourceManager shared].repos.count];
    } else {
        _titleLabel.text = [NSString stringWithFormat:@"源 · %lu 个 IPA", (unsigned long)self.displayedApps.count];
    }

    [self rebuildMenus];
}

- (void)rebuildDisplayedApps {
    NSArray<LCSGSourceRepo *> *repos = [LCSGSourceManager shared].repos;
    NSMutableArray<LCSGAppItem *> *result = [NSMutableArray array];

    if (self.navMode == LCSGNavModeTwoLevel && self.activeRepo != nil) {
        [result addObjectsFromArray:self.activeRepo.apps ?: @[]];
    } else if (self.navMode == LCSGNavModeFlat) {
        if (self.selectedPillIndex <= 0 || (NSUInteger)(self.selectedPillIndex - 1) >= repos.count) {
            for (LCSGSourceRepo *r in repos) {
                [result addObjectsFromArray:r.apps ?: @[]];
            }
        } else {
            LCSGSourceRepo *r = repos[(NSUInteger)(self.selectedPillIndex - 1)];
            [result addObjectsFromArray:r.apps ?: @[]];
        }
    } else if (self.searchQuery.length > 0) {
        for (LCSGSourceRepo *r in repos) {
            [result addObjectsFromArray:r.apps ?: @[]];
        }
    }

    if (self.searchQuery.length > 0) {
        NSString *q = self.searchQuery.lowercaseString;
        NSMutableArray<LCSGAppItem *> *filtered = [NSMutableArray array];
        for (LCSGAppItem *app in result) {
            if ([app.name.lowercaseString containsString:q] ||
                [app.bundleIdentifier.lowercaseString containsString:q] ||
                [app.subtitle.lowercaseString containsString:q] ||
                [app.sourceName.lowercaseString containsString:q]) {
                [filtered addObject:app];
            }
        }
        result = filtered;
    }

    if (self.sortMode == LCSGSortModeNameAsc) {
        [result sortUsingComparator:^NSComparisonResult(LCSGAppItem *a, LCSGAppItem *b) {
            return [a.name localizedStandardCompare:b.name];
        }];
    } else if (self.sortMode == LCSGSortModeNameDesc) {
        [result sortUsingComparator:^NSComparisonResult(LCSGAppItem *a, LCSGAppItem *b) {
            return [b.name localizedStandardCompare:a.name];
        }];
    } else if (self.sortMode == LCSGSortModeDateDesc) {
        [result sortUsingComparator:^NSComparisonResult(LCSGAppItem *a, LCSGAppItem *b) {
            NSString *da = a.versionDate ?: @"";
            NSString *db = b.versionDate ?: @"";
            return [db compare:da];
        }];
    }

    self.displayedApps = result;
    [self updateChromeState];

    if (repos.count == 0) {
        _emptyLabel.hidden = NO;
        _emptyLabel.text = @"暂无订阅源\n\n点击右上角「+」即可直接添加源链接";
    } else if (![self isShowingSourceList] && self.displayedApps.count == 0) {
        _emptyLabel.hidden = NO;
        _emptyLabel.text = self.searchQuery.length > 0 ? @"没有匹配的 IPA" : @"正在拉取订阅源或该源为空";
    } else {
        _emptyLabel.hidden = YES;
    }

    [_pillCollectionView reloadData];
    [_mainCollectionView reloadData];
}

- (void)reloadSourcesForce:(BOOL)force {
    __weak typeof(self) weakSelf = self;
    [[LCSGSourceManager shared] reloadAllSourcesForceNetwork:force onUpdate:^{
        [weakSelf.refreshControl endRefreshing];
        [weakSelf rebuildDisplayedApps];
    }];
}

#pragma mark - Actions

- (void)tapBack {
    self.activeRepo = nil;
    [self rebuildDisplayedApps];
}

- (void)tapRefresh {
    [self reloadSourcesForce:YES];
}

- (void)presentDiagnosticsAlert {
    NSMutableArray *diagLines = [NSMutableArray arrayWithArray:[LCSGSourceManager shared].diagnosticNotes ?: @[]];
    [diagLines insertObject:[NSString stringWithFormat:@"[App网格排序联动] Hook=%@ | 当前LCAppSortType=%@", gLCSGGridHookInstalled ? @"已启用" : @"未检测到LCGridLayout", gLCSGLastDetectedSortRaw] atIndex:0];
    NSString *diag = [diagLines componentsJoinedByString:@"\n"];
    UIAlertController *dAlert = [UIAlertController alertControllerWithTitle:@"诊断信息" message:diag preferredStyle:UIAlertControllerStyleAlert];
    [dAlert addAction:[UIAlertAction actionWithTitle:@"复制" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
        [UIPasteboard generalPasteboard].string = diag;
    }]];
    [dAlert addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:dAlert animated:YES completion:nil];
}

- (void)handleLongPress:(UILongPressGestureRecognizer *)gr {
    if (gr.state != UIGestureRecognizerStateBegan) return;
    if (![self isShowingSourceList]) return;
    CGPoint pt = [gr locationInView:_mainCollectionView];
    NSIndexPath *ip = [_mainCollectionView indexPathForItemAtPoint:pt];
    if (!ip || (NSUInteger)ip.item >= [LCSGSourceManager shared].repos.count) return;

    LCSGSourceRepo *repo = [LCSGSourceManager shared].repos[(NSUInteger)ip.item];
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:repo.name message:repo.url preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"复制源链接" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [UIPasteboard generalPasteboard].string = repo.url ?: @"";
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"删除此订阅源" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        [[LCSGSourceManager shared] removeCustomSourceURL:repo.url];
        [self reloadSourcesForce:NO];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)presentAddSourceAlert {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"添加订阅源"
                                                                   message:@"输入或粘贴 AltStore / SideStore 源链接（同步写入 LiveContainer 原生订阅源）"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"https://example.com/apps.json";
        tf.keyboardType = UIKeyboardTypeURL;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
        NSString *clip = [UIPasteboard generalPasteboard].string;
        if (LCSGNormalizeURL(clip)) tf.text = clip;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"添加并刷新" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *rawText = alert.textFields.firstObject.text ?: @"";
        NSArray<NSString *> *parts = [rawText componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSInteger addedCount = 0;
        for (NSString *p in parts) {
            NSString *norm = LCSGNormalizeURL(p);
            if (norm) {
                [[LCSGSourceManager shared] addCustomSourceURL:norm];
                addedCount++;
            }
        }
        if (addedCount > 0) {
            [self reloadSourcesForce:YES];
        } else {
            UIAlertController *err = [UIAlertController alertControllerWithTitle:@"链接格式无效"
                                                                         message:@"请确认链接以 http:// 或 https:// 开头"
                                                                  preferredStyle:UIAlertControllerStyleAlert];
            [err addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:err animated:YES completion:nil];
        }
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - UISearchBarDelegate

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText {
    self.searchQuery = searchText ?: @"";
    [self rebuildDisplayedApps];
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    [searchBar resignFirstResponder];
}

#pragma mark - UICollectionViewDataSource & Delegate

- (NSInteger)collectionView:(UICollectionView *)collectionView numberOfItemsInSection:(NSInteger)section {
    if (collectionView == _pillCollectionView) {
        return (NSInteger)[LCSGSourceManager shared].repos.count + 1;
    }
    if ([self isShowingSourceList]) {
        return (NSInteger)[LCSGSourceManager shared].repos.count;
    }
    return (NSInteger)self.displayedApps.count;
}

- (__kindof UICollectionViewCell *)collectionView:(UICollectionView *)collectionView cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    if (collectionView == _pillCollectionView) {
        LCSGPillCell *cell = [collectionView dequeueReusableCellWithReuseIdentifier:@"PillCell" forIndexPath:indexPath];
        if (indexPath.item == 0) {
            NSUInteger total = 0;
            for (LCSGSourceRepo *r in [LCSGSourceManager shared].repos) total += r.apps.count;
            [cell configureWithTitle:[NSString stringWithFormat:@"全部 (%lu)", (unsigned long)total] selected:(self.selectedPillIndex == 0)];
        } else {
            LCSGSourceRepo *repo = [LCSGSourceManager shared].repos[(NSUInteger)(indexPath.item - 1)];
            NSString *t = [NSString stringWithFormat:@"%@ (%lu)", repo.name, (unsigned long)repo.apps.count];
            [cell configureWithTitle:t selected:(self.selectedPillIndex == indexPath.item)];
        }
        return cell;
    }

    if ([self isShowingSourceList]) {
        LCSGSourceCardCell *cell = [collectionView dequeueReusableCellWithReuseIdentifier:@"SourceCardCell" forIndexPath:indexPath];
        LCSGSourceRepo *repo = [LCSGSourceManager shared].repos[(NSUInteger)indexPath.item];
        [cell configureWithRepo:repo];
        return cell;
    }

    LCSGAppItem *app = self.displayedApps[(NSUInteger)indexPath.item];
    if (self.layoutMode == LCSGLayoutModeCards) {
        LCSGAppCardCell *cell = [collectionView dequeueReusableCellWithReuseIdentifier:@"AppCardCell" forIndexPath:indexPath];
        [cell configureWithApp:app];
        __weak typeof(self) weakSelf = self;
        cell.onInstallTap = ^{
            [[LCSGSourceManager shared] installAppWithDownloadURL:app.downloadURL fromVC:weakSelf];
        };
        return cell;
    } else {
        LCSGAppGridCell *cell = [collectionView dequeueReusableCellWithReuseIdentifier:@"AppGridCell" forIndexPath:indexPath];
        [cell configureWithApp:app];
        return cell;
    }
}

- (CGSize)collectionView:(UICollectionView *)collectionView layout:(UICollectionViewLayout *)collectionViewLayout sizeForItemAtIndexPath:(NSIndexPath *)indexPath {
    if (collectionView == _pillCollectionView) {
        NSString *title = @"";
        if (indexPath.item == 0) {
            NSUInteger total = 0;
            for (LCSGSourceRepo *r in [LCSGSourceManager shared].repos) total += r.apps.count;
            title = [NSString stringWithFormat:@"全部 (%lu)", (unsigned long)total];
        } else {
            LCSGSourceRepo *repo = [LCSGSourceManager shared].repos[(NSUInteger)(indexPath.item - 1)];
            title = [NSString stringWithFormat:@"%@ (%lu)", repo.name, (unsigned long)repo.apps.count];
        }
        CGSize textSize = [title sizeWithAttributes:@{NSFontAttributeName: [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold]}];
        return CGSizeMake(ceil(textSize.width) + 28.0, 32.0);
    }

    CGFloat width = collectionView.bounds.size.width - 28.0;
    if (width < 100) width = UIScreen.mainScreen.bounds.size.width - 28.0;

    if ([self isShowingSourceList]) {
        return CGSizeMake(width, 76);
    }
    if (self.layoutMode == LCSGLayoutModeCards) {
        return CGSizeMake(width, 78);
    }
    NSInteger cols = (self.layoutMode == LCSGLayoutModeGrid4) ? 4 : 3;
    CGFloat spacing = 10.0 * (cols - 1);
    CGFloat itemW = floor((width - spacing) / cols);
    CGFloat itemH = itemW * 0.78 + 42.0;
    return CGSizeMake(itemW, itemH);
}

- (void)collectionView:(UICollectionView *)collectionView didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    if (collectionView == _pillCollectionView) {
        self.selectedPillIndex = indexPath.item;
        [self rebuildDisplayedApps];
        [collectionView scrollToItemAtIndexPath:indexPath atScrollPosition:UICollectionViewScrollPositionCenteredHorizontally animated:YES];
        return;
    }

    if ([self isShowingSourceList]) {
        LCSGSourceRepo *repo = [LCSGSourceManager shared].repos[(NSUInteger)indexPath.item];
        self.activeRepo = repo;
        [self rebuildDisplayedApps];
        return;
    }

    LCSGAppItem *app = self.displayedApps[(NSUInteger)indexPath.item];
    LCSGAppDetailViewController *detail = [[LCSGAppDetailViewController alloc] init];
    detail.app = app;
    if (@available(iOS 15.0, *)) {
        UISheetPresentationController *sheet = detail.sheetPresentationController;
        sheet.detents = @[UISheetPresentationControllerDetent.mediumDetent, UISheetPresentationControllerDetent.largeDetent];
        sheet.prefersGrabberVisible = YES;
    }
    [self presentViewController:detail animated:YES completion:nil];
}

@end

#pragma mark - LCGridLayout Sort Sync Patch (Syncs App Grid with LC Top-Right Sort Menu)

static __weak UIViewController *gLCSGGridController = nil;
static NSString *gLCSGLastSortSignature = nil;
static void (*gOrigLGFilter)(id, SEL) = NULL;
static void (*gOrigLGLayoutSubviews)(id, SEL) = NULL;
static void (*gOrigLGScrollDidScroll)(id, SEL, id) = NULL;
static void (*gOrigLGSyncLayout)(id, SEL) = NULL;

static NSUserDefaults *LCSGAppGroupUserDefaults(void) {
    static NSUserDefaults *cached = nil;
    static BOOL initialized = NO;
    if (!initialized) {
        initialized = YES;
        Class sharedUtils = NSClassFromString(@"LCSharedUtils");
        if (sharedUtils) {
            SEL idSel = NSSelectorFromString(@"appGroupID");
            if ([sharedUtils respondsToSelector:idSel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                id gid = [sharedUtils performSelector:idSel];
#pragma clang diagnostic pop
                if ([gid isKindOfClass:[NSString class]] && [(NSString *)gid length] > 0) {
                    cached = [[NSUserDefaults alloc] initWithSuiteName:(NSString *)gid];
                }
            }
            if (!cached) {
                SEL udSel = NSSelectorFromString(@"appGroupUserDefault");
                if ([sharedUtils respondsToSelector:udSel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                    id gud = [sharedUtils performSelector:udSel];
#pragma clang diagnostic pop
                    if ([gud isKindOfClass:[NSUserDefaults class]]) cached = (NSUserDefaults *)gud;
                }
            }
        }
    }
    return cached;
}

static id LCSGReadHostDefaultForKey(NSString *key) {
    NSUserDefaults *groupUD = LCSGAppGroupUserDefaults();
    id val = groupUD ? [groupUD objectForKey:key] : nil;
    if (val) return val;
    return [[NSUserDefaults standardUserDefaults] objectForKey:key];
}

static NSString *LCSGCurrentAppSortTypeRaw(void) {
    id raw = LCSGReadHostDefaultForKey(@"LCAppSortType");
    if ([raw isKindOfClass:[NSString class]]) return (NSString *)raw;
    if ([raw isKindOfClass:[NSNumber class]]) return [(NSNumber *)raw stringValue];
    return @"";
}

static id LCSGSafeValueForKey(id obj, NSString *key) {
    if (!obj || !key) return nil;
    @try {
        return [obj valueForKey:key];
    } @catch (NSException *ex) {
        return nil;
    }
}

static id LCSGGetIvarObject(id obj, const char *ivarName, NSString *fallbackKey) {
    if (!obj) return nil;
    Ivar ivar = class_getInstanceVariable([obj class], ivarName);
    if (ivar) return object_getIvar(obj, ivar);
    return LCSGSafeValueForKey(obj, fallbackKey);
}

static void LCSGSetIvarObject(id obj, const char *ivarName, NSString *fallbackKey, id value) {
    if (!obj) return;
    Ivar ivar = class_getInstanceVariable([obj class], ivarName);
    if (ivar) {
        object_setIvar(obj, ivar, value);
    } else {
        @try { [obj setValue:value forKey:fallbackKey]; } @catch (NSException *ex) {}
    }
}

static NSString *LCSGEntryDisplayName(id entry) {
    NSString *name = LCSGString(LCSGSafeValueForKey(entry, @"name"));
    if (name.length == 0) name = LCSGString(LCSGSafeValueForKey(entry, @"originalName"));
    if (name.length == 0) name = LCSGString(LCSGSafeValueForKey(entry, @"folder"));
    return name ?: @"";
}

static NSDate *LCSGEntryInstallDate(id entry) {
    NSURL *url = LCSGSafeValueForKey(entry, @"url");
    if (![url isKindOfClass:[NSURL class]]) return [NSDate distantPast];

    // Check LCAppInfo.plist first if it has an install date
    NSURL *plistURL = [url URLByAppendingPathComponent:@"LCAppInfo.plist"];
    NSDictionary *plist = [NSDictionary dictionaryWithContentsOfURL:plistURL];
    if (plist) {
        for (NSString *k in @[@"installDate", @"installedDate", @"LCInstallDate", @"dateInstalled"]) {
            id v = plist[k];
            if ([v isKindOfClass:[NSDate class]]) return (NSDate *)v;
            if ([v isKindOfClass:[NSNumber class]]) return [NSDate dateWithTimeIntervalSince1970:[(NSNumber *)v doubleValue]];
        }
    }

    NSDate *creation = nil;
    [url getResourceValue:&creation forKey:NSURLCreationDateKey error:nil];
    if (creation) return creation;

    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:url.path error:nil];
    return attrs[NSFileCreationDate] ?: attrs[NSFileModificationDate] ?: [NSDate distantPast];
}

static NSDate *LCSGEntryLastOpenedDate(id entry) {
    NSURL *url = LCSGSafeValueForKey(entry, @"url");
    if ([url isKindOfClass:[NSURL class]]) {
        NSURL *plistURL = [url URLByAppendingPathComponent:@"LCAppInfo.plist"];
        NSDictionary *plist = [NSDictionary dictionaryWithContentsOfURL:plistURL];
        if (plist) {
            for (NSString *k in plist) {
                NSString *lk = k.lowercaseString;
                if ([lk containsString:@"launch"] || [lk containsString:@"open"] || [lk containsString:@"lastused"]) {
                    id v = plist[k];
                    if ([v isKindOfClass:[NSDate class]]) return (NSDate *)v;
                    if ([v isKindOfClass:[NSNumber class]] && [(NSNumber *)v doubleValue] > 1000000) {
                        return [NSDate dateWithTimeIntervalSince1970:[(NSNumber *)v doubleValue]];
                    }
                }
            }
        }
    }

    // Fallback: check data container modification date
    NSString *container = LCSGString(LCSGSafeValueForKey(entry, @"container"));
    if (container.length > 0) {
        NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        NSString *cPath = [[docs stringByAppendingPathComponent:@"Data/Application"] stringByAppendingPathComponent:container];
        NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:cPath error:nil];
        if (attrs[NSFileModificationDate]) return attrs[NSFileModificationDate];
    }

    return LCSGEntryInstallDate(entry);
}

static NSComparator LCSGBuildSortComparator(NSString *lower) {
    if ([lower containsString:@"custom"] || [lower isEqualToString:@"5"]) {
        NSArray *customOrder = LCSGArray(LCSGReadHostDefaultForKey(@"LCCustomSortOrder"));
        if (customOrder.count == 0) return nil;
        NSMutableDictionary<NSString *, NSNumber *> *rank = [NSMutableDictionary dictionary];
        for (NSUInteger i = 0; i < customOrder.count; i++) {
            NSString *k = LCSGString(customOrder[i]);
            if (k) rank[k] = @(i);
        }
        return ^NSComparisonResult(id a, id b) {
            NSString *fa = LCSGString(LCSGSafeValueForKey(a, @"folder")) ?: @"";
            NSString *fb = LCSGString(LCSGSafeValueForKey(b, @"folder")) ?: @"";
            NSNumber *ra = rank[fa] ?: rank[LCSGString(LCSGSafeValueForKey(a, @"bundleId")) ?: @""] ?: @(NSIntegerMax);
            NSNumber *rb = rank[fb] ?: rank[LCSGString(LCSGSafeValueForKey(b, @"bundleId")) ?: @""] ?: @(NSIntegerMax);
            return [ra compare:rb];
        };
    }

    if (lower.length == 0 || [lower isEqualToString:@"default"] || [lower isEqualToString:@"0"] || [lower isEqualToString:@"none"]) {
        return nil;
    }

    if ([lower containsString:@"reverse"] || [lower containsString:@"desc"] || [lower isEqualToString:@"2"]) {
        // 名称降序 (LiveContainer 3.8.8 uses "reverse_alphabetical")
        return ^NSComparisonResult(id a, id b) {
            return [LCSGEntryDisplayName(b) localizedStandardCompare:LCSGEntryDisplayName(a)];
        };
    } else if ([lower containsString:@"alpha"] || [lower containsString:@"asc"] || [lower containsString:@"name"] || [lower isEqualToString:@"1"]) {
        // 名称升序
        return ^NSComparisonResult(id a, id b) {
            return [LCSGEntryDisplayName(a) localizedStandardCompare:LCSGEntryDisplayName(b)];
        };
    } else if ([lower containsString:@"open"] || [lower containsString:@"launch"] || [lower containsString:@"recent"] || [lower containsString:@"last"] || [lower isEqualToString:@"3"]) {
        // 上次打开 (最新在前)
        return ^NSComparisonResult(id a, id b) {
            NSComparisonResult r = [LCSGEntryLastOpenedDate(b) compare:LCSGEntryLastOpenedDate(a)];
            if (r == NSOrderedSame) return [LCSGEntryDisplayName(a) localizedStandardCompare:LCSGEntryDisplayName(b)];
            return r;
        };
    } else if ([lower containsString:@"install"] || [lower containsString:@"date"] || [lower containsString:@"time"] || [lower containsString:@"creat"] || [lower isEqualToString:@"4"]) {
        // 安装时间 (最新在前)
        return ^NSComparisonResult(id a, id b) {
            NSComparisonResult r = [LCSGEntryInstallDate(b) compare:LCSGEntryInstallDate(a)];
            if (r == NSOrderedSame) return [LCSGEntryDisplayName(a) localizedStandardCompare:LCSGEntryDisplayName(b)];
            return r;
        };
    }
    return nil;
}

static void LCSGApplySortToGridController(id gridVC) {
    if (!gridVC) return;

    NSString *raw = LCSGCurrentAppSortTypeRaw();
    NSString *lower = raw.lowercaseString;
    NSComparator cmp = LCSGBuildSortComparator(lower);

    NSUInteger spaceCount = 0;
    NSUInteger totalSorted = 0;

    if (cmp) {
        @try {
            // 1. Sort _filtered
            NSArray *filtered = LCSGArray(LCSGGetIvarObject(gridVC, "_filtered", @"filtered"));
            if (filtered.count > 1) {
                LCSGSetIvarObject(gridVC, "_filtered", @"filtered", [filtered sortedArrayUsingComparator:cmp]);
                totalSorted = filtered.count;
            }

            // 2. Sort EVERY space array inside _spaceEntries (this is what LCGridLayout v0.0.6 actually renders!)
            NSDictionary *spaceEntries = LCSGDict(LCSGGetIvarObject(gridVC, "_spaceEntries", @"spaceEntries"));
            if (spaceEntries.count > 0) {
                NSMutableDictionary *newSpaceEntries = [NSMutableDictionary dictionaryWithCapacity:spaceEntries.count];
                for (id spaceKey in spaceEntries) {
                    NSArray *arr = LCSGArray(spaceEntries[spaceKey]);
                    if (arr.count > 1) {
                        newSpaceEntries[spaceKey] = [arr sortedArrayUsingComparator:cmp];
                        totalSorted += arr.count;
                    } else if (arr) {
                        newSpaceEntries[spaceKey] = arr;
                    }
                    spaceCount++;
                }
                LCSGSetIvarObject(gridVC, "_spaceEntries", @"spaceEntries", [newSpaceEntries copy]);
            }

            // 3. Reload main _collection AND every UICollectionView inside _spaceCollections
            UICollectionView *mainCV = LCSGGetIvarObject(gridVC, "_collection", @"collection");
            if ([mainCV isKindOfClass:[UICollectionView class]]) {
                [mainCV reloadData];
            }
            NSDictionary *spaceCVs = LCSGDict(LCSGGetIvarObject(gridVC, "_spaceCollections", @"spaceCollections"));
            for (id k in spaceCVs) {
                id cv = spaceCVs[k];
                if ([cv isKindOfClass:[UICollectionView class]]) {
                    [(UICollectionView *)cv reloadData];
                }
            }
        } @catch (NSException *ex) {
            LCSGLog(@"Sort sync exception: %@", ex);
        }
    }

    gLCSGLastDetectedSortRaw = [NSString stringWithFormat:@"%@ (spaces=%lu, items=%lu)",
                                raw.length > 0 ? raw : @"default",
                                (unsigned long)spaceCount,
                                (unsigned long)totalSorted];
}

static void LCSGUpdateGridFooterVisibility(id gridVC, UIScrollView *scrollView) {
    UIView *footer = LCSGGetIvarObject(gridVC, "_footer", @"footer");
    if (![footer isKindOfClass:[UIView class]]) return;

    CGFloat contentH = scrollView.contentSize.height;
    CGFloat visibleH = scrollView.bounds.size.height - scrollView.contentInset.top - scrollView.contentInset.bottom;
    CGFloat offsetY = scrollView.contentOffset.y + scrollView.contentInset.top;

    BOOL nearBottom = (contentH <= visibleH + 10.0) || (offsetY + visibleH >= contentH - 36.0);
    CGFloat targetAlpha = nearBottom ? 1.0 : 0.0;
    if (fabs(footer.alpha - targetAlpha) > 0.05) {
        [UIView animateWithDuration:0.18 animations:^{
            footer.alpha = targetAlpha;
        }];
    }
    footer.userInteractionEnabled = nearBottom;
}

static void LCSGOptimizeGridLayout(UIViewController *gridVC) {
    if (![gridVC isKindOfClass:[UIViewController class]] || !gridVC.isViewLoaded) return;

    UIView *titleLbl = LCSGGetIvarObject(gridVC, "_titleLabel", @"titleLabel");
    UIView *footer = LCSGGetIvarObject(gridVC, "_footer", @"footer");
    UIView *spaceCtrl = LCSGGetIvarObject(gridVC, "_spaceControl", @"spaceControl");
    UIView *search = LCSGGetIvarObject(gridVC, "_search", @"search");
    UIScrollView *pager = LCSGGetIvarObject(gridVC, "_spacesPager", @"spacesPager");
    NSArray *spaces = LCSGArray(LCSGGetIvarObject(gridVC, "_spaces", @"spaces"));

    // 1. Hide redundant static "App" large title (native nav bar already displays "App")
    CGFloat reclaimedTop = 0;
    if ([titleLbl isKindOfClass:[UIView class]]) {
        reclaimedTop = titleLbl.frame.origin.y;
        titleLbl.hidden = YES;
    }

    // 2. Hide single-space house indicator when only 1 space exists
    if ([spaceCtrl isKindOfClass:[UIView class]]) {
        spaceCtrl.hidden = (spaces.count <= 1);
    }

    // 3. Expand _spacesPager full height (up under native nav bar, down behind liquid glass tab bar)
    if ([pager isKindOfClass:[UIScrollView class]]) {
        CGRect pf = pager.frame;
        CGFloat topY = (reclaimedTop > 0) ? reclaimedTop : pf.origin.y;
        if ([search isKindOfClass:[UIView class]] && !search.hidden && search.alpha > 0.1 && search.frame.size.height > 10.0) {
            CGFloat searchBottom = CGRectGetMaxY(search.frame) + 4.0;
            if (searchBottom > topY) topY = searchBottom;
        }
        CGFloat fullH = gridVC.view.bounds.size.height - topY;
        if (fullH > 120.0) {
            pf.origin.y = topY;
            pf.size.height = fullH;
            pager.frame = pf;
            if (pager.contentSize.height != fullH) {
                pager.contentSize = CGSizeMake(pager.contentSize.width, fullH);
            }
        }

        CGFloat bottomInset = gridVC.view.safeAreaInsets.bottom + 92.0;
        NSDictionary *spaceCVs = LCSGDict(LCSGGetIvarObject(gridVC, "_spaceCollections", @"spaceCollections"));
        UIScrollView *activeScroll = nil;
        for (id k in spaceCVs) {
            id cvObj = spaceCVs[k];
            if ([cvObj isKindOfClass:[UICollectionView class]]) {
                UICollectionView *cv = (UICollectionView *)cvObj;
                CGRect cf = cv.frame;
                cf.origin.y = 0;
                cf.size.height = pager.bounds.size.height;
                cv.frame = cf;
                UIEdgeInsets ins = cv.contentInset;
                if (ins.bottom < bottomInset) {
                    ins.bottom = bottomInset;
                    cv.contentInset = ins;
                    cv.scrollIndicatorInsets = UIEdgeInsetsMake(0, 0, gridVC.view.safeAreaInsets.bottom + 56.0, 0);
                }
                if (!activeScroll) activeScroll = cv;
            }
        }
        UICollectionView *mainCV = LCSGGetIvarObject(gridVC, "_collection", @"collection");
        if ([mainCV isKindOfClass:[UICollectionView class]] && mainCV.superview == gridVC.view) {
            CGRect mf = mainCV.frame;
            mf.origin.y = topY;
            mf.size.height = fullH;
            mainCV.frame = mf;
            UIEdgeInsets ins = mainCV.contentInset;
            if (ins.bottom < bottomInset) {
                ins.bottom = bottomInset;
                mainCV.contentInset = ins;
            }
            if (!activeScroll) activeScroll = mainCV;
        }

        // 4. Only reveal footer ("共 68 个 App") when scrolled to the bottom
        if ([footer isKindOfClass:[UIView class]]) {
            [gridVC.view bringSubviewToFront:footer];
            if (activeScroll) {
                LCSGUpdateGridFooterVisibility(gridVC, activeScroll);
            }
        }
    }
}

static void LCSGHookedLGViewDidLayoutSubviews(id self, SEL _cmd) {
    gLCSGGridController = self;
    if (gOrigLGLayoutSubviews) {
        gOrigLGLayoutSubviews(self, _cmd);
    }
    LCSGOptimizeGridLayout((UIViewController *)self);
}

static void LCSGHookedLGScrollDidScroll(id self, SEL _cmd, id scrollView) {
    if (gOrigLGScrollDidScroll) {
        gOrigLGScrollDidScroll(self, _cmd, scrollView);
    }
    if ([scrollView isKindOfClass:[UICollectionView class]]) {
        LCSGUpdateGridFooterVisibility(self, (UIScrollView *)scrollView);
    }
}

static void LCSGHookedLGSyncLayout(id self, SEL _cmd) {
    gLCSGGridController = self;
    if (gOrigLGSyncLayout) {
        gOrigLGSyncLayout(self, _cmd);
    }
    LCSGOptimizeGridLayout((UIViewController *)self);
}

static void LCSGHookedLGFilter(id self, SEL _cmd) {
    gLCSGGridController = self;
    if (gOrigLGFilter) {
        gOrigLGFilter(self, _cmd);
    }
    LCSGApplySortToGridController(self);
    LCSGOptimizeGridLayout((UIViewController *)self);
}

static void LCSGTryInstallGridSortHook(void) {
    if (gLCSGGridHookInstalled) return;
    Class cls = NSClassFromString(@"LGGridController");
    if (!cls) return;

    SEL filterSel = NSSelectorFromString(@"filter");
    Method m = class_getInstanceMethod(cls, filterSel);
    if (!m) return;

    gOrigLGFilter = (void (*)(id, SEL))method_getImplementation(m);
    method_setImplementation(m, (IMP)LCSGHookedLGFilter);

    Method mLayout = class_getInstanceMethod(cls, @selector(viewDidLayoutSubviews));
    if (mLayout) {
        gOrigLGLayoutSubviews = (void (*)(id, SEL))method_getImplementation(mLayout);
        method_setImplementation(mLayout, (IMP)LCSGHookedLGViewDidLayoutSubviews);
    }

    Method mScroll = class_getInstanceMethod(cls, @selector(scrollViewDidScroll:));
    if (mScroll) {
        gOrigLGScrollDidScroll = (void (*)(id, SEL, id))method_getImplementation(mScroll);
        method_setImplementation(mScroll, (IMP)LCSGHookedLGScrollDidScroll);
    }

    SEL syncSel = NSSelectorFromString(@"lgSyncLayout");
    Method mSync = class_getInstanceMethod(cls, syncSel);
    if (mSync) {
        gOrigLGSyncLayout = (void (*)(id, SEL))method_getImplementation(mSync);
        method_setImplementation(mSync, (IMP)LCSGHookedLGSyncLayout);
    }

    gLCSGGridHookInstalled = YES;
    LCSGLog(@"Installed LGGridController sort sync + edge-to-edge layout hooks!");
}

static void LCSGCheckSortChangeAndRefreshGrid(void) {
    LCSGTryInstallGridSortHook();
    if (!gLCSGGridHookInstalled || !gLCSGGridController) return;
    UIView *tLbl = LCSGGetIvarObject(gLCSGGridController, "_titleLabel", @"titleLabel");
    if ([tLbl isKindOfClass:[UIView class]] && !tLbl.hidden) {
        LCSGOptimizeGridLayout(gLCSGGridController);
    }

    NSString *raw = LCSGCurrentAppSortTypeRaw();
    NSArray *custom = LCSGArray(LCSGReadHostDefaultForKey(@"LCCustomSortOrder"));
    NSString *sig = [NSString stringWithFormat:@"%@|%lu|%@", raw, (unsigned long)custom.count, custom.firstObject ?: @""];

    if (!gLCSGLastSortSignature) {
        gLCSGLastSortSignature = sig;
        return;
    }

    if (![gLCSGLastSortSignature isEqualToString:sig]) {
        gLCSGLastSortSignature = sig;
        LCSGLog(@"Detected LCAppSortType change -> %@, refreshing App Grid", sig);
        SEL filterSel = NSSelectorFromString(@"filter");
        if ([gLCSGGridController respondsToSelector:filterSel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            [gLCSGGridController performSelector:filterSel];
#pragma clang diagnostic pop
        }
    }
}

#pragma mark - Host Tab Observer & Floating Switcher

@interface LCSGHostCoordinator : NSObject
@property (nonatomic, weak) UITabBarController *tabBarController;
@property (nonatomic, strong) LCSGOverlayViewController *overlayVC;
@property (nonatomic, strong) UIButton *floatingToggleButton;
@property (nonatomic, assign) BOOL overlayActive;
+ (instancetype)shared;
- (void)start;
@end

@implementation LCSGHostCoordinator {
    NSTimer *_pollTimer;
}

+ (instancetype)shared {
    static LCSGHostCoordinator *inst;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[LCSGHostCoordinator alloc] init];
    });
    return inst;
}

- (void)start {
    self.overlayActive = [[NSUserDefaults standardUserDefaults] boolForKey:kLCSGEnabledKey];
    LCSGLog(@"Coordinator starting (initial overlayActive=%d)", self.overlayActive);

    dispatch_async(dispatch_get_main_queue(), ^{
        self->_pollTimer = [NSTimer scheduledTimerWithTimeInterval:0.25
                                                            target:self
                                                          selector:@selector(tick)
                                                          userInfo:nil
                                                           repeats:YES];
    });
}

- (UIWindow *)activeKeyWindow {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (scene.activationState == UISceneActivationStateForegroundActive && [scene isKindOfClass:[UIWindowScene class]]) {
            UIWindowScene *ws = (UIWindowScene *)scene;
            for (UIWindow *w in ws.windows) {
                if (w.isKeyWindow) return w;
            }
            if (ws.windows.firstObject) return ws.windows.firstObject;
        }
    }
    return nil;
}

- (UITabBarController *)findTabBarControllerFrom:(UIViewController *)vc {
    if (!vc) return nil;
    if ([vc isKindOfClass:[UITabBarController class]]) return (UITabBarController *)vc;
    if (vc.presentedViewController) {
        UITabBarController *found = [self findTabBarControllerFrom:vc.presentedViewController];
        if (found) return found;
    }
    for (UIViewController *child in vc.childViewControllers) {
        UITabBarController *found = [self findTabBarControllerFrom:child];
        if (found) return found;
    }
    return nil;
}

- (BOOL)isOnSourcesTab:(UITabBarController *)tbc {
    if (!tbc) return NO;
    NSString *title = (tbc.tabBar.selectedItem.title ?: tbc.selectedViewController.tabBarItem.title ?: @"").lowercaseString;
    if ([title isEqualToString:@"源"] || [title isEqualToString:@"sources"] || [title isEqualToString:@"repos"]) {
        return YES;
    }
    if (tbc.viewControllers.count >= 4 && tbc.selectedIndex == 0) {
        return YES;
    }
    return NO;
}

- (void)ensureFloatingButtonInWindow:(UIWindow *)window {
    if (!window) return;
    if (!self.floatingToggleButton) {
        // Sleek Liquid Glass circular button (only shown on native view so enhanced view has zero clutter)
        UIButton *btn = LCSGMakeGlassCircleButton(@"square.grid.2x2", 44.0);
        btn.layer.shadowOpacity = 0.14;
        btn.layer.shadowRadius = 8.0;
        [btn addTarget:self action:@selector(toggleOverlay) forControlEvents:UIControlEventTouchUpInside];
        self.floatingToggleButton = btn;
    }
    if (self.floatingToggleButton.superview != window) {
        [self.floatingToggleButton removeFromSuperview];
        [window addSubview:self.floatingToggleButton];
        [NSLayoutConstraint activateConstraints:@[
            [self.floatingToggleButton.trailingAnchor constraintEqualToAnchor:window.safeAreaLayoutGuide.trailingAnchor constant:-18],
            [self.floatingToggleButton.bottomAnchor constraintEqualToAnchor:window.safeAreaLayoutGuide.bottomAnchor constant:-70],
            [self.floatingToggleButton.widthAnchor constraintEqualToConstant:44],
            [self.floatingToggleButton.heightAnchor constraintEqualToConstant:44]
        ]];
    }
    [window bringSubviewToFront:self.floatingToggleButton];
}

- (void)mountOverlayOnTabBarController:(UITabBarController *)tbc {
    UIViewController *targetVC = tbc.selectedViewController;
    if (!targetVC) return;

    if (!self.overlayVC) {
        self.overlayVC = [[LCSGOverlayViewController alloc] init];
        __weak typeof(self) weakSelf = self;
        self.overlayVC.onRequestNativeSwitch = ^{
            [weakSelf toggleOverlay];
        };
    }

    if (self.overlayVC.parentViewController != targetVC) {
        [self.overlayVC willMoveToParentViewController:nil];
        [self.overlayVC.view removeFromSuperview];
        [self.overlayVC removeFromParentViewController];

        [targetVC addChildViewController:self.overlayVC];
        self.overlayVC.view.frame = targetVC.view.bounds;
        self.overlayVC.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [targetVC.view addSubview:self.overlayVC.view];
        [self.overlayVC didMoveToParentViewController:targetVC];
    }
    self.overlayVC.view.hidden = NO;
    [targetVC.view bringSubviewToFront:self.overlayVC.view];
}

- (void)hideOverlay {
    if (self.overlayVC) {
        self.overlayVC.view.hidden = YES;
    }
}

- (void)toggleOverlay {
    self.overlayActive = !self.overlayActive;
    [[NSUserDefaults standardUserDefaults] setBool:self.overlayActive forKey:kLCSGEnabledKey];
    [[NSUserDefaults standardUserDefaults] synchronize];

    UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [haptic impactOccurred];

    [self tick];
}

- (void)tick {
    LCSGCheckSortChangeAndRefreshGrid();
    UIWindow *window = [self activeKeyWindow];
    if (!window) return;

    UITabBarController *tbc = self.tabBarController;
    if (!tbc || tbc.view.window != window) {
        tbc = [self findTabBarControllerFrom:window.rootViewController];
        self.tabBarController = tbc;
    }
    if (!tbc) return;

    BOOL onSources = [self isOnSourcesTab:tbc];
    BOOL hasModal = (tbc.presentedViewController != nil || self.overlayVC.presentedViewController != nil);

    [self ensureFloatingButtonInWindow:window];
    // Show sleek glass toggle ONLY on native Sources view; hide on enhanced view (switch back via top-right "..." menu)
    self.floatingToggleButton.hidden = (!onSources || hasModal || self.overlayActive);

    if (onSources && self.overlayActive) {
        [self mountOverlayOnTabBarController:tbc];
    } else {
        [self hideOverlay];
    }
}

@end

#pragma mark - Entry Point

__attribute__((constructor))
static void LCSGInit(void) {
    @autoreleasepool {
        // Host gate: only run inside LiveContainer host process, never inside guest apps
        if (!NSClassFromString(@"LCSharedUtils")) {
            return;
        }
        NSDictionary *info = [[NSBundle mainBundle] infoDictionary];
        if (info[@"lcGuestAppId"] != nil) {
            return;
        }
        LCSGLog(@"Loaded inside LiveContainer %@ (%@)",
                info[@"CFBundleShortVersionString"] ?: @"?",
                info[@"CFBundleVersion"] ?: @"?");
        [[LCSGHostCoordinator shared] start];
    }
}
