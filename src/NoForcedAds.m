// NoForcedAds 0.2.6-exp
// TrollFools injection prototype: suppress forced interstitial / banner ads only.
// Rewarded-ad classes and shared show APIs (e.g. UnityAds show:placementId:)
// are deliberately NOT hooked, so rewarded ads keep working as-is.
//
// Written against the Objective-C runtime only (no SDK headers), so it can be
// cross-compiled to an arm64 Mach-O dylib without Xcode. All external symbols
// are resolved from the host app process at load time.

// No libc headers: this cross-compiles without an iOS SDK.
typedef unsigned long size_t;
typedef unsigned long long uint64_t;
typedef long long int64_t;
#define NULL ((void *)0)

typedef void *id;
typedef struct objc_class *Class;
typedef struct objc_selector *SEL;
typedef void (*IMP)(void);
typedef signed char BOOL;
typedef long NSInteger;
typedef unsigned long NSUInteger;
typedef double CGFloat;

typedef struct { CGFloat x, y; } CGPoint;
typedef struct { CGFloat width, height; } CGSize;
typedef struct { CGPoint origin; CGSize size; } CGRect;

#define YES ((BOOL)1)
#define NO ((BOOL)0)
#define NULL_ID ((id)0)

// ---- runtime / libc declarations (resolved dynamically in host process) ----
extern void *_NSConcreteGlobalBlock;
Class objc_getClass(const char *name);
SEL sel_registerName(const char *name);
id objc_msgSend(id self, SEL op, ...);
Class object_getClass(id obj);
const char *class_getName(Class cls);
struct objc_method;
typedef struct objc_method *Method;
Method class_getInstanceMethod(Class cls, SEL name);
IMP method_getImplementation(Method m);
const char *method_getTypeEncoding(Method m);
BOOL class_addMethod(Class cls, SEL name, IMP imp, const char *types);
IMP method_setImplementation(Method m, IMP imp);
Class objc_allocateClassPair(Class superclass, const char *name, size_t extraBytes);
void objc_registerClassPair(Class cls);
id objc_retain(id obj);
void *Block_copy(const void *block);
void Block_release(const void *block);

int strcmp(const char *a, const char *b);
size_t strlen(const char *s);
int snprintf(char *buf, size_t size, const char *fmt, ...);
void *malloc(size_t size);
void free(void *ptr);

// ---- GCD (main queue via the well-known _dispatch_main_q symbol) ----
typedef void *dispatch_queue_t;
typedef uint64_t dispatch_time_t;
extern struct dispatch_queue_s _dispatch_main_q;
dispatch_time_t dispatch_time(dispatch_time_t when, int64_t delta);
void dispatch_after_f(dispatch_time_t when, dispatch_queue_t queue, void *context, void (*work)(void *));
#define MAIN_QUEUE ((dispatch_queue_t)&_dispatch_main_q)
#define NSEC_PER_SEC 1000000000LL

// ---- helpers ----
static SEL S(const char *name) { return sel_registerName(name); }

static id msg0(id self, const char *sel) {
    return ((id (*)(id, SEL))objc_msgSend)(self, S(sel));
}
static id msg_id(id self, const char *sel, id arg) {
    return ((id (*)(id, SEL, id))objc_msgSend)(self, S(sel), arg);
}
static BOOL msg_bool0(id self, const char *sel) {
    return ((BOOL (*)(id, SEL))objc_msgSend)(self, S(sel));
}
static void msg_void_bool(id self, const char *sel, BOOL arg) {
    ((void (*)(id, SEL, BOOL))objc_msgSend)(self, S(sel), arg);
}
static id nsstr(const char *utf8) {
    Class cls = objc_getClass("NSString");
    if (!cls) return NULL_ID;
    return ((id (*)(id, SEL, const char *))objc_msgSend)((id)cls, S("stringWithUTF8String:"), utf8);
}

// ---- state ----
static int g_mode = 0; // 0: suppress+10x, 1: fast-forward(10x), 2: OFF
static int g_stateLoaded = 0;
static long g_blockedInterstitial = 0;
static long g_blockedBanner = 0;
static long g_closeAttemptCount = 0;
static char g_lastDismissInfo[128] = "none";
static int g_closeVisible = 0; // hidden by default; toggleable via 3-tap
static long g_enabledButtonsCount = 0;
static char g_lastEnableInfo[128] = "none";
static id g_button = NULL_ID;
static id g_close_button = NULL_ID;
static Class g_buttonClass = NULL;

static void loadState(void) {
    if (g_stateLoaded) return;
    Class defaultsCls = objc_getClass("NSUserDefaults");
    if (!defaultsCls) return;
    id defaults = msg0((id)defaultsCls, "standardUserDefaults");
    if (!defaults) return;
    id key = nsstr("NoForcedAdsMode");
    id value = msg_id(defaults, "objectForKey:", key);
    if (value) {
        NSInteger mode = ((NSInteger (*)(id, SEL, id))objc_msgSend)(defaults, S("integerForKey:"), key);
        if (mode < 0 || mode > 2) mode = 0;
        g_mode = (int)mode;
    } else {
        g_mode = 0;
    }
    g_stateLoaded = 1;
}

static void saveState(void) {
    Class defaultsCls = objc_getClass("NSUserDefaults");
    if (!defaultsCls) return;
    id defaults = msg0((id)defaultsCls, "standardUserDefaults");
    if (!defaults) return;
    ((void (*)(id, SEL, NSInteger, id))objc_msgSend)(defaults, S("setInteger:forKey:"),
                                                   (NSInteger)g_mode, nsstr("NoForcedAdsMode"));
    msg0(defaults, "synchronize");
}

// ---- hook registry ----
typedef struct {
    const char *className;
    const char *selName;
    int isClassMethod;
    IMP replacement;
    IMP original;
    int installed;
} Hook;

static IMP origFor(const char *className, const char *selName);

static id makeError(void) {
    Class cls = objc_getClass("NSError");
    if (!cls) return NULL_ID;
    return ((id (*)(id, SEL, id, NSInteger, id))objc_msgSend)(
        (id)cls, S("errorWithDomain:code:userInfo:"), nsstr("NoForcedAds"), 1, NULL_ID);
}

// GADInterstitialAd +loadWithAdUnitID:request:completionHandler:
typedef void (^GADCompletion)(id ad, id error);
static void hook_gad_load(id self, SEL _cmd, id adUnitID, id request, GADCompletion completion) {
    if (g_mode != 0) {
        IMP orig = origFor("GADInterstitialAd", "loadWithAdUnitID:request:completionHandler:");
        if (orig) ((void (*)(id, SEL, id, id, GADCompletion))orig)(self, _cmd, adUnitID, request, completion);
        return;
    }
    g_blockedInterstitial++;
    if (completion) {
        completion(NULL_ID, makeError());
    }
}

