// src/bridge.m — TOTK Direct Touch (nn::hid touchscreen HLE)
//
// Provides a real implementation of nn::hid::GetTouchScreenState<N> /
// GetTouchScreenStates<N> by rebinding the game's imported symbols at load,
// and feeds them from a transparent UIKit overlay.
//
// Toggle at runtime: three-finger double-tap, or Settings.app -> TOTK.
//
// Build:
//   xcrun -sdk iphoneos clang -target arm64-apple-ios15.0 -dynamiclib \
//     -isysroot $(xcrun --sdk iphoneos --show-sdk-path) \
//     -framework Foundation -framework UIKit -fobjc-arc -O2 \
//     -install_name @executable_path/Frameworks/libTotkTouch.dylib \
//     src/bridge.m -o out/libTotkTouch.dylib

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <os/lock.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <mach-o/nlist.h>
#import <string.h>
#import <stdio.h>

#ifndef INDIRECT_SYMBOL_ABS
#define INDIRECT_SYMBOL_ABS 0x40000000u
#endif

#define TNK_W 1280
#define TNK_H 720
#define TNK_MAX 16

// ---------------------------------------------------------------
// nn::hid types
// ---------------------------------------------------------------

typedef struct __attribute__((packed)) {
    int64_t delta;
    int32_t attributes;      // 1=down 2=move 3=up
    int32_t reserved0;
    int32_t x;               // 0..1279
    int32_t y;               // 0..719
    int32_t diameter_x;
    int32_t diameter_y;
    int32_t rotation_angle;
    int32_t reserved1;
} TnkTouch;

typedef struct __attribute__((packed)) {
    int64_t sampling_number;
    int32_t count;
    int32_t reserved;
    TnkTouch touches[16];
} TnkTouchState16;

typedef struct __attribute__((packed)) {
    int64_t sampling_number;
    int32_t count;
    int32_t reserved;
    TnkTouch touches[1];
} TnkTouchState1;

// ---------------------------------------------------------------
// Shared state
// ---------------------------------------------------------------

static TnkTouch        g_touch[TNK_MAX];
static int32_t         g_touchCount = 0;
static int64_t         g_sample = 0;
static os_unfair_lock  g_lock = OS_UNFAIR_LOCK_INIT;
static BOOL            g_enabled = YES;
static int             g_reboundState = 0;   // console diagnostics
static int             g_reboundStates = 0;

static void tnk_log(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"[TotkTouch] %@", s);
    @try {
        static NSString *path = nil;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
            if (docs) path = [docs stringByAppendingPathComponent:@"totk_touch.log"];
        });
        if (!path) return;
        FILE *f = fopen(path.UTF8String, "a");
        if (f) { fprintf(f, "%s\n", s.UTF8String); fclose(f); }
    } @catch (NSException *e) { }
}

// ---------------------------------------------------------------
// HLE: GetTouchScreenState<N>(TouchScreenState<N> *)
//      GetTouchScreenStates<N>(TouchScreenState<N> *, int) -> int
// ---------------------------------------------------------------

#define TNK_DEFINE_HLE(N)                                                        \
static void tnk_state_##N(void *out) {                                           \
    if (!out) return;                                                            \
    TnkTouch *dst = (TnkTouch *)((char *)out + 16);                              \
    size_t cap = (N);                                                            \
    int n;                                                                       \
    os_unfair_lock_lock(&g_lock);                                                \
    *(int64_t *)out = g_sample;                                                  \
    *(int32_t *)((char *)out + 8) = 0;                                           \
    n = (g_touchCount < (int)cap) ? g_touchCount : (int)cap;                     \
    if (n > 0) memcpy(dst, g_touch, (size_t)n * sizeof(TnkTouch));               \
    os_unfair_lock_unlock(&g_lock);                                              \
    *(int32_t *)((char *)out + 8) = n;                                           \
}                                                                                \
static int tnk_states_##N(void *out, int count) {                                \
    if (!out || count <= 0) return 0;                                            \
    tnk_state_##N(out);                                                          \
    return 1;                                                                    \
}

