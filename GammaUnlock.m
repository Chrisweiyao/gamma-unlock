// Gamma (com.Spookysoft.gamma) 内购解锁 —— TrollStore / TrollFools 注入用 dylib
//
// 编译: xcrun -sdk iphoneos clang -arch arm64 -dynamiclib \
//         -o GammaUnlock.dylib GammaUnlock.m \
//         -framework Foundation -fobjc-arc -miphoneos-version-min=15.0
// 签名: ldid -S GammaUnlock.dylib
//
// ---------------------------------------------------------------------------
// 目标信息（从 Gamma 2.0.2 二进制静态分析确认）
//   Bundle ID : com.Spookysoft.gamma
//   Team ID   : 268V65D459
//   架构      : arm64, cryptid=0 (已脱壳)
//
// UserDefaults key（从 registerDefaults @0x1001e1bb4 的 Swift 内联小字符串解出，
// 并用 __cstring 交叉验证）：
//   gammaIsPro                  BOOL   Pro 是否已购买
//   gammaIsSupporter            BOOL   Supporter 订阅是否有效
//   gammaTimeKey                INT    时间戳
//   gammaUseCounter             INT    使用计数
//   did_purchase_pro            BOOL
//   did_purchase_subscription   BOOL
//   last_pro_screen_app_run     INT
//
// Pro 解锁的功能：去广告、7z/RAR/ECM 导入、DeepLinks、金手指、2x 以上分辨率
// Supporter 档位：GAMMA_SUPPORTER_GREAT / FANTASTIC / INCREDIBLE / GOAT
// ---------------------------------------------------------------------------

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <StoreKit/StoreKit.h>

#pragma mark - Pro key 判定

// 布尔型 Pro key：读取时恒为 YES
static NSArray<NSString *> *proBoolKeys(void) {
    static NSArray *keys;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keys = @[
            @"gammaIsPro",
            @"gammaIsSupporter",
            @"did_purchase_pro",
            @"did_purchase_subscription",
        ];
    });
    return keys;
}

// 整数型 key：读取时返回有意义的值，避免"过期/未激活"判定
static NSArray<NSString *> *proIntKeys(void) {
    static NSArray *keys;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keys = @[
            @"gammaTimeKey",
            @"last_pro_screen_app_run",
        ];
    });
    return keys;
}

static BOOL isProBoolKey(NSString *key) {
    if (![key isKindOfClass:[NSString class]]) return NO;
    return [proBoolKeys() containsObject:key];
}

static BOOL isProIntKey(NSString *key) {
    if (![key isKindOfClass:[NSString class]]) return NO;
    return [proIntKeys() containsObject:key];
}

#pragma mark - 写入初始值

static void seedDefaults(void) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    for (NSString *k in proBoolKeys()) {
        [d setBool:YES forKey:k];
    }
    // gammaTimeKey 用当前时间，gammaUseCounter 给个大数
    [d setInteger:(NSInteger)[[NSDate date] timeIntervalSince1970] forKey:@"gammaTimeKey"];
    [d setInteger:999999 forKey:@"gammaUseCounter"];
    [d synchronize];
    NSLog(@"[GammaUnlock] defaults seeded");
}

#pragma mark - Hook: NSUserDefaults 读取

static BOOL (*orig_boolForKey)(id, SEL, NSString *);

static BOOL hook_boolForKey(id self, SEL _cmd, NSString *key) {
    if (isProBoolKey(key)) {
        return YES;
    }
    return orig_boolForKey(self, _cmd, key);
}

static id (*orig_objectForKey)(id, SEL, NSString *);

static id hook_objectForKey(id self, SEL _cmd, NSString *key) {
    if (isProBoolKey(key)) {
        return @YES;
    }
    return orig_objectForKey(self, _cmd, key);
}

static NSInteger (*orig_integerForKey)(id, SEL, NSString *);

static NSInteger hook_integerForKey(id self, SEL _cmd, NSString *key) {
    if (isProIntKey(key)) {
        if ([key isEqualToString:@"gammaUseCounter"]) {
            return 999999;
        }
        return (NSInteger)[[NSDate date] timeIntervalSince1970];
    }
    return orig_integerForKey(self, _cmd, key);
}