// GADInterstitialAd -presentFromRootViewController: (backstop)
static void hook_gad_present(id self, SEL _cmd, id rootVC) {
    if (g_mode != 0) {
        IMP orig = origFor("GADInterstitialAd", "presentFromRootViewController:");
        if (orig) ((void (*)(id, SEL, id))orig)(self, _cmd, rootVC);
        return;
    }
    g_blockedInterstitial++;
    id delegate = NULL_ID;
    if (((BOOL (*)(id, SEL, SEL))objc_msgSend)(self, S("respondsToSelector:"), S("fullScreenContentDelegate"))) {
        delegate = msg0(self, "fullScreenContentDelegate");
    }
    SEL failSel = S("ad:didFailToPresentFullScreenContentWithError:");
    if (delegate && ((BOOL (*)(id, SEL, SEL))objc_msgSend)(delegate, S("respondsToSelector:"), failSel)) {
        ((void (*)(id, SEL, id, id))objc_msgSend)(delegate, failSel, self, makeError());
    }
}

// Generic no-arg interstitial load/show suppression, one IMP per hook so the
// original can be called when blocking is OFF.
#define DEFINE_SUPPRESS(name, className, selName, counter)                                     \
    static void name(id self, SEL _cmd) {                                                      \
        if (g_mode != 0) {                                                                     \
            IMP orig = origFor(className, selName);                                            \
            if (orig) ((void (*)(id, SEL))orig)(self, _cmd);                                   \
            return;                                                                            \
        }                                                                                      \
        counter++;                                                                             \
    }
#define DEFINE_SUPPRESS1(name, className, selName, counter)                                    \
    static void name(id self, SEL _cmd, id arg) {                                              \
        if (g_mode != 0) {                                                                     \
            IMP orig = origFor(className, selName);                                            \
            if (orig) ((void (*)(id, SEL, id))orig)(self, _cmd, arg);                          \
            return;                                                                            \
        }                                                                                      \
        counter++;                                                                             \
    }
#define DEFINE_SUPPRESS2(name, className, selName, counter)                                    \
    static void name(id self, SEL _cmd, id a, id b) {                                          \
        if (g_mode != 0) {                                                                     \
            IMP orig = origFor(className, selName);                                            \
            if (orig) ((void (*)(id, SEL, id, id))orig)(self, _cmd, a, b);                     \
            return;                                                                            \
        }                                                                                      \
        counter++;                                                                             \
    }
#define DEFINE_BANNER_LOAD(name, className, selName)                                           \
    static void name(id self, SEL _cmd) {                                                      \
        if (g_mode != 0) {                                                                     \
            IMP orig = origFor(className, selName);                                            \
            if (orig) ((void (*)(id, SEL))orig)(self, _cmd);                                   \
            return;                                                                            \
        }                                                                                      \
        g_blockedBanner++;                                                                     \
        msg_void_bool(self, "setHidden:", YES);                                                \
    }

DEFINE_SUPPRESS(hook_ma_load, "MAInterstitialAd", "loadAd", g_blockedInterstitial)
DEFINE_SUPPRESS(hook_ma_show, "MAInterstitialAd", "showAd", g_blockedInterstitial)
DEFINE_BANNER_LOAD(hook_ma_banner_load, "MAAdView", "loadAd")
DEFINE_SUPPRESS(hook_is_load, "IronSource", "loadInterstitial", g_blockedInterstitial)
DEFINE_SUPPRESS1(hook_is_show, "IronSource", "showInterstitialWithViewController:", g_blockedInterstitial)
DEFINE_SUPPRESS2(hook_is_show_p, "IronSource", "showInterstitialWithViewController:placement:", g_blockedInterstitial)
DEFINE_SUPPRESS(hook_lpm_load, "LPMInterstitialAd", "loadAd", g_blockedInterstitial)
DEFINE_SUPPRESS2(hook_lpm_show, "LPMInterstitialAd", "showAdWithViewController:placementName:", g_blockedInterstitial)
DEFINE_SUPPRESS(hook_fb_load, "FBInterstitialAd", "loadAd", g_blockedInterstitial)
DEFINE_SUPPRESS1(hook_fb_show, "FBInterstitialAd", "showAdFromRootViewController:", g_blockedInterstitial)
DEFINE_BANNER_LOAD(hook_fb_banner_load, "FBAdView", "loadAd")
DEFINE_SUPPRESS(hook_an_load, "ANInterstitialAd", "loadAd", g_blockedInterstitial)
DEFINE_SUPPRESS1(hook_an_show, "ANInterstitialAd", "displayAdFromViewController:", g_blockedInterstitial)

// GADBannerView -loadRequest:
static void hook_gad_banner_load(id self, SEL _cmd, id request) {
    if (g_mode != 0) {
        IMP orig = origFor("GADBannerView", "loadRequest:");
        if (orig) ((void (*)(id, SEL, id))orig)(self, _cmd, request);
        return;
    }
    g_blockedBanner++;
    msg_void_bool(self, "setHidden:", YES);
}

// ---- newer SDKs / formats (0.2.0) ----
#define DEFINE_LOAD_FAIL3(name, className, selName)                                            \
    static void name(id self, SEL _cmd, id a, id b, GADCompletion completion) {                \
        if (g_mode != 0) {                                                                     \
            IMP orig = origFor(className, selName);                                            \
            if (orig) ((void (*)(id, SEL, id, id, GADCompletion))orig)(self, _cmd, a, b, completion); \
            return;                                                                            \
        }                                                                                      \
        g_blockedInterstitial++;                                                               \
        if (completion) {                                                                      \
            completion(NULL_ID, makeError());                                                  \
        }                                                                                      \
    }
#define DEFINE_PRESENT_FAIL(name, className, selName, delegateSel, failSel)                    \
    static void name(id self, SEL _cmd, id rootVC) {                                           \
        if (g_mode != 0) {                                                                     \
            IMP orig = origFor(className, selName);                                            \
            if (orig) ((void (*)(id, SEL, id))orig)(self, _cmd, rootVC);                       \
            return;                                                                            \
        }                                                                                      \
        g_blockedInterstitial++;                                                               \
        id delegate = NULL_ID;                                                                 \
        if (((BOOL (*)(id, SEL, SEL))objc_msgSend)(self, S("respondsToSelector:"), S(delegateSel))) { \
            delegate = msg0(self, delegateSel);                                                \
        }                                                                                      \
        SEL fs = S(failSel);                                                                   \
        if (delegate && ((BOOL (*)(id, SEL, SEL))objc_msgSend)(delegate, S("respondsToSelector:"), fs)) { \
            ((void (*)(id, SEL, id, id))objc_msgSend)(delegate, fs, self, makeError());        \
        }                                                                                      \
    }