TNK_DEFINE_HLE(1)  TNK_DEFINE_HLE(2)  TNK_DEFINE_HLE(3)  TNK_DEFINE_HLE(4)
TNK_DEFINE_HLE(5)  TNK_DEFINE_HLE(6)  TNK_DEFINE_HLE(7)  TNK_DEFINE_HLE(8)
TNK_DEFINE_HLE(9)  TNK_DEFINE_HLE(10) TNK_DEFINE_HLE(11) TNK_DEFINE_HLE(12)
TNK_DEFINE_HLE(13) TNK_DEFINE_HLE(14) TNK_DEFINE_HLE(15) TNK_DEFINE_HLE(16)

// ---------------------------------------------------------------
// Minimal fishhook
// ---------------------------------------------------------------

typedef struct { const char *name; void *repl; void **orig; int *hit; } TnkRebind;

static void tnk_rebind(TnkRebind *rb, size_t nrb) {
    for (uint32_t img = 0; img < _dyld_image_count(); img++) {
        const struct mach_header_64 *hdr =
            (const struct mach_header_64 *)_dyld_get_image_header(img);
        if (!hdr || hdr->magic != MH_MAGIC_64) continue;
        if (hdr->filetype != MH_EXECUTE) continue;

        /* --- locate LC_SYMTAB and LC_DYSYMTAB --- */
        uint32_t symoff = 0, nsyms = 0, stroff = 0, strsize = 0;
        uint32_t indirectoff = 0, nindirect = 0;
        BOOL haveDysym = NO;

        struct load_command *lc = (struct load_command *)(hdr + 1);
        for (uint32_t i = 0; i < hdr->ncmds; i++) {
            if (lc->cmd == LC_SYMTAB) {
                struct symtab_command *st = (struct symtab_command *)lc;
                symoff = st->symoff; nsyms = st->nsyms;
                stroff = st->stroff; strsize = st->strsize;
            } else if (lc->cmd == LC_DYSYMTAB) {
                struct dysymtab_command *dy = (struct dysymtab_command *)lc;
                indirectoff = dy->indirectsymoff;
                nindirect   = dy->nindirectsyms;
                haveDysym   = YES;
            }
            lc = (struct load_command *)((char *)lc + lc->cmdsize);
        }
        if (!nsyms || !stroff || !haveDysym || !nindirect) continue;

        const struct nlist_64 *syms = (const struct nlist_64 *)((const char *)hdr + symoff);
        const char *strs = (const char *)hdr + stroff;
        const uint32_t *indirectBase = (const uint32_t *)((const char *)hdr + indirectoff);

        lc = (struct load_command *)(hdr + 1);
        for (uint32_t i = 0; i < hdr->ncmds; i++) {
            if (lc->cmd != LC_SEGMENT_64) {
                lc = (struct load_command *)((char *)lc + lc->cmdsize);
                continue;
            }
            struct segment_command_64 *seg = (struct segment_command_64 *)lc;
            struct section_64 *secs = (struct section_64 *)(seg + 1);
            for (uint32_t s = 0; s < seg->nsects; s++) {
                uint32_t type = secs[s].flags & SECTION_TYPE;
                BOOL isPtr = (type == S_LAZY_SYMBOL_POINTERS) ||
                             (type == S_NON_LAZY_SYMBOL_POINTERS) ||
                             (type == S_THREAD_LOCAL_VARIABLE_POINTERS);
                if (!isPtr) continue;
                if (secs[s].size == 0) continue;

                void **slots = (void **)((char *)hdr + secs[s].offset);
                uint32_t nslots = (uint32_t)(secs[s].size / sizeof(void *));
                uint32_t base   = secs[s].reserved1;

                for (uint32_t e = 0; e < nslots; e++) {
                    uint32_t ii = base + e;
                    if (ii >= nindirect) continue;              /* bounds */
                    uint32_t idx = indirectBase[ii];
                    if (idx == INDIRECT_SYMBOL_ABS || idx == INDIRECT_SYMBOL_LOCAL) continue;
                    if ((idx & (INDIRECT_SYMBOL_ABS | INDIRECT_SYMBOL_LOCAL)) != 0) continue;
                    if (idx >= nsyms) continue;                 /* bounds */

                    uint32_t strx = syms[idx].n_un.n_strx;
                    if (strx == 0 || strx >= strsize) continue;  /* bounds */
                    const char *nm = strs + strx;

                    for (size_t r = 0; r < nrb; r++) {
                        if (strncmp(nm, rb[r].name, strsize - strx) != 0) continue;
                        if (rb[r].orig && !*rb[r].orig) *rb[r].orig = slots[e];
                        slots[e] = rb[r].repl;
                        if (rb[r].hit) (*rb[r].hit)++;
                        break;
                    }
                }
            }
            lc = (struct load_command *)((char *)lc + lc->cmdsize);
        }
        break; /* only the main executable */
    }
}

