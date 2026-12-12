// Gamma (com.Spookysoft.gamma) 内购解锁 v3 —— 诊断结果落文件
//
// 编译: clang -target arm64-apple-ios15.0 -isysroot $SDKROOT -dynamiclib -O2 \
//         -fobjc-arc -fuse-ld=lld -framework Foundation -framework StoreKit \
//         -framework UIKit -o GammaUnlock.dylib GammaUnlock.m
//
// v3 变更：诊断结果写进 App 自己的 Documents/gamma-debug.txt
//          （Gamma 的 UIFileSharingEnabled=true，可直接用「文件」App 打开）
//          同时写 /var/mobile/Documents/gamma-debug.txt 作为备份路径
// ---------------------------------------------------------------------------

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <StoreKit/StoreKit.h>
#import <UIKit/UIKit.h>

#define LOG(fmt, ...) NSLog(@"[GammaUnlock] " fmt, ##__VA_ARGS__)

#pragma mark - 全局日志缓冲

static NSMutableString *gLog = nil;
static dispatch_queue_t gLogQ = nil;

static void logInit(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gLog = [NSMutableString new];
        gLogQ = dispatch_queue_create("gammaunlock.log", DISPATCH_QUEUE_SERIAL);
    });
}

static void L(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);

    NSLog(@"[GammaUnlock] %@", s);

    logInit();
    dispatch_async(gLogQ, ^{
        [gLog appendFormat:@"%@\n", s];
    });
}

#pragma mark - 落盘

static NSArray<NSString *> *candidatePaths(void) {
    NSMutableArray *a = [NSMutableArray array];

    // 1) App 自己的 Documents（UIFileSharingEnabled=true，文件 App 可见）
    NSArray *dirs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    for (NSString *d in dirs) {
        [a addObject:[d stringByAppendingPathComponent:@"gamma-debug.txt"]];
    }

    // 2) 常见可写位置
    [a addObject:@"/var/mobile/Documents/gamma-debug.txt"];
    [a addObject:@"/var/mobile/Media/gamma-debug.txt"];
    [a addObject:@"/tmp/gamma-debug.txt"];

    return a;
}

static void flushLog(void) {
    logInit();
    __block NSString *snapshot = nil;
    dispatch_sync(gLogQ, ^{
        snapshot = [gLog copy];
    });
    if (!snapshot) return;

    NSData *data = [snapshot dataUsingEncoding:NSUTF8StringEncoding];
    NSFileManager *fm = [NSFileManager defaultManager];

    for (NSString *p in candidatePaths()) {
        NSString *dir = [p stringByDeletingLastPathComponent];
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        BOOL ok = [data writeToFile:p atomically:YES];
        if (ok) {
            NSLog(@"[GammaUnlock] wrote %lu bytes -> %@", (unsigned long)data.length, p);
        }
    }
}

#pragma mark - Pro key

static NSSet<NSString *> *gBoolKeys(void) {
    static NSSet *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [NSSet setWithArray:@[
            @"gammaIsPro",
            @"gammaIsSupporter",
            @"did_purchase_pro",
            @"did_purchase_subscription",
        ]];
    });
    return s;
}

static NSSet<NSString *> *gIntKeys(void) {
    static NSSet *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [NSSet setWithArray:@[@"gammaTimeKey", @"last_pro_screen_app_run"]];
    });
    return s;
}

static inline BOOL isBoolKey(NSString *k) {
    return [k isKindOfClass:[NSString class]] && [gBoolKeys() containsObject:k];
}
static inline BOOL isIntKey(NSString *k) {
    return [k isKindOfClass:[NSString class]] && [gIntKeys() containsObject:k];
}

static void seedDefaults(void) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    if (!d) return;
    for (NSString *k in gBoolKeys()) [d setBool:YES forKey:k];
    [d setInteger:(NSInteger)[[NSDate date] timeIntervalSince1970] forKey:@"gammaTimeKey"];
    [d setInteger:999999 forKey:@"gammaUseCounter"];
    [d synchronize];
}

#pragma mark - 诊断内容

