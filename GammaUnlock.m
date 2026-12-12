// Gamma (com.Spookysoft.gamma) 内购解锁 v8 —— 替换 GOT 槽
//
// 编译: clang -target arm64-apple-ios15.0 -isysroot $SDKROOT -dynamiclib -O2 \
//         -fobjc-arc -fuse-ld=lld -framework Foundation -framework StoreKit \
//         -framework UIKit -o GammaUnlock.dylib GammaUnlock.m
//
// ---------------------------------------------------------------------------
// v7 结论（gamma-debug 4.txt）：
//   Gamma 主程序 slide = 0x880000
//   currentEntitlements slot = 0x1030069b8  (__DATA_CONST)
//   updates             slot = 0x103006a38
//   productID           slot = 0x103006a60
//   all                 slot = 0x1030069d0
//
// 换算成静态 vmaddr（减去 slide）：
//   currentEntitlements -> 0x1027869b8   fileoff 0x27869b8
//   updates             -> 0x102786a38   fileoff 0x2786a38
//   productID           -> 0x102786a60   fileoff 0x2786a60
//   all                 -> 0x1027869d0   fileoff 0x27869d0
//
// __text 里没有直接的 ADRP+LDR 引用 → Gamma 通过 Swift thunk 间接调用
//   → 直接在运行时改写 GOT 槽的值，把函数指针换成我们的实现
//
// v8 策略：
//   1. 找到槽地址（用 v7 的扫描逻辑，动态定位，不硬编码）
//   2. mprotect 解锁 __DATA_CONST 写权限
//   3. 把槽值替换成我们的 stub
//   4. stub 负责：调用原函数但拦截结果 / 或直接返回伪造值
//
// 关键难点：currentEntitlements 返回 Swift opaque type Transactions<Transaction>，
// 无法在 C 里构造。因此本版【先只替换 productID】——它返回 String，
// 签名简单，且 Gamma 用 productID 比对商品标识。
// ---------------------------------------------------------------------------

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <StoreKit/StoreKit.h>
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <stdlib.h>
#import <unistd.h>
#import <stdarg.h>
#import <string.h>
#import <sys/mman.h>
#import <errno.h>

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

#pragma mark - Pro key 兜底

static NSSet *gBoolKeys(void) {
    static NSSet *s; static dispatch_once_t o;
    dispatch_once(&o, ^{ s = [NSSet setWithArray:@[@"gammaIsPro", @"gammaIsSupporter",
                                                   @"did_purchase_pro", @"did_purchase_subscription"]]; });
    return s;
}
static void seedDefaults(void) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    if (!d) return;
    for (NSString *k in gBoolKeys()) [d setBool:YES forKey:k];
    [d setInteger:(NSInteger)[[NSDate date] timeIntervalSince1970] forKey:@"gammaTimeKey"];
    [d synchronize];
}

#pragma mark - 目标符号

typedef struct {
    const char *name;
    void *real;
    uintptr_t *slot;      // 运行时找到的 GOT 槽
    const char *label;
} SymEntry;

static SymEntry gSyms[] = {
    {"$s8StoreKit11TransactionV19currentEntitlementsAC12TransactionsVvgZ", NULL, NULL, "currentEntitlements"},
    {"$s8StoreKit11TransactionV7updatesAC12TransactionsVvgZ",             NULL, NULL, "updates"},
    {"$s8StoreKit11TransactionV9productIDSSvg",                           NULL, NULL, "productID"},
    {"$s8StoreKit11TransactionV3allAC12TransactionsVvgZ",                 NULL, NULL, "all"},
    {"$s8StoreKit11TransactionV12TransactionsVMa",                        NULL, NULL, "Transactions.Ma"},
    {"$s8StoreKit11TransactionVMa",                                       NULL, NULL, "Transaction.Ma"},
    {NULL, NULL, NULL, NULL}
};

#pragma mark - 找 GOT 槽（同 v7）

