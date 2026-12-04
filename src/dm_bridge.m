// src/dm_bridge.m — DmIOS (com.kyns.native.totk) direct-touch bridge
//
// How it works:
//   The DmIOS port ships a complete Switch touchscreen HLE:
//     game code → h_hid_Touch* stubs (32 call sites, handheld mode) →
//     touch_fill_n (×1280×720, 40-byte TouchState) → nn::hid::TouchScreenState.
//   The host-side writer `touch_apply(entries, count)` (12-byte entries
//   {int32 slot; float x; float y;}, normalized 0..1) already exists and is
//   used by the input replay engine — it just has no live UIKit feed.
//   This dylib resolves `_touch_apply` from the main executable's symbol
//   table (local symbol, not dlsym-able) and feeds it from a transparent
//   overlay, re-pushing every frame so external clears cannot starve it.
//
// Toggle: three-finger double-tap anywhere, or Settings → DmIOS → Direct touch.
// Log: Documents/dm_touch.log
//
// Build: see .github/workflows/build.yml

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <mach-o/nlist.h>
#import <string.h>

typedef struct { int32_t id; float x; float y; } DmEntry;   // 12 bytes

static void (*g_apply)(const DmEntry *, int) = NULL;
static BOOL g_on = YES;
static UIView *g_overlay = nil;
static CADisplayLink *g_link = nil;
static NSMutableDictionary<UITouch *, NSNumber *> *g_map = nil;
static BOOL g_busy[16];
static long g_pushes = 0;

static void dm_log(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"[DmTouch] %@", s);
    @try {
        static NSString *path = nil;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
            if (docs) path = [docs stringByAppendingPathComponent:@"dm_touch.log"];
        });
        if (!path) return;
        FILE *f = fopen(path.UTF8String, "a");
        if (f) { fprintf(f, "%s\n", s.UTF8String); fclose(f); }
    } @catch (NSException *e) {}
}

// ---------------- symbol resolution (main executable, local symbols) ----------------

typedef struct { uint64_t vm, fo, fs; } DmSeg;

static uintptr_t dm_seg_map(const DmSeg *segs, int ns, uintptr_t slide, uint32_t off) {
    for (int k = 0; k < ns; k++) {
        if (off >= segs[k].fo && off < segs[k].fo + segs[k].fs)
            return slide + segs[k].vm + (off - segs[k].fo);
    }
    return 0;
}

static void *dm_resolve(const char *want) {
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const struct mach_header_64 *h = (const struct mach_header_64 *)_dyld_get_image_header(i);
        if (!h || h->magic != MH_MAGIC_64 || h->filetype != MH_EXECUTE) continue;

        DmSeg segs[24]; int ns = 0;
        const struct symtab_command *st = NULL;
        const struct load_command *lc = (const struct load_command *)(h + 1);
        for (uint32_t j = 0; j < h->ncmds; j++, lc = (const struct load_command *)((const char *)lc + lc->cmdsize)) {
            if (lc->cmd == LC_SEGMENT_64 && ns < 24) {
                const struct segment_command_64 *sg = (const struct segment_command_64 *)lc;
                segs[ns].vm = sg->vmaddr; segs[ns].fo = sg->fileoff; segs[ns].fs = sg->filesize;
                ns++;
            } else if (lc->cmd == LC_SYMTAB) {
                st = (const struct symtab_command *)lc;
            }
        }
        if (!st || !ns) continue;

        uintptr_t slide = (uintptr_t)_dyld_get_image_vmaddr_slide(i);
        uintptr_t symbase = dm_seg_map(segs, ns, slide, st->symoff);
        uintptr_t strbase = dm_seg_map(segs, ns, slide, st->stroff);
        if (!symbase || !strbase) continue;

        const struct nlist_64 *sy = (const struct nlist_64 *)symbase;
        const char *strs = (const char *)strbase;
        for (uint32_t k = 0; k < st->nsyms; k++) {
            if (!sy[k].n_value) continue;
            uint32_t x = sy[k].n_un.n_strx;
            if (!x || x >= st->strsize) continue;
            if (strcmp(strs + x, want) == 0)
                return (void *)((uintptr_t)sy[k].n_value + slide);
        }
    }
    return NULL;
}

