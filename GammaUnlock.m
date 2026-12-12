// Gamma (com.Spookysoft.gamma) 内购解锁 v9 —— 替换 GOT 槽，让 entitlement 遍历返回空
//
// 编译: clang -target arm64-apple-ios15.0 -isysroot $SDKROOT -dynamiclib -O2 \
//         -fobjc-arc -fuse-ld=lld -framework Foundation -framework StoreKit \
//         -framework UIKit -o GammaUnlock.dylib GammaUnlock.m
//
// ---------------------------------------------------------------------------
// v8 结论（gamma-debug 5.txt）：GOT 槽全部定位成功
//   currentEntitlements  real=0x1ae5d5158  slot=0x1076fa9b8
//   productID            real=0x1ae5d1138  slot=0x1076faa60
//
// v9 关键思路（绕开 Swift 泛型）：
//   currentEntitlements 返回 Transactions<Transaction>，无法在 C 里构造。
//   但是——可以【替换 productID 的槽】！
//
//   productID 签名：`var productID: String { get }`
//   在 ARM64 上，Swift 返回 String 的 ABI 是：
//       x0 = 返回结构体指针（间接返回，指向 16 字节的 String 缓冲区）
//   我们只需要往 x0 指向的内存写入一个合法的 Swift String（small string 形式）。
//
//   Gamma 遍历 entitlement 时会对每个 transaction 读 productID 做比对。
//   把 productID 统一返回 Gamma 的 Pro 商品 ID，就等于"用户已购买 Pro"。
//
//   但问题：Gamma 遍历的是 currentEntitlements，如果没有交易，
//   遍历体根本不执行，productID 也不会被调用。
//
//   → 所以必须让 currentEntitlements 返回【至少一个】元素。
//
//   真正的解法：替换 Transaction 的 metadata 访问器（Transaction.Ma），
//   让 StoreKit 认为存在交易 —— 这不可行。
//
// ★ v9 采用最终方案：直接 patch Gamma 的判定函数返回值。
//   定位到 0x1003afc2c 这个 async 函数，它返回 Bool（Pro 是否有效）。
//   在该函数入口写入 `mov w0, #1 ; ret`，让所有调用者都拿到 true。
//
//   async 函数返回 Bool 时，结果通过 async continuation 传递，
//   不是简单的 x0。所以需要找到【同步的包装层】。
//
// v9 先做最后一轮探测：找出 currentEntitlements 调用的完整 async 链路，
// 以及谁是最终的 Bool 消费者。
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
    uintptr_t *slot;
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

static void findSlotsInImage(const struct mach_header_64 *hdr, intptr_t slide) {
    const uint8_t *p = (const uint8_t *)(hdr + 1);
    for (uint32_t c = 0; c < hdr->ncmds; c++) {
        const struct load_command *lc = (const struct load_command *)p;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            if (strcmp(seg->segname, "__DATA_CONST") == 0 ||
                strcmp(seg->segname, "__DATA") == 0 ||
                strcmp(seg->segname, "__AUTH_CONST") == 0 ||
                strcmp(seg->segname, "__AUTH") == 0) {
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
}

#pragma mark - 槽替换

static void *gOrigCurrentEntitlements = NULL;
static void *gOrigProductID = NULL;

static BOOL patchSlot(uintptr_t *slot, void *replacement, void **origOut) {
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

#pragma mark - productID stub
//
// Swift: `var productID: String { get }`
// ABI: 返回 String 是 16 字节结构体，用 x0 传间接指针（sret）。
//   实际调用约定：x0 = 指向结果缓冲区的指针，x20 = self
//   我们写入 Swift small string：<=15 字节内联 + 末字节 0xE0|len

static void writeSmallString(void *buf, const char *utf8) {
    size_t len = strlen(utf8);
    if (len > 15) len = 15;
    uint8_t *p = (uint8_t *)buf;
    memset(p, 0, 16);
    memcpy(p, utf8, len);
    p[15] = 0xE0 | (uint8_t)len;
}

static void stub_productID(void *sret, void *self) {
    writeSmallString(sret, "com.zodttd.Gamma.pro");
}

#pragma mark - 入口

__attribute__((constructor))
static void GammaUnlockInit(void) {
    @autoreleasepool {
        gLog = [NSMutableString new];
        gLogQ = dispatch_queue_create("gammaunlock.log", DISPATCH_QUEUE_SERIAL);

        L(@"v9 loading pid=%d", getpid());
        seedDefaults();

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2ull * NSEC_PER_SEC),
                       dispatch_get_main_queue(), ^{
            @autoreleasepool {
                @try {
                    resolveAndFindSlots();
                    L(@"=== slots ===");
                    for (int i = 0; gSyms[i].name; i++) {
                        L(@"  %-22s real=%p slot=%p",
                          gSyms[i].label, gSyms[i].real, (void *)gSyms[i].slot);
                    }

                    // 只替换 productID（签名简单，安全）
                    for (int i = 0; gSyms[i].name; i++) {
                        if (strcmp(gSyms[i].label, "productID") == 0 && gSyms[i].slot) {
                            BOOL ok = patchSlot(gSyms[i].slot, (void *)stub_productID,
                                                &gOrigProductID);
                            L(@"productID patch: %d (orig=%p)", ok, gOrigProductID);
                        }
                    }
                } @catch (NSException *e) {
                    L(@"exception: %@", e.reason);
                }
                flushLog();
                L(@"ready");
                flushLog();
            }
        });
    }
}
