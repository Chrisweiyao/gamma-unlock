// Gamma (com.Spookysoft.gamma) 内购解锁 v7 —— 定位 GOT 槽
//
// 编译: clang -target arm64-apple-ios15.0 -isysroot $SDKROOT -dynamiclib -O2 \
//         -fobjc-arc -fuse-ld=lld -framework Foundation -framework StoreKit \
//         -framework UIKit -o GammaUnlock.dylib GammaUnlock.m
//
// ---------------------------------------------------------------------------
// v6 探测结论（gamma-debug 3.txt）：
//   currentEntitlements -> 0x1ae5d5158
//   updates             -> 0x1ae5d5664
//   productID           -> 0x1ae5d1138
//   all                 -> 0x1ae5ce8b8
//   Transactions.Ma     -> 0x1ae5da648
//   Transaction.Ma      -> 0x1ae5d11f8
//   Gamma 里只有 4 个 Pro 相关 Swift 类，且都是广告 SDK
//   → PurchaseOperations 是 struct，Pro 判定在 struct/全局函数里
//
// v7 目标：在运行时扫描 Gamma 的 __DATA_CONST / __AUTH_CONST 段，
//          找出哪个 GOT 槽的值等于上面这些真实地址。
//          拿到槽地址后，就能反推文件偏移，再静态定位引用它的函数。
//
// 本版【只探测不修改】，安全。
// ---------------------------------------------------------------------------

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <StoreKit/StoreKit.h>
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <mach-o/nlist.h>
#import <stdlib.h>
#import <unistd.h>
#import <stdarg.h>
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

#pragma mark - Pro key（保留兜底）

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
    void *addr;
    const char *label;
} SymEntry;

static SymEntry gSyms[] = {
    {"$s8StoreKit11TransactionV19currentEntitlementsAC12TransactionsVvgZ", NULL, "currentEntitlements"},
    {"$s8StoreKit11TransactionV7updatesAC12TransactionsVvgZ",             NULL, "updates"},
    {"$s8StoreKit11TransactionV9productIDSSvg",                           NULL, "productID"},
    {"$s8StoreKit11TransactionV3allAC12TransactionsVvgZ",                 NULL, "all"},
    {"$s8StoreKit11TransactionV12TransactionsVMa",                        NULL, "Transactions.Ma"},
    {"$s8StoreKit11TransactionVMa",                                       NULL, "Transaction.Ma"},
    {NULL, NULL, NULL}
};

#pragma mark - 扫描 Gamma 的 GOT

static void scanImageForPointer(const struct mach_header_64 *hdr,
                                intptr_t slide,
                                const char *imgName,
                                void *target,
                                const char *label)
{
    const uint8_t *p = (const uint8_t *)(hdr + 1);
    for (uint32_t c = 0; c < hdr->ncmds; c++) {
        const struct load_command *lc = (const struct load_command *)p;

        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;

            // 只看可能存放 GOT 的段
            if (strcmp(seg->segname, "__DATA_CONST") != 0 &&
                strcmp(seg->segname, "__DATA") != 0 &&
                strcmp(seg->segname, "__AUTH_CONST") != 0 &&
                strcmp(seg->segname, "__AUTH") != 0) {
                p += lc->cmdsize;
                continue;
            }

            uintptr_t start = (uintptr_t)(seg->vmaddr + slide);
            uintptr_t end = start + seg->vmsize;
            if (start == 0 || end <= start) { p += lc->cmdsize; continue; }

            uint64_t *q = (uint64_t *)start;
            size_t n = (size_t)(end - start) / 8;
            for (size_t k = 0; k < n; k++) {
                if ((void *)q[k] == target) {
                    uintptr_t slotAddr = (uintptr_t)&q[k];
                    L(@"  HIT %-22s slot=%p  seg=%s  img=%s",
                      label, (void *)slotAddr, seg->segname, imgName);
                }
            }
        }
        p += lc->cmdsize;
    }
}

static void findGotSlots(void) {
    L(@"");
    L(@"=== scanning for GOT slots ===");

    uint32_t imgCount = _dyld_image_count();
    for (uint32_t i = 0; i < imgCount; i++) {
        const char *imgName = _dyld_get_image_name(i);
        if (!imgName) continue;
        // 只看 Gamma 主程序
        if (!strstr(imgName, "Gamma.app")) continue;

        const struct mach_header_64 *hdr =
            (const struct mach_header_64 *)_dyld_get_image_header(i);
        if (!hdr || hdr->magic != MH_MAGIC_64) continue;

        intptr_t slide = _dyld_get_image_vmaddr_slide(i);
        L(@"image[%u] %s", i, imgName);
        L(@"  header=%p slide=%#lx", hdr, (long)slide);

        for (int s = 0; gSyms[s].name; s++) {
            if (!gSyms[s].addr) continue;
            scanImageForPointer(hdr, slide, imgName, gSyms[s].addr, gSyms[s].label);
        }
    }
    L(@"=== scan done ===");
}

#pragma mark - 入口

__attribute__((constructor))
static void GammaUnlockInit(void) {
    @autoreleasepool {
        gLog = [NSMutableString new];
        gLogQ = dispatch_queue_create("gammaunlock.log", DISPATCH_QUEUE_SERIAL);

        L(@"v7 loading pid=%d", getpid());
        seedDefaults();

        // 解析符号（此时 dylib 已加载完毕）
        void *h = dlopen("/System/Library/Frameworks/StoreKit.framework/StoreKit",
                         RTLD_LAZY | RTLD_NOLOAD);
        for (int i = 0; gSyms[i].name; i++) {
            void *p = h ? dlsym(h, gSyms[i].name) : NULL;
            if (!p) p = dlsym(RTLD_DEFAULT, gSyms[i].name);
            gSyms[i].addr = p;
        }

        L(@"symbols resolved");

        // 延迟一点，等 Gamma 自己的 dylib 都加载完
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2ull * NSEC_PER_SEC),
                       dispatch_get_main_queue(), ^{
            @autoreleasepool {
                @try { findGotSlots(); } @catch (NSException *e) {
                    L(@"scan exception: %@", e.reason);
                }
                flushLog();
                L(@"ready");
                flushLog();
            }
        });
    }
}