DEFINE_LOAD_FAIL3(hook_gad_appopen_load, "GADAppOpenAd", "loadWithAdUnitID:request:completionHandler:")
DEFINE_PRESENT_FAIL(hook_gad_appopen_present, "GADAppOpenAd", "presentFromRootViewController:",
                    "fullScreenContentDelegate", "ad:didFailToPresentFullScreenContentWithError:")
DEFINE_LOAD_FAIL3(hook_pag_load, "PAGLInterstitialAd", "loadAdWithSlotID:request:completionHandler:")
DEFINE_PRESENT_FAIL(hook_pag_present, "PAGLInterstitialAd", "presentFromRootViewController:",
                    "delegate", "adDidDismiss:")
DEFINE_LOAD_FAIL3(hook_pag_appopen_load, "PAGLAppOpenAd", "loadAdWithSlotID:request:completionHandler:")
DEFINE_PRESENT_FAIL(hook_pag_appopen_present, "PAGLAppOpenAd", "presentFromRootViewController:",
                    "delegate", "adDidDismiss:")

DEFINE_SUPPRESS(hook_ma_appopen_load, "MAAppOpenAd", "loadAd", g_blockedInterstitial)
DEFINE_SUPPRESS(hook_ma_appopen_show, "MAAppOpenAd", "showAd", g_blockedInterstitial)
DEFINE_SUPPRESS1(hook_ma_appopen_show_p, "MAAppOpenAd", "showAdForPlacement:", g_blockedInterstitial)
DEFINE_SUPPRESS1(hook_ma_show_p, "MAInterstitialAd", "showAdForPlacement:", g_blockedInterstitial)

DEFINE_SUPPRESS(hook_chb_cache, "CHBInterstitial", "cache", g_blockedInterstitial)
DEFINE_SUPPRESS1(hook_chb_show, "CHBInterstitial", "showFromViewController:", g_blockedInterstitial)
DEFINE_BANNER_LOAD(hook_chb_banner_cache, "CHBBanner", "cache")

DEFINE_SUPPRESS(hook_im_load, "IMInterstitial", "load", g_blockedInterstitial)
DEFINE_SUPPRESS1(hook_im_show, "IMInterstitial", "showFrom:", g_blockedInterstitial)
DEFINE_SUPPRESS2(hook_im_show_anim, "IMInterstitial", "showFrom:with:", g_blockedInterstitial)
DEFINE_SUPPRESS1(hook_im_show_old, "IMInterstitial", "showFromViewController:", g_blockedInterstitial)
DEFINE_BANNER_LOAD(hook_im_banner_load, "IMBanner", "load")

DEFINE_SUPPRESS2(hook_nad_load1, "NADInterstitial", "loadAdWithApiKey:spotID:", g_blockedInterstitial)
DEFINE_SUPPRESS2(hook_nad_load2, "NADInterstitial", "loadAdWithSpotID:apiKey:", g_blockedInterstitial)
DEFINE_BANNER_LOAD(hook_nad_banner_load, "NADView", "load")

static Hook g_hooks[] = {
    {"GADInterstitialAd", "loadWithAdUnitID:request:completionHandler:", 1, (IMP)hook_gad_load, NULL, 0},
    {"GADInterstitialAd", "presentFromRootViewController:", 0, (IMP)hook_gad_present, NULL, 0},
    {"GADBannerView", "loadRequest:", 0, (IMP)hook_gad_banner_load, NULL, 0},
    {"MAInterstitialAd", "loadAd", 0, (IMP)hook_ma_load, NULL, 0},
    {"MAInterstitialAd", "showAd", 0, (IMP)hook_ma_show, NULL, 0},
    {"MAAdView", "loadAd", 0, (IMP)hook_ma_banner_load, NULL, 0},
    {"IronSource", "loadInterstitial", 1, (IMP)hook_is_load, NULL, 0},
    {"IronSource", "showInterstitialWithViewController:", 1, (IMP)hook_is_show, NULL, 0},
    {"IronSource", "showInterstitialWithViewController:placement:", 1, (IMP)hook_is_show_p, NULL, 0},
    {"LPMInterstitialAd", "loadAd", 0, (IMP)hook_lpm_load, NULL, 0},
    {"LPMInterstitialAd", "showAdWithViewController:placementName:", 0, (IMP)hook_lpm_show, NULL, 0},
    {"FBInterstitialAd", "loadAd", 0, (IMP)hook_fb_load, NULL, 0},
    {"FBInterstitialAd", "showAdFromRootViewController:", 0, (IMP)hook_fb_show, NULL, 0},
    {"FBAdView", "loadAd", 0, (IMP)hook_fb_banner_load, NULL, 0},
    {"ANInterstitialAd", "loadAd", 0, (IMP)hook_an_load, NULL, 0},
    {"ANInterstitialAd", "displayAdFromViewController:", 0, (IMP)hook_an_show, NULL, 0},
    {"GADAppOpenAd", "loadWithAdUnitID:request:completionHandler:", 1, (IMP)hook_gad_appopen_load, NULL, 0},
    {"GADAppOpenAd", "presentFromRootViewController:", 0, (IMP)hook_gad_appopen_present, NULL, 0},
    {"MAAppOpenAd", "loadAd", 0, (IMP)hook_ma_appopen_load, NULL, 0},
    {"MAAppOpenAd", "showAd", 0, (IMP)hook_ma_appopen_show, NULL, 0},
    {"MAAppOpenAd", "showAdForPlacement:", 0, (IMP)hook_ma_appopen_show_p, NULL, 0},
    {"MAInterstitialAd", "showAdForPlacement:", 0, (IMP)hook_ma_show_p, NULL, 0},
    {"PAGLInterstitialAd", "loadAdWithSlotID:request:completionHandler:", 1, (IMP)hook_pag_load, NULL, 0},
    {"PAGLInterstitialAd", "presentFromRootViewController:", 0, (IMP)hook_pag_present, NULL, 0},
    {"PAGLAppOpenAd", "loadAdWithSlotID:request:completionHandler:", 1, (IMP)hook_pag_appopen_load, NULL, 0},
    {"PAGLAppOpenAd", "presentFromRootViewController:", 0, (IMP)hook_pag_appopen_present, NULL, 0},
    {"CHBInterstitial", "cache", 0, (IMP)hook_chb_cache, NULL, 0},
    {"CHBInterstitial", "showFromViewController:", 0, (IMP)hook_chb_show, NULL, 0},
    {"CHBBanner", "cache", 0, (IMP)hook_chb_banner_cache, NULL, 0},
    {"IMInterstitial", "load", 0, (IMP)hook_im_load, NULL, 0},
    {"IMInterstitial", "showFrom:", 0, (IMP)hook_im_show, NULL, 0},
    {"IMInterstitial", "showFrom:with:", 0, (IMP)hook_im_show_anim, NULL, 0},
    {"IMInterstitial", "showFromViewController:", 0, (IMP)hook_im_show_old, NULL, 0},
    {"IMBanner", "load", 0, (IMP)hook_im_banner_load, NULL, 0},
    {"NADInterstitial", "loadAdWithApiKey:spotID:", 0, (IMP)hook_nad_load1, NULL, 0},
    {"NADInterstitial", "loadAdWithSpotID:apiKey:", 0, (IMP)hook_nad_load2, NULL, 0},
    {"NADView", "load", 0, (IMP)hook_nad_banner_load, NULL, 0},
};
static const int g_hookCount = (int)(sizeof(g_hooks) / sizeof(g_hooks[0]));

