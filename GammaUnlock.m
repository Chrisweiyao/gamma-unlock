// Gamma (com.Spookysoft.gamma) 内购解锁 v4
//
// 编译: clang -target arm64-apple-ios15.0 -isysroot $SDKROOT -dynamiclib -O2 \
//         -fobjc-arc -fuse-ld=lld -framework Foundation -framework StoreKit \
//         -framework UIKit -o GammaUnlock.dylib GammaUnlock.m
//
// ---------------------------------------------------------------------------
// v3 诊断结论（gamma-debug.txt）：
//   - gammaIsPro / did_purchase_pro 已被写入 1，但 UI 仍显示"移除广告并解锁功能"
//   - receipt exists: 0  → 设备无 App Store 收据
//   - PurchaseOperations 无 ObjC 方法 → 纯 Swift 类
//   - 存在 currentEntitlement 字段名 → Swift 结构体缓存 StoreKit 2 entitlement
//
// ★ v3 的致命 bug：hook 是在启动后 2 秒才装的。
//   Gamma 在启动早期就读完了 Pro 状态，那时 hook 还没生效。
//
// v4 修复：
//   1. 在 constructor 里【立即】装 hook 并写入 defaults —— 早于 main()
//   2. 同时 hook 类簇的实际子类（NSKVONotifying_NSUserDefaults）
//   3. 保留 SKPaymentQueue 兜底
//   4. 额外 hook NSUserDefaults 的 objectForKey / dictionaryRepresentation，
//      覆盖所有读取路径
// ---------------------------------------------------------------------------

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <StoreKit/StoreKit.h>
#import <UIKit/UIKit.h>

#define LOG(fmt, ...) NSLog(@"[GammaUnlock] " fmt, ##__VA_ARGS__)

#pragma mark - 日志缓冲（落盘到 Documents/gamma-debug.txt）

static NSMutableString *gLog = nil;
static dispatch_queue_t gLogQ = nil;

static void L(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"[GammaUnlock] %@", s);
    if (gLog) {
        NSMutableString *lg = gLog;
        dispatch_async(gLogQ, ^{ [lg appendFormat:@"%@\n", s]; });
    }
}

static void flushLog(void) {
    if (!gLog) return;
    __block NSString *snap = nil;
    dispatch_sync(gLogQ, ^{ snap = [gLog copy]; });
    if (!snap) return;
    NSData *d = [snap dataUsingEncoding:NSUTF8StringEncoding];
    NSMutableArray *paths = [NSMutableArray array];
    NSArray *dirs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    for (NSString *x in dirs) [paths addObject:[x stringByAppendingPathComponent:@"gamma-debug.txt"]];
    [paths addObject:@"/var/mobile/Documents/gamma-debug.txt"];
    [paths addObject:@"/tmp/gamma-debug.txt"];
    for (NSString *p in paths) {
        [[NSFileManager defaultManager] createDirectoryAtPath:[p stringByDeletingLastPathComponent]
                                  withIntermediateDirectories:YES attributes:nil error:nil];
        [d writeToFile:p atomically:YES];
    }
}

#pragma mark - Pro key 集合

static NSSet *gBoolKeys(void) {
    static NSSet *s; static dispatch_once_t o;
    dispatch_once(&o, ^{
        s = [NSSet setWithArray:@[
            @"gammaIsPro",
            @"gammaIsSupporter",
            @"did_purchase_pro",
            @"did_purchase_subscription",
        ]];
    });
    return s;
}