static NSString *describeValue(id v) {
    if (!v) return @"(nil)";
    if ([v isKindOfClass:[NSData class]]) {
        NSData *d = (NSData *)v;
        NSString *hex = @"";
        NSUInteger n = MIN(d.length, (NSUInteger)48);
        NSMutableString *h = [NSMutableString string];
        const uint8_t *b = d.bytes;
        for (NSUInteger i = 0; i < n; i++) [h appendFormat:@"%02x", b[i]];
        hex = h;
        return [NSString stringWithFormat:@"<NSData %lu bytes> %@%@",
                (unsigned long)d.length, hex, d.length > n ? @"…" : @""];
    }
    NSString *s = [v description];
    if (s.length > 200) s = [[s substringToIndex:200] stringByAppendingString:@"…"];
    return s;
}

static void dumpDefaults(void) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    NSDictionary *all = [d dictionaryRepresentation];

    L(@"");
    L(@"==============================================================");
    L(@"=== UserDefaults dump: %lu keys ===", (unsigned long)all.count);
    L(@"==============================================================");

    NSArray *sorted = [[all allKeys] sortedArrayUsingSelector:@selector(compare:)];
    for (NSString *k in sorted) {
        L(@"  %@ = %@", k, describeValue(all[k]));
    }
    L(@"=== end dump ===");
}

static void probeStoreKit(void) {
    L(@"");
    L(@"=== StoreKit probe ===");

    NSBundle *mb = [NSBundle mainBundle];
    L(@"bundle id: %@", mb.bundleIdentifier);
    L(@"bundle path: %@", mb.bundlePath);

    NSURL *receipt = [mb appStoreReceiptURL];
    L(@"receipt path: %@", receipt.path ?: @"(nil)");

    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL exists = receipt && [fm fileExistsAtPath:receipt.path];
    L(@"receipt exists: %d", exists);
    if (exists) {
        NSData *data = [NSData dataWithContentsOfURL:receipt];
        L(@"receipt size: %lu bytes", (unsigned long)data.length);
        // receipt 头两字节
        if (data.length > 8) {
            const uint8_t *b = data.bytes;
            L(@"receipt head: %02x%02x%02x%02x", b[0], b[1], b[2], b[3]);
        }
    }

    // bundle 里的配置文件
    L(@"--- bundle files with product hints ---");
    NSArray *files = [fm contentsOfDirectoryAtPath:mb.bundlePath error:nil];
    for (NSString *f in files) {
        if ([f hasSuffix:@".storekit"] ||
            [f hasSuffix:@".plist"] ||
            [f.lowercaseString containsString:@"product"] ||
            [f.lowercaseString containsString:@"storekit"] ||
            [f.lowercaseString containsString:@"paywall"]) {
            L(@"  %@", f);
        }
    }

    // StoreKit 配置文件内容
    for (NSString *f in files) {
        if ([f hasSuffix:@".storekit"]) {
            NSString *p = [mb.bundlePath stringByAppendingPathComponent:f];
            NSData *d = [NSData dataWithContentsOfFile:p];
            if (d) {
                NSString *txt = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
                L(@"  --- %@ (%lu bytes) ---", f, (unsigned long)d.length);
                L(@"  %@", txt.length > 3000 ? [txt substringToIndex:3000] : txt);
            }
        }
    }

    L(@"=== end StoreKit probe ===");
}

static void probeMainClasses(void) {
    L(@"");
    L(@"=== class scan for Pro/Store ===");

    int count = objc_getClassList(NULL, 0);
    if (count <= 0) return;
    Class *classes = (Class *)malloc(sizeof(Class) * count);
    if (!classes) return;
    objc_getClassList(classes, count);

    NSMutableArray *hits = [NSMutableArray array];
    for (int i = 0; i < count; i++) {
        const char *n = class_getName(classes[i]);
        if (!n) continue;
        NSString *name = [NSString stringWithUTF8String:n];
        if ([name hasPrefix:@"_TtC5Gamma"] || [name hasPrefix:@"_TtC9ZodMMP"]) {
            NSString *low = name.lowercaseString;
            if ([low containsString:@"pro"] ||
                [low containsString:@"supporter"] ||
                [low containsString:@"purchase"] ||
                [low containsString:@"entitle"] ||
                [low containsString:@"paywall"] ||
                [low containsString:@"store"]) {
                [hits addObject:name];
            }
        }
    }
    free(classes);

    [hits sortUsingSelector:@selector(compare:)];
    for (NSString *h in hits) {
        L(@"  %@", h);
    }
    L(@"=== end class scan (%lu hits) ===", (unsigned long)hits.count);
}