static IMP origFor(const char *className, const char *selName) {
    for (int i = 0; i < g_hookCount; i++) {
        if (strcmp(g_hooks[i].className, className) == 0 && strcmp(g_hooks[i].selName, selName) == 0) {
            return g_hooks[i].original;
        }
    }
    return NULL;
}

static void installHooks(void) {
    for (int i = 0; i < g_hookCount; i++) {
        Hook *h = &g_hooks[i];
        if (h->installed) continue;
        Class cls = objc_getClass(h->className);
        if (!cls) continue;  // SDK not loaded (yet); retry on next tick
        Class target = h->isClassMethod ? object_getClass((id)cls) : cls;
        SEL sel = S(h->selName);
        Method m = class_getInstanceMethod(target, sel);
        if (!m) continue;
        IMP orig = method_getImplementation(m);
        const char *types = method_getTypeEncoding(m);
        if (!class_addMethod(target, sel, h->replacement, types)) {
            method_setImplementation(m, h->replacement);
        }
        h->original = orig;
        h->installed = 1;
    }
}

// ---- banner view scan (catches mediation banners) ----
static const char *g_bannerClasses[] = {
    "GADBannerView", "MAAdView", "FBAdView", "ISBannerView",
    "LPMBannerAdView", "ALAdView", "UADSBannerView", "ANBannerAdView",
    "MPAdView", "PAGBannerAdView", "PAGLBannerAdView", "CHBBanner",
    "IMBanner", "NADView", "MTGBannerAdView", NULL
};

static int isBannerClass(const char *name) {
    for (int i = 0; g_bannerClasses[i]; i++) {
        if (strcmp(name, g_bannerClasses[i]) == 0) return 1;
    }
    return 0;
}

// ---- 10x speed hooks for AVPlayer & WKWebView ----
static IMP g_orig_av_play = NULL;
static IMP g_orig_av_set_rate = NULL;
static int g_av_hooks_installed = 0;

static void hook_av_play(id self, SEL _cmd) {
    if (g_orig_av_play) {
        ((void (*)(id, SEL))g_orig_av_play)(self, _cmd);
    }
    if ((g_mode == 0 || g_mode == 1) && self && g_orig_av_set_rate) {
        ((void (*)(id, SEL, float))g_orig_av_set_rate)(self, S("setRate:"), 10.0f);
    }
}

static void hook_av_set_rate(id self, SEL _cmd, float rate) {
    float target = rate;
    if ((g_mode == 0 || g_mode == 1) && rate > 0.0f && rate < 10.0f) {
        target = 10.0f;
    }
    if (g_orig_av_set_rate) {
        ((void (*)(id, SEL, float))g_orig_av_set_rate)(self, _cmd, target);
    }
}

static void installAVSpeedHooks(void) {
    if (g_av_hooks_installed) return;
    Class avCls = objc_getClass("AVPlayer");
    if (!avCls) return;
    Method playM = class_getInstanceMethod(avCls, S("play"));
    Method rateM = class_getInstanceMethod(avCls, S("setRate:"));
    if (!playM && !rateM) return;
    if (playM) {
        g_orig_av_play = method_getImplementation(playM);
        method_setImplementation(playM, (IMP)hook_av_play);
    }
    if (rateM) {
        g_orig_av_set_rate = method_getImplementation(rateM);
        method_setImplementation(rateM, (IMP)hook_av_set_rate);
    }
    g_av_hooks_installed = 1;
}

// ---- NSTimer 10x acceleration (g_mode == 1 only) ----
static IMP g_orig_timer_sched_block = NULL;
static IMP g_orig_timer_sched_target = NULL;
static int g_timer_hooks_installed = 0;

static double nfa_scale_timer_interval(double interval) {
    if (g_mode == 1 && interval >= 0.5) {
        double scaled = interval / 10.0;
        return scaled < 0.05 ? 0.05 : scaled;
    }
    return interval;
}

static id hook_timer_sched_block(id self, SEL _cmd, double interval, BOOL repeats, id block) {
    double next = nfa_scale_timer_interval(interval);
    if (g_orig_timer_sched_block) {
        return ((id (*)(id, SEL, double, BOOL, id))g_orig_timer_sched_block)(self, _cmd, next, repeats, block);
    }
    return NULL_ID;
}

static id hook_timer_sched_target(id self, SEL _cmd, double interval, id target, SEL selector, id userInfo, BOOL repeats) {
    double next = nfa_scale_timer_interval(interval);
    if (g_orig_timer_sched_target) {
        return ((id (*)(id, SEL, double, id, SEL, id, BOOL))g_orig_timer_sched_target)(
            self, _cmd, next, target, selector, userInfo, repeats);
    }
    return NULL_ID;
}

static void installTimerSpeedHooks(void) {
    if (g_timer_hooks_installed) return;
    Class timerCls = objc_getClass("NSTimer");
    if (!timerCls) return;
    Class meta = object_getClass((id)timerCls);
    Method mBlock = class_getInstanceMethod(meta, S("scheduledTimerWithTimeInterval:repeats:block:"));
    Method mTarget = class_getInstanceMethod(meta, S("scheduledTimerWithTimeInterval:target:selector:userInfo:repeats:"));
    if (mBlock) {
        g_orig_timer_sched_block = method_getImplementation(mBlock);
        method_setImplementation(mBlock, (IMP)hook_timer_sched_block);
    }
    if (mTarget) {
        g_orig_timer_sched_target = method_getImplementation(mTarget);
        method_setImplementation(mTarget, (IMP)hook_timer_sched_target);
    }
    g_timer_hooks_installed = 1;
}