static NSSet *gIntKeys(void) {
    static NSSet *s; static dispatch_once_t o;
    dispatch_once(&o, ^{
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

#pragma mark - 原始 IMP

static BOOL      (*o_boolForKey)(id, SEL, NSString *);
static id        (*o_objectForKey)(id, SEL, NSString *);
static NSInteger (*o_integerForKey)(id, SEL, NSString *);
static double    (*o_doubleForKey)(id, SEL, NSString *);
static void      (*o_setBool)(id, SEL, BOOL, NSString *);
static void      (*o_removeObjectForKey)(id, SEL, NSString *);
static NSDictionary* (*o_dictRep)(id, SEL);
static void      (*o_addPayment)(id, SEL, SKPayment *);

#pragma mark - Hook 实现

static BOOL h_boolForKey(id s, SEL c, NSString *k) {
    if (isBoolKey(k)) return YES;
    return o_boolForKey ? o_boolForKey(s, c, k) : NO;
}

static id h_objectForKey(id s, SEL c, NSString *k) {
    if (isBoolKey(k)) return @YES;
    return o_objectForKey ? o_objectForKey(s, c, k) : nil;
}

static NSInteger h_integerForKey(id s, SEL c, NSString *k) {
    if (isIntKey(k)) {
        if ([k isEqualToString:@"gammaUseCounter"]) return 999999;
        return (NSInteger)[[NSDate date] timeIntervalSince1970];
    }
    return o_integerForKey ? o_integerForKey(s, c, k) : 0;
}

static double h_doubleForKey(id s, SEL c, NSString *k) {
    if (isIntKey(k)) return (double)[[NSDate date] timeIntervalSince1970];
    return o_doubleForKey ? o_doubleForKey(s, c, k) : 0.0;
}

static void h_setBool(id s, SEL c, BOOL v, NSString *k) {
    // App 想写 NO？钉死为 YES
    if (isBoolKey(k)) {
        if (o_setBool) o_setBool(s, c, YES, k);
        return;
    }
    if (o_setBool) o_setBool(s, c, v, k);
}

static void h_removeObjectForKey(id s, SEL c, NSString *k) {
    if (isBoolKey(k) || isIntKey(k)) {
        L(@"blocked removal of %@", k);
        return;
    }
    if (o_removeObjectForKey) o_removeObjectForKey(s, c, k);
}

static NSDictionary *h_dictRep(id s, SEL c) {
    NSDictionary *d = o_dictRep ? o_dictRep(s, c) : @{};
    NSMutableDictionary *m = [d mutableCopy];
    for (NSString *k in gBoolKeys()) m[k] = @YES;
    m[@"gammaTimeKey"] = @((NSInteger)[[NSDate date] timeIntervalSince1970]);
    return m;
}

static void h_addPayment(id s, SEL c, SKPayment *p) {
    L(@"addPayment: %@ — swallowed (no real payment)", p.productIdentifier);
    seedDefaults();
}

#pragma mark - Swizzle

static BOOL swz(Class cls, SEL sel, IMP imp, void **orig) {
    if (!cls || !sel || !imp) return NO;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NO;
    if (orig && !*orig) *orig = (void *)method_getImplementation(m);
    method_setImplementation(m, imp);
    return YES;
}

static void hookDefaultsClass(Class c) {
    if (!c) return;
    swz(c, @selector(boolForKey:),          (IMP)h_boolForKey,         (void **)&o_boolForKey);
    swz(c, @selector(objectForKey:),        (IMP)h_objectForKey,       (void **)&o_objectForKey);
    swz(c, @selector(integerForKey:),       (IMP)h_integerForKey,      (void **)&o_integerForKey);
    swz(c, @selector(doubleForKey:),        (IMP)h_doubleForKey,       (void **)&o_doubleForKey);
    swz(c, @selector(setBool:forKey:),      (IMP)h_setBool,            (void **)&o_setBool);
    swz(c, @selector(removeObjectForKey:),  (IMP)h_removeObjectForKey, (void **)&o_removeObjectForKey);
    swz(c, @selector(dictionaryRepresentation), (IMP)h_dictRep,        (void **)&o_dictRep);
}

static void installAllHooks(void) {
    // 1) NSUserDefaults 本体
    hookDefaultsClass([NSUserDefaults class]);

    // 2) 类簇实际子类（NSKVONotifying_NSUserDefaults 等）
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    if (d) {
        Class a = object_getClass(d);
        if (a && a != [NSUserDefaults class]) {
            L(@"hooking class cluster: %@", NSStringFromClass(a));
            hookDefaultsClass(a);
        }
    }

    // 3) StoreKit 1 支付队列
    Class PQ = NSClassFromString(@"SKPaymentQueue");
    if (PQ) {
        swz(PQ, @selector(addPayment:), (IMP)h_addPayment, (void **)&o_addPayment);
    }
}

#pragma mark - 入口（立即执行，早于 main）

__attribute__((constructor))
static void GammaUnlockInit(void) {
    @autoreleasepool {
        gLog = [NSMutableString new];
        gLogQ = dispatch_queue_create("gammaunlock.log", DISPATCH_QUEUE_SERIAL);

        L(@"v4 loading pid=%d", getpid());

        // ★ 先写 defaults，再装 hook，全部在 constructor 内同步完成
        @try {
            seedDefaults();
            L(@"defaults seeded (pre-main)");
        } @catch (NSException *e) {
            L(@"seedDefaults exception: %@", e.reason);
        }

        @try {
            installAllHooks();
            L(@"hooks installed (pre-main)");
        } @catch (NSException *e) {
            L(@"installHooks exception: %@", e.reason);
        }

        // 补写一次并落盘（此时 App 可能已开始跑）
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500ull * NSEC_PER_MSEC),
                       dispatch_get_main_queue(), ^{
            @autoreleasepool {
                @try { seedDefaults(); } @catch (NSException *e) {}
                L(@"ready");
                flushLog();
            }
        });

        // 定时保活
        dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                     dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
        if (t) {
            dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, 20ull * NSEC_PER_SEC),
                                      60ull * NSEC_PER_SEC, 20ull * NSEC_PER_SEC);
            dispatch_source_set_event_handler(t, ^{
                @try { seedDefaults(); } @catch (NSException *e) {}
                flushLog();
            });
            dispatch_resume(t);
        }
    }
}