// 枚举某个类的方法名（含 Swift mangled），找 Pro 相关
static void dumpClassMethods(NSString *clsName) {
    Class c = NSClassFromString(clsName);
    if (!c) {
        L(@"  class not found: %@", clsName);
        return;
    }
    unsigned int n = 0;
    Method *ms = class_copyMethodList(c, &n);
    L(@"  %@ : %u methods", clsName, n);
    for (unsigned int i = 0; i < n; i++) {
        const char *sn = sel_getName(method_getName(ms[i]));
        if (!sn) continue;
        NSString *s = [NSString stringWithUTF8String:sn];
        NSString *low = s.lowercaseString;
        if ([low containsString:@"pro"] ||
            [low containsString:@"supporter"] ||
            [low containsString:@"purchase"] ||
            [low containsString:@"entitle"]) {
            L(@"      - %@", s);
        }
    }
    free(ms);
}

#pragma mark - 原始 IMP

static BOOL      (*orig_boolForKey)(id, SEL, NSString *);
static id        (*orig_objectForKey)(id, SEL, NSString *);
static NSInteger (*orig_integerForKey)(id, SEL, NSString *);
static double    (*orig_doubleForKey)(id, SEL, NSString *);
static void      (*orig_setBool)(id, SEL, BOOL, NSString *);
static void      (*orig_removeObjectForKey)(id, SEL, NSString *);
static void      (*orig_addPayment)(id, SEL, SKPayment *);
static NSDictionary* (*orig_dictionaryRepresentation)(id, SEL);

#pragma mark - Hook

static BOOL hook_boolForKey(id self, SEL _cmd, NSString *key) {
    if (isBoolKey(key)) return YES;
    if (!orig_boolForKey) return NO;
    return orig_boolForKey(self, _cmd, key);
}

static id hook_objectForKey(id self, SEL _cmd, NSString *key) {
    if (isBoolKey(key)) return @YES;
    if (!orig_objectForKey) return nil;
    return orig_objectForKey(self, _cmd, key);
}

static NSInteger hook_integerForKey(id self, SEL _cmd, NSString *key) {
    if (isIntKey(key)) {
        if ([key isEqualToString:@"gammaUseCounter"]) return 999999;
        return (NSInteger)[[NSDate date] timeIntervalSince1970];
    }
    if (!orig_integerForKey) return 0;
    return orig_integerForKey(self, _cmd, key);
}

static double hook_doubleForKey(id self, SEL _cmd, NSString *key) {
    if (isIntKey(key)) return (double)[[NSDate date] timeIntervalSince1970];
    if (!orig_doubleForKey) return 0.0;
    return orig_doubleForKey(self, _cmd, key);
}

static void hook_setBool(id self, SEL _cmd, BOOL value, NSString *key) {
    if (isBoolKey(key)) {
        if (orig_setBool) orig_setBool(self, _cmd, YES, key);
        return;
    }
    if (orig_setBool) orig_setBool(self, _cmd, value, key);
}

static void hook_removeObjectForKey(id self, SEL _cmd, NSString *key) {
    if (isBoolKey(key) || isIntKey(key)) {
        L(@"blocked removal of %@", key);
        return;
    }
    if (orig_removeObjectForKey) orig_removeObjectForKey(self, _cmd, key);
}