static void injectSpeedToWebView(id view) {
    if (!(g_mode == 0 || g_mode == 1) || !view) return;
    Class wkCls = objc_getClass("WKWebView");
    if (!wkCls) return;
    if (!((BOOL (*)(id, SEL, Class))objc_msgSend)(view, S("isKindOfClass:"), wkCls)) return;
    const char *js =
        "(function(){"
        "var vids=document.querySelectorAll('video');"
        "for(var i=0;i<vids.length;i++){"
        "try{vids[i].muted=true;vids[i].playbackRate=10.0;}catch(e){}"
        "}"
        "if(!window.__nfaTimerHooked){"
        "window.__nfaTimerHooked=true;"
        "var origTO=window.setTimeout;"
        "var origTI=window.setInterval;"
        "window.setTimeout=function(fn,d){"
        "var args=Array.prototype.slice.call(arguments);"
        "if(typeof d==='number'&&d>50){args[1]=Math.max(1,Math.floor(d/10));}"
        "return origTO.apply(this,args);"
        "};"
        "window.setInterval=function(fn,d){"
        "var args=Array.prototype.slice.call(arguments);"
        "if(typeof d==='number'&&d>50){args[1]=Math.max(1,Math.floor(d/10));}"
        "return origTI.apply(this,args);"
        "};"
        "}"
        "})();";
    id jsStr = nsstr(js);
    SEL evalSel = S("evaluateJavaScript:completionHandler:");
    if (jsStr && ((BOOL (*)(id, SEL, SEL))objc_msgSend)(view, S("respondsToSelector:"), evalSel)) {
        ((void (*)(id, SEL, id, id))objc_msgSend)(view, evalSel, jsStr, NULL_ID);
    }
}

static void scanView(id view, int depth, int *budget) {
    if (!view || depth > 12 || *budget <= 0) return;
    (*budget)--;
    if (view != g_button && view != g_close_button) {
        injectSpeedToWebView(view);
        const char *name = class_getName(object_getClass(view));
        if (name && isBannerClass(name)) {
            BOOL hidden = msg_bool0(view, "isHidden");
            if (g_mode == 0 && !hidden) {
                msg_void_bool(view, "setHidden:", YES);
                g_blockedBanner++;
            } else if (g_mode != 0 && hidden) {
                msg_void_bool(view, "setHidden:", NO);
            }
        }
    }
    id subviews = msg0(view, "subviews");
    if (!subviews) return;
    NSUInteger count = ((NSUInteger (*)(id, SEL))objc_msgSend)(subviews, S("count"));
    for (NSUInteger i = 0; i < count; i++) {
        id child = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(subviews, S("objectAtIndex:"), i);
        scanView(child, depth + 1, budget);
        if (*budget <= 0) return;
    }
}

// ---- overlay button ----
static id keyWindow(void) {
    Class appCls = objc_getClass("UIApplication");
    if (!appCls) return NULL_ID;
    id app = msg0((id)appCls, "sharedApplication");
    if (!app) return NULL_ID;
    id window = msg0(app, "keyWindow");
    if (window) return window;
    id windows = msg0(app, "windows");
    if (windows && ((NSUInteger (*)(id, SEL))objc_msgSend)(windows, S("count")) > 0) {
        return ((id (*)(id, SEL, NSUInteger))objc_msgSend)(windows, S("objectAtIndex:"), 0);
    }
    return NULL_ID;
}

static const char *modeLabel(int mode) {
    if (mode == 0) return "\xe6\x8a\x91\xe5\x88\xb6\xe4\xb8\xad"; // 抑制中
    if (mode == 1) return "\xe6\x97\xa9\xe9\x80\x81\xe3\x82\x8a"; // 早送り
    return "OFF";
}

static void updateButtonTitle(void) {
    if (!g_button) return;
    id title = nsstr(modeLabel(g_mode));
    ((void (*)(id, SEL, id, NSUInteger))objc_msgSend)(g_button, S("setTitle:forState:"), title, 0);
    id bg = NULL_ID;
    Class colorCls = objc_getClass("UIColor");
    if (colorCls) {
        if (g_mode == 0) {
            bg = ((id (*)(id, SEL, CGFloat, CGFloat, CGFloat, CGFloat))objc_msgSend)(
                (id)colorCls, S("colorWithRed:green:blue:alpha:"), 0.10, 0.55, 0.28, 0.90);
        } else if (g_mode == 1) {
            bg = ((id (*)(id, SEL, CGFloat, CGFloat, CGFloat, CGFloat))objc_msgSend)(
                (id)colorCls, S("colorWithRed:green:blue:alpha:"), 0.85, 0.52, 0.05, 0.92);
        } else {
            bg = ((id (*)(id, SEL, CGFloat, CGFloat, CGFloat, CGFloat))objc_msgSend)(
                (id)colorCls, S("colorWithRed:green:blue:alpha:"), 0.45, 0.45, 0.48, 0.85);
        }
    }
    if (bg) msg_id(g_button, "setBackgroundColor:", bg);
}

static void flashCloseButtonFeedback(const char *label) {
    if (!g_close_button) return;
    ((void (*)(id, SEL, id, NSUInteger))objc_msgSend)(g_close_button, S("setTitle:forState:"), nsstr(label), 0);
    Class colorCls = objc_getClass("UIColor");
    if (colorCls) {
        id bg = ((id (*)(id, SEL, CGFloat, CGFloat, CGFloat, CGFloat))objc_msgSend)(
            (id)colorCls, S("colorWithRed:green:blue:alpha:"), 0.15, 0.45, 0.85, 0.95);
        msg_id(g_close_button, "setBackgroundColor:", bg);
    }
}

static void restoreCloseButtonStyle(void) {
    if (!g_close_button) return;
    ((void (*)(id, SEL, id, NSUInteger))objc_msgSend)(g_close_button, S("setTitle:forState:"), nsstr("Close"), 0);
    Class colorCls = objc_getClass("UIColor");
    if (colorCls) {
        id bg = ((id (*)(id, SEL, CGFloat, CGFloat, CGFloat, CGFloat))objc_msgSend)(
            (id)colorCls, S("colorWithRed:green:blue:alpha:"), 0.78, 0.16, 0.22, 0.88);
        msg_id(g_close_button, "setBackgroundColor:", bg);
    }
}