static double (*orig_doubleForKey)(id, SEL, NSString *);

static double hook_doubleForKey(id self, SEL _cmd, NSString *key) {
    if (isProIntKey(key)) {
        return (double)[[NSDate date] timeIntervalSince1970];
    }
    return orig_doubleForKey(self, _cmd, key);
}

#pragma mark - Hook: NSUserDefaults 写入（防止被重置）

static void (*orig_setBool)(id, SEL, BOOL, NSString *);

static void hook_setBool(id self, SEL _cmd, BOOL value, NSString *key) {
    // 无论 App 想写什么，Pro key 一律钉死为 YES
    if (isProBoolKey(key)) {
        orig_setBool(self, _cmd, YES, key);
        return;
    }
    orig_setBool(self, _cmd, value, key);
}

static void (*orig_removeObjectForKey)(id, SEL, NSString *);

static void hook_removeObjectForKey(id self, SEL _cmd, NSString *key) {
    // 阻止清除 Pro 标记（例如 restore 失败时的清理逻辑）
    if (isProBoolKey(key)) {
        NSLog(@"[GammaUnlock] blocked removal of %@", key);
        return;
    }
    orig_removeObjectForKey(self, _cmd, key);
}

#pragma mark - Hook: StoreKit 支付队列（吞掉真实支付）

static void (*orig_addPayment)(id, SEL, SKPayment *);

static void hook_addPayment(id self, SEL _cmd, SKPayment *payment) {
    NSLog(@"[GammaUnlock] intercepted addPayment: %@", payment.productIdentifier);
    // 不调用原实现 —— 不弹 Apple 支付框，也不产生交易
    // 直接补写 Pro 标记，让 UI 认为购买成功
    seedDefaults();
    [[NSNotificationCenter defaultCenter]
        postNotificationName:@"GammaUnlockPurchaseBypassed"
                      object:payment.productIdentifier];
}

#pragma mark - 安装

static void swizzleInstance(Class cls, SEL sel, IMP newImp, void **origOut) {
    if (!cls || !sel) return;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) {
        NSLog(@"[GammaUnlock] selector not found: %@ on %@", NSStringFromSelector(sel), cls);
        return;
    }
    if (origOut) {
        *origOut = (void *)method_getImplementation(m);
    }
    method_setImplementation(m, newImp);
}

static void installHooks(void) {
    Class UD = [NSUserDefaults class];

    swizzleInstance(UD, @selector(boolForKey:),       (IMP)hook_boolForKey,       (void **)&orig_boolForKey);
    swizzleInstance(UD, @selector(objectForKey:),     (IMP)hook_objectForKey,     (void **)&orig_objectForKey);
    swizzleInstance(UD, @selector(integerForKey:),    (IMP)hook_integerForKey,    (void **)&orig_integerForKey);
    swizzleInstance(UD, @selector(doubleForKey:),     (IMP)hook_doubleForKey,     (void **)&orig_doubleForKey);
    swizzleInstance(UD, @selector(setBool:forKey:),   (IMP)hook_setBool,          (void **)&orig_setBool);
    swizzleInstance(UD, @selector(removeObjectForKey:), (IMP)hook_removeObjectForKey, (void **)&orig_removeObjectForKey);

    Class PQ = NSClassFromString(@"SKPaymentQueue");
    if (PQ) {
        swizzleInstance(PQ, @selector(addPayment:), (IMP)hook_addPayment, (void **)&orig_addPayment);
    } else {
        NSLog(@"[GammaUnlock] SKPaymentQueue not found (deferred?)");
    }

    NSLog(@"[GammaUnlock] all hooks installed");
}

#pragma mark - 入口

__attribute__((constructor))
static void GammaUnlockInit(void) {
    @autoreleasepool {
        NSLog(@"[GammaUnlock] loading, pid=%d", getpid());
        seedDefaults();
        installHooks();
    }
}
