// Gamma (com.Spookysoft.gamma) 内购解锁 v5 —— StoreKit 2 entitlement 伪造
//
// 编译: clang -target arm64-apple-ios15.0 -isysroot $SDKROOT -dynamiclib -O2 \
//         -fobjc-arc -fuse-ld=lld -framework Foundation -framework StoreKit \
//         -framework UIKit -o GammaUnlock.dylib GammaUnlock.m
//
// ---------------------------------------------------------------------------
// v4 结论：UserDefaults hook 已生效（gammaIsPro=1），但 UI 仍锁定
//   → Gamma 不读 UserDefaults，Pro 状态来自 StoreKit 2 的 Transaction.currentEntitlements
//   → 购买页能正常渲染，说明 Product.products(for:) 查询成功
//
// v5 策略（分层，从深到浅）：
//   L1. 探测 StoreKit 2 符号是否可解析，把结果写日志
//   L2. 用 fishhook 风格 rebind：把 Gamma 里对 currentEntitlements 的 lazy bind
//       改指向我们的实现（返回一个"已购买"的 Transactions 序列）
//   L3. 兜底：hook SKPaymentQueue / SKProductsRequest，让购买流程直接成功
//   L4. 保留 UserDefaults hook
//
// 说明：L2 需要精确的 Swift 泛型 ABI，风险高。因此 v5 先做【探测】：
//       把 StoreKit 2 相关符号的地址、Transaction 类型的 metadata 打出来，
//       据此决定 v6 怎么写真正的 hook。
// ---------------------------------------------------------------------------

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <StoreKit/StoreKit.h>
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <mach-o/dyld.h>
#import <mach-o/nlist.h>
#import <mach-o/loader.h>

#define LOG(fmt, ...) NSLog(@"[GammaUnlock] " fmt, ##__VA_ARGS__)

#pragma mark - 日志

static NSMutableString *gLog = nil;
static dispatch_queue_t gLogQ = nil;

static void L(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"[GammaUnlock] %@", s);
    if (gLog) { NSMutableString *lg = gLog; dispatch_async(gLogQ, ^{ [lg appendFormat:@"%@\n", s]; }); }
}

static void flushLog(void) {
    if (!gLog) return;
    __block NSString *snap = nil;
    dispatch_sync(gLogQ, ^{ snap = [gLog copy]; });
    if (!snap) return;
    NSData *d = [snap dataUsingEncoding:NSUTF8StringEncoding];
    NSMutableArray *paths = [NSMutableArray array];
    for (NSString *x in NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES))
        [paths addObject:[x stringByAppendingPathComponent:@"gamma-debug.txt"]];
    [paths addObject:@"/var/mobile/Documents/gamma-debug.txt"];
    [paths addObject:@"/tmp/gamma-debug.txt"];
    for (NSString *p in paths) {
        [[NSFileManager defaultManager] createDirectoryAtPath:[p stringByDeletingLastPathComponent]
                                  withIntermediateDirectories:YES attributes:nil error:nil];
        [d writeToFile:p atomically:YES];
    }
}

#pragma mark - Pro key / defaults

static NSSet *gBoolKeys(void) {
    static NSSet *s; static dispatch_once_t o;
    dispatch_once(&o, ^{ s = [NSSet setWithArray:@[@"gammaIsPro", @"gammaIsSupporter",
                                                   @"did_purchase_pro", @"did_purchase_subscription"]]; });
    return s;
}
static NSSet *gIntKeys(void) {
    static NSSet *s; static dispatch_once_t o;
    dispatch_once(&o, ^{ s = [NSSet setWithArray:@[@"gammaTimeKey", @"last_pro_screen_app_run"]]; });
    return s;
}
static inline BOOL isBoolKey(NSString *k) { return [k isKindOfClass:[NSString class]] && [gBoolKeys() containsObject:k]; }
static inline BOOL isIntKey(NSString *k)  { return [k isKindOfClass:[NSString class]] && [gIntKeys() containsObject:k]; }

static void seedDefaults(void) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    if (!d) return;
    for (NSString *k in gBoolKeys()) [d setBool:YES forKey:k];
    [d setInteger:(NSInteger)[[NSDate date] timeIntervalSince1970] forKey:@"gammaTimeKey"];
    [d setInteger:999999 forKey:@"gammaUseCounter"];
    [d synchronize];
}

#pragma mark - StoreKit 2 符号探测

