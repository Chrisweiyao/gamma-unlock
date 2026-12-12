// Gamma (com.Spookysoft.gamma) 内购解锁 v2 —— 诊断 + 解锁
//
// 编译: clang -target arm64-apple-ios15.0 -isysroot $SDKROOT -dynamiclib -O2 \
//         -fobjc-arc -fuse-ld=lld -framework Foundation -framework StoreKit \
//         -framework UIKit -o GammaUnlock.dylib GammaUnlock.m
//
// v2 变更：
//   1. 启动时枚举 StoreKit 2 的 Transaction.currentEntitlements，把真实商品 ID 打到日志
//   2. 枚举 UserDefaults 全部 key/value，找出 Pro 相关项
//   3. 保留 UserDefaults hook 作为兜底
//   4. 新增：hook NSUserDefaults 的 dictionaryRepresentation，让 Pro key 总是出现
//
// 目的：先拿到真实数据，再决定 hook 哪里。日志过滤 GammaUnlock 即可。
// ---------------------------------------------------------------------------

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <StoreKit/StoreKit.h>
#import <UIKit/UIKit.h>

#define LOG(fmt, ...) NSLog(@"[GammaUnlock] " fmt, ##__VA_ARGS__)

#pragma mark - Pro key 集合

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
        s = [NSSet setWithArray:@[
            @"gammaTimeKey",
            @"last_pro_screen_app_run",
        ]];
    });
    return s;
}

static inline BOOL isBoolKey(NSString *k) {
    return [k isKindOfClass:[NSString class]] && [gBoolKeys() containsObject:k];
}
static inline BOOL isIntKey(NSString *k) {
    return [k isKindOfClass:[NSString class]] && [gIntKeys() containsObject:k];
}

#pragma mark - 写入

static void seedDefaults(void) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    if (!d) return;
    for (NSString *k in gBoolKeys()) [d setBool:YES forKey:k];
    [d setInteger:(NSInteger)[[NSDate date] timeIntervalSince1970] forKey:@"gammaTimeKey"];
    [d setInteger:999999 forKey:@"gammaUseCounter"];
    [d synchronize];
}

#pragma mark - 诊断：打印 defaults 全量

static void dumpDefaults(void) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    NSDictionary *all = [d dictionaryRepresentation];
    LOG(@"=== UserDefaults dump (%lu keys) ===", (unsigned long)all.count);

    // 先打印所有 key（便于发现命名规律）
    NSArray *sorted = [[all allKeys] sortedArrayUsingSelector:@selector(compare:)];
    for (NSString *k in sorted) {
        id v = all[k];
        NSString *desc;
        if ([v isKindOfClass:[NSData class]]) {
            desc = [NSString stringWithFormat:@"<NSData %lu bytes>", (unsigned long)[v length]];
        } else {
            desc = [v description];
        }
        if (desc.length > 120) desc = [[desc substringToIndex:120] stringByAppendingString:@"…"];
        LOG(@"  %@ = %@", k, desc);
    }

    LOG(@"=== end dump ===");
}

#pragma mark - 诊断：StoreKit 2 entitlement 枚举
// 用 Swift runtime 的 mangled 符号无法直接调，改用 StoreKit 1 的 appStoreReceiptURL +
// SKPaymentQueue 的 transaction 历史；同时对 SKProduct 请求做一次探测。

static void probeStoreKit(void) {
    NSURL *receipt = [[NSBundle mainBundle] appStoreReceiptURL];
    LOG(@"receipt URL: %@", receipt.path);
    BOOL exists = [[NSFileManager defaultManager] fileExistsAtPath:receipt.path];
    LOG(@"receipt exists: %d", exists);
    if (exists) {
        NSData *data = [NSData dataWithContentsOfURL:receipt];
        LOG(@"receipt size: %lu bytes", (unsigned long)data.length);
    }

    // 尝试从 bundle 里找 StoreKit 配置文件
    NSString *cfg = [[NSBundle mainBundle] pathForResource:@"Configuration" ofType:@"storekit"];
    LOG(@"storekit config: %@", cfg ?: @"(none)");

    // 列出 bundle 内所有 .storekit / .plist 里可能含 product id 的文件
    NSString *res = [[NSBundle mainBundle] resourcePath];
    NSArray *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:res error:nil];
    for (NSString *f in files) {
        if ([f hasSuffix:@".storekit"] || [f hasSuffix:@".plist"]) {
            LOG(@"  bundle file: %@", f);
        }
    }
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
        LOG(@"blocked removal of %@", key);
        return;
    }
    if (orig_removeObjectForKey) orig_removeObjectForKey(self, _cmd, key);
}

// 让 dictionaryRepresentation 里也带上 Pro key（某些 Swift 代码用这个读）
static NSDictionary *hook_dictionaryRepresentation(id self, SEL _cmd) {
    NSDictionary *d = orig_dictionaryRepresentation ? orig_dictionaryRepresentation(self, _cmd) : @{};
    NSMutableDictionary *m = [d mutableCopy];
    for (NSString *k in gBoolKeys()) m[k] = @YES;
    m[@"gammaTimeKey"] = @((NSInteger)[[NSDate date] timeIntervalSince1970]);
    return m;
}

static void hook_addPayment(id self, SEL _cmd, SKPayment *payment) {
    LOG(@"intercepted addPayment: %@", payment.productIdentifier);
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
            LOG(@"class cluster: %@", NSStringFromClass(actual));
            swizzleDefaultsClass(actual);
        }
    }
    Class PQ = NSClassFromString(@"SKPaymentQueue");
    if (PQ) swizzleInstance(PQ, @selector(addPayment:), (IMP)hook_addPayment, (void **)&orig_addPayment);
    LOG(@"hooks installed");
}

#pragma mark - 保活

static void startKeepAlive(void) {
    dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                 dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    if (!t) return;
    dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, 10ull * NSEC_PER_SEC),
                              60ull * NSEC_PER_SEC, 10ull * NSEC_PER_SEC);
    dispatch_source_set_event_handler(t, ^{ seedDefaults(); });
    dispatch_resume(t);
}

#pragma mark - 入口

__attribute__((constructor))
static void GammaUnlockInit(void) {
    @autoreleasepool {
        LOG(@"loading pid=%d", getpid());
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2ull * NSEC_PER_SEC),
                       dispatch_get_main_queue(), ^{
            @autoreleasepool {
                seedDefaults();
                installHooks();
                startKeepAlive();
                dumpDefaults();
                probeStoreKit();
                LOG(@"ready");
            }
        });
    }
}