// ---------------------------------------------------------------
// Overlay
// ---------------------------------------------------------------

@class TnkGestureTrap;

@interface TnkOverlay : UIView
@end

static CGFloat g_scale = 1.0, g_offX = 0, g_offY = 0;

@implementation TnkOverlay

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = UIColor.clearColor;
        self.multipleTouchEnabled = YES;
        self.opaque = NO;
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat sw = self.bounds.size.width / (CGFloat)TNK_W;
    CGFloat sh = self.bounds.size.height / (CGFloat)TNK_H;
    g_scale = fmin(sw, sh);
    if (g_scale <= 0) g_scale = 1;
    g_offX = (self.bounds.size.width - (CGFloat)TNK_W * g_scale) * 0.5;
    g_offY = (self.bounds.size.height - (CGFloat)TNK_H * g_scale) * 0.5;
}

- (CGPoint)gamePoint:(UITouch *)t {
    CGPoint p = [t locationInView:self];
    CGFloat x = (p.x - g_offX) / g_scale;
    CGFloat y = (p.y - g_offY) / g_scale;
    if (x < 0) x = 0; if (x > TNK_W - 1) x = TNK_W - 1;
    if (y < 0) y = 0; if (y > TNK_H - 1) y = TNK_H - 1;
    return CGPointMake(x, y);
}

- (void)push:(NSSet<UITouch *> *)touches attr:(int32_t)attr {
    os_unfair_lock_lock(&g_lock);
    g_sample++;
    int n = 0;
    for (UITouch *t in touches) {
        if (n >= TNK_MAX) break;
        CGPoint p = [self gamePoint:t];
        g_touch[n].delta = 0;
        g_touch[n].attributes = attr;
        g_touch[n].x = (int32_t)p.x;
        g_touch[n].y = (int32_t)p.y;
        g_touch[n].diameter_x = 30;
        g_touch[n].diameter_y = 30;
        g_touch[n].rotation_angle = 0;
        n++;
    }
    g_touchCount = n;
    os_unfair_lock_unlock(&g_lock);
}

- (void)touchesBegan:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e { if (g_enabled) [self push:t attr:1]; else [super touchesBegan:t withEvent:e]; }
- (void)touchesMoved:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e { if (g_enabled) [self push:t attr:2]; else [super touchesMoved:t withEvent:e]; }
- (void)touchesEnded:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e {
    if (!g_enabled) { [super touchesEnded:t withEvent:e]; return; }
    os_unfair_lock_lock(&g_lock); g_touchCount = 0; os_unfair_lock_unlock(&g_lock);
}
- (void)touchesCancelled:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e {
    if (!g_enabled) { [super touchesCancelled:t withEvent:e]; return; }
    os_unfair_lock_lock(&g_lock); g_touchCount = 0; os_unfair_lock_unlock(&g_lock);
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (!g_enabled) return nil;              // pass through to the gamepad below
    return [super hitTest:point withEvent:event];
}
@end

// ---------------------------------------------------------------
// Toggle
// ---------------------------------------------------------------

static TnkOverlay *g_overlay = nil;