static void dismissTopModal(void) {
    g_closeAttemptCount++;
    flashCloseButtonFeedback("Sent");
    dispatch_after_f(dispatch_time(0, (int64_t)(0.8 * NSEC_PER_SEC)), MAIN_QUEUE, NULL,
                     (void (*)(void *))restoreCloseButtonStyle);

    Class appCls = objc_getClass("UIApplication");
    if (!appCls) {
        snprintf(g_lastDismissInfo, sizeof(g_lastDismissInfo), "no UIApplication");
        return;
    }
    id app = msg0((id)appCls, "sharedApplication");
    if (!app) {
        snprintf(g_lastDismissInfo, sizeof(g_lastDismissInfo), "no app");
        return;
    }
    id windows = msg0(app, "windows");
    NSUInteger wcount = windows ? ((NSUInteger (*)(id, SEL))objc_msgSend)(windows, S("count")) : 0;

    id rootWin = keyWindow();
    id rootVC = rootWin ? msg0(rootWin, "rootViewController") : NULL_ID;
    id top = rootVC;
    while (top && msg0(top, "presentedViewController")) {
        top = msg0(top, "presentedViewController");
    }

    if (top && top != rootVC) {
        const char *tname = class_getName(object_getClass(top));
        ((void (*)(id, SEL, BOOL, id))objc_msgSend)(
            top, S("dismissViewControllerAnimated:completion:"), YES, NULL_ID);
        snprintf(g_lastDismissInfo, sizeof(g_lastDismissInfo), "dismissed %s", tname ? tname : "VC");
        return;
    }

    // Fallback: check secondary windows (e.g., alert/overlay windows)
    for (NSUInteger i = wcount; i > 0; i--) {
        id w = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(windows, S("objectAtIndex:"), i - 1);
        if (!w || w == rootWin) continue;
        const char *wname = class_getName(object_getClass(w));
        if (wname && strcmp(wname, "UITextEffectsWindow") == 0) continue;
        id wvc = msg0(w, "rootViewController");
        id wtop = wvc;
        while (wtop && msg0(wtop, "presentedViewController")) {
            wtop = msg0(wtop, "presentedViewController");
        }
        if (wtop && wtop != g_button) {
            const char *tname = class_getName(object_getClass(wtop));
            msg_void_bool(w, "setHidden:", YES);
            snprintf(g_lastDismissInfo, sizeof(g_lastDismissInfo), "hid win %s (%s)",
                     wname ? wname : "win", tname ? tname : "vc");
            return;
        }
    }

    const char *rname = rootVC ? class_getName(object_getClass(rootVC)) : "nil";
    snprintf(g_lastDismissInfo, sizeof(g_lastDismissInfo), "no modal (root=%s, wins=%lu)",
             rname ? rname : "nil", (unsigned long)wcount);
}

static void scanAndEnableButtons(id view, int depth, int *budget, long *enabledThisRun) {
    if (!view || depth > 24 || *budget <= 0) return;
    (*budget)--;
    if (view != g_button && view != g_close_button) {
        Class btnCls = objc_getClass("UIButton");
        if (btnCls && ((BOOL (*)(id, SEL, Class))objc_msgSend)(view, S("isKindOfClass:"), btnCls)) {
            BOOL isEnabled = msg_bool0(view, "isEnabled");
            if (!isEnabled) {
                msg_void_bool(view, "setEnabled:", YES);
                ((void (*)(id, SEL, CGFloat))objc_msgSend)(view, S("setAlpha:"), 1.0);
                (*enabledThisRun)++;
                g_enabledButtonsCount++;
            }
        }
    }
    id subviews = msg0(view, "subviews");
    if (!subviews) return;
    NSUInteger count = ((NSUInteger (*)(id, SEL))objc_msgSend)(subviews, S("count"));
    for (NSUInteger i = 0; i < count; i++) {
        id child = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(subviews, S("objectAtIndex:"), i);
        scanAndEnableButtons(child, depth + 1, budget, enabledThisRun);
        if (*budget <= 0) return;
    }
}

static void enableDisabledButtonsExperiment(void) {
    Class appCls = objc_getClass("UIApplication");
    if (!appCls) {
        snprintf(g_lastEnableInfo, sizeof(g_lastEnableInfo), "no UIApplication");
        return;
    }
    id app = msg0((id)appCls, "sharedApplication");
    id windows = app ? msg0(app, "windows") : NULL_ID;
    NSUInteger wcount = windows ? ((NSUInteger (*)(id, SEL))objc_msgSend)(windows, S("count")) : 0;
    long enabledThisRun = 0;
    int budget = 6000;
    for (NSUInteger i = 0; i < wcount; i++) {
        id w = ((id (*)(id, SEL, NSUInteger))objc_msgSend)(windows, S("objectAtIndex:"), i);
        if (!w) continue;
        const char *wname = class_getName(object_getClass(w));
        if (wname && strcmp(wname, "UITextEffectsWindow") == 0) continue;
        scanAndEnableButtons(w, 0, &budget, &enabledThisRun);
    }
    snprintf(g_lastEnableInfo, sizeof(g_lastEnableInfo), "enabled %ld (wins=%lu)",
             enabledThisRun, (unsigned long)wcount);
}

static void toggleCloseVisibility(void) __attribute__((unused));
static void toggleCloseVisibility(void) {
    g_closeVisible = g_closeVisible ? 0 : 1;
    if (g_close_button) {
        msg_void_bool(g_close_button, "setHidden:", g_closeVisible ? NO : YES);
    }
}

static void showDiagnostic(void) {
    Class alertCls = objc_getClass("UIAlertController");
    Class actCls = objc_getClass("UIAlertAction");
    if (!alertCls || !actCls) return;
    int installed = 0;
    int total = (int)(sizeof(g_hooks) / sizeof(g_hooks[0]));
    for (int i = 0; i < total; i++) {
        if (g_hooks[i].installed) installed++;
    }
    char buf[512];
    snprintf(buf, sizeof(buf),
             "Mode: %s (%d)\n"
             "Hooks installed: %d/%d\n"
             "Blocked interstitials: %ld\n"
             "Blocked banners: %ld\n"
             "AV hooks: %d\n"
             "Timer hooks: %d\n"
             "Close taps: %ld\n"
             "Last close: %s\n"
             "Close visible: %d\n"
             "Exp enabled total: %ld\n"
             "Last exp: %s\n"
             "[Close tap x2 in 1.2s = toggle Close]\n"
             "[Mode tap x3 in 1.5s = toggle Close]",
             modeLabel(g_mode), g_mode,
             installed, total, g_blockedInterstitial, g_blockedBanner,
             g_av_hooks_installed, g_timer_hooks_installed,
             g_closeAttemptCount, g_lastDismissInfo,
             g_closeVisible, g_enabledButtonsCount, g_lastEnableInfo);
    id alert = ((id (*)(id, SEL, id, id, NSInteger))objc_msgSend)(
        (id)alertCls, S("alertControllerWithTitle:message:preferredStyle:"),
        nsstr("NoForcedAds"), nsstr(buf), 1);
    if (!alert) return;
    id ok = ((id (*)(id, SEL, id, NSInteger, id))objc_msgSend)(
        (id)actCls, S("actionWithTitle:style:handler:"), nsstr("OK"), 0, NULL_ID);
    if (ok) msg_id(alert, "addAction:", ok);
    id win = keyWindow();
    id vc = win ? msg0(win, "rootViewController") : NULL_ID;
    while (vc && msg0(vc, "presentedViewController")) {
        vc = msg0(vc, "presentedViewController");
    }
    if (vc) {
        ((void (*)(id, SEL, id, BOOL, id))objc_msgSend)(
            vc, S("presentViewController:animated:completion:"), alert, YES, NULL_ID);
    }
}

