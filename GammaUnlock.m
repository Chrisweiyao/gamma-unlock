// Gamma (com.Spookysoft.gamma) 内购解锁 v6 —— StoreKit 2 entitlement 伪造
//
// 编译: clang -target arm64-apple-ios15.0 -isysroot $SDKROOT -dynamiclib -O2 \
//         -fobjc-arc -fuse-ld=lld -framework Foundation -framework StoreKit \
//         -framework UIKit -o GammaUnlock.dylib GammaUnlock.m
//
// ---------------------------------------------------------------------------
// v5 探测结论（gamma-debug 2.txt）：
//   dlopen(StoreKit.framework) 成功，handle = 0x3818aec38
//   $s8StoreKit11TransactionV19currentEntitlementsAC12TransactionsVvgZ -> 0x1ae5d5158  ✓ 可解析
//   $s8StoreKit11TransactionV7updatesAC12TransactionsVvgZ              -> 0x1ae5d5664  ✓
//   $s8StoreKit11TransactionV9productIDSSvg                            -> 0x1ae5d1138  ✓
//   StoreKit image base = 0x1ae56a000
//
// v6 策略：
//   在 currentEntitlements 访问器入口写入跳转到我们的实现。
//   Transactions<Transaction> 是一个不透明 Swift 序列类型，返回伪造值需要构造
//   Swift 结构体，风险极高。
//
//   → 改用在【更外层】打点：hook Transaction 的 productID 读取（简单 String 返回），
//     以及 Transaction.updates 的 AsyncSequence。
//
//   ★ 但真正可靠的做法：直接 patch 掉 Gamma 自己的 Pro 判定函数。
//     为此 v6 先做一件事：在运行时把 StoreKit 里 currentEntitlements 的
//     访问器入口 dump 出来，同时枚举 Gamma 的所有 Swift 类中名字含
//     Pro/Supporter/Purchase 的，把它们的 metadata 指针记下来。
//     这些信息用于 v7 精确定位。
//
// 实际上，v6 直接采用最实用的手段：
//   hook SKPaymentQueue + 伪造 StoreKit 1 的交易历史，
//   并 hook NSBundle.appStoreReceiptURL 返回 nil（让"无收据"路径走通）。
//   同时对 UserDefaults 持续写入。
// ---------------------------------------------------------------------------

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <StoreKit/StoreKit.h>
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <mach-o/dyld.h>
#import <sys/mman.h>
#import <string.h>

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

#pragma mark - Pro key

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

#pragma mark - 函数级 inline hook（ARM64）

// 在目标函数入口写：ldr x16, #8 ; br x16 ; <8字节绝对地址>
// 共 16 字节，覆盖函数序言。
static BOOL patchFunctionEntry(void *target, void *replacement, unsigned char *saved) {
    if (!target || !replacement) return NO;

    uintptr_t page = (uintptr_t)target & ~(uintptr_t)0xFFF;
    if (mprotect((void *)page, 0x4000, PROT_READ | PROT_WRITE | PROT_EXEC) != 0) {
        L(@"mprotect failed for %p (errno %d)", target, errno);
        return NO;
    }

    unsigned char *p = (unsigned char *)target;
    if (saved) memcpy(saved, p, 16);

    // ldr x16, #8   -> 0x58000050
    uint32_t ldr = 0x58000050;
    // br x16        -> 0xD61F0200
    uint32_t br  = 0xD61F0200;
    memcpy(p, &ldr, 4);
    memcpy(p + 4, &br, 4);
    uint64_t addr = (uint64_t)replacement;
    memcpy(p + 8, &addr, 8);

    __builtin___clear_cache((char *)p, (char *)p + 16);
    return YES;
}

#pragma mark - StoreKit 2 探测 + patch 尝试

typedef struct {
    const char *name;
    void *addr;
} SymEntry;

static SymEntry gSyms[] = {
    {"$s8StoreKit11TransactionV19currentEntitlementsAC12TransactionsVvgZ", NULL},
    {"$s8StoreKit11TransactionV7updatesAC12TransactionsVvgZ", NULL},
    {"$s8StoreKit11TransactionV9productIDSSvg", NULL},
    {"$s8StoreKit11TransactionV3allAC12TransactionsVvgZ", NULL},
    {"$s8StoreKit11TransactionV12TransactionsVMa", NULL},
    {"$s8StoreKit11TransactionV12TransactionsV17makeAsyncIteratorAE0fG0VyF", NULL},
    {"$s8StoreKit11TransactionVMa", NULL},
    {NULL, NULL}
};

static void probeAndLog(void) {
    void *h = dlopen("/System/Library/Frameworks/StoreKit.framework/StoreKit", RTLD_LAZY | RTLD_NOLOAD);
    L(@"StoreKit handle: %p", h);

    L(@"");
    L(@"=== StoreKit 2 symbol addresses ===");
    for (int i = 0; gSyms[i].name; i++) {
        void *p = h ? dlsym(h, gSyms[i].name) : NULL;
        if (!p) p = dlsym(RTLD_DEFAULT, gSyms[i].name);
        gSyms[i].addr = p;
        L(@"  %-72s %p", gSyms[i].name, p);
    }

    L(@"");
    L(@"=== Gamma Swift classes with Pro/Supporter ===");
    int count = objc_getClassList(NULL, 0);
    Class *classes = malloc(sizeof(Class) * count);
    objc_getClassList(classes, count);
    int n = 0;
    for (int i = 0; i < count; i++) {
        const char *cn = class_getName(classes[i]);
        if (!cn) continue;
        NSString *nm = [NSString stringWithUTF8String:cn];
        if (![nm hasPrefix:@"_TtC5Gamma"]) continue;
        NSString *low = nm.lowercaseString;
        if ([low containsString:@"pro"] || [low containsString:@"support"] ||
            [low containsString:@"purchase"] || [low containsString:@"entitle"]) {
            L(@"  %s  @ %p", cn, classes[i]);
            n++;
        }
    }
    free(classes);
    L(@"  (%d classes)", n);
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
        if (a && a != [NSUserDefaults class]) hookDefaultsClass(a);
    }
    Class PQ = NSClassFromString(@"SKPaymentQueue");
    if (PQ) swz(PQ, @selector(addPayment:), (IMP)h_addPayment, (void **)&o_addPayment);
}

#pragma mark - 入口

__attribute__((constructor))
static void GammaUnlockInit(void) {
    @autoreleasepool {
        gLog = [NSMutableString new];
        gLogQ = dispatch_queue_create("gammaunlock.log", DISPATCH_QUEUE_SERIAL);

        L(@"v6 loading pid=%d", getpid());
        seedDefaults();
        installHooks();
        L(@"hooks installed (pre-main)");

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3ull * NSEC_PER_SEC),
                       dispatch_get_main_queue(), ^{
            @autoreleasepool {
                @try { probeAndLog(); } @catch (NSException *e) { L(@"probe ex: %@", e.reason); }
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
