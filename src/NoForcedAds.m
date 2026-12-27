// NoForcedAds 0.2.0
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
void objc_release(id obj);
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
static int g_enabled = 1;          // blocking ON by default
static int g_stateLoaded = 0;
static long g_blockedInterstitial = 0;
static long g_blockedBanner = 0;
static id g_button = NULL_ID;
static Class g_buttonClass = NULL;

static void loadState(void) {
    if (g_stateLoaded) return;
    Class defaultsCls = objc_getClass("NSUserDefaults");
    if (!defaultsCls) return;
    id defaults = msg0((id)defaultsCls, "standardUserDefaults");
    if (!defaults) return;
    id key = nsstr("NoForcedAdsEnabled");
    id value = msg_id(defaults, "objectForKey:", key);
    if (value) {
        g_enabled = ((BOOL (*)(id, SEL, id))objc_msgSend)(defaults, S("boolForKey:"), key) ? 1 : 0;
    }
    g_stateLoaded = 1;
}

static void saveState(void) {
    Class defaultsCls = objc_getClass("NSUserDefaults");
    if (!defaultsCls) return;
    id defaults = msg0((id)defaultsCls, "standardUserDefaults");
    if (!defaults) return;
    ((void (*)(id, SEL, BOOL, id))objc_msgSend)(defaults, S("setBool:forKey:"),
                                                g_enabled ? YES : NO, nsstr("NoForcedAdsEnabled"));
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
typedef struct { GADCompletion completion; } GADFailContext;
static void gadFailWork(void *ctx) {
    GADFailContext *c = (GADFailContext *)ctx;
    if (c->completion) {
        c->completion(NULL_ID, makeError());
        Block_release(c->completion);
    }
    free(c);
}
static void hook_gad_load(id self, SEL _cmd, id adUnitID, id request, GADCompletion completion) {
    if (!g_enabled) {
        IMP orig = origFor("GADInterstitialAd", "loadWithAdUnitID:request:completionHandler:");
        if (orig) ((void (*)(id, SEL, id, id, GADCompletion))orig)(self, _cmd, adUnitID, request, completion);
        return;
    }
    g_blockedInterstitial++;
    if (completion) {
        GADFailContext *c = (GADFailContext *)malloc(sizeof(GADFailContext));
        c->completion = (GADCompletion)Block_copy(completion);
        dispatch_after_f(dispatch_time(0, NSEC_PER_SEC / 10), MAIN_QUEUE, c, gadFailWork);
    }
}

// GADInterstitialAd -presentFromRootViewController: (backstop)
static void hook_gad_present(id self, SEL _cmd, id rootVC) {
    if (!g_enabled) {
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
        if (!g_enabled) {                                                                      \
            IMP orig = origFor(className, selName);                                            \
            if (orig) ((void (*)(id, SEL))orig)(self, _cmd);                                   \
            return;                                                                            \
        }                                                                                      \
        counter++;                                                                             \
    }
#define DEFINE_SUPPRESS1(name, className, selName, counter)                                    \
    static void name(id self, SEL _cmd, id arg) {                                              \
        if (!g_enabled) {                                                                      \
            IMP orig = origFor(className, selName);                                            \
            if (orig) ((void (*)(id, SEL, id))orig)(self, _cmd, arg);                          \
            return;                                                                            \
        }                                                                                      \
        counter++;                                                                             \
    }
#define DEFINE_SUPPRESS2(name, className, selName, counter)                                    \
    static void name(id self, SEL _cmd, id a, id b) {                                          \
        if (!g_enabled) {                                                                      \
            IMP orig = origFor(className, selName);                                            \
            if (orig) ((void (*)(id, SEL, id, id))orig)(self, _cmd, a, b);                     \
            return;                                                                            \
        }                                                                                      \
        counter++;                                                                             \
    }
#define DEFINE_BANNER_LOAD(name, className, selName)                                           \
    static void name(id self, SEL _cmd) {                                                      \
        if (!g_enabled) {                                                                      \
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
    if (!g_enabled) {
        IMP orig = origFor("GADBannerView", "loadRequest:");
        if (orig) ((void (*)(id, SEL, id))orig)(self, _cmd, request);
        return;
    }
    g_blockedBanner++;
    msg_void_bool(self, "setHidden:", YES);
}


// ---- newer SDKs / formats (0.2.0) ----
// Completion-handler load suppression shared by AdMob App Open and Pangle:
// completion(ad, error) is called back with an error, like a no-fill.
#define DEFINE_LOAD_FAIL3(name, className, selName)                                            \
    static void name(id self, SEL _cmd, id a, id b, GADCompletion completion) {                \
        if (!g_enabled) {                                                                      \
            IMP orig = origFor(className, selName);                                            \
            if (orig) ((void (*)(id, SEL, id, id, GADCompletion))orig)(self, _cmd, a, b, completion); \
            return;                                                                            \
        }                                                                                      \
        g_blockedInterstitial++;                                                               \
        if (completion) {                                                                      \
            GADFailContext *c = (GADFailContext *)malloc(sizeof(GADFailContext));              \
            c->completion = (GADCompletion)Block_copy(completion);                             \
            dispatch_after_f(dispatch_time(0, NSEC_PER_SEC / 10), MAIN_QUEUE, c, gadFailWork); \
        }                                                                                      \
    }
// Present suppression that notifies the delegate it failed / was dismissed,
// so games waiting on a close callback can move on.
#define DEFINE_PRESENT_FAIL(name, className, selName, delegateSel, failSel)                    \
    static void name(id self, SEL _cmd, id rootVC) {                                           \
        if (!g_enabled) {                                                                      \
            IMP orig = origFor(className, selName);                                            \
            if (orig) ((void (*)(id, SEL, id))orig)(self, _cmd, rootVC);                      \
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
// ---- Delayed Rewarded Bypass (0.3s reward -> 0.5s dismiss) ----
typedef struct {
    id ad;
    void (^rewardBlock)(void);
} GADRewardCtx;

static void gadDismissWork(void *ptr) {
    GADRewardCtx *c = (GADRewardCtx *)ptr;
    id delegate = NULL_ID;
    if (c->ad && ((BOOL (*)(id, SEL, SEL))objc_msgSend)(c->ad, S("respondsToSelector:"), S("fullScreenContentDelegate"))) {
        delegate = msg0(c->ad, "fullScreenContentDelegate");
    }
    SEL dismissSel = S("adDidDismissFullScreenContent:");
    if (delegate && ((BOOL (*)(id, SEL, SEL))objc_msgSend)(delegate, S("respondsToSelector:"), dismissSel)) {
        ((void (*)(id, SEL, id))objc_msgSend)(delegate, dismissSel, c->ad);
    }
    if (c->ad) {
        ((void (*)(id, SEL))objc_msgSend)(c->ad, S("release"));
    }
    free(c);
}

static void gadRewardWork(void *ptr) {
    GADRewardCtx *c = (GADRewardCtx *)ptr;
    if (c->rewardBlock) {
        c->rewardBlock();
        Block_release(c->rewardBlock);
        c->rewardBlock = NULL;
    }
    dispatch_after_f(dispatch_time(0, NSEC_PER_SEC / 5), MAIN_QUEUE, c, gadDismissWork);
}

static void gad_reward_complete(id self, id rewardHandler) {
    g_blockedInterstitial++;
    GADRewardCtx *c = (GADRewardCtx *)malloc(sizeof(GADRewardCtx));
    c->ad = self ? msg0(self, "retain") : NULL_ID;
    c->rewardBlock = rewardHandler ? (void (^)(void))Block_copy(rewardHandler) : NULL;
    dispatch_after_f(dispatch_time(0, (NSEC_PER_SEC * 3) / 10), MAIN_QUEUE, c, gadRewardWork);
}

static void hook_gad_rewarded_present(id self, SEL _cmd, id rootVC, id rewardHandler) {
    if (!g_enabled) {
        IMP orig = origFor("GADRewardedAd", "presentFromRootViewController:userDidEarnRewardHandler:");
        if (orig) ((void (*)(id, SEL, id, id))orig)(self, _cmd, rootVC, rewardHandler);
        return;
    }
    gad_reward_complete(self, rewardHandler);
}

static void hook_gad_rewarded_inter_present(id self, SEL _cmd, id rootVC, id rewardHandler) {
    if (!g_enabled) {
        IMP orig = origFor("GADRewardedInterstitialAd", "presentFromRootViewController:userDidEarnRewardHandler:");
        if (orig) ((void (*)(id, SEL, id, id))orig)(self, _cmd, rootVC, rewardHandler);
        return;
    }
    gad_reward_complete(self, rewardHandler);
}

typedef struct {
    id ad;
} MARewardCtx;

static void maDismissWork(void *ptr) {
    MARewardCtx *c = (MARewardCtx *)ptr;
    if (c->ad) {
        id delegate = NULL_ID;
        if (((BOOL (*)(id, SEL, SEL))objc_msgSend)(c->ad, S("respondsToSelector:"), S("delegate"))) {
            delegate = msg0(c->ad, "delegate");
        }
        SEL hideSel = S("didHideAd:");
        if (delegate && ((BOOL (*)(id, SEL, SEL))objc_msgSend)(delegate, S("respondsToSelector:"), hideSel)) {
            ((void (*)(id, SEL, id))objc_msgSend)(delegate, hideSel, c->ad);
        }
        ((void (*)(id, SEL))objc_msgSend)(c->ad, S("release"));
    }
    free(c);
}

static void maRewardWork(void *ptr) {
    MARewardCtx *c = (MARewardCtx *)ptr;
    if (c->ad) {
        id delegate = NULL_ID;
        if (((BOOL (*)(id, SEL, SEL))objc_msgSend)(c->ad, S("respondsToSelector:"), S("delegate"))) {
            delegate = msg0(c->ad, "delegate");
        }
        SEL rewardSel = S("didRewardUserForAd:withReward:");
        if (delegate && ((BOOL (*)(id, SEL, SEL))objc_msgSend)(delegate, S("respondsToSelector:"), rewardSel)) {
            ((void (*)(id, SEL, id, id))objc_msgSend)(delegate, rewardSel, c->ad, NULL_ID);
        }
    }
    dispatch_after_f(dispatch_time(0, NSEC_PER_SEC / 5), MAIN_QUEUE, c, maDismissWork);
}

static void trigger_ma_reward_callbacks(id self) {
    g_blockedInterstitial++;
    MARewardCtx *c = (MARewardCtx *)malloc(sizeof(MARewardCtx));
    c->ad = self ? msg0(self, "retain") : NULL_ID;
    dispatch_after_f(dispatch_time(0, (NSEC_PER_SEC * 3) / 10), MAIN_QUEUE, c, maRewardWork);
}

static void hook_ma_rewarded_show(id self, SEL _cmd) {
    if (!g_enabled) {
        IMP orig = origFor("MARewardedAd", "showAd");
        if (orig) ((void (*)(id, SEL))orig)(self, _cmd);
        return;
    }
    trigger_ma_reward_callbacks(self);
}

static void hook_ma_rewarded_show_p(id self, SEL _cmd, id placement) {
    if (!g_enabled) {
        IMP orig = origFor("MARewardedAd", "showAdForPlacement:");
        if (orig) ((void (*)(id, SEL, id))orig)(self, _cmd, placement);
        return;
    }
    trigger_ma_reward_callbacks(self);
}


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
            {"GADRewardedAd", "presentFromRootViewController:userDidEarnRewardHandler:", 0, (IMP)hook_gad_rewarded_present, NULL, 0},
            {"GADRewardedInterstitialAd", "presentFromRootViewController:userDidEarnRewardHandler:", 0, (IMP)hook_gad_rewarded_inter_present, NULL, 0},
            {"MARewardedAd", "showAd", 0, (IMP)hook_ma_rewarded_show, NULL, 0},
            {"MARewardedAd", "showAdForPlacement:", 0, (IMP)hook_ma_rewarded_show_p, NULL, 0},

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
        // Adding the replacement as an override on this exact class keeps a
        // shared superclass implementation (e.g. rewarded sibling classes)
        // untouched. If the method is defined directly on the class,
        // class_addMethod fails and we swap the implementation instead.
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

static void scanView(id view, int depth, int *budget) {
    if (!view || depth > 12 || *budget <= 0) return;
    (*budget)--;
    if (view != g_button) {
        const char *name = class_getName(object_getClass(view));
        if (name && isBannerClass(name)) {
            BOOL hidden = msg_bool0(view, "isHidden");
            if (g_enabled && !hidden) {
                msg_void_bool(view, "setHidden:", YES);
                g_blockedBanner++;
            } else if (!g_enabled && hidden) {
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

static void updateButtonTitle(void) {
    if (!g_button) return;
    // Label shows the suppression state: 抑制中 = blocking, 抑制OFF = allowed.
    id title = nsstr(g_enabled ? "\xe6\x8a\x91\xe5\x88\xb6\xe4\xb8\xad" : "\xe6\x8a\x91\xe5\x88\xb6OFF");
    ((void (*)(id, SEL, id, NSUInteger))objc_msgSend)(g_button, S("setTitle:forState:"), title, 0);
}

static void nfaToggle(id self, SEL _cmd, id sender) {
    (void)self; (void)_cmd; (void)sender;
    g_enabled = g_enabled ? 0 : 1;
    saveState();
    updateButtonTitle();
    id window = keyWindow();
    if (window) {
        int budget = 3000;
        scanView(window, 0, &budget);
    }
}

static void nfaPan(id self, SEL _cmd, id gesture) {
    (void)_cmd;
    id superview = msg0(self, "superview");
    if (!superview) return;
    CGPoint translation = ((CGPoint (*)(id, SEL, id))objc_msgSend)(gesture, S("translationInView:"), superview);
    CGPoint center = ((CGPoint (*)(id, SEL))objc_msgSend)(self, S("center"));
    center.x += translation.x;
    center.y += translation.y;
    ((void (*)(id, SEL, CGPoint))objc_msgSend)(self, S("setCenter:"), center);
    CGPoint zero = {0, 0};
    ((void (*)(id, SEL, CGPoint, id))objc_msgSend)(gesture, S("setTranslation:inView:"), zero, superview);
}

static void showDiagnostic(void) {
    id window = keyWindow();
    if (!window) return;
    id rootVC = msg0(window, "rootViewController");
    if (!rootVC) return;
    id presented = msg0(rootVC, "presentedViewController");
    int guard = 0;
    while (presented && guard++ < 8) {
        rootVC = presented;
        presented = msg0(rootVC, "presentedViewController");
    }

    static const char *detect[] = {
        "GADInterstitialAd", "GADBannerView", "MAInterstitialAd", "MAAdView",
        "IronSource", "LPMInterstitialAd", "FBInterstitialAd", "FBAdView",
        "ANInterstitialAd", "UnityAds", "GADAppOpenAd", "MAAppOpenAd",
        "PAGLInterstitialAd", "PAGLAppOpenAd", "CHBInterstitial",
        "IMInterstitial", "NADInterstitial", "MTGSDK", "VungleSDK", NULL
    };
    static const char *rewarded[] = {
        "GADRewardedAd", "MARewardedAd", "LPMRewardedAd",
        "PAGRewardedAd", "CHBRewarded", "GADRewardedInterstitialAd", NULL
    };

    char buf[1600];
    int off = 0;
    off += snprintf(buf + off, sizeof(buf) - off,
                    "NoForcedAds 0.2.0\n\xe5\xba\x83\xe5\x91\x8a\xe6\x8a\x91\xe5\x88\xb6: %s\n"
                    "\xe6\xad\xa2\xe3\x82\x81\xe3\x81\x9f\xe5\x85\xa8\xe7\x94\xbb\xe9\x9d\xa2: %ld / "
                    "\xe3\x83\x90\xe3\x83\x8a\xe3\x83\xbc: %ld\n\n"
                    "\xe6\xa4\x9c\xe5\x87\xba\xe3\x81\x97\xe3\x81\x9fSDK:\n",
                    g_enabled ? "ON" : "OFF", g_blockedInterstitial, g_blockedBanner);
    int found = 0;
    for (int i = 0; detect[i]; i++) {
        if (objc_getClass(detect[i])) {
            off += snprintf(buf + off, sizeof(buf) - off, "  %s\n", detect[i]);
            found++;
        }
    }
    if (!found) {
        off += snprintf(buf + off, sizeof(buf) - off,
                        "  (\xe3\x81\xaa\xe3\x81\x97)\n");
    }
    off += snprintf(buf + off, sizeof(buf) - off,
                    "\n\xe5\xa0\xb1\xe9\x85\xac\xe5\xba\x83\xe5\x91\x8a(\xe8\xa7\xa6\xe3\x82\x8c\xe3\x81\xa6\xe3\x81\x84\xe3\x81\xaa\xe3\x81\x84):\n");
    int foundR = 0;
    for (int i = 0; rewarded[i]; i++) {
        if (objc_getClass(rewarded[i])) {
            off += snprintf(buf + off, sizeof(buf) - off, "  %s\n", rewarded[i]);
            foundR++;
        }
    }
    if (!foundR) {
        off += snprintf(buf + off, sizeof(buf) - off, "  (\xe3\x81\xaa\xe3\x81\x97)\n");
    }
    int installed = 0;
    for (int i = 0; i < g_hookCount; i++) if (g_hooks[i].installed) installed++;
    off += snprintf(buf + off, sizeof(buf) - off,
                    "\n\xe3\x83\x95\xe3\x83\x83\xe3\x82\xaf: %d/%d",
                    installed, g_hookCount);
    Class alertCls = objc_getClass("UIAlertController");
    Class actionCls = objc_getClass("UIAlertAction");
    if (!alertCls || !actionCls) return;
    id alert = ((id (*)(id, SEL, id, id, NSInteger))objc_msgSend)(
        (id)alertCls, S("alertControllerWithTitle:message:preferredStyle:"),
        nsstr("NoForcedAds"), nsstr(buf), 1);
    id ok = ((id (*)(id, SEL, id, NSInteger, id))objc_msgSend)(
        (id)actionCls, S("actionWithTitle:style:handler:"), nsstr("OK"), 0, NULL_ID);
    msg_id(alert, "addAction:", ok);
    ((void (*)(id, SEL, id, BOOL, id))objc_msgSend)(
        rootVC, S("presentViewController:animated:completion:"), alert, YES, NULL_ID);
}

static void nfaLongPress(id self, SEL _cmd, id gesture) {
    (void)self; (void)_cmd;
    NSInteger state = ((NSInteger (*)(id, SEL))objc_msgSend)(gesture, S("state"));
    if (state == 1) showDiagnostic();  // UIGestureRecognizerStateBegan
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
        objc_registerClassPair(g_buttonClass);
    }

    if (!g_button) {
        g_button = ((id (*)(id, SEL, NSInteger))objc_msgSend)((id)g_buttonClass, S("buttonWithType:"), 0);
        if (!g_button) return;
        objc_retain(g_button);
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
            if (pan) msg_id(g_button, "addGestureRecognizer:", pan);
        }
        Class longCls = objc_getClass("UILongPressGestureRecognizer");
        if (longCls) {
            id lp = ((id (*)(id, SEL, id, SEL))objc_msgSend)(
                msg0((id)longCls, "alloc"), S("initWithTarget:action:"), g_button, S("nfaLongPress:"));
            if (lp) {
                ((void (*)(id, SEL, double))objc_msgSend)(lp, S("setMinimumPressDuration:"), 0.6);
                msg_id(g_button, "addGestureRecognizer:", lp);
            }
        }
        updateButtonTitle();
    }

    id superview = msg0(g_button, "superview");
    if (superview != window) {
        if (superview) msg0(g_button, "removeFromSuperview");
        msg_id(window, "addSubview:", g_button);
    }
    msg_id(window, "bringSubviewToFront:", g_button);
}

// ---- periodic tick ----
static void tick(void *ctx) {
    (void)ctx;
    loadState();
    installHooks();
    ensureOverlay();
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