// ---------------- overlay ----------------

@interface DmOverlay : UIView
@end

@implementation DmOverlay {
    CGRect _game;      // 16:9 game area in view coords
}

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
    CGFloat sw = self.bounds.size.width / 1280.0;
    CGFloat sh = self.bounds.size.height / 720.0;
    CGFloat s = fmin(sw, sh);
    if (s <= 0) s = 1;
    CGFloat w = 1280.0 * s, h = 720.0 * s;
    _game = CGRectMake((self.bounds.size.width - w) / 2, (self.bounds.size.height - h) / 2, w, h);
}

- (CGPoint)norm:(CGPoint)p {
    CGFloat x = (p.x - CGRectGetMinX(_game)) / fmax(CGRectGetWidth(_game), 1);
    CGFloat y = (p.y - CGRectGetMinY(_game)) / fmax(CGRectGetHeight(_game), 1);
    x = fmax(0.0, fmin(1.0, x));
    y = fmax(0.0, fmin(1.0, y));
    return CGPointMake(x, y);
}

- (void)feed {
    if (!g_apply) return;
    DmEntry e[16];
    int n = 0;
    for (UITouch *t in g_map) {
        if (n >= 16) break;
        NSNumber *sn = g_map[t];
        if (!sn) continue;
        CGPoint u = [self norm:[t locationInView:self]];
        e[n].id = sn.intValue;
        e[n].x = (float)u.x;
        e[n].y = (float)u.y;
        n++;
    }
    g_apply(e, n);
    g_pushes++;
}

- (void)touchesBegan:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)ev {
    if (!g_on) { [super touchesBegan:ts withEvent:ev]; return; }
    for (UITouch *t in ts) {
        int slot = -1;
        for (int i = 0; i < 16; i++) if (!g_busy[i]) { slot = i; break; }
        if (slot < 0) break;
        g_busy[slot] = YES;
        g_map[t] = @(slot);
    }
    [self feed];
}

- (void)touchesMoved:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)ev {
    if (!g_on) { [super touchesMoved:ts withEvent:ev]; return; }
    [self feed];
}

- (void)endTouches:(NSSet<UITouch *> *)ts {
    for (UITouch *t in ts) {
        NSNumber *sn = g_map[t];
        if (sn) { g_busy[sn.intValue] = NO; }
        [g_map removeObjectForKey:t];
    }
    [self feed];
}

- (void)touchesEnded:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)ev {
    if (!g_on) { [super touchesEnded:ts withEvent:ev]; return; }
    [self endTouches:ts];
}

- (void)touchesCancelled:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)ev {
    if (!g_on) { [super touchesCancelled:ts withEvent:ev]; return; }
    [self endTouches:ts];
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (!g_on) return nil;
    return [super hitTest:point withEvent:event];
}
@end

// ---------------- toggle ----------------