static void tnk_apply_state(BOOL announce) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    if ([d objectForKey:@"TOTK_DIRECT_TOUCH"]) g_enabled = [d boolForKey:@"TOTK_DIRECT_TOUCH"];

    dispatch_async(dispatch_get_main_queue(), ^{
        g_overlay.userInteractionEnabled = g_enabled;
        g_overlay.hidden = NO;              // keep alive so the toggle gesture still works
        g_overlay.alpha = 1.0;              // clear background, so it is invisible anyway
        if (!announce) return;

        UIViewController *vc = UIApplication.sharedApplication.keyWindow.rootViewController;
        while (vc.presentedViewController) vc = vc.presentedViewController;
        UIAlertController *a = [UIAlertController
            alertControllerWithTitle:(g_enabled ? @"直接触屏：开" : @"直接触屏：关")
                             message:(g_enabled ? @"点击游戏界面可直接交互（菜单 / 地图 / 背包）。三指双击切换。"
                                                : @"已恢复虚拟按键模式。三指双击切换。")
                      preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [vc presentViewController:a animated:YES completion:nil];
    });
}

static void tnk_toggle(void) {
    g_enabled = !g_enabled;
    [NSUserDefaults.standardUserDefaults setBool:g_enabled forKey:@"TOTK_DIRECT_TOUCH"];
    [NSUserDefaults.standardUserDefaults synchronize];
    tnk_log(@"toggled -> %@", g_enabled ? @"ON" : @"OFF");
    tnk_apply_state(YES);
}

@interface TnkGestureTrap : NSObject
+ (instancetype)shared;
- (void)fire:(UITapGestureRecognizer *)g;
@end

@implementation TnkGestureTrap
+ (instancetype)shared {
    static TnkGestureTrap *i; static dispatch_once_t t;
    dispatch_once(&t, ^{ i = [self new]; });
    return i;
}
- (void)fire:(UITapGestureRecognizer *)g {
    if (g.state == UIGestureRecognizerStateRecognized) tnk_toggle();
}
@end

// ---------------------------------------------------------------
// Boot
// ---------------------------------------------------------------

static void tnk_install_overlay(void) {
    @try {
        UIWindow *w = nil;
        for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
            if (![s isKindOfClass:UIWindowScene.class]) continue;
            UIWindowScene *ws = (UIWindowScene *)s;
            for (UIWindow *cw in ws.windows) { if (cw.isKeyWindow) { w = cw; break; } }
            if (!w) w = ws.windows.firstObject;
            if (w) break;
        }
        if (!w) w = UIApplication.sharedApplication.keyWindow;
        if (!w) { tnk_log(@"no window yet"); return; }

        if (g_overlay && g_overlay.superview) { [g_overlay.superview bringSubviewToFront:g_overlay]; return; }
        if (!w.rootViewController) { tnk_log(@"no rootViewController yet"); return; }

        g_overlay = [[TnkOverlay alloc] initWithFrame:w.bounds];
        g_overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [w addSubview:g_overlay];
        [w bringSubviewToFront:g_overlay];
        g_overlay.userInteractionEnabled = g_enabled;

        UIView *root = w.rootViewController.view;
        if (root) {
            UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
                initWithTarget:TnkGestureTrap.shared action:@selector(fire:)];
            tap.numberOfTouchesRequired = 3;
            tap.numberOfTapsRequired = 2;
            tap.cancelsTouchesInView = NO;
            tap.delaysTouchesBegan = NO;
            tap.delaysTouchesEnded = NO;
            [root addGestureRecognizer:tap];
        } else {
            tnk_log(@"root view nil, gesture not installed");
        }

        tnk_log(@"overlay installed, window=%@ enabled=%@", NSStringFromClass(w.class), g_enabled ? @"YES" : @"NO");
    } @catch (NSException *e) {
        tnk_log(@"install_overlay exception: %@", e.reason);
    }
}