static void probeSwiftSymbols(void) {
    L(@"");
    L(@"=== StoreKit 2 symbol probe ===");

    // 1) StoreKit 动态库路径
    const char *paths[] = {
        "/System/Library/Frameworks/StoreKit.framework/StoreKit",
        "/System/Library/Frameworks/StoreKit.framework/StoreKitFramework",
        NULL
    };
    void *handle = NULL;
    for (int i = 0; paths[i]; i++) {
        handle = dlopen(paths[i], RTLD_LAZY | RTLD_NOLOAD);
        L(@"  dlopen(%s) -> %p", paths[i], handle);
        if (handle) break;
    }
    if (!handle) {
        handle = dlopen("/System/Library/Frameworks/StoreKit.framework/StoreKit", RTLD_LAZY);
        L(@"  dlopen (no NOLOAD) -> %p", handle);
    }

    // 2) 尝试 dlsym 关键符号
    const char *syms[] = {
        "$s8StoreKit11TransactionV19currentEntitlementsAC12TransactionsVvgZ",
        "_$s8StoreKit11TransactionV19currentEntitlementsAC12TransactionsVvgZ",
        "$s8StoreKit11TransactionV7updatesAC12TransactionsVvgZ",
        "$s8StoreKit7ProductV8products3forSayACGSaySSG_tYaKFZ",
        "$s8StoreKit11TransactionV9productIDSSvg",
        "$s8StoreKit11TransactionV10expiration10Foundation4DateVSgvg",
        "$s8StoreKit11TransactionV12isUpgradedSbvg",
        NULL
    };
    for (int i = 0; syms[i]; i++) {
        void *p1 = handle ? dlsym(handle, syms[i]) : NULL;
        void *p2 = dlsym(RTLD_DEFAULT, syms[i]);
        L(@"  %-70s RTLD_LOCAL=%p RTLD_DEFAULT=%p", syms[i], p1, p2);
    }

    // 3) 列出所有已加载 image 里含 StoreKit 的
    L(@"  --- loaded images containing StoreKit ---");
    uint32_t cnt = _dyld_image_count();
    for (uint32_t i = 0; i < cnt; i++) {
        const char *n = _dyld_get_image_name(i);
        if (n && strstr(n, "StoreKit")) {
            L(@"    [%u] %s  base=%p", i, n, _dyld_get_image_header(i));
        }
    }

    // 4) Swift metadata: 找 Transaction 类型
    L(@"  --- swift type metadata probe ---");
    // 通过 ObjC runtime 看不到 Swift struct，这里试 NSClassFromString
    for (NSString *n in @[@"StoreKit.Transaction", @"_TtC8StoreKit11Transaction"]) {
        Class c = NSClassFromString(n);
        L(@"    NSClassFromString(%@) = %p", n, c);
    }

    L(@"=== end symbol probe ===");
}

#pragma mark - UserDefaults hooks

static BOOL      (*o_boolForKey)(id, SEL, NSString *);
static id        (*o_objectForKey)(id, SEL, NSString *);
static NSInteger (*o_integerForKey)(id, SEL, NSString *);
static void      (*o_setBool)(id, SEL, BOOL, NSString *);
static void      (*o_removeObjectForKey)(id, SEL, NSString *);
static NSDictionary* (*o_dictRep)(id, SEL);
static void      (*o_addPayment)(id, SEL, SKPayment *);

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
static void h_setBool(id s, SEL c, BOOL v, NSString *k) {
    if (isBoolKey(k)) { if (o_setBool) o_setBool(s, c, YES, k); return; }
    if (o_setBool) o_setBool(s, c, v, k);
}
static void h_removeObjectForKey(id s, SEL c, NSString *k) {
    if (isBoolKey(k) || isIntKey(k)) return;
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
    L(@"addPayment: %@ — swallowed", p.productIdentifier);
    seedDefaults();
}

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
    swz(c, @selector(setBool:forKey:),      (IMP)h_setBool,            (void **)&o_setBool);
    swz(c, @selector(removeObjectForKey:),  (IMP)h_removeObjectForKey, (void **)&o_removeObjectForKey);
    swz(c, @selector(dictionaryRepresentation), (IMP)h_dictRep,        (void **)&o_dictRep);
}

static void installHooks(void) {
    hookDefaultsClass([NSUserDefaults class]);
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    if (d) {
        Class a = object_getClass(d);
        if (a && a != [NSUserDefaults class]) {
            L(@"class cluster: %@", NSStringFromClass(a));
            hookDefaultsClass(a);
        }
    }
    Class PQ = NSClassFromString(@"SKPaymentQueue");
    if (PQ) swz(PQ, @selector(addPayment:), (IMP)h_addPayment, (void **)&o_addPayment);
    L(@"hooks installed");
}

#pragma mark - 入口

__attribute__((constructor))
static void GammaUnlockInit(void) {
    @autoreleasepool {
        gLog = [NSMutableString new];
        gLogQ = dispatch_queue_create("gammaunlock.log", DISPATCH_QUEUE_SERIAL);

        L(@"v5 loading pid=%d", getpid());
        seedDefaults();
        installHooks();
        L(@"hooks installed (pre-main)");

        // StoreKit 2 符号探测要在 dylib 都加载完之后做
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3ull * NSEC_PER_SEC),
                       dispatch_get_main_queue(), ^{
            @autoreleasepool {
                @try { probeSwiftSymbols(); } @catch (NSException *e) {
                    L(@"probe exception: %@", e.reason);
                }
                flushLog();
                L(@"ready");
                flushLog();
            }
        });

        dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                     dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
        if (t) {
            dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, 25ull * NSEC_PER_SEC),
                                      90ull * NSEC_PER_SEC, 25ull * NSEC_PER_SEC);
            dispatch_source_set_event_handler(t, ^{
                @try { seedDefaults(); } @catch (NSException *e) {}
                flushLog();
            });
            dispatch_resume(t);
        }
    }
}