static void dm_apply_state(BOOL announce) {
    dispatch_async(dispatch_get_main_queue(), ^{
        g_overlay.userInteractionEnabled = g_on;
        if (!g_on && g_apply && g_map.count) {
            [g_map removeAllObjects];
            memset(g_busy, 0, sizeof(g_busy));
            DmEntry e[1];
            g_apply(e, 0);
        }
        if (!announce) return;
        UIViewController *vc = UIApplication.sharedApplication.keyWindow.rootViewController;
        while (vc.presentedViewController) vc = vc.presentedViewController;
        UIAlertController *a = [UIAlertController
            alertControllerWithTitle:(g_on ? @"直接触屏：开" : @"直接触屏：关")
                             message:(g_on ? @"点按游戏画面即可操作（菜单 / 地图 / 背包）。三指双击切换。"
                                                : @"已回到虚拟按键模式。三指双击切换。")
                      preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [vc presentViewController:a animated:YES completion:nil];
    });
}

static void dm_toggle(void) {
    g_on = !g_on;
    [NSUserDefaults.standardUserDefaults setBool:g_on forKey:@"dm_touch_direct"];
    [NSUserDefaults.standardUserDefaults synchronize];
    dm_log(@"toggled -> %@ (pushes so far: %ld)", g_on ? @"ON" : @"OFF", g_pushes);
    dm_apply_state(YES);
}

@interface DmTapTrap : NSObject
+ (instancetype)shared;
- (void)fire:(UITapGestureRecognizer *)g;
@end
@implementation DmTapTrap
+ (instancetype)shared { static DmTapTrap *i; static dispatch_once_t t; dispatch_once(&t, ^{ i = [self new]; }); return i; }
- (void)fire:(UITapGestureRecognizer *)g { if (g.state == UIGestureRecognizerStateRecognized) dm_toggle(); }
@end

// ---------------- install ----------------

static void dm_install(void) {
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
        if (!w) { dm_log(@"no window yet"); return; }

        if (g_overlay && g_overlay.superview) {
            [g_overlay.superview bringSubviewToFront:g_overlay];
        } else {
            g_overlay = [[DmOverlay alloc] initWithFrame:w.bounds];
            g_overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            g_overlay.userInteractionEnabled = g_on;
            [w addSubview:g_overlay];
            [w bringSubviewToFront:g_overlay];
            dm_log(@"overlay installed on %@", NSStringFromClass(w.class));
        }

        // three-finger double-tap on the window itself: visible in both modes
        static BOOL gesture_added = NO;
        if (!gesture_added) {
            gesture_added = YES;
            UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
                initWithTarget:DmTapTrap.shared action:@selector(fire:)];
            tap.numberOfTouchesRequired = 3;
            tap.numberOfTapsRequired = 2;
            tap.cancelsTouchesInView = NO;
            tap.delaysTouchesBegan = NO;
            tap.delaysTouchesEnded = NO;
            [w addGestureRecognizer:tap];
            dm_log(@"toggle gesture installed");
        }

        if (!g_link) {
            g_link = [CADisplayLink displayLinkWithTarget:g_overlay selector:@selector(feed)];
            [g_link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
            dm_log(@"per-frame refeed started");
        }
    } @catch (NSException *e) {
        dm_log(@"install exception: %@", e.reason);
    }
}

// ---------------- boot ----------------

__attribute__((constructor))
static void dm_boot(void) {
    dm_log(@"=== DmTouch dylib loaded ===");
    @try {
        NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
        if ([d objectForKey:@"dm_touch_direct"]) g_on = [d boolForKey:@"dm_touch_direct"];
    } @catch (NSException *e) {}

    g_map = [NSMutableDictionary dictionary];

    g_apply = (void (*)(const DmEntry *, int))dm_resolve("_touch_apply");
    if (!g_apply) {
        g_on = NO;
        dm_log(@"_touch_apply NOT FOUND -> staying idle (no changes)");
        return;
    }
    dm_log(@"_touch_apply resolved at %p", g_apply);

    for (int i = 0; i < 20; i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((0.5 + i * 0.5) * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ if (!g_overlay || !g_overlay.superview) dm_install(); });
    }

    [NSNotificationCenter.defaultCenter addObserverForName:NSUserDefaultsDidChangeNotification
                                                    object:nil queue:[NSOperationQueue mainQueue]
                                                usingBlock:^(NSNotification *n) {
        NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
        if (![d objectForKey:@"dm_touch_direct"]) return;
        BOOL v = [d boolForKey:@"dm_touch_direct"];
        if (v != g_on) { g_on = v; dm_log(@"defaults -> %@", g_on ? @"ON" : @"OFF"); dm_apply_state(NO); }
    }];

    [NSNotificationCenter.defaultCenter addObserverForName: UIApplicationDidEnterBackgroundNotification
                                                    object:nil queue:[NSOperationQueue mainQueue]
                                                usingBlock:^(NSNotification *n) {
        if (g_apply && g_map.count) {
            [g_map removeAllObjects];
            memset(g_busy, 0, sizeof(g_busy));
            DmEntry e[1];
            g_apply(e, 0);
            dm_log(@"backgrounded: touches cleared");
        }
    }];
}