static double g_lastToggleSec = 0.0;
static int g_toggleStreak = 0;

static double g_lastInteractSec = 0.0;
static const double kIdleFadeSec = 3.0;
static const CGFloat kIdleAlpha = 0.25;

static double nfaNowSec(void) {
    Class dateCls = objc_getClass("NSDate");
    if (!dateCls) return 0.0;
    id nowObj = msg0((id)dateCls, "date");
    if (!nowObj) return 0.0;
    return ((double (*)(id, SEL))objc_msgSend)(nowObj, S("timeIntervalSinceReferenceDate"));
}

static void setOverlayAlpha(CGFloat alpha) {
    if (g_button) {
        ((void (*)(id, SEL, CGFloat))objc_msgSend)(g_button, S("setAlpha:"), alpha);
    }
    if (g_close_button) {
        ((void (*)(id, SEL, CGFloat))objc_msgSend)(g_close_button, S("setAlpha:"), alpha);
    }
}

static void markOverlayActive(void) {
    g_lastInteractSec = nfaNowSec();
    setOverlayAlpha(1.0);
}

static void updateOverlayFade(void) {
    double now = nfaNowSec();
    if (g_lastInteractSec <= 0.0) {
        g_lastInteractSec = now;
        return;
    }
    if ((now - g_lastInteractSec) >= kIdleFadeSec) {
        setOverlayAlpha(kIdleAlpha);
    }
}

static void nfaCloseModal(id self, SEL _cmd, id sender) {
    (void)self; (void)_cmd; (void)sender;
    markOverlayActive();
    dismissTopModal();
}

static void nfaToggle(id self, SEL _cmd, id sender) {
    (void)self; (void)_cmd; (void)sender;
    markOverlayActive();
    double now = nfaNowSec();
    if (g_lastToggleSec > 0.0 && (now - g_lastToggleSec) < 1.5) {
        g_toggleStreak++;
    } else {
        g_toggleStreak = 1;
    }
    g_lastToggleSec = now;

    g_mode = (g_mode + 1) % 3;
    saveState();
    updateButtonTitle();
    id win = keyWindow();
    if (win) {
        int budget = 3000;
        scanView(win, 0, &budget);
    }
    if (g_toggleStreak >= 3) {
        g_toggleStreak = 0;
        g_closeVisible = g_closeVisible ? 0 : 1;
        if (g_closeVisible) {
            enableDisabledButtonsExperiment();
        }
        restoreCloseButtonStyle();
        if (g_close_button) {
            msg_void_bool(g_close_button, "setHidden:", g_closeVisible ? NO : YES);
        }
    }
}

static void panView(id target, id gesture) {
    if (!target || !gesture) return;
    markOverlayActive();
    id superview = msg0(target, "superview");
    if (!superview) return;
    CGPoint tr = ((CGPoint (*)(id, SEL, id))objc_msgSend)(gesture, S("translationInView:"), superview);
    CGRect fr = ((CGRect (*)(id, SEL))objc_msgSend)(target, S("frame"));
    CGRect b = ((CGRect (*)(id, SEL))objc_msgSend)(superview, S("bounds"));
    fr.origin.x += tr.x;
    fr.origin.y += tr.y;
    if (fr.origin.x < 0) fr.origin.x = 0;
    if (fr.origin.y < 0) fr.origin.y = 0;
    if (fr.origin.x + fr.size.width > b.size.width) fr.origin.x = b.size.width - fr.size.width;
    if (fr.origin.y + fr.size.height > b.size.height) fr.origin.y = b.size.height - fr.size.height;
    ((void (*)(id, SEL, CGRect))objc_msgSend)(target, S("setFrame:"), fr);
    ((void (*)(id, SEL, CGPoint, id))objc_msgSend)(gesture, S("setTranslation:inView:"), (CGPoint){0, 0}, superview);
}

static void nfaPan(id self, SEL _cmd, id gesture) {
    (void)self; (void)_cmd;
    panView(g_button, gesture);
}

static void nfaClosePan(id self, SEL _cmd, id gesture) {
    (void)self; (void)_cmd;
    panView(g_close_button, gesture);
}

static void nfaLongPress(id self, SEL _cmd, id gesture) {
    (void)self; (void)_cmd;
    if (!gesture) return;
    markOverlayActive();
    NSInteger st = ((NSInteger (*)(id, SEL))objc_msgSend)(gesture, S("state"));
    if (st == 1) { // UIGestureRecognizerStateBegan
        showDiagnostic();
    }
}