static NSDictionary *hook_dictionaryRepresentation(id self, SEL _cmd) {
    NSDictionary *d = orig_dictionaryRepresentation ? orig_dictionaryRepresentation(self, _cmd) : @{};
    NSMutableDictionary *m = [d mutableCopy];
    for (NSString *k in gBoolKeys()) m[k] = @YES;
    m[@"gammaTimeKey"] = @((NSInteger)[[NSDate date] timeIntervalSince1970]);
    return m;
}

static void hook_addPayment(id self, SEL _cmd, SKPayment *payment) {
    L(@"intercepted addPayment: %@", payment.productIdentifier);
    seedDefaults();
}

#pragma mark - Swizzle

static BOOL swizzleInstance(Class cls, SEL sel, IMP newImp, void **origOut) {
    if (!cls || !sel || !newImp) return NO;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NO;
    if (origOut && !*origOut) *origOut = (void *)method_getImplementation(m);
    method_setImplementation(m, newImp);
    return YES;
}

static void swizzleDefaultsClass(Class c) {
    if (!c) return;
    swizzleInstance(c, @selector(boolForKey:),         (IMP)hook_boolForKey,        (void **)&orig_boolForKey);
    swizzleInstance(c, @selector(objectForKey:),       (IMP)hook_objectForKey,      (void **)&orig_objectForKey);
    swizzleInstance(c, @selector(integerForKey:),      (IMP)hook_integerForKey,     (void **)&orig_integerForKey);
    swizzleInstance(c, @selector(doubleForKey:),       (IMP)hook_doubleForKey,      (void **)&orig_doubleForKey);
    swizzleInstance(c, @selector(setBool:forKey:),     (IMP)hook_setBool,           (void **)&orig_setBool);
    swizzleInstance(c, @selector(removeObjectForKey:), (IMP)hook_removeObjectForKey,(void **)&orig_removeObjectForKey);
    swizzleInstance(c, @selector(dictionaryRepresentation), (IMP)hook_dictionaryRepresentation, (void **)&orig_dictionaryRepresentation);
}

static void installHooks(void) {
    swizzleDefaultsClass([NSUserDefaults class]);
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    if (d) {
        Class actual = object_getClass(d);
        if (actual && actual != [NSUserDefaults class]) {
            L(@"class cluster: %@", NSStringFromClass(actual));
            swizzleDefaultsClass(actual);
        }
    }
    Class PQ = NSClassFromString(@"SKPaymentQueue");
    if (PQ) swizzleInstance(PQ, @selector(addPayment:), (IMP)hook_addPayment, (void **)&orig_addPayment);
    L(@"hooks installed");
}

#pragma mark - 保活

static void startKeepAlive(void) {
    dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                 dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    if (!t) return;
    dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, 15ull * NSEC_PER_SEC),
                              120ull * NSEC_PER_SEC, 15ull * NSEC_PER_SEC);
    dispatch_source_set_event_handler(t, ^{
        seedDefaults();
        flushLog();
    });
    dispatch_resume(t);
}

#pragma mark - 入口

__attribute__((constructor))
static void GammaUnlockInit(void) {
    @autoreleasepool {
        logInit();
        L(@"loading pid=%d", getpid());
        L(@"timestamp: %@", [NSDate date]);

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2ull * NSEC_PER_SEC),
                       dispatch_get_main_queue(), ^{
            @autoreleasepool {
                @try {
                    seedDefaults();
                    installHooks();
                    startKeepAlive();

                    dumpDefaults();
                    probeStoreKit();
                    probeMainClasses();

                    L(@"");
                    L(@"=== Gamma classes method scan ===");
                    for (NSString *c in @[@"PurchaseOperations",
                                          @"GammaProMemberView",
                                          @"GammaSupporterView",
                                          @"ProSettingsView"]) {
                        NSString *full = [@"_TtC5Gamma" stringByAppendingFormat:@"%lu%@",
                                          (unsigned long)c.length, c];
                        dumpClassMethods(full);
                    }

                    L(@"ready");
                } @catch (NSException *e) {
                    L(@"EXCEPTION: %@ — %@", e.name, e.reason);
                }

                flushLog();
            }
        });
    }
}