static void findSlotsInImage(const struct mach_header_64 *hdr, intptr_t slide) {
    const uint8_t *p = (const uint8_t *)(hdr + 1);
    for (uint32_t c = 0; c < hdr->ncmds; c++) {
        const struct load_command *lc = (const struct load_command *)p;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            if (strcmp(seg->segname, "__DATA_CONST") != 0 &&
                strcmp(seg->segname, "__DATA") != 0 &&
                strcmp(seg->segname, "__AUTH_CONST") != 0 &&
                strcmp(seg->segname, "__AUTH") != 0) {
                p += lc->cmdsize;
                continue;
            }
            uintptr_t start = (uintptr_t)(seg->vmaddr + slide);
            uintptr_t end = start + seg->vmsize;
            if (start && end > start) {
                uint64_t *q = (uint64_t *)start;
                size_t cnt = (size_t)(end - start) / 8;
                for (size_t k = 0; k < cnt; k++) {
                    for (int s = 0; gSyms[s].name; s++) {
                        if (gSyms[s].real && (void *)q[k] == gSyms[s].real && !gSyms[s].slot) {
                            gSyms[s].slot = (uintptr_t *)&q[k];
                        }
                    }
                }
            }
        }
        p += lc->cmdsize;
    }
}

static void resolveAndFindSlots(void) {
    void *h = dlopen("/System/Library/Frameworks/StoreKit.framework/StoreKit",
                     RTLD_LAZY | RTLD_NOLOAD);
    for (int i = 0; gSyms[i].name; i++) {
        void *p = h ? dlsym(h, gSyms[i].name) : NULL;
        if (!p) p = dlsym(RTLD_DEFAULT, gSyms[i].name);
        gSyms[i].real = p;
    }

    uint32_t imgCount = _dyld_image_count();
    for (uint32_t i = 0; i < imgCount; i++) {
        const char *nm = _dyld_get_image_name(i);
        if (!nm || !strstr(nm, "Gamma.app/Gamma")) continue;
        const struct mach_header_64 *hdr =
            (const struct mach_header_64 *)_dyld_get_image_header(i);
        if (!hdr || hdr->magic != MH_MAGIC_64) continue;
        findSlotsInImage(hdr, _dyld_get_image_vmaddr_slide(i));
    }

    L(@"=== slots found ===");
    for (int i = 0; gSyms[i].name; i++) {
        L(@"  %-22s real=%p slot=%p", gSyms[i].label, gSyms[i].real, (void *)gSyms[i].slot);
    }
}

#pragma mark - 替换 GOT 槽

static BOOL replaceSlot(uintptr_t *slot, void *replacement, void **origOut) {
    if (!slot || !replacement) return NO;
    if (origOut) *origOut = (void *)*slot;

    uintptr_t page = (uintptr_t)slot & ~(uintptr_t)0xFFF;
    if (mprotect((void *)page, 0x4000, PROT_READ | PROT_WRITE) != 0) {
        L(@"mprotect(%p) failed: %s", (void *)page, strerror(errno));
        return NO;
    }
    *slot = (uintptr_t)replacement;
    __builtin___clear_cache((char *)slot, (char *)slot + 8);
    return YES;
}

#pragma mark - 入口

__attribute__((constructor))
static void GammaUnlockInit(void) {
    @autoreleasepool {
        gLog = [NSMutableString new];
        gLogQ = dispatch_queue_create("gammaunlock.log", DISPATCH_QUEUE_SERIAL);

        L(@"v8 loading pid=%d", getpid());
        seedDefaults();

        // 等 Gamma 自己的 dylib 加载完
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2ull * NSEC_PER_SEC),
                       dispatch_get_main_queue(), ^{
            @autoreleasepool {
                @try {
                    resolveAndFindSlots();
                } @catch (NSException *e) {
                    L(@"resolve exception: %@", e.reason);
                }
                flushLog();
                L(@"ready");
                flushLog();
            }
        });
    }
}