static void ensureOverlay(void) {
    Class buttonCls = objc_getClass("UIButton");
    if (!buttonCls) return;
    id window = keyWindow();
    if (!window) return;

    if (!g_buttonClass) {
        g_buttonClass = objc_allocateClassPair(buttonCls, "NFAOverlayButton", 0);
        if (!g_buttonClass) return;
        class_addMethod(g_buttonClass, S("nfaToggle:"), (IMP)nfaToggle, "v@:@");
        class_addMethod(g_buttonClass, S("nfaPan:"), (IMP)nfaPan, "v@:@");
        class_addMethod(g_buttonClass, S("nfaLongPress:"), (IMP)nfaLongPress, "v@:@");
        class_addMethod(g_buttonClass, S("nfaCloseModal:"), (IMP)nfaCloseModal, "v@:@");
        class_addMethod(g_buttonClass, S("nfaClosePan:"), (IMP)nfaClosePan, "v@:@");
        objc_registerClassPair(g_buttonClass);
    }

    int createdAny = 0;

    if (!g_button) {
        g_button = ((id (*)(id, SEL, NSInteger))objc_msgSend)((id)g_buttonClass, S("buttonWithType:"), 0);
        if (!g_button) return;
        msg0(g_button, "retain");
        CGRect bounds = ((CGRect (*)(id, SEL))objc_msgSend)(window, S("bounds"));
        CGRect frame = {{bounds.size.width - 92, 54}, {84, 32}};
        ((void (*)(id, SEL, CGRect))objc_msgSend)(g_button, S("setFrame:"), frame);
        Class colorCls = objc_getClass("UIColor");
        if (colorCls) {
            id bg = ((id (*)(id, SEL, CGFloat, CGFloat, CGFloat, CGFloat))objc_msgSend)(
                (id)colorCls, S("colorWithRed:green:blue:alpha:"), 0.10, 0.10, 0.12, 0.72);
            msg_id(g_button, "setBackgroundColor:", bg);
            id white = msg0((id)colorCls, "whiteColor");
            ((void (*)(id, SEL, id, NSUInteger))objc_msgSend)(
                g_button, S("setTitleColor:forState:"), white, 0);
        }
        id layer = msg0(g_button, "layer");
        if (layer) {
            ((void (*)(id, SEL, CGFloat))objc_msgSend)(layer, S("setCornerRadius:"), 16.0);
            msg_void_bool(layer, "setMasksToBounds:", YES);
        }
        id titleLabel = msg0(g_button, "titleLabel");
        if (titleLabel) {
            Class fontCls = objc_getClass("UIFont");
            if (fontCls) {
                id font = ((id (*)(id, SEL, CGFloat))objc_msgSend)(
                    (id)fontCls, S("boldSystemFontOfSize:"), 13.0);
                msg_id(titleLabel, "setFont:", font);
            }
        }
        ((void (*)(id, SEL, id, SEL, NSUInteger))objc_msgSend)(
            g_button, S("addTarget:action:forControlEvents:"),
            g_button, S("nfaToggle:"), (NSUInteger)(1 << 6));  // TouchUpInside

        Class panCls = objc_getClass("UIPanGestureRecognizer");
        if (panCls) {
            id pan = ((id (*)(id, SEL, id, SEL))objc_msgSend)(
                msg0((id)panCls, "alloc"), S("initWithTarget:action:"), g_button, S("nfaPan:"));
            if (pan) {
                msg_id(g_button, "addGestureRecognizer:", pan);
                msg0(pan, "release");
            }
        }
        Class longCls = objc_getClass("UILongPressGestureRecognizer");
        if (longCls) {
            id lp = ((id (*)(id, SEL, id, SEL))objc_msgSend)(
                msg0((id)longCls, "alloc"), S("initWithTarget:action:"), g_button, S("nfaLongPress:"));
            if (lp) {
                ((void (*)(id, SEL, double))objc_msgSend)(lp, S("setMinimumPressDuration:"), 0.6);
                msg_id(g_button, "addGestureRecognizer:", lp);
                msg0(lp, "release");
            }
        }
        updateButtonTitle();
        createdAny = 1;
    }

    id superview = msg0(g_button, "superview");
    if (superview != window) {
        if (superview) msg0(g_button, "removeFromSuperview");
        msg_id(window, "addSubview:", g_button);
    }
    msg_id(window, "bringSubviewToFront:", g_button);

    if (!g_close_button) {
        g_close_button = ((id (*)(id, SEL, NSInteger))objc_msgSend)((id)g_buttonClass, S("buttonWithType:"), 0);
        if (g_close_button) {
            msg0(g_close_button, "retain");
            CGRect bounds = ((CGRect (*)(id, SEL))objc_msgSend)(window, S("bounds"));
            CGRect cframe = {{bounds.size.width - 92, 92}, {84, 28}};
            ((void (*)(id, SEL, CGRect))objc_msgSend)(g_close_button, S("setFrame:"), cframe);
            Class colorCls = objc_getClass("UIColor");
            if (colorCls) {
                id bg = ((id (*)(id, SEL, CGFloat, CGFloat, CGFloat, CGFloat))objc_msgSend)(
                    (id)colorCls, S("colorWithRed:green:blue:alpha:"), 0.78, 0.16, 0.22, 0.88);
                msg_id(g_close_button, "setBackgroundColor:", bg);
                id white = msg0((id)colorCls, "whiteColor");
                ((void (*)(id, SEL, id, NSUInteger))objc_msgSend)(
                    g_close_button, S("setTitleColor:forState:"), white, 0);
            }
            id layer = msg0(g_close_button, "layer");
            if (layer) {
                ((void (*)(id, SEL, CGFloat))objc_msgSend)(layer, S("setCornerRadius:"), 14.0);
                msg_void_bool(layer, "setMasksToBounds:", YES);
            }
            id titleLabel = msg0(g_close_button, "titleLabel");
            if (titleLabel) {
                Class fontCls = objc_getClass("UIFont");
                if (fontCls) {
                    id font = ((id (*)(id, SEL, CGFloat))objc_msgSend)(
                        (id)fontCls, S("boldSystemFontOfSize:"), 12.0);
                    msg_id(titleLabel, "setFont:", font);
                }
            }
            ((void (*)(id, SEL, id, NSUInteger))objc_msgSend)(
                g_close_button, S("setTitle:forState:"), nsstr("Close"), 0);
            ((void (*)(id, SEL, id, SEL, NSUInteger))objc_msgSend)(
                g_close_button, S("addTarget:action:forControlEvents:"),
                g_close_button, S("nfaCloseModal:"), (NSUInteger)(1 << 6));
            Class panCls2 = objc_getClass("UIPanGestureRecognizer");
            if (panCls2) {
                id pan2 = ((id (*)(id, SEL, id, SEL))objc_msgSend)(
                    msg0((id)panCls2, "alloc"), S("initWithTarget:action:"), g_close_button, S("nfaClosePan:"));
                if (pan2) {
                    msg_id(g_close_button, "addGestureRecognizer:", pan2);
                    msg0(pan2, "release");
                }
            }
            createdAny = 1;
        }
    }
    if (g_close_button) {
        id csv = msg0(g_close_button, "superview");
        if (csv != window) {
            if (csv) msg0(g_close_button, "removeFromSuperview");
            msg_id(window, "addSubview:", g_close_button);
        }
        msg_void_bool(g_close_button, "setHidden:", g_closeVisible ? NO : YES);
        msg_id(window, "bringSubviewToFront:", g_close_button);
    }

    if (createdAny) {
        markOverlayActive();
    }
}

// ---- periodic tick ----
static void tick(void *ctx) {
    (void)ctx;
    loadState();
    installHooks();
    installAVSpeedHooks();
    installTimerSpeedHooks();
    ensureOverlay();
    updateOverlayFade();
    id window = keyWindow();
    if (window) {
        int budget = 3000;
        scanView(window, 0, &budget);
    }
    dispatch_after_f(dispatch_time(0, 2 * NSEC_PER_SEC), MAIN_QUEUE, NULL, tick);
}

__attribute__((constructor))
static void NoForcedAdsInit(void) {
    // Keep the constructor minimal: touching NSUserDefaults or swizzling
    // methods during dyld initialization can crash some host apps.
    // Everything else runs on the first tick, after launch.
    dispatch_after_f(dispatch_time(0, NSEC_PER_SEC / 2), MAIN_QUEUE, NULL, tick);
}