__attribute__((constructor))
static void tnk_boot(void) {
    tnk_log(@"=== TotkTouch dylib loaded ===");
    @try {
        NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
        if ([d objectForKey:@"TOTK_DIRECT_TOUCH"]) g_enabled = [d boolForKey:@"TOTK_DIRECT_TOUCH"];
    } @catch (NSException *e) { }

    TnkRebind rb[] = {
        {"__ZN2nn3hid19GetTouchScreenStateILm1EEEvPNS0_16TouchScreenStateIXT_EEE",  (void *)tnk_state_1,  NULL, &g_reboundState},
        {"__ZN2nn3hid19GetTouchScreenStateILm2EEEvPNS0_16TouchScreenStateIXT_EEE",  (void *)tnk_state_2,  NULL, &g_reboundState},
        {"__ZN2nn3hid19GetTouchScreenStateILm3EEEvPNS0_16TouchScreenStateIXT_EEE",  (void *)tnk_state_3,  NULL, &g_reboundState},
        {"__ZN2nn3hid19GetTouchScreenStateILm4EEEvPNS0_16TouchScreenStateIXT_EEE",  (void *)tnk_state_4,  NULL, &g_reboundState},
        {"__ZN2nn3hid19GetTouchScreenStateILm5EEEvPNS0_16TouchScreenStateIXT_EEE",  (void *)tnk_state_5,  NULL, &g_reboundState},
        {"__ZN2nn3hid19GetTouchScreenStateILm6EEEvPNS0_16TouchScreenStateIXT_EEE",  (void *)tnk_state_6,  NULL, &g_reboundState},
        {"__ZN2nn3hid19GetTouchScreenStateILm7EEEvPNS0_16TouchScreenStateIXT_EEE",  (void *)tnk_state_7,  NULL, &g_reboundState},
        {"__ZN2nn3hid19GetTouchScreenStateILm8EEEvPNS0_16TouchScreenStateIXT_EEE",  (void *)tnk_state_8,  NULL, &g_reboundState},
        {"__ZN2nn3hid19GetTouchScreenStateILm9EEEvPNS0_16TouchScreenStateIXT_EEE",  (void *)tnk_state_9,  NULL, &g_reboundState},
        {"__ZN2nn3hid19GetTouchScreenStateILm10EEEvPNS0_16TouchScreenStateIXT_EEE", (void *)tnk_state_10, NULL, &g_reboundState},
        {"__ZN2nn3hid19GetTouchScreenStateILm11EEEvPNS0_16TouchScreenStateIXT_EEE", (void *)tnk_state_11, NULL, &g_reboundState},
        {"__ZN2nn3hid19GetTouchScreenStateILm12EEEvPNS0_16TouchScreenStateIXT_EEE", (void *)tnk_state_12, NULL, &g_reboundState},
        {"__ZN2nn3hid19GetTouchScreenStateILm13EEEvPNS0_16TouchScreenStateIXT_EEE", (void *)tnk_state_13, NULL, &g_reboundState},
        {"__ZN2nn3hid19GetTouchScreenStateILm14EEEvPNS0_16TouchScreenStateIXT_EEE", (void *)tnk_state_14, NULL, &g_reboundState},
        {"__ZN2nn3hid19GetTouchScreenStateILm15EEEvPNS0_16TouchScreenStateIXT_EEE", (void *)tnk_state_15, NULL, &g_reboundState},
        {"__ZN2nn3hid19GetTouchScreenStateILm16EEEvPNS0_16TouchScreenStateIXT_EEE", (void *)tnk_state_16, NULL, &g_reboundState},

        {"__ZN2nn3hid20GetTouchScreenStatesILm1EEEiPNS0_16TouchScreenStateIXT_EEEi",  (void *)tnk_states_1,  NULL, &g_reboundStates},
        {"__ZN2nn3hid20GetTouchScreenStatesILm2EEEiPNS0_16TouchScreenStateIXT_EEEi",  (void *)tnk_states_2,  NULL, &g_reboundStates},
        {"__ZN2nn3hid20GetTouchScreenStatesILm3EEEiPNS0_16TouchScreenStateIXT_EEEi",  (void *)tnk_states_3,  NULL, &g_reboundStates},
        {"__ZN2nn3hid20GetTouchScreenStatesILm4EEEiPNS0_16TouchScreenStateIXT_EEEi",  (void *)tnk_states_4,  NULL, &g_reboundStates},
        {"__ZN2nn3hid20GetTouchScreenStatesILm5EEEiPNS0_16TouchScreenStateIXT_EEEi",  (void *)tnk_states_5,  NULL, &g_reboundStates},
        {"__ZN2nn3hid20GetTouchScreenStatesILm6EEEiPNS0_16TouchScreenStateIXT_EEEi",  (void *)tnk_states_6,  NULL, &g_reboundStates},
        {"__ZN2nn3hid20GetTouchScreenStatesILm7EEEiPNS0_16TouchScreenStateIXT_EEEi",  (void *)tnk_states_7,  NULL, &g_reboundStates},
        {"__ZN2nn3hid20GetTouchScreenStatesILm8EEEiPNS0_16TouchScreenStateIXT_EEEi",  (void *)tnk_states_8,  NULL, &g_reboundStates},
        {"__ZN2nn3hid20GetTouchScreenStatesILm9EEEiPNS0_16TouchScreenStateIXT_EEEi",  (void *)tnk_states_9,  NULL, &g_reboundStates},
        {"__ZN2nn3hid20GetTouchScreenStatesILm10EEEiPNS0_16TouchScreenStateIXT_EEEi", (void *)tnk_states_10, NULL, &g_reboundStates},
        {"__ZN2nn3hid20GetTouchScreenStatesILm11EEEiPNS0_16TouchScreenStateIXT_EEEi", (void *)tnk_states_11, NULL, &g_reboundStates},
        {"__ZN2nn3hid20GetTouchScreenStatesILm12EEEiPNS0_16TouchScreenStateIXT_EEEi", (void *)tnk_states_12, NULL, &g_reboundStates},
        {"__ZN2nn3hid20GetTouchScreenStatesILm13EEEiPNS0_16TouchScreenStateIXT_EEEi", (void *)tnk_states_13, NULL, &g_reboundStates},
        {"__ZN2nn3hid20GetTouchScreenStatesILm14EEEiPNS0_16TouchScreenStateIXT_EEEi", (void *)tnk_states_14, NULL, &g_reboundStates},
        {"__ZN2nn3hid20GetTouchScreenStatesILm15EEEiPNS0_16TouchScreenStateIXT_EEEi", (void *)tnk_states_15, NULL, &g_reboundStates},
        {"__ZN2nn3hid20GetTouchScreenStatesILm16EEEiPNS0_16TouchScreenStateIXT_EEEi", (void *)tnk_states_16, NULL, &g_reboundStates},
    };
    tnk_rebind(rb, sizeof(rb) / sizeof(rb[0]));
    tnk_log(@"rebind done: state=%d states=%d", g_reboundState, g_reboundStates);

    if (g_reboundState + g_reboundStates == 0) {
        /* This port has no dynamically-bound nn::hid touchscreen symbols.
           Do nothing at all so the game behaves exactly as before. */
        g_enabled = NO;
        tnk_log(@"no touchscreen symbols in this build -> direct touch unavailable, staying idle");
        return;
    }

    for (int i = 0; i < 20; i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((0.5 + i * 0.5) * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            tnk_install_overlay();
        });
    }

    @try {
        [NSNotificationCenter.defaultCenter addObserverForName:NSUserDefaultsDidChangeNotification
                                                        object:nil
                                                         queue:NSOperationQueue.mainQueue
                                                    usingBlock:^(NSNotification *n) {
            BOOL v = g_enabled;
            NSUserDefaults *d2 = NSUserDefaults.standardUserDefaults;
            if ([d2 objectForKey:@"TOTK_DIRECT_TOUCH"]) v = [d2 boolForKey:@"TOTK_DIRECT_TOUCH"];
            if (v != g_enabled) { g_enabled = v; tnk_apply_state(NO); }
        }];
    } @catch (NSException *e) { }
}