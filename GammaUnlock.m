// Gamma (com.Spookysoft.gamma) 内购解锁 —— TrollStore / TrollFools 注入用 dylib
//
// 编译: xcrun -sdk iphoneos clang -arch arm64 -dynamiclib \
//         -o GammaUnlock.dylib GammaUnlock.m \
//         -framework Foundation -framework StoreKit -fobjc-arc -miphoneos-version-min=15.0
// 签名: ldid -S GammaUnlock.dylib
//
// ---------------------------------------------------------------------------
// 目标信息（Gamma 2.0.2 二进制静态分析确认）
//   Bundle ID : com.Spookysoft.gamma
//   Team ID   : 268V65D459
//   架构      : arm64, cryptid=0 (已脱壳)
//
// UserDefaults key（从 registerDefaults @0x1001e1bb4 的 Swift 内联小字符串解出，
// __cstring 交叉验证）：
//   gammaIsPro                  BOOL   Pro 是否已购买
//   gammaIsSupporter            BOOL   Supporter 订阅是否有效
//   gammaTimeKey                INT    时间戳
//   gammaUseCounter             INT    使用计数
//   did_purchase_pro            BOOL
//   did_purchase_subscription   BOOL
//   last_pro_screen_app_run     INT
//
// Pro 解锁：去广告、7z/RAR/ECM 导入、DeepLinks、金手指、2x 以上分辨率、配色自定义
// Supporter 档位：GREAT / FANTASTIC / INCREDIBLE / GOAT
// ---------------------------------------------------------------------------

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <StoreKit/StoreKit.h>
#import <UIKit/UIKit.h>

#pragma mark - 配置

// 布尔型 Pro key：读取恒为 YES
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

// 整数型 key：读取返回有意义的值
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

    for (NSString *k in gBoolKeys()) {
        [d setBool:YES forKey:k];
    }
    [d setInteger:(NSInteger)[[NSDate date] timeIntervalSince1970] forKey:@"gammaTimeKey"];
    [d setInteger:999999 forKey:@"gammaUseCounter"];
    [d synchronize];
}

#pragma mark - 原始 IMP

static BOOL      (*orig_boolForKey)(id, SEL, NSString *);
static id        (*orig_objectForKey)(id, SEL, NSString *);
static NSInteger (*orig_integerForKey)(id, SEL, NSString *);
static double    (*orig_doubleForKey)(id, SEL, NSString *);
static void      (*orig_setBool)(id, SEL, BOOL, NSString *);
static void      (*orig_removeObjectForKey)(id, SEL, NSString *);
static void      (*orig_addPayment)(id, SEL, SKPayment *);

#pragma mark - Hook 实现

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
    // App 想把 Pro 标记改成 NO？一律钉死为 YES
    if (isBoolKey(key)) {
        if (orig_setBool) orig_setBool(self, _cmd, YES, key);
        return;
    }
    if (orig_setBool) orig_setBool(self, _cmd, value, key);
}

static void hook_removeObjectForKey(id self, SEL _cmd, NSString *key) {
    // 阻止清除（restore 失败 / 订阅过期时的清理逻辑）
    if (isBoolKey(key) || isIntKey(key)) {
        NSLog(@"[GammaUnlock] blocked removal of %@", key);
        return;
    }
    if (orig_removeObjectForKey) orig_removeObjectForKey(self, _cmd, key);
}

static void hook_addPayment(id self, SEL _cmd, SKPayment *payment) {
    NSLog(@"[GammaUnlock] intercepted addPayment: %@", payment.productIdentifier);
    // 不调原实现 —— 不弹 Apple 支付框，不产生交易
    seedDefaults();
}

#pragma mark - Swizzle 工具

static BOOL swizzleInstance(Class cls, SEL sel, IMP newImp, void **origOut) {
    if (!cls || !sel || !newImp) return NO;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NO;
    if (origOut && !*origOut) {
        *origOut = (void *)method_getImplementation(m);
    }
    method_setImplementation(m, newImp);
    return YES;
}

// NSUserDefaults 是类簇：standardUserDefaults 返回的可能是私有子类。
// 对实际实例的类再挂一遍，保证 hook 一定命中。
static void swizzleDefaultsClass(Class c) {
    if (!c) return;
    swizzleInstance(c, @selector(boolForKey:),        (IMP)hook_boolForKey,        (void **)&orig_boolForKey);
    swizzleInstance(c, @selector(objectForKey:),      (IMP)hook_objectForKey,      (void **)&orig_objectForKey);
    swizzleInstance(c, @selector(integerForKey:),     (IMP)hook_integerForKey,     (void **)&orig_integerForKey);
    swizzleInstance(c, @selector(doubleForKey:),      (IMP)hook_doubleForKey,      (void **)&orig_doubleForKey);
    swizzleInstance(c, @selector(setBool:forKey:),    (IMP)hook_setBool,           (void **)&orig_setBool);
    swizzleInstance(c, @selector(removeObjectForKey:),(IMP)hook_removeObjectForKey,(void **)&orig_removeObjectForKey);
}

static void installHooks(void) {
    // 1) NSUserDefaults 本身
    swizzleDefaultsClass([NSUserDefaults class]);

    // 2) 实际实例的类（类簇兜底）
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    if (d) {
        Class actual = object_getClass(d);
        if (actual && actual != [NSUserDefaults class]) {
            NSLog(@"[GammaUnlock] class cluster detected: %@", NSStringFromClass(actual));
            swizzleDefaultsClass(actual);
        }
    }

    // 3) StoreKit 1 支付队列
    Class PQ = NSClassFromString(@"SKPaymentQueue");
    if (PQ) {
        swizzleInstance(PQ, @selector(addPayment:), (IMP)hook_addPayment, (void **)&orig_addPayment);
    }

    NSLog(@"[GammaUnlock] hooks installed");
}

#pragma mark - 定时兜底

// App 可能在某些时机整体重写 defaults，定时补写一次
static void startKeepAlive(void) {
    dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                 dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    if (!t) return;
    dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, 5ull * NSEC_PER_SEC),
                              30ull * NSEC_PER_SEC, 5ull * NSEC_PER_SEC);
    dispatch_source_set_event_handler(t, ^{
        seedDefaults();
    });
    dispatch_resume(t);
}

#pragma mark - 入口

__attribute__((constructor))
static void GammaUnlockInit(void) {
    @autoreleasepool {
        NSLog(@"[GammaUnlock] loading pid=%d", getpid());

        // 等 UIApplication 起来再装 hook，避免过早调用 Foundation 私有路径
        dispatch_async(dispatch_get_main_queue(), ^{
            @autoreleasepool {
                seedDefaults();
                installHooks();
                startKeepAlive();
                NSLog(@"[GammaUnlock] ready");
            }
        });
    }
}
