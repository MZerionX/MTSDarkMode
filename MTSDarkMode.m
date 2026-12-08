//
// MTSDarkMode.m (v4)
// Dark Mode + Liquid Glass Navigation + Sideload Keychain/AppGroup Fix
// for "Мой МТС (Беларусь)" (by.mts.mymts, v3.6.0, Flutter 3.38 / Impeller)
//
// Zero external dependencies (no Substrate / ElleKit / Theos required).
// Works with LCSign, ESign, Feather, Sideloadly, AltStore, SideStore,
// TrollStore, TrollFools, LiveContainer, and jailbreaks.
//
// Features (v4):
//   - Built-in automatic sideload fix for errSecMissingEntitlement (-34018) on
//     re-signed IPAs (hardcoded N5NX4355DU.by.mts.mymts.keychain in .env.prod
//     and Runner.KeychainService), using 3 layered zero-crash hooks:
//       1) DYLD_INTERPOSE (__DATA,__interpose, S_INTERPOSING) for SecItem*
//       2) Pure ObjC hook on SwiftFlutterSecureStoragePlugin (dlopen/LoadControl safe)
//       3) Guarded vm_protect(VM_PROT_COPY) GOT rebind on app-bundle images
//   - Sandbox fallback for NSFileManager containerURLForSecurityApplicationGroupIdentifier:.
//   - Triple-layer dark in-app MTS splash screen:
//       1) UIImage imageNamed:* hooks (LaunchBackground -> solid #101011/#000000,
//          BrandingImage -> light #C8CCD2, LaunchImage red MTS logo untouched)
//       2) FlutterViewController splash hooks (splashScreenFromStoryboard:,
//          loadDefaultSplashScreenView, installSplashScreenViewIfNecessary,
//          setSplashScreenView:, viewDidLoad, viewWillAppear:)
//       3) Smooth dark native transition cover while async Metal compiles (max 1.2s)
//   - Optional Liquid Glass navigation ("Стекло навигации"):
//       - Floating frosted/refractive glass capsule over Flutter's BottomNavigationBar
//         (works in BOTH dark and light themes; keeps icons & Cyrillic text razor-sharp;
//         auto-hides while keyboard is open or on full-bleed screens)
//       - Subtle top status-bar frosted sheen
//       - Native iOS 26 UIGlassEffect (UIBlurEffect fallback on iOS 15-25) on
//         MTSMoneyBY navigation/tab bars and on the floating gear button
//   - Fixed status bar visibility in BOTH dark (UIStatusBarStyleLightContent) and
//     light (UIStatusBarStyleDarkContent) modes, including system-dark + tweak-light.
//   - Double-tap 1-finger gesture to open settings + draggable floating glass gear button
//     (tap = settings, long-press = quick dark/light toggle, edge snap, auto-dim).
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <Metal/Metal.h>
#import <WebKit/WebKit.h>
#import <Security/Security.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <os/lock.h>
#import <stdatomic.h>

#include <dlfcn.h>
#include <mach/mach.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <stdlib.h>
#include <string.h>

#if __has_include("MTSDarkShaderGen.h")
#include "MTSDarkShaderGen.h"
#endif

#pragma mark - Settings & State

typedef NS_ENUM(NSInteger, MTSDarkThemeMode) {
    MTSDarkThemeModeAuto  = 0, // Follow iOS system appearance
    MTSDarkThemeModeDark  = 1, // Always dark
    MTSDarkThemeModeLight = 2, // Always light (bypass)
};

typedef NS_ENUM(uint32_t, MTSDarkStyle) {
    MTSDarkStyleGraphite = 0, // Soft dark graphite (#101010 / #252628)
    MTSDarkStyleOLED     = 1, // Pure OLED black (#000000 / #141417)
    MTSDarkStyleClassic  = 2, // Classic HSL lightness invert
};

typedef NS_ENUM(NSInteger, MTSSplashImgKind) {
    MTSSplashImgKeep         = 0, // Colored logo (e.g. red MTS LaunchImage)
    MTSSplashImgSolidWhiteBg = 1, // Solid opaque white background (LaunchBackground)
    MTSSplashImgDarkMono     = 2, // Dark monochrome text/mark on transparent (BrandingImage)
};

typedef struct {
    uint32_t style;        // 0 = Graphite, 1 = OLED Black, 2 = Classic HSL Invert
    uint32_t isLinear;     // 1 = *_sRGB / RGBA16Float, 0 = gamma sRGB / XR
    uint32_t darkActive;   // 1 = dark inversion enabled, 0 = light passthrough
    uint32_t glassMode;    // 0 = off, 1 = Liquid Glass navigation
    float    dimAccents;   // 0.0 = normal, 1.0 = dimmed accents
    float    scale;        // screen contentScaleFactor
    float    safeTopPx;    // safeAreaInsets.top * scale
    float    safeBottomPx; // safeAreaInsets.bottom * scale
} MTSDarkUniforms;

_Static_assert(sizeof(MTSDarkUniforms) == 32, "MTSDarkUniforms must stay 32 bytes to match MSL");

static NSString * const kPrefMode         = @"com.mtsdark.mode";
static NSString * const kPrefStyle        = @"com.mtsdark.style";
static NSString * const kPrefDimAccents   = @"com.mtsdark.dimAccents";
static NSString * const kPrefWebView      = @"com.mtsdark.webViewDark";
static NSString * const kPrefGlassNav     = @"com.mtsdark.glassNav";
static NSString * const kPrefHasInit      = @"com.mtsdark.initialized";
static NSString * const kPrefLastDark     = @"com.mtsdark.lastDark";
static NSString * const kPrefBtnVisible   = @"com.mtsdark.btnVisible";
static NSString * const kPrefBtnHasInit   = @"com.mtsdark.btnHasInit";
static NSString * const kPrefBtnEdgeRight = @"com.mtsdark.btnEdgeRight";
static NSString * const kPrefBtnYRatio    = @"com.mtsdark.btnYRatio";

static _Atomic(int)      gThemeMode          = MTSDarkThemeModeAuto;
static _Atomic(uint32_t) gDarkStyle          = MTSDarkStyleGraphite;
static _Atomic(int)      gDimAccents         = 0;
static _Atomic(int)      gWebViewDark        = 1;
static _Atomic(int)      gGlassNav           = 0; // Opt-in toggle in settings
static _Atomic(int)      gDarkActive         = 0;
static _Atomic(int)      gBtnVisible         = 1;
static _Atomic(int)      gKeyboardVisible    = 0;
static _Atomic(int)      gStripKeychainGroup = 0;
static _Atomic(uint64_t) gKeychainFixCount   = 0;
static _Atomic(uint64_t) gAppGroupFixCount   = 0;

// Lock-free cached window metrics (points + screen scale, stored as float bit-patterns)
static _Atomic(uint32_t) gScaleBits      = 0x40400000u; // 3.0f default
static _Atomic(uint32_t) gWinWidthPtBits = 0u;
static _Atomic(uint32_t) gSafeTopPtBits  = 0u;
static _Atomic(uint32_t) gSafeBotPtBits  = 0u;

static inline void MTSStoreAtomicFloat(_Atomic(uint32_t) *dst, float v) {
    uint32_t bits = 0;
    memcpy(&bits, &v, sizeof(bits));
    atomic_store_explicit(dst, bits, memory_order_relaxed);
}

static inline float MTSLoadAtomicFloat(_Atomic(uint32_t) *src) {
    uint32_t bits = atomic_load_explicit(src, memory_order_relaxed);
    float v = 0.0f;
    memcpy(&v, &bits, sizeof(v));
    return v;
}

static os_unfair_lock gMetalLock  = OS_UNFAIR_LOCK_INIT;
static os_unfair_lock gTrackLock  = OS_UNFAIR_LOCK_INIT;
static os_unfair_lock gRebindLock = OS_UNFAIR_LOCK_INIT;

static NSHashTable *gFlutterVCs = nil;
static NSHashTable *gWebViews   = nil;
static NSHashTable *gMapViews   = nil;
static NSHashTable *gMoneyVCs   = nil;

static __weak id    gPlatformPlugin       = nil;
static NSDictionary *gLastOrigOverlayDict = nil;

static id<MTLDevice>        gCachedDevice     = nil;
static id<MTLLibrary>       gCachedLibrary    = nil;
static NSMutableDictionary *gPipelineCache    = nil; // @(MTLPixelFormat) -> id<MTLRenderPipelineState>
static NSMutableSet        *gCompilingFormats = nil; // @(MTLPixelFormat)
static NSMutableSet        *gPendingFormats   = nil; // @(MTLPixelFormat)
static BOOL                 gLibraryCompiling = NO;
static BOOL                 gShaderFailed     = NO;

static NSBundle *gMainBundle      = nil;
static BOOL      gSplashDismissed = NO;
static UIView   *gMetalCoverView  = nil;

// Private selector declarations to satisfy -Wundeclared-selector
@protocol MTSPrivateSelectors <NSObject>
@optional
- (void)setFramebufferOnly:(BOOL)flag;
- (void)flutterPrepareForPresent:(id<MTLCommandBuffer>)commandBuffer;
- (id<MTLTexture>)texture;
- (id)layer;
- (UIView *)splashScreenView;
- (void)setSplashScreenView:(UIView *)view;
- (void)loadDefaultSplashScreenView;
- (BOOL)installSplashScreenViewIfNecessary;
- (UIView *)splashScreenFromStoryboard:(NSString *)name;
- (void)removeSplashScreenWithCompletion:(void (^)(void))completion;
- (UIStatusBarStyle)statusBarStyle;
- (void)setStatusBarStyle:(UIStatusBarStyle)style;
- (void)setSystemChromeSystemUIOverlayStyle:(NSDictionary *)style;
- (void)onUserSettingsChanged:(id)notification;
- (void)updateViewportMetricsIfNeeded;
- (id)engine;
- (BOOL)isDisplayingFlutterUI;
- (void)textureFrameAvailable:(int64_t)textureId;
- (id)mapWindow;
- (id)map;
- (void)setNightModeEnabled:(BOOL)enabled;
// flutter_secure_storage / FlutterMethodCall / FlutterError
- (void)handleMethodCall:(id)call result:(void (^)(id))result;
+ (id)methodCallWithMethodName:(NSString *)method arguments:(id)arguments;
- (NSString *)method;
- (id)arguments;
- (NSString *)code;
- (NSString *)message;
- (id)details;
// iOS 26+ UIGlassEffect (invoked purely dynamically when present)
+ (id)effectWithStyle:(NSInteger)style;
- (void)setInteractive:(BOOL)interactive;
- (void)setTintColor:(UIColor *)color;
@end

static const void *kScratchTextureKey   = &kScratchTextureKey;
static const void *kDrawableDoneKey     = &kDrawableDoneKey;
static const void *kWebViewHookedKey    = &kWebViewHookedKey;
static const void *kGestureAddedKey     = &kGestureAddedKey;
static const void *kOrigBgColorKey      = &kOrigBgColorKey;
static const void *kOrigNavStyleKey     = &kOrigNavStyleKey;
static const void *kOrigNavStdAppKey    = &kOrigNavStdAppKey;
static const void *kOrigNavScrollAppKey = &kOrigNavScrollAppKey;
static const void *kOrigTabStdAppKey    = &kOrigTabStdAppKey;
static const void *kOrigTabScrollAppKey = &kOrigTabScrollAppKey;
static const void *kOrigSplashImgKey    = &kOrigSplashImgKey;
static const void *kSplashImgKindKey    = &kSplashImgKindKey;
static const void *kOrigSplashBgKey     = &kOrigSplashBgKey;

static void MTSRefreshAllUIOnMain(BOOL forceFlutterRedraw);
static void MTSInstallDeferredHooks(void);
static void MTSWarmupMetalEarly(void);
static void MTSUpdateGearButtonOnMain(BOOL dark);
static void MTSAttachGearToWindowOnMain(UIWindow *w);
static void MTSRevealGearOnMain(void);
static void MTSDismissMetalCoverOnMain(BOOL animated);

static inline BOOL MTSIsDarkActive(void) {
    return atomic_load_explicit(&gDarkActive, memory_order_relaxed) != 0;
}

static inline BOOL MTSIsGlassNavActive(void) {
    return atomic_load_explicit(&gGlassNav, memory_order_relaxed) != 0;
}

static inline uint32_t MTSCurrentStyle(void) {
    return atomic_load_explicit(&gDarkStyle, memory_order_relaxed);
}

static UIColor *MTSBaseBgColor(void) {
    if (MTSCurrentStyle() == MTSDarkStyleOLED) {
        return [UIColor blackColor];
    }
    return [UIColor colorWithRed:0.063 green:0.063 blue:0.067 alpha:1.0]; // #101011
}

static UIColor *MTSCardBgColor(void) {
    if (MTSCurrentStyle() == MTSDarkStyleOLED) {
        return [UIColor colorWithRed:0.078 green:0.078 blue:0.090 alpha:1.0]; // #141417
    }
    return [UIColor colorWithRed:0.145 green:0.149 blue:0.157 alpha:1.0]; // #252628
}

static UIColor *MTSHex(uint32_t rgb, CGFloat alpha) {
    return [UIColor colorWithRed:((rgb >> 16) & 0xFF) / 255.0
                           green:((rgb >> 8)  & 0xFF) / 255.0
                            blue:( rgb        & 0xFF) / 255.0
                           alpha:alpha];
}

// Returns native iOS 26 UIGlassEffect when available (runtime lookup, zero crash on iOS < 26),
// or graceful UIBlurEffect fallback on iOS 15-25 / Reduce Transparency.
static UIVisualEffect *MTSCreateGlassEffect(BOOL dark, BOOL interactive, BOOL chromeStyle, BOOL *outIsNativeGlass) {
    if (outIsNativeGlass) *outIsNativeGlass = NO;
    if (!UIAccessibilityIsReduceTransparencyEnabled()) {
        Class glassCls = objc_getClass("UIGlassEffect");
        if (glassCls) {
            id eff = nil;
            SEL selStyle = @selector(effectWithStyle:);
            if ([glassCls respondsToSelector:selStyle]) {
                eff = ((id (*)(id, SEL, NSInteger))objc_msgSend)(glassCls, selStyle, 0); // regular
            } else {
                eff = [[glassCls alloc] init];
            }
            if (eff && [eff isKindOfClass:[UIVisualEffect class]]) {
                SEL selInt = @selector(setInteractive:);
                if ([eff respondsToSelector:selInt]) {
                    ((void (*)(id, SEL, BOOL))objc_msgSend)(eff, selInt, interactive);
                }
                SEL selTint = @selector(setTintColor:);
                if ([eff respondsToSelector:selTint]) {
                    UIColor *tint = dark
                        ? [UIColor colorWithRed:0.14 green:0.15 blue:0.18 alpha:0.34]
                        : [UIColor colorWithRed:0.96 green:0.97 blue:0.99 alpha:0.32];
                    ((void (*)(id, SEL, UIColor *))objc_msgSend)(eff, selTint, tint);
                }
                if (outIsNativeGlass) *outIsNativeGlass = YES;
                return (UIVisualEffect *)eff;
            }
        }
    }
    UIBlurEffectStyle bs;
    if (chromeStyle) {
        bs = dark ? UIBlurEffectStyleSystemChromeMaterialDark : UIBlurEffectStyleSystemChromeMaterialLight;
    } else {
        bs = dark ? UIBlurEffectStyleSystemThinMaterialDark : UIBlurEffectStyleSystemThinMaterialLight;
    }
    return [UIBlurEffect effectWithStyle:bs];
}

#pragma mark - Fallback Inline Metal Source (used when compiled without MTSDarkShaderGen.h)

#ifndef MTS_HAS_EMBEDDED_METAL_SOURCE
static const char * const kMTSDarkMetalSource =
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct MTSDarkUniforms { uint style; uint isLinear; uint darkActive; uint glassMode; float dimAccents; float scale; float safeTopPx; float safeBottomPx; };\n"
"struct VSOut { float4 position [[position]]; };\n"
"vertex VSOut mts_dark_vs(uint vid [[vertex_id]]) {\n"
"    float2 pos = float2((vid == 2u) ? 3.0f : -1.0f, (vid == 1u) ? -3.0f : 1.0f);\n"
"    VSOut o; o.position = float4(pos, 0.0f, 1.0f); return o;\n"
"}\n"
"static inline float safe_pow(float x, float e) { return (x <= 0.0f) ? 0.0f : pow(x, e); }\n"
"static inline float safe_cbrt(float x) { float ax = abs(x); return (ax <= 1e-12f) ? 0.0f : copysign(pow(ax, 1.0f / 3.0f), x); }\n"
"static inline float srgb_to_lin_ch(float c) { float a = abs(c); float l = (a <= 0.04045f) ? (a / 12.92f) : pow((a + 0.055f) / 1.055f, 2.4f); return copysign(l, c); }\n"
"static inline float lin_to_srgb_ch(float c) { float a = clamp(c, 0.0f, 1.0f); return (a <= 0.0031308f) ? (a * 12.92f) : (1.055f * safe_pow(a, 1.0f / 2.4f) - 0.055f); }\n"
"static inline float3 srgb_to_lin(float3 c) { return float3(srgb_to_lin_ch(c.r), srgb_to_lin_ch(c.g), srgb_to_lin_ch(c.b)); }\n"
"static inline float3 lin_to_srgb(float3 c) { return float3(lin_to_srgb_ch(c.r), lin_to_srgb_ch(c.g), lin_to_srgb_ch(c.b)); }\n"
"static inline float3 lin_rgb_to_oklab(float3 c) {\n"
"    float l = safe_cbrt(0.4122214708f * c.r + 0.5363325363f * c.g + 0.0514459929f * c.b);\n"
"    float m = safe_cbrt(0.2119034982f * c.r + 0.6806995451f * c.g + 0.1073969566f * c.b);\n"
"    float s = safe_cbrt(0.0883024619f * c.r + 0.2817188376f * c.g + 0.6299787005f * c.b);\n"
"    return float3(0.2104542553f*l + 0.7936177850f*m - 0.0040720468f*s,\n"
"                  1.9779984951f*l - 2.4285922050f*m + 0.4505937099f*s,\n"
"                  0.0259040371f*l + 0.7827717662f*m - 0.8086757660f*s);\n"
"}\n"
"static inline float3 oklab_to_lin_rgb(float3 lab) {\n"
"    float l_ = lab.x + 0.3963377774f*lab.y + 0.2158037573f*lab.z;\n"
"    float m_ = lab.x - 0.1055613458f*lab.y - 0.0638541728f*lab.z;\n"
"    float s_ = lab.x - 0.0894841775f*lab.y - 1.2914855480f*lab.z;\n"
"    float l = l_*l_*l_, m = m_*m_*m_, s = s_*s_*s_;\n"
"    return float3(+4.0767416621f*l - 3.3077115913f*m + 0.2309699292f*s,\n"
"                  -1.2684380046f*l + 2.6097574011f*m - 0.3413193965f*s,\n"
"                  -0.0041960863f*l - 0.7034186147f*m + 1.7076147010f*s);\n"
"}\n"
"static inline float3 gamut_fit_srgb(float L, float a, float b) {\n"
"    float3 rgb = oklab_to_lin_rgb(float3(L, a, b));\n"
"    if (min(rgb.r, min(rgb.g, rgb.b)) >= 0.0f && max(rgb.r, max(rgb.g, rgb.b)) <= 1.0f) return rgb;\n"
"    float lo = 0.0f, hi = 1.0f;\n"
"    for (int i = 0; i < 8; ++i) {\n"
"        float mid = 0.5f * (lo + hi);\n"
"        float3 t = oklab_to_lin_rgb(float3(L, a * mid, b * mid));\n"
"        if (min(t.r, min(t.g, t.b)) >= 0.0f && max(t.r, max(t.g, t.b)) <= 1.0f) lo = mid; else hi = mid;\n"
"    }\n"
"    return clamp(oklab_to_lin_rgb(float3(L, a * lo, b * lo)), 0.0f, 1.0f);\n"
"}\n"
"static inline float3 classic_hsl_invert_srgb(float3 c) {\n"
"    c = clamp(c, 0.0f, 1.0f);\n"
"    float cmax = max(c.r, max(c.g, c.b)), cmin = min(c.r, min(c.g, c.b)), d = cmax - cmin;\n"
"    float L = 0.5f * (cmax + cmin);\n"
"    float S = (d < 1e-6f) ? 0.0f : d / max(1.0f - abs(2.0f * L - 1.0f), 1e-6f);\n"
"    float H = 0.0f;\n"
"    if (d >= 1e-6f) {\n"
"        if (cmax == c.r) H = fmod((c.g - c.b) / d + 6.0f, 6.0f);\n"
"        else if (cmax == c.g) H = (c.b - c.r) / d + 2.0f;\n"
"        else H = (c.r - c.g) / d + 4.0f;\n"
"    }\n"
"    float L2 = clamp(1.0f - L, 0.0f, 0.94f);\n"
"    float C = (1.0f - abs(2.0f * L2 - 1.0f)) * S;\n"
"    float X = C * (1.0f - abs(fmod(H, 2.0f) - 1.0f));\n"
"    float m = L2 - 0.5f * C;\n"
"    float3 r = (H < 1.0f) ? float3(C,X,0) : (H < 2.0f) ? float3(X,C,0) : (H < 3.0f) ? float3(0,C,X) : (H < 4.0f) ? float3(0,X,C) : (H < 5.0f) ? float3(X,0,C) : float3(C,0,X);\n"
"    return clamp(r + m, 0.0f, 1.0f);\n"
"}\n"
"static inline float3 theme_to_srgb(float3 rgb, constant MTSDarkUniforms &u) {\n"
"    if (u.darkActive == 0u) return clamp((u.isLinear != 0u) ? lin_to_srgb(rgb) : rgb, 0.0f, 1.0f);\n"
"    if (u.style == 2u) return classic_hsl_invert_srgb((u.isLinear != 0u) ? lin_to_srgb(rgb) : rgb);\n"
"    float3 lin = (u.isLinear != 0u) ? rgb : srgb_to_lin(rgb);\n"
"    float3 lab = lin_rgb_to_oklab(lin);\n"
"    float L = clamp(lab.x, 0.0f, 1.0f), C = length(lab.yz), inv = clamp(1.0f - L, 0.0f, 1.0f);\n"
"    float L_inv = (u.style == 1u) ? (0.96f * safe_pow(inv, 0.48f) * ((inv < 0.004f) ? inv * 250.0f : 1.0f)) : (0.175f + 0.78f * safe_pow(inv, 0.64f));\n"
"    float aw = smoothstep(0.045f, 0.155f, C);\n"
"    float La = clamp(max(L, 0.635f), 0.55f, 0.87f) * ((u.dimAccents > 0.5f) ? 0.88f : 1.0f);\n"
"    float cs = mix(1.0f, (u.dimAccents > 0.5f) ? 0.82f : 0.94f, aw);\n"
"    return lin_to_srgb(gamut_fit_srgb(mix(L_inv, La, aw), lab.y * cs, lab.z * cs));\n"
"}\n"
"static inline float3 read_srgb_clamped(texture2d<float, access::read> src, float2 p, uint2 mc, uint lin) {\n"
"    float4 s = src.read(uint2(clamp(p, float2(0.0f), float2(mc))));\n"
"    float3 rgb = (s.a > 0.002f && s.a < 0.999f) ? (s.rgb / s.a) : s.rgb;\n"
"    return clamp((lin != 0u) ? lin_to_srgb(rgb) : rgb, 0.0f, 1.0f);\n"
"}\n"
"static inline float sd_rounded_box(float2 p, float2 hs, float r) {\n"
"    float2 q = abs(p) - hs + float2(r);\n"
"    return length(max(q, float2(0.0f))) + min(max(q.x, q.y), 0.0f) - r;\n"
"}\n"
"constant float kGaussW[5] = { 0.06136f, 0.24477f, 0.38774f, 0.24477f, 0.06136f };\n"
"static inline float3 sample_frosted_backdrop(texture2d<float, access::read> src, float2 c, float maxY, float stepPx, uint2 mc, constant MTSDarkUniforms &u) {\n"
"    float3 acc = float3(0.0f);\n"
"    for (int j = -2; j <= 2; ++j) {\n"
"        float wy = kGaussW[j + 2], sy = min(c.y + float(j) * stepPx, maxY);\n"
"        for (int i = -2; i <= 2; ++i) {\n"
"            acc += read_srgb_clamped(src, float2(c.x + float(i) * stepPx * 1.15f, sy), mc, u.isLinear) * (wy * kGaussW[i + 2]);\n"
"        }\n"
"    }\n"
"    float lum = dot(acc, float3(0.2126f, 0.7152f, 0.0722f));\n"
"    acc = clamp(mix(float3(lum), acc, 1.18f), 0.0f, 1.0f);\n"
"    return theme_to_srgb((u.isLinear != 0u) ? srgb_to_lin(acc) : acc, u);\n"
"}\n"
"fragment float4 mts_dark_fs(VSOut in [[stage_in]], texture2d<float, access::read> src [[texture(0)]], constant MTSDarkUniforms &u [[buffer(0)]]) {\n"
"    uint w = src.get_width(), h = src.get_height();\n"
"    uint2 mc = uint2(w - 1u, h - 1u), coord = min(uint2(in.position.xy), mc);\n"
"    float4 px = src.read(coord); float alpha = px.a;\n"
"    if (alpha <= 0.002f) return px;\n"
"    float3 rgb = (alpha < 0.999f) ? (px.rgb / max(alpha, 0.002f)) : px.rgb;\n"
"    float3 outSrgb = theme_to_srgb(rgb, u);\n"
"    if (u.glassMode != 0u && alpha > 0.98f && h > 400u && w > 240u) {\n"
"        float sc = max(u.scale, 1.0f), fw = float(w), fh = float(h);\n"
"        float2 pos = float2(coord);\n"
"        float sb = clamp(u.safeBottomPx, 0.0f, fh * 0.15f), st = clamp(u.safeTopPx, 0.0f, fh * 0.15f);\n"
"        float pTop = fh - sb - 56.0f * sc, pBot = fh - max(sb + 1.0f * sc, 3.0f * sc), zTop = pTop - 2.0f * sc;\n"
"        if (pos.y >= zTop && pBot > pTop + 28.0f * sc) {\n"
"            float my = clamp(0.5f * (pTop + pBot), 0.0f, fh - 1.0f);\n"
"            float3 sL = read_srgb_clamped(src, float2(3.5f*sc, my), mc, u.isLinear);\n"
"            float3 sR = read_srgb_clamped(src, float2(fw - 3.5f*sc, my), mc, u.isLinear);\n"
"            float3 sB = read_srgb_clamped(src, float2(fw * 0.5f, fh - 2.0f*sc), mc, u.isLinear);\n"
"            float err = max(length(sL - sR), length(sL - sB));\n"
"            float bl = dot(sL, float3(0.2126f, 0.7152f, 0.0722f));\n"
"            float bc = max(sL.r, max(sL.g, sL.b)) - min(sL.r, min(sL.g, sL.b));\n"
"            if (err < 0.06f && bl > 0.78f && bc < 0.08f) {\n"
"                float3 rbg = (sL + sR + sB) * (1.0f / 3.0f);\n"
"                float3 rc = clamp((u.isLinear != 0u) ? lin_to_srgb(rgb) : rgb, 0.0f, 1.0f);\n"
"                float dist = length(rc - rbg);\n"
"                float bm = 1.0f - smoothstep(0.02f, 0.21f, dist);\n"
"                float rl = dot(rc, float3(0.2126f, 0.7152f, 0.0722f));\n"
"                float rch = max(rc.r, max(rc.g, rc.b)) - min(rc.r, min(rc.g, rc.b));\n"
"                if (pos.y >= pTop - 2.0f*sc && pos.y <= pTop + 5.0f*sc && rch < 0.04f && rl > 0.76f) bm = max(bm, 1.0f - smoothstep(0.16f, 0.30f, dist));\n"
"                if (bm > 0.005f) {\n"
"                    float2 ctr = float2(fw * 0.5f, 0.5f * (pTop + pBot));\n"
"                    float2 hs = float2(max(fw * 0.5f - 9.0f*sc, 40.0f*sc), 0.5f * (pBot - pTop));\n"
"                    float2 rel = pos - ctr;\n"
"                    float d = sd_rounded_box(rel, hs, min(hs.y * 0.98f, 28.5f*sc));\n"
"                    float ce = max(pTop - 1.5f*sc, 0.0f);\n"
"                    float2 sp = float2(pos.x, ce - max(pos.y - pTop, 0.0f) * 0.72f);\n"
"                    if (d < 0.0f) { float eb = 1.0f - smoothstep(0.0f, 11.0f*sc, -d); float rlen = length(rel); sp -= ((rlen > 1e-3f) ? (rel / rlen) : float2(0.0f, -1.0f)) * (eb * 6.5f * sc); }\n"
"                    float ny = clamp((pos.y - pTop) / max(pBot - pTop, 1.0f), 0.0f, 1.0f);\n"
"                    float nx = clamp(rel.x / max(hs.x, 1.0f), -1.0f, 1.0f);\n"
"                    float3 bd = sample_frosted_backdrop(src, sp, ce, (d < 0.0f) ? ((4.0f + ny * 2.8f)*sc) : (3.8f*sc), mc, u);\n"
"                    float ins = 1.0f - smoothstep(-0.65f*sc, 0.65f*sc, d);\n"
"                    float ofd = exp(-max(pos.y - pBot, 0.0f) / (12.0f*sc)) * 0.20f;\n"
"                    float3 gc, oc;\n"
"                    if (u.darkActive != 0u) {\n"
"                        bool ol = (u.style == 1u);\n"
"                        float3 tint = mix(ol ? float3(0.180f,0.190f,0.225f) : float3(0.232f,0.244f,0.282f), ol ? float3(0.072f,0.077f,0.095f) : float3(0.112f,0.118f,0.140f), ny);\n"
"                        gc = mix(bd * 1.12f, tint, ol ? 0.64f : 0.62f) + float3(exp(-ny * 4.8f) * (0.110f + 0.040f * (1.0f - abs(nx))) + exp(-(1.0f - ny) * 6.5f) * 0.045f);\n"
"                        float rim = exp(-abs(d + 0.55f*sc) / (0.58f*sc));\n"
"                        float rb = (mix(1.0f, 0.36f, smoothstep(0.0f, 0.80f, ny)) + 0.34f * smoothstep(0.62f, 1.0f, ny)) * (0.86f + 0.18f * cos(nx * 2.1f));\n"
"                        gc += float3(0.90f, 0.93f, 1.0f) * (rim * 0.42f * rb);\n"
"                        oc = mix(ol ? float3(0.0f) : float3(0.047f,0.048f,0.054f), bd * 0.50f, ofd) * (1.0f - exp(-max(d, 0.0f) / (7.5f*sc)) * 0.56f);\n"
"                    } else {\n"
"                        gc = clamp(mix(bd, mix(float3(0.990f,0.993f,1.0f), float3(0.905f,0.920f,0.952f), ny), 0.60f) + float3(exp(-ny * 4.5f) * 0.12f), 0.0f, 1.0f);\n"
"                        gc = mix(gc, float3(1.0f), exp(-abs(d + 0.85f*sc) / (0.68f*sc)) * 0.78f) - float3(0.16f,0.17f,0.21f) * (exp(-abs(d - 0.35f*sc) / (0.52f*sc)) * 0.58f);\n"
"                        oc = mix(float3(0.942f,0.948f,0.964f), bd, ofd) - float3(exp(-max(d, 0.0f) / (9.0f*sc)) * 0.16f);\n"
"                    }\n"
"                    float em = bm * ((d < 0.0f) ? 1.0f : smoothstep(zTop, pTop, pos.y));\n"
"                    outSrgb = clamp(mix(outSrgb, mix(oc, gc, ins), em), 0.0f, 1.0f);\n"
"                }\n"
"            }\n"
"        } else if (st >= 18.0f*sc && pos.y <= st + 2.0f*sc) {\n"
"            float ny = clamp(pos.y / max(st, 1.0f), 0.0f, 1.0f);\n"
"            float3 sTop = read_srgb_clamped(src, float2(fw * 0.5f, st + 6.0f*sc), mc, u.isLinear);\n"
"            float3 sCur = clamp((u.isLinear != 0u) ? lin_to_srgb(rgb) : rgb, 0.0f, 1.0f);\n"
"            float tm = 1.0f - smoothstep(0.04f, 0.18f, length(sCur - sTop));\n"
"            if (tm > 0.01f) outSrgb = mix(outSrgb, (u.darkActive != 0u) ? float3(0.135f,0.142f,0.165f) : float3(0.955f,0.965f,0.985f), (1.0f - smoothstep(0.45f, 1.0f, ny)) * 0.24f * tm);\n"
"        }\n"
"    }\n"
"    float3 outRgb = (u.isLinear != 0u) ? srgb_to_lin(outSrgb) : outSrgb;\n"
"    return float4(outRgb * alpha, alpha);\n"
"}\n";
#endif

#pragma mark - Sideload Fix S1: SecItem* (-34018 errSecMissingEntitlement)

static CFMutableDictionaryRef MTSCopyDictWithoutAccessGroup(CFDictionaryRef dict) {
    if (!dict || !kSecAttrAccessGroup) return NULL;
    if (!CFDictionaryContainsKey(dict, kSecAttrAccessGroup)) return NULL;
    CFMutableDictionaryRef mut = CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, dict);
    if (mut) {
        CFDictionaryRemoveValue(mut, kSecAttrAccessGroup);
    }
    return mut;
}

static OSStatus mts_SecItemAdd(CFDictionaryRef attributes, CFTypeRef * CF_RETURNS_RETAINED result) {
    OSStatus st = SecItemAdd(attributes, result);
    if (st == errSecMissingEntitlement) {
        CFMutableDictionaryRef patched = MTSCopyDictWithoutAccessGroup(attributes);
        if (patched) {
            atomic_store_explicit(&gStripKeychainGroup, 1, memory_order_relaxed);
            atomic_fetch_add_explicit(&gKeychainFixCount, 1, memory_order_relaxed);
            if (result) *result = NULL;
            st = SecItemAdd(patched, result);
            CFRelease(patched);
        }
    }
    return st;
}

static OSStatus mts_SecItemCopyMatching(CFDictionaryRef query, CFTypeRef * CF_RETURNS_RETAINED result) {
    OSStatus st = SecItemCopyMatching(query, result);
    if (st == errSecMissingEntitlement) {
        CFMutableDictionaryRef patched = MTSCopyDictWithoutAccessGroup(query);
        if (patched) {
            atomic_store_explicit(&gStripKeychainGroup, 1, memory_order_relaxed);
            atomic_fetch_add_explicit(&gKeychainFixCount, 1, memory_order_relaxed);
            if (result) *result = NULL;
            st = SecItemCopyMatching(patched, result);
            CFRelease(patched);
        }
    }
    return st;
}

static OSStatus mts_SecItemUpdate(CFDictionaryRef query, CFDictionaryRef attributesToUpdate) {
    OSStatus st = SecItemUpdate(query, attributesToUpdate);
    if (st == errSecMissingEntitlement) {
        CFMutableDictionaryRef q2 = MTSCopyDictWithoutAccessGroup(query);
        CFMutableDictionaryRef a2 = MTSCopyDictWithoutAccessGroup(attributesToUpdate);
        if (q2 || a2) {
            atomic_store_explicit(&gStripKeychainGroup, 1, memory_order_relaxed);
            atomic_fetch_add_explicit(&gKeychainFixCount, 1, memory_order_relaxed);
            st = SecItemUpdate(q2 ? q2 : query, a2 ? a2 : attributesToUpdate);
        }
        if (q2) CFRelease(q2);
        if (a2) CFRelease(a2);
    }
    return st;
}

static OSStatus mts_SecItemDelete(CFDictionaryRef query) {
    OSStatus st = SecItemDelete(query);
    if (st == errSecMissingEntitlement) {
        CFMutableDictionaryRef patched = MTSCopyDictWithoutAccessGroup(query);
        if (patched) {
            atomic_store_explicit(&gStripKeychainGroup, 1, memory_order_relaxed);
            atomic_fetch_add_explicit(&gKeychainFixCount, 1, memory_order_relaxed);
            st = SecItemDelete(patched);
            CFRelease(patched);
        }
    }
    return st;
}

#define MTS_DYLD_INTERPOSE(_replacement, _replacee) \
    __attribute__((used, section("__DATA,__interpose,interposing"))) \
    static struct { \
        const void *replacement; \
        const void *replacee; \
    } _mts_interpose_##_replacee = { \
        (const void *)(uintptr_t)&_replacement, \
        (const void *)(uintptr_t)&_replacee \
    }

MTS_DYLD_INTERPOSE(mts_SecItemAdd, SecItemAdd);
MTS_DYLD_INTERPOSE(mts_SecItemCopyMatching, SecItemCopyMatching);
MTS_DYLD_INTERPOSE(mts_SecItemUpdate, SecItemUpdate);
MTS_DYLD_INTERPOSE(mts_SecItemDelete, SecItemDelete);

typedef struct {
    const char *name;
    const void *original;
    void       *replacement;
} MTSSymRebind;

static void MTSRebindImageGOT(const struct mach_header *header, intptr_t slide,
                              const MTSSymRebind *table, size_t tableCount) {
    if (!header || header->magic != MH_MAGIC_64) return;
    const struct mach_header_64 *mh = (const struct mach_header_64 *)header;

    const struct segment_command_64 *linkedit = NULL;
    const struct symtab_command *symtabCmd = NULL;
    const struct dysymtab_command *dysymtabCmd = NULL;

    uintptr_t cur = (uintptr_t)mh + sizeof(struct mach_header_64);
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)cur;
        if (lc->cmdsize == 0) return;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            if (strcmp(seg->segname, SEG_LINKEDIT) == 0) {
                linkedit = seg;
            }
        } else if (lc->cmd == LC_SYMTAB) {
            symtabCmd = (const struct symtab_command *)lc;
        } else if (lc->cmd == LC_DYSYMTAB) {
            dysymtabCmd = (const struct dysymtab_command *)lc;
        }
        cur += lc->cmdsize;
    }

    if (!linkedit || !symtabCmd || !dysymtabCmd || dysymtabCmd->nindirectsyms == 0) return;
    if (linkedit->vmaddr < linkedit->fileoff) return;

    uintptr_t linkeditBase = (uintptr_t)slide + (uintptr_t)(linkedit->vmaddr - linkedit->fileoff);
    const struct nlist_64 *symtab = (const struct nlist_64 *)(linkeditBase + symtabCmd->symoff);
    const char *strtab = (const char *)(linkeditBase + symtabCmd->stroff);
    const uint32_t *indirectSyms = (const uint32_t *)(linkeditBase + dysymtabCmd->indirectsymoff);

    cur = (uintptr_t)mh + sizeof(struct mach_header_64);
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)cur;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            if (strcmp(seg->segname, SEG_DATA) == 0 || strcmp(seg->segname, "__DATA_CONST") == 0) {
                const struct section_64 *sects = (const struct section_64 *)(cur + sizeof(struct segment_command_64));
                for (uint32_t s = 0; s < seg->nsects; s++) {
                    uint32_t stype = sects[s].flags & SECTION_TYPE;
                    if (stype != S_NON_LAZY_SYMBOL_POINTERS && stype != S_LAZY_SYMBOL_POINTERS) {
                        continue;
                    }
                    uint32_t count = (uint32_t)(sects[s].size / sizeof(void *));
                    if (count == 0) continue;
                    void **bindings = (void **)((uintptr_t)slide + (uintptr_t)sects[s].addr);
                    uint32_t firstIndirect = sects[s].reserved1;

                    for (uint32_t j = 0; j < count; j++) {
                        if (firstIndirect + j >= dysymtabCmd->nindirectsyms) break;
                        uint32_t symIdx = indirectSyms[firstIndirect + j];
                        if (symIdx == INDIRECT_SYMBOL_ABS ||
                            symIdx == INDIRECT_SYMBOL_LOCAL ||
                            symIdx == (INDIRECT_SYMBOL_LOCAL | INDIRECT_SYMBOL_ABS) ||
                            symIdx >= symtabCmd->nsyms) {
                            continue;
                        }
                        uint32_t strOff = symtab[symIdx].n_un.n_strx;
                        if (strOff >= symtabCmd->strsize) continue;
                        const char *symName = strtab + strOff;

                        for (size_t k = 0; k < tableCount; k++) {
                            if (strcmp(symName, table[k].name) == 0) {
                                if (bindings[j] == table[k].original && bindings[j] != table[k].replacement) {
                                    vm_address_t page = (vm_address_t)(uintptr_t)&bindings[j] & ~(vm_page_size - 1);
                                    kern_return_t kr = vm_protect(mach_task_self(),
                                                                  page,
                                                                  vm_page_size,
                                                                  FALSE,
                                                                  VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
                                    if (kr == KERN_SUCCESS) {
                                        bindings[j] = table[k].replacement;
                                    }
                                }
                                break;
                            }
                        }
                    }
                }
            }
        }
        cur += lc->cmdsize;
    }
}

static void MTSRebindSecItemInAppImages(void) {
    os_unfair_lock_lock(&gRebindLock);

    Dl_info selfInfo;
    memset(&selfInfo, 0, sizeof(selfInfo));
    const void *selfBase = (dladdr((const void *)(uintptr_t)&mts_SecItemAdd, &selfInfo) != 0)
                           ? selfInfo.dli_fbase
                           : NULL;

    const char *bundlePath = gMainBundle ? gMainBundle.bundlePath.fileSystemRepresentation : NULL;
    size_t bundleLen = bundlePath ? strlen(bundlePath) : 0;

    if (!bundlePath || bundleLen == 0) {
        os_unfair_lock_unlock(&gRebindLock);
        return;
    }

    const MTSSymRebind table[] = {
        { "_SecItemAdd",          (const void *)(uintptr_t)&SecItemAdd,          (void *)(uintptr_t)&mts_SecItemAdd },
        { "_SecItemCopyMatching", (const void *)(uintptr_t)&SecItemCopyMatching, (void *)(uintptr_t)&mts_SecItemCopyMatching },
        { "_SecItemUpdate",       (const void *)(uintptr_t)&SecItemUpdate,       (void *)(uintptr_t)&mts_SecItemUpdate },
        { "_SecItemDelete",       (const void *)(uintptr_t)&SecItemDelete,       (void *)(uintptr_t)&mts_SecItemDelete },
    };
    const size_t tableCount = sizeof(table) / sizeof(table[0]);

    uint32_t imgCount = _dyld_image_count();
    for (uint32_t i = 0; i < imgCount; i++) {
        const struct mach_header *mh = _dyld_get_image_header(i);
        if (!mh || (const void *)mh == selfBase) continue;
        const char *imgName = _dyld_get_image_name(i);
        if (!imgName || strncmp(imgName, bundlePath, bundleLen) != 0) continue;
        if (strstr(imgName, "MTSDarkMode") != NULL) continue;
        MTSRebindImageGOT(mh, _dyld_get_image_vmaddr_slide(i), table, tableCount);
    }

    os_unfair_lock_unlock(&gRebindLock);
}

#pragma mark - WebView Dark CSS Script

static NSString *MTSWebViewApplyJS(BOOL enable) {
    if (enable) {
        return
        @"(function(){"
         "try{"
          "var id='__mts_dark_css';"
          "var el=document.getElementById(id);"
          "if(!el){"
           "el=document.createElement('style');"
           "el.id=id;"
           "el.textContent="
            "'html{filter:invert(1) hue-rotate(180deg) !important;background:#101011 !important;color-scheme:dark !important;}"
            "img,video,picture,canvas,iframe,[style*=\"background-image\"]{filter:invert(1) hue-rotate(180deg) !important;}';"
           "(document.head||document.documentElement).appendChild(el);"
          "}"
         "}catch(e){}"
        "})();";
    }
    return
    @"(function(){"
     "try{"
      "var el=document.getElementById('__mts_dark_css');"
      "if(el&&el.parentNode){el.parentNode.removeChild(el);}"
     "}catch(e){}"
    "})();";
}

#pragma mark - Helpers: Window, Metrics & Preferences

static BOOL MTSIsMainAppWindow(UIWindow *w) {
    if (!w) return NO;
    if (w.windowLevel != UIWindowLevelNormal) return NO;
    if (!w.rootViewController) return NO;
    NSString *clsName = NSStringFromClass([w class]);
    if (!clsName) return NO;
    if ([clsName containsString:@"Keyboard"] ||
        [clsName containsString:@"TextEffects"] ||
        [clsName containsString:@"StatusBar"] ||
        [clsName containsString:@"Snapshot"] ||
        [clsName containsString:@"Alert"]) {
        return NO;
    }
    return YES;
}

static NSArray<UIWindow *> *MTSAllWindows(void) {
    NSMutableArray<UIWindow *> *result = [NSMutableArray array];
    UIApplication *app = [UIApplication sharedApplication];
    for (UIScene *scene in app.connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            UIWindowScene *ws = (UIWindowScene *)scene;
            [result addObjectsFromArray:ws.windows];
        }
    }
    return result;
}

static UIWindow *MTSKeyWindow(void) {
    NSArray<UIWindow *> *wins = MTSAllWindows();
    for (UIWindow *w in wins) {
        if (w.isKeyWindow && !w.isHidden && MTSIsMainAppWindow(w)) {
            return w;
        }
    }
    for (UIWindow *w in wins) {
        if (!w.isHidden && MTSIsMainAppWindow(w)) {
            return w;
        }
    }
    for (UIWindow *w in wins) {
        if (w.isKeyWindow && !w.isHidden) {
            return w;
        }
    }
    return wins.firstObject;
}

static void MTSUpdateWindowMetricsOnMain(UIWindow *w) {
    if (!w || !MTSIsMainAppWindow(w)) return;
    // NOTE: UIWindow.contentScaleFactor is 1.0 on iOS; always prefer windowScene.screen.scale!
    CGFloat sc = 0.0;
    if (w.windowScene && w.windowScene.screen) {
        sc = w.windowScene.screen.scale;
    }
    if (sc < 1.0 && w.rootViewController.isViewLoaded) {
        sc = w.rootViewController.view.contentScaleFactor;
    }
    if (sc < 1.0) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        sc = [UIScreen mainScreen].scale;
#pragma clang diagnostic pop
    }
    if (sc < 1.0) sc = 2.0;

    UIEdgeInsets sa = w.safeAreaInsets;
    CGFloat winW = w.bounds.size.width;
    MTSStoreAtomicFloat(&gScaleBits, (float)sc);
    if (winW > 100.0) {
        MTSStoreAtomicFloat(&gWinWidthPtBits, (float)winW);
    }
    MTSStoreAtomicFloat(&gSafeTopPtBits, (float)sa.top);
    MTSStoreAtomicFloat(&gSafeBotPtBits, (float)sa.bottom);
}

static BOOL MTSDetectSystemDarkOnMain(BOOL *outResolved) {
    UIUserInterfaceStyle style = UIUserInterfaceStyleUnspecified;

    UIWindow *kw = MTSKeyWindow();
    if (kw && kw.windowScene) {
        style = kw.windowScene.traitCollection.userInterfaceStyle;
        if (style == UIUserInterfaceStyleUnspecified && kw.windowScene.screen) {
            style = kw.windowScene.screen.traitCollection.userInterfaceStyle;
        }
    }

    if (style == UIUserInterfaceStyleUnspecified) {
        UIApplication *app = [UIApplication sharedApplication];
        for (UIScene *scene in app.connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]]) {
                UIWindowScene *ws = (UIWindowScene *)scene;
                style = ws.traitCollection.userInterfaceStyle;
                if (style == UIUserInterfaceStyleUnspecified && ws.screen) {
                    style = ws.screen.traitCollection.userInterfaceStyle;
                }
                if (style != UIUserInterfaceStyleUnspecified) break;
            }
        }
    }

    if (style == UIUserInterfaceStyleUnspecified) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        UIScreen *ms = [UIScreen mainScreen];
#pragma clang diagnostic pop
        if (ms) {
            style = ms.traitCollection.userInterfaceStyle;
        }
    }

    if (style == UIUserInterfaceStyleUnspecified) {
        style = [UITraitCollection currentTraitCollection].userInterfaceStyle;
    }

    if (outResolved) *outResolved = (style != UIUserInterfaceStyleUnspecified);
    return (style == UIUserInterfaceStyleDark);
}

static void MTSEnsurePreferencesLoaded(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        if (![ud boolForKey:kPrefHasInit]) {
            [ud setInteger:MTSDarkThemeModeAuto forKey:kPrefMode];
            [ud setInteger:MTSDarkStyleGraphite forKey:kPrefStyle];
            [ud setBool:NO forKey:kPrefDimAccents];
            [ud setBool:YES forKey:kPrefWebView];
            [ud setBool:NO forKey:kPrefGlassNav];
            [ud setBool:YES forKey:kPrefHasInit];
        }
        if (![ud boolForKey:kPrefBtnHasInit]) {
            [ud setBool:YES forKey:kPrefBtnVisible];
            [ud setBool:YES forKey:kPrefBtnEdgeRight];
            [ud setDouble:0.22 forKey:kPrefBtnYRatio];
            [ud setBool:YES forKey:kPrefBtnHasInit];
        }
        int mode = (int)[ud integerForKey:kPrefMode];
        atomic_store_explicit(&gThemeMode,   mode, memory_order_relaxed);
        atomic_store_explicit(&gDarkStyle,   (uint32_t)[ud integerForKey:kPrefStyle], memory_order_relaxed);
        atomic_store_explicit(&gDimAccents,  [ud boolForKey:kPrefDimAccents] ? 1 : 0, memory_order_relaxed);
        atomic_store_explicit(&gWebViewDark, [ud boolForKey:kPrefWebView] ? 1 : 0, memory_order_relaxed);
        atomic_store_explicit(&gGlassNav,    [ud boolForKey:kPrefGlassNav] ? 1 : 0, memory_order_relaxed);
        atomic_store_explicit(&gBtnVisible,  [ud boolForKey:kPrefBtnVisible] ? 1 : 0, memory_order_relaxed);

        if (mode == MTSDarkThemeModeDark) {
            atomic_store_explicit(&gDarkActive, 1, memory_order_relaxed);
        } else if (mode == MTSDarkThemeModeLight) {
            atomic_store_explicit(&gDarkActive, 0, memory_order_relaxed);
        } else if ([NSThread isMainThread]) {
            BOOL resolved = NO;
            BOOL isDark = MTSDetectSystemDarkOnMain(&resolved);
            if (!resolved && [ud objectForKey:kPrefLastDark] != nil) {
                isDark = [ud boolForKey:kPrefLastDark];
            }
            atomic_store_explicit(&gDarkActive, isDark ? 1 : 0, memory_order_relaxed);
        } else if ([ud objectForKey:kPrefLastDark] != nil) {
            atomic_store_explicit(&gDarkActive, [ud boolForKey:kPrefLastDark] ? 1 : 0, memory_order_relaxed);
        }
    });
}

static void MTSSavePreferences(void) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setInteger:atomic_load_explicit(&gThemeMode, memory_order_relaxed) forKey:kPrefMode];
    [ud setInteger:atomic_load_explicit(&gDarkStyle, memory_order_relaxed) forKey:kPrefStyle];
    [ud setBool:(atomic_load_explicit(&gDimAccents, memory_order_relaxed) != 0) forKey:kPrefDimAccents];
    [ud setBool:(atomic_load_explicit(&gWebViewDark, memory_order_relaxed) != 0) forKey:kPrefWebView];
    [ud setBool:(atomic_load_explicit(&gGlassNav, memory_order_relaxed) != 0) forKey:kPrefGlassNav];
    [ud setBool:(atomic_load_explicit(&gBtnVisible, memory_order_relaxed) != 0) forKey:kPrefBtnVisible];
    [ud setBool:YES forKey:kPrefHasInit];
    [ud setBool:YES forKey:kPrefBtnHasInit];
}

#pragma mark - Splash Screen Darkening (UIImage Hooks + View Tree + Metal Cover)

static UIImage *MTSSolid1x1Image(UIColor *color) {
    CGFloat r = 0.063, g = 0.063, b = 0.067, a = 1.0;
    if (color) {
        if (![color getRed:&r green:&g blue:&b alpha:&a]) {
            CGFloat w = 0.0;
            if ([color getWhite:&w alpha:&a]) { r = g = b = w; }
        }
    }
    uint8_t px[4] = {
        (uint8_t)(fmin(fmax(r, 0.0), 1.0) * 255.0 + 0.5),
        (uint8_t)(fmin(fmax(g, 0.0), 1.0) * 255.0 + 0.5),
        (uint8_t)(fmin(fmax(b, 0.0), 1.0) * 255.0 + 0.5),
        (uint8_t)(fmin(fmax(a, 0.0), 1.0) * 255.0 + 0.5),
    };
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    if (!cs) return nil;
    CGContextRef ctx = CGBitmapContextCreate(px, 1, 1, 8, 4, cs,
                                             kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!ctx) return nil;
    CGImageRef cg = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    if (!cg) return nil;
    UIImage *img = [UIImage imageWithCGImage:cg scale:1.0 orientation:UIImageOrientationUp];
    CGImageRelease(cg);
    return img;
}

static BOOL MTSColorIsLight(UIColor *color, UITraitCollection *traits) {
    if (!color) return NO;
    UIColor *resolved = traits ? [color resolvedColorWithTraitCollection:traits] : color;
    CGFloat r = 0, g = 0, b = 0, a = 0;
    if ([resolved getRed:&r green:&g blue:&b alpha:&a]) {
        return (a > 0.90 && r > 0.88 && g > 0.88 && b > 0.88);
    }
    CGFloat w = 0;
    if ([resolved getWhite:&w alpha:&a]) {
        return (a > 0.90 && w > 0.88);
    }
    return NO;
}

static MTSSplashImgKind MTSClassifySplashImage(UIImage *img) {
    if (!img) return MTSSplashImgKeep;

    // LaunchBackground is a 1x1 stretched tile in Assets.car
    if (img.size.width > 0 && img.size.height > 0 &&
        img.size.width <= 8.0 && img.size.height <= 8.0) {
        return MTSSplashImgSolidWhiteBg;
    }

    CGImageRef cg = img.CGImage;
    if (!cg) return MTSSplashImgKeep;

    const size_t kDim = 32;
    uint8_t px[kDim * kDim * 4];
    memset(px, 0, sizeof(px));

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    if (!cs) return MTSSplashImgKeep;
    CGContextRef ctx = CGBitmapContextCreate(px, kDim, kDim, 8, kDim * 4, cs,
                                             kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!ctx) return MTSSplashImgKeep;

    CGContextSetInterpolationQuality(ctx, kCGInterpolationLow);
    CGContextDrawImage(ctx, CGRectMake(0, 0, kDim, kDim), cg);
    CGContextRelease(ctx);

    uint32_t trans = 0, nonTrans = 0, white = 0, dark = 0, colored = 0;
    for (size_t i = 0; i < kDim * kDim; i++) {
        uint8_t a = px[i * 4 + 3];
        if (a < 16) {
            trans++;
            continue;
        }
        nonTrans++;
        int r = (a < 255) ? ((int)px[i * 4 + 0] * 255) / a : px[i * 4 + 0];
        int g = (a < 255) ? ((int)px[i * 4 + 1] * 255) / a : px[i * 4 + 1];
        int b = (a < 255) ? ((int)px[i * 4 + 2] * 255) / a : px[i * 4 + 2];
        if (r > 255) r = 255;
        if (g > 255) g = 255;
        if (b > 255) b = 255;

        if (r > 220 && g > 220 && b > 220) {
            white++;
        }
        int cmax = (r > g ? (r > b ? r : b) : (g > b ? g : b));
        int cmin = (r < g ? (r < b ? r : b) : (g < b ? g : b));
        if (cmax - cmin > 35) {
            colored++;
        } else if (r < 120 && g < 120 && b < 120) {
            dark++;
        }
    }

    if (trans == 0 && nonTrans > 0 && white * 100u >= nonTrans * 92u) {
        return MTSSplashImgSolidWhiteBg; // LaunchBackground
    }
    if (trans > 0 && nonTrans > 0 && colored * 100u <= nonTrans * 5u && dark * 100u >= nonTrans * 75u) {
        return MTSSplashImgDarkMono;     // BrandingImage
    }
    return MTSSplashImgKeep;             // LaunchImage (red MTS logo)
}

static void MTSThemeSplashRecursive(UIView *view, BOOL dark, int depth) {
    if (!view || depth > 8) return;

    if ([view isKindOfClass:[UIImageView class]]) {
        UIImageView *iv = (UIImageView *)view;
        UIImage *origImg = objc_getAssociatedObject(iv, kOrigSplashImgKey);
        NSNumber *kindNum = objc_getAssociatedObject(iv, kSplashImgKindKey);
        if (!kindNum && iv.image) {
            origImg = iv.image;
            MTSSplashImgKind k = MTSClassifySplashImage(origImg);
            kindNum = @(k);
            objc_setAssociatedObject(iv, kOrigSplashImgKey, origImg, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(iv, kSplashImgKindKey, kindNum, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        MTSSplashImgKind kind = kindNum ? (MTSSplashImgKind)kindNum.integerValue : MTSSplashImgKeep;
        if (dark) {
            if (kind == MTSSplashImgSolidWhiteBg) {
                iv.image = nil;
                iv.opaque = YES;
                iv.backgroundColor = MTSBaseBgColor();
            } else if (kind == MTSSplashImgDarkMono && origImg) {
                iv.opaque = NO;
                iv.backgroundColor = [UIColor clearColor];
                iv.image = [origImg imageWithTintColor:MTSHex(0xC8CCD2, 1.0)
                                         renderingMode:UIImageRenderingModeAlwaysOriginal];
            } else {
                iv.opaque = NO;
                iv.backgroundColor = [UIColor clearColor];
            }
        } else if (origImg) {
            iv.image = origImg;
            if (kind == MTSSplashImgSolidWhiteBg) {
                iv.backgroundColor = [UIColor whiteColor];
            }
        }
        return;
    }

    UIColor *savedBg = objc_getAssociatedObject(view, kOrigSplashBgKey);
    if (dark) {
        if (!savedBg && view.backgroundColor && MTSColorIsLight(view.backgroundColor, view.traitCollection)) {
            objc_setAssociatedObject(view, kOrigSplashBgKey, view.backgroundColor, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            view.backgroundColor = MTSBaseBgColor();
        } else if (savedBg || depth == 0) {
            view.backgroundColor = MTSBaseBgColor();
        }
    } else if (savedBg) {
        view.backgroundColor = savedBg;
    }

    for (UIView *sub in view.subviews) {
        MTSThemeSplashRecursive(sub, dark, depth + 1);
    }
}

static void MTSThemeFlutterVCSplash(UIViewController *fvc, BOOL dark) {
    if (!fvc) return;
    if (fvc.isViewLoaded) {
        fvc.view.backgroundColor = dark ? MTSBaseBgColor() : [UIColor whiteColor];
    }
    SEL selSplash = @selector(splashScreenView);
    if ([fvc respondsToSelector:selSplash]) {
        UIView *splash = ((UIView *(*)(id, SEL))objc_msgSend)(fvc, selSplash);
        if (splash) {
            MTSThemeSplashRecursive(splash, dark, 0);
        }
    }
}

// Holds a sleek dark cover across removeSplashScreenWithCompletion: while async Metal compiles
// (strict 1.2s max timeout — cannot hang). Prevents cold-launch white Flutter frame flash.
static void MTSShowMetalCoverIfNeededOnMain(UIWindow *w) {
    if (![NSThread isMainThread] || !w || gMetalCoverView || !MTSIsDarkActive()) return;

    os_unfair_lock_lock(&gMetalLock);
    BOOL ready = (gPipelineCache.count > 0) || gShaderFailed;
    os_unfair_lock_unlock(&gMetalLock);
    if (ready) return;

    UIView *cover = [[UIView alloc] initWithFrame:w.bounds];
    cover.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    cover.backgroundColor = MTSBaseBgColor();
    cover.userInteractionEnabled = NO;
    cover.layer.zPosition = 9000.0;

    UIImage *logo = [UIImage imageNamed:@"LaunchImage"];
    if (logo) {
        UIImageView *lv = [[UIImageView alloc] initWithImage:logo];
        lv.contentMode = UIViewContentModeCenter;
        lv.translatesAutoresizingMaskIntoConstraints = NO;
        [cover addSubview:lv];
        [NSLayoutConstraint activateConstraints:@[
            [lv.centerXAnchor constraintEqualToAnchor:cover.centerXAnchor],
            [lv.centerYAnchor constraintEqualToAnchor:cover.centerYAnchor],
        ]];
    }

    UIImage *brand = [UIImage imageNamed:@"BrandingImage"];
    if (brand) {
        UIImageView *bv = [[UIImageView alloc] initWithImage:
                           [brand imageWithTintColor:MTSHex(0xC8CCD2, 1.0)
                                       renderingMode:UIImageRenderingModeAlwaysOriginal]];
        bv.contentMode = UIViewContentModeScaleAspectFit;
        bv.translatesAutoresizingMaskIntoConstraints = NO;
        [cover addSubview:bv];
        [NSLayoutConstraint activateConstraints:@[
            [bv.centerXAnchor constraintEqualToAnchor:cover.centerXAnchor],
            [bv.bottomAnchor constraintEqualToAnchor:cover.safeAreaLayoutGuide.bottomAnchor constant:-24.0],
        ]];
    }

    [w addSubview:cover];
    gMetalCoverView = cover;

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        MTSDismissMetalCoverOnMain(YES);
    });
}

static void MTSDismissMetalCoverOnMain(BOOL animated) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ MTSDismissMetalCoverOnMain(animated); });
        return;
    }
    UIView *cover = gMetalCoverView;
    if (!cover) return;
    gMetalCoverView = nil;
    if (animated) {
        [UIView animateWithDuration:0.16 animations:^{
            cover.alpha = 0.0;
        } completion:^(__unused BOOL finished) {
            [cover removeFromSuperview];
        }];
    } else {
        [cover removeFromSuperview];
    }
}

// Fast UIImage hooks specifically for LaunchBackground (len 16) & BrandingImage (len 13)
static UIImage *(*gOrigImgNamed)(id, SEL, NSString *) = NULL;
static UIImage *(*gOrigImgNamedTraits)(id, SEL, NSString *, NSBundle *, UITraitCollection *) = NULL;
static UIImage *(*gOrigImgNamedCfg)(id, SEL, NSString *, NSBundle *, UIImageConfiguration *) = NULL;

static UIImage *MTSMaybeThemeLaunchImage(NSString *name, NSBundle *bundle, UIImage *orig) {
    if (![name isKindOfClass:[NSString class]]) return orig;
    NSUInteger len = name.length;
    if (len != 16 && len != 13) return orig;
    if (bundle && gMainBundle && bundle != gMainBundle) return orig;

    if (len == 16 && [name isEqualToString:@"LaunchBackground"]) {
        MTSEnsurePreferencesLoaded();
        if (MTSIsDarkActive()) {
            UIImage *solid = MTSSolid1x1Image(MTSBaseBgColor());
            if (solid) return solid;
        }
    } else if (len == 13 && [name isEqualToString:@"BrandingImage"]) {
        MTSEnsurePreferencesLoaded();
        if (MTSIsDarkActive() && orig) {
            return [orig imageWithTintColor:MTSHex(0xC8CCD2, 1.0)
                              renderingMode:UIImageRenderingModeAlwaysOriginal];
        }
    }
    return orig;
}

static UIImage *mts_img_named(Class self, SEL _cmd, NSString *name) {
    UIImage *orig = gOrigImgNamed(self, _cmd, name);
    return MTSMaybeThemeLaunchImage(name, nil, orig);
}

static UIImage *mts_img_namedTraits(Class self, SEL _cmd, NSString *name, NSBundle *bundle, UITraitCollection *traits) {
    UIImage *orig = gOrigImgNamedTraits(self, _cmd, name, bundle, traits);
    return MTSMaybeThemeLaunchImage(name, bundle, orig);
}

static UIImage *mts_img_namedCfg(Class self, SEL _cmd, NSString *name, NSBundle *bundle, UIImageConfiguration *cfg) {
    UIImage *orig = gOrigImgNamedCfg(self, _cmd, name, bundle, cfg);
    return MTSMaybeThemeLaunchImage(name, bundle, orig);
}

#pragma mark - Native Sub-Module Theming (MTSMoneyBY / Yandex Maps / WKWebView)

static void MTSApplyMoneyViewTheme(UIView *view, BOOL dark, int depth) {
    if (!view || depth > 14) return;
    if ([view isKindOfClass:[UIImageView class]] || [view isKindOfClass:[UISwitch class]]) {
        return;
    }
    UIColor *saved = objc_getAssociatedObject(view, kOrigBgColorKey);
    if (dark) {
        UIColor *bg = view.backgroundColor;
        if (bg && !saved) {
            CGFloat r = 0, g = 0, b = 0, a = 0;
            UIColor *res = [bg resolvedColorWithTraitCollection:view.traitCollection];
            if ([res getRed:&r green:&g blue:&b alpha:&a] && a > 0.90) {
                if (r > 0.96 && g > 0.96 && b > 0.96) {
                    objc_setAssociatedObject(view, kOrigBgColorKey, bg, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    view.backgroundColor = MTSBaseBgColor();
                } else if (r > 0.90 && g > 0.90 && b > 0.92 && fabs(r - b) < 0.05) {
                    objc_setAssociatedObject(view, kOrigBgColorKey, bg, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    view.backgroundColor = MTSCardBgColor();
                }
            }
        } else if (saved) {
            CGFloat r = 0, g = 0, b = 0, a = 0;
            if ([saved getRed:&r green:&g blue:&b alpha:&a]) {
                view.backgroundColor = (r > 0.96 && g > 0.96 && b > 0.96) ? MTSBaseBgColor() : MTSCardBgColor();
            }
        }
    } else if (saved) {
        view.backgroundColor = saved;
        objc_setAssociatedObject(view, kOrigBgColorKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    for (UIView *sub in view.subviews) {
        MTSApplyMoneyViewTheme(sub, dark, depth + 1);
    }
}

static void MTSApplyMapViewTheme(id mapView, BOOL dark) {
    if (!mapView) return;
    SEL selWin = @selector(mapWindow);
    SEL selMap = @selector(map);
    SEL selNight = @selector(setNightModeEnabled:);
    if (![mapView respondsToSelector:selWin]) return;
    id mw = ((id (*)(id, SEL))objc_msgSend)(mapView, selWin);
    if (!mw || ![mw respondsToSelector:selMap]) return;
    id map = ((id (*)(id, SEL))objc_msgSend)(mw, selMap);
    if (!map || ![map respondsToSelector:selNight]) return;
    ((void (*)(id, SEL, BOOL))objc_msgSend)(map, selNight, dark);
}

static void MTSApplyWebViewTheme(WKWebView *wv, BOOL dark) {
    if (!wv) return;
    BOOL shouldDark = dark && (atomic_load_explicit(&gWebViewDark, memory_order_relaxed) != 0);
    wv.overrideUserInterfaceStyle = shouldDark ? UIUserInterfaceStyleDark : UIUserInterfaceStyleLight;
    wv.opaque = !shouldDark;
    if (shouldDark) {
        wv.backgroundColor = MTSBaseBgColor();
        wv.scrollView.backgroundColor = MTSBaseBgColor();
    } else {
        wv.backgroundColor = [UIColor whiteColor];
        wv.scrollView.backgroundColor = [UIColor whiteColor];
    }
    [wv evaluateJavaScript:MTSWebViewApplyJS(shouldDark) completionHandler:nil];
}

static void MTSApplyMoneyVCTheme(UIViewController *vc, BOOL dark) {
    if (!vc) return;
    BOOL glass = MTSIsGlassNavActive();
    vc.overrideUserInterfaceStyle = dark ? UIUserInterfaceStyleDark : UIUserInterfaceStyleLight;
    if (vc.isViewLoaded) {
        MTSApplyMoneyViewTheme(vc.view, dark, 0);
    }

    UINavigationBar *nb = vc.navigationController.navigationBar;
    if (nb) {
        if (!objc_getAssociatedObject(nb, kOrigNavStyleKey)) {
            objc_setAssociatedObject(nb, kOrigNavStyleKey, @(nb.barStyle), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (dark) {
            nb.barStyle = UIBarStyleBlack;
            nb.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
        } else {
            nb.barStyle = UIBarStyleDefault;
            nb.overrideUserInterfaceStyle = UIUserInterfaceStyleLight;
        }

        if (glass) {
            if (!objc_getAssociatedObject(nb, kOrigNavStdAppKey) && nb.standardAppearance) {
                objc_setAssociatedObject(nb, kOrigNavStdAppKey, [nb.standardAppearance copy], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            if (!objc_getAssociatedObject(nb, kOrigNavScrollAppKey) && nb.scrollEdgeAppearance) {
                objc_setAssociatedObject(nb, kOrigNavScrollAppKey, [nb.scrollEdgeAppearance copy], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            UINavigationBarAppearance *app = [[UINavigationBarAppearance alloc] init];
            [app configureWithTransparentBackground];
            app.backgroundEffect = [UIBlurEffect effectWithStyle:dark
                                    ? UIBlurEffectStyleSystemChromeMaterialDark
                                    : UIBlurEffectStyleSystemChromeMaterialLight];
            app.backgroundColor = dark
                ? [UIColor colorWithRed:0.10 green:0.11 blue:0.13 alpha:0.42]
                : [UIColor colorWithRed:0.96 green:0.97 blue:0.99 alpha:0.52];
            app.shadowColor = dark
                ? [UIColor colorWithWhite:1.0 alpha:0.12]
                : [UIColor colorWithWhite:0.0 alpha:0.08];
            nb.translucent = YES;
            nb.standardAppearance = app;
            nb.scrollEdgeAppearance = app;
        } else {
            UINavigationBarAppearance *origStd = objc_getAssociatedObject(nb, kOrigNavStdAppKey);
            if (origStd) {
                nb.standardAppearance = origStd;
                objc_setAssociatedObject(nb, kOrigNavStdAppKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            UINavigationBarAppearance *origScr = objc_getAssociatedObject(nb, kOrigNavScrollAppKey);
            if (origScr) {
                nb.scrollEdgeAppearance = origScr;
                objc_setAssociatedObject(nb, kOrigNavScrollAppKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
        }
    }

    UITabBar *tb = vc.tabBarController.tabBar;
    if (tb) {
        tb.overrideUserInterfaceStyle = dark ? UIUserInterfaceStyleDark : UIUserInterfaceStyleLight;
        if (glass) {
            if (!objc_getAssociatedObject(tb, kOrigTabStdAppKey) && tb.standardAppearance) {
                objc_setAssociatedObject(tb, kOrigTabStdAppKey, [tb.standardAppearance copy], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            if (!objc_getAssociatedObject(tb, kOrigTabScrollAppKey) && tb.scrollEdgeAppearance) {
                objc_setAssociatedObject(tb, kOrigTabScrollAppKey, [tb.scrollEdgeAppearance copy], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            UITabBarAppearance *tapp = [[UITabBarAppearance alloc] init];
            [tapp configureWithTransparentBackground];
            tapp.backgroundEffect = [UIBlurEffect effectWithStyle:dark
                                     ? UIBlurEffectStyleSystemChromeMaterialDark
                                     : UIBlurEffectStyleSystemChromeMaterialLight];
            tapp.backgroundColor = dark
                ? [UIColor colorWithRed:0.10 green:0.11 blue:0.13 alpha:0.45]
                : [UIColor colorWithRed:0.96 green:0.97 blue:0.99 alpha:0.54];
            tapp.shadowColor = dark
                ? [UIColor colorWithWhite:1.0 alpha:0.16]
                : [UIColor colorWithWhite:0.0 alpha:0.10];
            tb.translucent = YES;
            tb.standardAppearance = tapp;
            tb.scrollEdgeAppearance = tapp;
        } else {
            UITabBarAppearance *origStd = objc_getAssociatedObject(tb, kOrigTabStdAppKey);
            if (origStd) {
                tb.standardAppearance = origStd;
                objc_setAssociatedObject(tb, kOrigTabStdAppKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            UITabBarAppearance *origScr = objc_getAssociatedObject(tb, kOrigTabScrollAppKey);
            if (origScr) {
                tb.scrollEdgeAppearance = origScr;
                objc_setAssociatedObject(tb, kOrigTabScrollAppKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
        }
    }

    [vc setNeedsStatusBarAppearanceUpdate];
    [vc.navigationController setNeedsStatusBarAppearanceUpdate];
}

// Forward declarations for status bar hook originals
static void (*gOrigFVCSetStatusBarStyle)(id, SEL, UIStatusBarStyle) = NULL;
static void (*gOrigPlatformOverlay)(id, SEL, NSDictionary *) = NULL;

static void MTSApplyStatusBarOnMain(BOOL dark) {
    UIStatusBarStyle desired = dark ? UIStatusBarStyleLightContent : UIStatusBarStyleDarkContent;

    id plugin = gPlatformPlugin;
    if (plugin && gOrigPlatformOverlay) {
        NSMutableDictionary *mut = gLastOrigOverlayDict
            ? [gLastOrigOverlayDict mutableCopy]
            : [NSMutableDictionary dictionary];
        mut[@"statusBarBrightness"]     = dark ? @"Brightness.dark"  : @"Brightness.light";
        mut[@"statusBarIconBrightness"] = dark ? @"Brightness.light" : @"Brightness.dark";
        gOrigPlatformOverlay(plugin, @selector(setSystemChromeSystemUIOverlayStyle:), mut);
    }

    os_unfair_lock_lock(&gTrackLock);
    NSArray *fvcs = gFlutterVCs.allObjects;
    os_unfair_lock_unlock(&gTrackLock);

    for (UIViewController *fvc in fvcs) {
        if (gOrigFVCSetStatusBarStyle) {
            gOrigFVCSetStatusBarStyle(fvc, @selector(setStatusBarStyle:), desired);
        }
        [fvc setNeedsStatusBarAppearanceUpdate];
    }

    for (UIWindow *w in MTSAllWindows()) {
        if (!MTSIsMainAppWindow(w)) continue;
        UIViewController *vc = w.rootViewController;
        [vc setNeedsStatusBarAppearanceUpdate];
        while (vc.presentedViewController) {
            vc = vc.presentedViewController;
            if (![vc isKindOfClass:[UIAlertController class]]) {
                [vc setNeedsStatusBarAppearanceUpdate];
            }
        }
    }
}

static void MTSRefreshAllUIOnMain(BOOL forceFlutterRedraw) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            MTSRefreshAllUIOnMain(forceFlutterRedraw);
        });
        return;
    }

    MTSEnsurePreferencesLoaded();

    int mode = atomic_load_explicit(&gThemeMode, memory_order_relaxed);
    BOOL dark = NO;
    if (mode == MTSDarkThemeModeDark) {
        dark = YES;
    } else if (mode == MTSDarkThemeModeLight) {
        dark = NO;
    } else {
        BOOL resolved = NO;
        dark = MTSDetectSystemDarkOnMain(&resolved);
        if (resolved) {
            NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
            if ([ud objectForKey:kPrefLastDark] == nil || [ud boolForKey:kPrefLastDark] != dark) {
                [ud setBool:dark forKey:kPrefLastDark];
            }
        } else if ([[NSUserDefaults standardUserDefaults] objectForKey:kPrefLastDark] != nil) {
            dark = [[NSUserDefaults standardUserDefaults] boolForKey:kPrefLastDark];
        }
    }
    int prev = atomic_exchange_explicit(&gDarkActive, dark ? 1 : 0, memory_order_relaxed);
    BOOL changed = ((prev != 0) != dark);

    if (dark || MTSIsGlassNavActive()) {
        MTSWarmupMetalEarly();
    }

    for (UIWindow *w in MTSAllWindows()) {
        if (MTSIsMainAppWindow(w)) {
            w.backgroundColor = dark ? MTSBaseBgColor() : [UIColor whiteColor];
            MTSUpdateWindowMetricsOnMain(w);
        }
    }

    MTSApplyStatusBarOnMain(dark);

    NSArray *fvcs = nil;
    NSArray *wvs = nil;
    NSArray *maps = nil;
    NSArray *mvcs = nil;
    os_unfair_lock_lock(&gTrackLock);
    fvcs = gFlutterVCs.allObjects;
    wvs  = gWebViews.allObjects;
    maps = gMapViews.allObjects;
    mvcs = gMoneyVCs.allObjects;
    os_unfair_lock_unlock(&gTrackLock);

    for (UIViewController *fvc in fvcs) {
        MTSThemeFlutterVCSplash(fvc, dark);
        if (changed || forceFlutterRedraw) {
            // NEVER call [fvc.view.layer setNeedsDisplay] on FlutterMetalLayer (a CALayer
            // subclass): CoreAnimation replaces its GPU IOSurface with a CABackingStore via
            // -[FlutterView drawLayer:inContext:] -> takeScreenshot:UncompressedImage, where
            // Impeller's BGRA10_XR (Wide Gamut) returns ScreenshotFormat::kUnknown and is
            // drawn as RGBA8888 (solid neon green flash for 1-2s until the next Metal frame).
            SEL selSettings = @selector(onUserSettingsChanged:);
            if ([fvc respondsToSelector:selSettings]) {
                ((void (*)(id, SEL, id))objc_msgSend)(fvc, selSettings, nil);
            }
            SEL selMetrics = @selector(updateViewportMetricsIfNeeded);
            if ([fvc respondsToSelector:selMetrics]) {
                ((void (*)(id, SEL))objc_msgSend)(fvc, selMetrics);
            }
            // Schedule a clean GPU-only Impeller re-composite (regenerate_layer_tree = false)
            // on the next vsync so even completely static screens update instantly.
            BOOL canSchedule = fvc.isViewLoaded && (fvc.view.window != nil);
            if (canSchedule) {
                SEL selDisp = @selector(isDisplayingFlutterUI);
                if ([fvc respondsToSelector:selDisp] &&
                    !((BOOL (*)(id, SEL))objc_msgSend)(fvc, selDisp)) {
                    canSchedule = NO;
                }
            }
            if (canSchedule) {
                SEL selEng = @selector(engine);
                if ([fvc respondsToSelector:selEng] &&
                    ((id (*)(id, SEL))objc_msgSend)(fvc, selEng) == nil) {
                    canSchedule = NO;
                }
            }
            if (canSchedule) {
                SEL selTex = @selector(textureFrameAvailable:);
                if ([fvc respondsToSelector:selTex]) {
                    ((void (*)(id, SEL, int64_t))objc_msgSend)(fvc, selTex, (int64_t)0x7FFFFF4D54530001LL);
                }
            }
        }
    }
    for (WKWebView *wv in wvs) {
        MTSApplyWebViewTheme(wv, dark);
    }
    for (id mv in maps) {
        MTSApplyMapViewTheme(mv, dark);
    }
    for (UIViewController *mvc in mvcs) {
        MTSApplyMoneyVCTheme(mvc, dark);
    }

    MTSUpdateGearButtonOnMain(dark);
}

#pragma mark - Settings Sheet & Floating Draggable Glass Gear Button

@interface MTSDarkMenuHandler : NSObject <UIGestureRecognizerDelegate>
+ (instancetype)shared;
- (void)presentMenu;
- (void)quickToggleTheme;
- (void)handleSingleFingerDoubleTap:(UITapGestureRecognizer *)gr;
@end

@interface MTSFloatingGearView : UIView
@property (nonatomic, strong) UIVisualEffectView *blurView;
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *fallbackLabel;
@property (nonatomic, assign) BOOL edgeRight;
@property (nonatomic, assign) CGFloat yRatio;
@property (nonatomic, assign) BOOL isDragging;
@property (nonatomic, assign) CGSize lastSuperSize;
@property (nonatomic, assign) UIEdgeInsets lastSafeInsets;
@property (nonatomic, assign) NSUInteger fadeToken;
@property (nonatomic, assign) BOOL revealed;
- (void)applyAppearanceDark:(BOOL)dark;
- (void)snapToEdgeAnimated:(BOOL)animated;
- (void)bumpOpacityAndScheduleFade;
@end

static MTSFloatingGearView *gGearView = nil;
static const CGFloat kMTSGearSize = 38.0;
static const CGFloat kMTSGearMargin = 10.0;
static const CGFloat kMTSGearActiveAlpha = 0.94;
static const CGFloat kMTSGearIdleAlpha = 0.42;

@implementation MTSFloatingGearView

- (instancetype)init {
    self = [super initWithFrame:CGRectMake(0, 0, kMTSGearSize, kMTSGearSize)];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.clipsToBounds = NO;
        self.userInteractionEnabled = YES;
        self.exclusiveTouch = YES;
        self.accessibilityLabel = @"Настройки тёмной темы";
        self.accessibilityTraits = UIAccessibilityTraitButton;

        self.layer.zPosition = 9999.0;
        self.layer.shadowColor = [UIColor blackColor].CGColor;
        self.layer.shadowOpacity = 0.28f;
        self.layer.shadowRadius = 6.0;
        self.layer.shadowOffset = CGSizeMake(0, 2);

        BOOL isGlass = NO;
        UIVisualEffect *eff = MTSCreateGlassEffect(MTSIsDarkActive(), YES, NO, &isGlass);
        _blurView = [[UIVisualEffectView alloc] initWithEffect:eff];
        _blurView.frame = self.bounds;
        _blurView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _blurView.layer.cornerRadius = kMTSGearSize * 0.5;
        _blurView.layer.masksToBounds = YES;
        _blurView.layer.borderWidth = isGlass ? 0.0 : 0.75;
        _blurView.userInteractionEnabled = NO;
        [self addSubview:_blurView];

        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:17.0
                                                                                          weight:UIImageSymbolWeightMedium];
        UIImage *gearImg = [UIImage systemImageNamed:@"gearshape.fill" withConfiguration:cfg];
        if (gearImg) {
            _iconView = [[UIImageView alloc] initWithImage:gearImg];
            _iconView.contentMode = UIViewContentModeCenter;
            _iconView.frame = self.bounds;
            _iconView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            _iconView.userInteractionEnabled = NO;
            [_blurView.contentView addSubview:_iconView];
        } else {
            _fallbackLabel = [[UILabel alloc] initWithFrame:self.bounds];
            _fallbackLabel.text = @"⚙";
            _fallbackLabel.textAlignment = NSTextAlignmentCenter;
            _fallbackLabel.font = [UIFont systemFontOfSize:19.0 weight:UIFontWeightMedium];
            _fallbackLabel.userInteractionEnabled = NO;
            [_blurView.contentView addSubview:_fallbackLabel];
        }

        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        _edgeRight = ([ud objectForKey:kPrefBtnEdgeRight] != nil) ? [ud boolForKey:kPrefBtnEdgeRight] : YES;
        double savedRatio = ([ud objectForKey:kPrefBtnYRatio] != nil) ? [ud doubleForKey:kPrefBtnYRatio] : 0.22;
        if (savedRatio < 0.0) savedRatio = 0.0;
        if (savedRatio > 1.0) savedRatio = 1.0;
        _yRatio = (CGFloat)savedRatio;

        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onTap:)];
        [self addGestureRecognizer:tap];

        UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(onLongPress:)];
        lp.minimumPressDuration = 0.45;
        [self addGestureRecognizer:lp];

        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)];
        [self addGestureRecognizer:pan];

        self.alpha = 0.0;
        self.hidden = YES;
        [self applyAppearanceDark:MTSIsDarkActive()];
    }
    return self;
}

- (void)applyAppearanceDark:(BOOL)dark {
    BOOL isGlass = NO;
    _blurView.effect = MTSCreateGlassEffect(dark, YES, NO, &isGlass);
    _blurView.overrideUserInterfaceStyle = dark ? UIUserInterfaceStyleDark : UIUserInterfaceStyleLight;
    _blurView.layer.borderWidth = isGlass ? 0.5 : 0.75;
    if (dark) {
        _blurView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:(isGlass ? 0.28 : 0.24)].CGColor;
        UIColor *tint = [UIColor colorWithRed:0.95 green:0.96 blue:0.98 alpha:1.0];
        _iconView.tintColor = tint;
        _fallbackLabel.textColor = tint;
        self.layer.shadowOpacity = 0.36f;
    } else {
        _blurView.layer.borderColor = [UIColor colorWithWhite:0.0 alpha:(isGlass ? 0.12 : 0.16)].CGColor;
        UIColor *tint = [UIColor colorWithRed:0.11 green:0.13 blue:0.14 alpha:1.0];
        _iconView.tintColor = tint;
        _fallbackLabel.textColor = tint;
        self.layer.shadowOpacity = 0.20f;
    }
}

- (void)bumpOpacityAndScheduleFade {
    if (!self.revealed || self.hidden) return;
    self.fadeToken++;
    NSUInteger token = self.fadeToken;

    [UIView animateWithDuration:0.18 animations:^{
        self.alpha = kMTSGearActiveAlpha;
    }];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self.fadeToken != token || self.isDragging || self.hidden || !self.revealed) return;
        [UIView animateWithDuration:0.45 animations:^{
            self.alpha = kMTSGearIdleAlpha;
        }];
    });
}

- (void)snapToEdgeAnimated:(BOOL)animated {
    UIView *sup = self.superview;
    if (!sup) return;
    CGRect b = sup.bounds;
    if (b.size.width < 100 || b.size.height < 100) return;

    UIEdgeInsets sa = sup.safeAreaInsets;
    self.lastSuperSize = b.size;
    self.lastSafeInsets = sa;

    CGFloat half = kMTSGearSize * 0.5;
    CGFloat minY = sa.top + 8.0 + half;
    CGFloat maxY = b.size.height - sa.bottom - 12.0 - half;
    if (maxY < minY) maxY = minY;

    CGFloat targetY = minY + (maxY - minY) * self.yRatio;
    if (targetY < minY) targetY = minY;
    if (targetY > maxY) targetY = maxY;

    CGFloat targetX = self.edgeRight
        ? (b.size.width - sa.right - kMTSGearMargin - half)
        : (sa.left + kMTSGearMargin + half);

    CGPoint targetCenter = CGPointMake(targetX, targetY);
    if (animated) {
        [UIView animateWithDuration:0.32
                              delay:0
             usingSpringWithDamping:0.78
              initialSpringVelocity:0.6
                            options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            self.center = targetCenter;
            self.transform = CGAffineTransformIdentity;
        } completion:nil];
    } else {
        self.center = targetCenter;
    }
}

- (void)onTap:(UITapGestureRecognizer *)gr {
    if (gr.state != UIGestureRecognizerStateRecognized) return;
    [self bumpOpacityAndScheduleFade];
    [UIView animateWithDuration:0.09 animations:^{
        self.transform = CGAffineTransformMakeScale(0.88, 0.88);
    } completion:^(__unused BOOL finished) {
        [UIView animateWithDuration:0.14 animations:^{
            self.transform = CGAffineTransformIdentity;
        }];
    }];
    [[MTSDarkMenuHandler shared] presentMenu];
}

- (void)onLongPress:(UILongPressGestureRecognizer *)gr {
    if (gr.state != UIGestureRecognizerStateBegan) return;
    [self bumpOpacityAndScheduleFade];
    [UIView animateWithDuration:0.12 animations:^{
        self.transform = CGAffineTransformMakeScale(1.12, 1.12);
    } completion:^(__unused BOOL finished) {
        [UIView animateWithDuration:0.18 animations:^{
            self.transform = CGAffineTransformIdentity;
        }];
    }];
    [[MTSDarkMenuHandler shared] quickToggleTheme];
}

- (void)onPan:(UIPanGestureRecognizer *)gr {
    UIView *sup = self.superview;
    if (!sup) return;
    CGRect b = sup.bounds;
    UIEdgeInsets sa = sup.safeAreaInsets;
    CGFloat half = kMTSGearSize * 0.5;

    if (gr.state == UIGestureRecognizerStateBegan) {
        self.isDragging = YES;
        self.fadeToken++;
        [UIView animateWithDuration:0.12 animations:^{
            self.alpha = kMTSGearActiveAlpha;
            self.transform = CGAffineTransformMakeScale(1.08, 1.08);
        }];
    } else if (gr.state == UIGestureRecognizerStateChanged) {
        CGPoint t = [gr translationInView:sup];
        [gr setTranslation:CGPointZero inView:sup];
        CGFloat nx = self.center.x + t.x;
        CGFloat ny = self.center.y + t.y;
        CGFloat minX = sa.left + half + 4.0;
        CGFloat maxX = b.size.width - sa.right - half - 4.0;
        CGFloat minY = sa.top + 8.0 + half;
        CGFloat maxY = b.size.height - sa.bottom - 12.0 - half;
        if (nx < minX) nx = minX;
        if (nx > maxX) nx = maxX;
        if (ny < minY) ny = minY;
        if (ny > maxY) ny = maxY;
        self.center = CGPointMake(nx, ny);
    } else if (gr.state == UIGestureRecognizerStateEnded ||
               gr.state == UIGestureRecognizerStateCancelled ||
               gr.state == UIGestureRecognizerStateFailed) {
        self.isDragging = NO;
        CGFloat minY = sa.top + 8.0 + half;
        CGFloat maxY = b.size.height - sa.bottom - 12.0 - half;
        CGFloat span = (maxY > minY) ? (maxY - minY) : 1.0;
        CGFloat ratio = (self.center.y - minY) / span;
        if (ratio < 0.0) ratio = 0.0;
        if (ratio > 1.0) ratio = 1.0;

        self.edgeRight = (self.center.x >= b.size.width * 0.5);
        self.yRatio = ratio;

        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        [ud setBool:self.edgeRight forKey:kPrefBtnEdgeRight];
        [ud setDouble:(double)self.yRatio forKey:kPrefBtnYRatio];

        [self snapToEdgeAnimated:YES];
        [self bumpOpacityAndScheduleFade];
    }
}

@end

static BOOL gReorderingGear = NO;

static void MTSBringGearToFront(UIWindow *w) {
    if (!w || !gGearView || gGearView.superview != w || gReorderingGear) return;
    gReorderingGear = YES;
    [w bringSubviewToFront:gGearView];
    gReorderingGear = NO;
}

static void MTSAttachGearToWindowOnMain(UIWindow *w) {
    if (![NSThread isMainThread]) return;
    if (!MTSIsMainAppWindow(w)) return;
    MTSEnsurePreferencesLoaded();

    if (!gGearView) {
        gGearView = [[MTSFloatingGearView alloc] init];
    }
    if (gGearView.superview != w) {
        [w addSubview:gGearView];
        [gGearView snapToEdgeAnimated:NO];
    }
    MTSBringGearToFront(w);
    [gGearView applyAppearanceDark:MTSIsDarkActive()];

    static dispatch_once_t safetyOnce;
    dispatch_once(&safetyOnce, ^{
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            MTSRevealGearOnMain();
        });
    });

    if (gSplashDismissed) {
        MTSRevealGearOnMain();
    }
}

static void MTSRevealGearOnMain(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ MTSRevealGearOnMain(); });
        return;
    }
    gSplashDismissed = YES;
    MTSEnsurePreferencesLoaded();
    if (!gGearView) {
        UIWindow *kw = MTSKeyWindow();
        if (kw) MTSAttachGearToWindowOnMain(kw);
    }
    if (!gGearView) return;

    BOOL show = (atomic_load_explicit(&gBtnVisible, memory_order_relaxed) != 0);
    gGearView.revealed = YES;
    [gGearView snapToEdgeAnimated:NO];
    [gGearView applyAppearanceDark:MTSIsDarkActive()];
    if (show) {
        if (gGearView.hidden) {
            gGearView.alpha = 0.0;
            gGearView.hidden = NO;
        }
        [gGearView bumpOpacityAndScheduleFade];
        if ([gGearView.superview isKindOfClass:[UIWindow class]]) {
            MTSBringGearToFront((UIWindow *)gGearView.superview);
        }
    } else {
        gGearView.hidden = YES;
    }
}

static void MTSUpdateGearButtonOnMain(BOOL dark) {
    if (![NSThread isMainThread]) return;
    if (!gGearView) {
        UIWindow *kw = MTSKeyWindow();
        if (kw && MTSIsMainAppWindow(kw)) {
            MTSAttachGearToWindowOnMain(kw);
        }
    }
    if (!gGearView) return;

    [gGearView applyAppearanceDark:dark];
    BOOL show = (atomic_load_explicit(&gBtnVisible, memory_order_relaxed) != 0);
    if (gGearView.revealed) {
        if (show && gGearView.hidden) {
            gGearView.alpha = 0.0;
            gGearView.hidden = NO;
            [gGearView snapToEdgeAnimated:NO];
            [gGearView bumpOpacityAndScheduleFade];
        } else if (!show && !gGearView.hidden) {
            gGearView.hidden = YES;
        }
    }
    if ([gGearView.superview isKindOfClass:[UIWindow class]]) {
        MTSBringGearToFront((UIWindow *)gGearView.superview);
    }
}

@implementation MTSDarkMenuHandler

+ (instancetype)shared {
    static MTSDarkMenuHandler *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[MTSDarkMenuHandler alloc] init];
    });
    return inst;
}

- (UIViewController *)topViewController {
    UIViewController *vc = MTSKeyWindow().rootViewController;
    while (vc.presentedViewController) {
        vc = vc.presentedViewController;
    }
    return vc;
}

- (void)quickToggleTheme {
    MTSEnsurePreferencesLoaded();
    UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [haptic impactOccurred];

    BOOL currentlyDark = MTSIsDarkActive();
    atomic_store_explicit(&gThemeMode, currentlyDark ? MTSDarkThemeModeLight : MTSDarkThemeModeDark, memory_order_relaxed);
    MTSSavePreferences();
    MTSRefreshAllUIOnMain(YES);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.10 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        MTSRefreshAllUIOnMain(YES);
    });
}

- (void)presentMenu {
    MTSEnsurePreferencesLoaded();
    UIViewController *top = [self topViewController];
    if (!top || [top isKindOfClass:[UIAlertController class]]) return;

    UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [haptic impactOccurred];

    int mode = atomic_load_explicit(&gThemeMode, memory_order_relaxed);
    uint32_t style = atomic_load_explicit(&gDarkStyle, memory_order_relaxed);
    BOOL dim = atomic_load_explicit(&gDimAccents, memory_order_relaxed) != 0;
    BOOL web = atomic_load_explicit(&gWebViewDark, memory_order_relaxed) != 0;
    BOOL glass = atomic_load_explicit(&gGlassNav, memory_order_relaxed) != 0;
    BOOL btnVis = atomic_load_explicit(&gBtnVisible, memory_order_relaxed) != 0;
    uint64_t kcFixes = atomic_load_explicit(&gKeychainFixCount, memory_order_relaxed);

    os_unfair_lock_lock(&gMetalLock);
    BOOL metalReady = (gPipelineCache.count > 0);
    BOOL metalFailed = gShaderFailed;
    os_unfair_lock_unlock(&gMetalLock);

    NSString *modeName = (mode == MTSDarkThemeModeAuto) ? @"Авто (iOS)" :
                         (mode == MTSDarkThemeModeDark) ? @"Всегда тёмная" : @"Светлая";
    NSString *styleName = (style == MTSDarkStyleGraphite) ? @"Graphite" :
                          (style == MTSDarkStyleOLED) ? @"OLED Black" : @"Classic Invert";
    NSString *metalState = metalFailed ? @"ошибка" : (metalReady ? @"готов" : @"компиляция…");

    NSString *statusLine = (kcFixes > 0)
        ? [NSString stringWithFormat:@"Metal: %@ • Keychain-фикс: %llu", metalState, (unsigned long long)kcFixes]
        : [NSString stringWithFormat:@"Metal: %@", metalState];
    NSString *msg = [NSString stringWithFormat:@"Режим: %@ • Стиль: %@\n%@\nУдержание ⚙ — вкл/выкл • Жест: двойной тап 1 пальцем",
                     modeName, styleName, statusLine];

    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"Мой МТС — Тёмная тема (v4.2.1)"
                                                                   message:msg
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    sheet.overrideUserInterfaceStyle = MTSIsDarkActive() ? UIUserInterfaceStyleDark : UIUserInterfaceStyleLight;

    void (^applyAndRedraw)(void) = ^{
        MTSSavePreferences();
        MTSRefreshAllUIOnMain(YES);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.10 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            MTSRefreshAllUIOnMain(YES);
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.30 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            MTSApplyStatusBarOnMain(MTSIsDarkActive());
        });
    };

    [sheet addAction:[UIAlertAction actionWithTitle:(mode == MTSDarkThemeModeAuto ? @"✓ Режим: Авто (как в iOS)" : @"Режим: Авто (как в iOS)")
                                              style:UIAlertActionStyleDefault
                                            handler:^(__unused UIAlertAction *a) {
        atomic_store_explicit(&gThemeMode, MTSDarkThemeModeAuto, memory_order_relaxed);
        applyAndRedraw();
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:(mode == MTSDarkThemeModeDark ? @"✓ Режим: Всегда тёмная" : @"Режим: Всегда тёмная")
                                              style:UIAlertActionStyleDefault
                                            handler:^(__unused UIAlertAction *a) {
        atomic_store_explicit(&gThemeMode, MTSDarkThemeModeDark, memory_order_relaxed);
        applyAndRedraw();
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:(mode == MTSDarkThemeModeLight ? @"✓ Режим: Всегда светлая" : @"Режим: Всегда светлая")
                                              style:UIAlertActionStyleDefault
                                            handler:^(__unused UIAlertAction *a) {
        atomic_store_explicit(&gThemeMode, MTSDarkThemeModeLight, memory_order_relaxed);
        applyAndRedraw();
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:(style == MTSDarkStyleGraphite ? @"✓ Стиль: Graphite (тёмно-серый)" : @"Стиль: Graphite (тёмно-серый)")
                                              style:UIAlertActionStyleDefault
                                            handler:^(__unused UIAlertAction *a) {
        atomic_store_explicit(&gDarkStyle, MTSDarkStyleGraphite, memory_order_relaxed);
        applyAndRedraw();
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:(style == MTSDarkStyleOLED ? @"✓ Стиль: OLED Black (чистый чёрный)" : @"Стиль: OLED Black (чистый чёрный)")
                                              style:UIAlertActionStyleDefault
                                            handler:^(__unused UIAlertAction *a) {
        atomic_store_explicit(&gDarkStyle, MTSDarkStyleOLED, memory_order_relaxed);
        applyAndRedraw();
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:(style == MTSDarkStyleClassic ? @"✓ Стиль: Classic HSL Invert" : @"Стиль: Classic HSL Invert")
                                              style:UIAlertActionStyleDefault
                                            handler:^(__unused UIAlertAction *a) {
        atomic_store_explicit(&gDarkStyle, MTSDarkStyleClassic, memory_order_relaxed);
        applyAndRedraw();
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:(glass ? @"Стекло для навигации: Вкл ✓" : @"Стекло для навигации: Выкл")
                                              style:UIAlertActionStyleDefault
                                            handler:^(__unused UIAlertAction *a) {
        atomic_store_explicit(&gGlassNav, glass ? 0 : 1, memory_order_relaxed);
        applyAndRedraw();
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:(dim ? @"Яркость акцентов: Приглушённая ✓" : @"Яркость акцентов: Обычная")
                                              style:UIAlertActionStyleDefault
                                            handler:^(__unused UIAlertAction *a) {
        atomic_store_explicit(&gDimAccents, dim ? 0 : 1, memory_order_relaxed);
        applyAndRedraw();
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:(web ? @"Веб-страницы (WebView): Вкл ✓" : @"Веб-страницы (WebView): Выкл")
                                              style:UIAlertActionStyleDefault
                                            handler:^(__unused UIAlertAction *a) {
        atomic_store_explicit(&gWebViewDark, web ? 0 : 1, memory_order_relaxed);
        applyAndRedraw();
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:(btnVis ? @"Иконка ⚙ на экране: Показана ✓" : @"Иконка ⚙ на экране: Скрыта")
                                              style:UIAlertActionStyleDefault
                                            handler:^(__unused UIAlertAction *a) {
        BOOL next = !btnVis;
        atomic_store_explicit(&gBtnVisible, next ? 1 : 0, memory_order_relaxed);
        MTSSavePreferences();
        MTSUpdateGearButtonOnMain(MTSIsDarkActive());
        if (!next) {
            UIAlertController *hint = [UIAlertController alertControllerWithTitle:@"Иконка скрыта"
                                                                          message:@"Чтобы снова открыть настройки и вернуть шестерёнку, сделайте двойной тап одним пальцем в любом месте экрана."
                                                                   preferredStyle:UIAlertControllerStyleAlert];
            hint.overrideUserInterfaceStyle = MTSIsDarkActive() ? UIUserInterfaceStyleDark : UIUserInterfaceStyleLight;
            [hint addAction:[UIAlertAction actionWithTitle:@"Понятно" style:UIAlertActionStyleDefault handler:nil]];
            UIViewController *t = [self topViewController];
            if (t && ![t isKindOfClass:[UIAlertController class]]) {
                [t presentViewController:hint animated:YES completion:nil];
            }
        }
    }]];

    [sheet addAction:[UIAlertAction actionWithTitle:@"Закрыть" style:UIAlertActionStyleCancel handler:nil]];

    UIPopoverPresentationController *pop = sheet.popoverPresentationController;
    if (pop) {
        if (gGearView && !gGearView.hidden && gGearView.superview) {
            pop.sourceView = gGearView;
            pop.sourceRect = gGearView.bounds;
        } else {
            pop.sourceView = top.view;
            pop.sourceRect = CGRectMake(CGRectGetMidX(top.view.bounds), CGRectGetMidY(top.view.bounds), 1, 1);
            pop.permittedArrowDirections = 0;
        }
    }

    [top presentViewController:sheet animated:YES completion:nil];
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    for (UIView *cur = touch.view; cur && cur != gestureRecognizer.view; cur = cur.superview) {
        if (gGearView && !gGearView.hidden && cur == gGearView) {
            return NO;
        }
        if ([cur isKindOfClass:[UIControl class]] ||
            [cur isKindOfClass:[UITextField class]] ||
            [cur isKindOfClass:[UITextView class]]) {
            return NO;
        }
    }
    return YES;
}

- (void)handleSingleFingerDoubleTap:(UITapGestureRecognizer *)gr {
    if (gr.state == UIGestureRecognizerStateRecognized) {
        [self presentMenu];
    }
}

@end

static void MTSInstallGestureOnWindow(UIWindow *w) {
    if (!w) return;
    if (!MTSIsMainAppWindow(w)) return;
    if (![objc_getAssociatedObject(w, kGestureAddedKey) boolValue]) {
        objc_setAssociatedObject(w, kGestureAddedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:[MTSDarkMenuHandler shared]
                                                                              action:@selector(handleSingleFingerDoubleTap:)];
        tap.numberOfTouchesRequired = 1;
        tap.numberOfTapsRequired = 2; // Double tap with 1 finger
        tap.cancelsTouchesInView = NO;
        tap.delaysTouchesBegan = NO;
        tap.delaysTouchesEnded = NO;
        tap.delegate = [MTSDarkMenuHandler shared];
        [w addGestureRecognizer:tap];
    }
    MTSAttachGearToWindowOnMain(w);
}

#pragma mark - Async Metal Pipeline Cache & Per-Frame Encoding

static BOOL MTSIsSupportedPixelFormat(MTLPixelFormat fmt, uint32_t *outIsLinear) {
    switch (fmt) {
        case MTLPixelFormatBGRA8Unorm:
        case MTLPixelFormatRGBA8Unorm:
        case MTLPixelFormatRGB10A2Unorm:
            *outIsLinear = 0u;
            return YES;
        case MTLPixelFormatBGRA8Unorm_sRGB:
        case MTLPixelFormatRGBA8Unorm_sRGB:
        case MTLPixelFormatRGBA16Float:
            *outIsLinear = 1u;
            return YES;
#if !TARGET_OS_SIMULATOR
        case MTLPixelFormatBGRA10_XR:
        case MTLPixelFormatBGR10_XR:
            *outIsLinear = 0u;
            return YES;
        case MTLPixelFormatBGRA10_XR_sRGB:
        case MTLPixelFormatBGR10_XR_sRGB:
            *outIsLinear = 1u;
            return YES;
#endif
        default:
            return NO;
    }
}

static void MTSCompilePipelineAsync(id<MTLDevice> device, MTLPixelFormat fmt) {
    if (!device || fmt == MTLPixelFormatInvalid) return;

    os_unfair_lock_lock(&gMetalLock);
    if (gShaderFailed || gCachedDevice != device || !gCachedLibrary ||
        gPipelineCache[@(fmt)] != nil || [gCompilingFormats containsObject:@(fmt)]) {
        os_unfair_lock_unlock(&gMetalLock);
        return;
    }
    [gCompilingFormats addObject:@(fmt)];
    id<MTLLibrary> lib = gCachedLibrary;
    os_unfair_lock_unlock(&gMetalLock);

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        id<MTLFunction> vs = [lib newFunctionWithName:@"mts_dark_vs"];
        id<MTLFunction> fs = [lib newFunctionWithName:@"mts_dark_fs"];
        if (!vs || !fs) {
            NSLog(@"[MTSDarkMode] Missing shader functions");
            os_unfair_lock_lock(&gMetalLock);
            if (gCachedDevice == device) {
                [gCompilingFormats removeObject:@(fmt)];
                gShaderFailed = YES;
            }
            os_unfair_lock_unlock(&gMetalLock);
            MTSDismissMetalCoverOnMain(YES);
            return;
        }

        MTLRenderPipelineDescriptor *desc = [[MTLRenderPipelineDescriptor alloc] init];
        desc.label = @"MTSDarkModePipeline";
        desc.vertexFunction = vs;
        desc.fragmentFunction = fs;
        desc.colorAttachments[0].pixelFormat = fmt;
        desc.colorAttachments[0].blendingEnabled = NO;

        [device newRenderPipelineStateWithDescriptor:desc
                                   completionHandler:^(id<MTLRenderPipelineState> pso, NSError *psoErr) {
            BOOL stored = NO;
            os_unfair_lock_lock(&gMetalLock);
            if (gCachedDevice == device) {
                [gCompilingFormats removeObject:@(fmt)];
                if (pso) {
                    gPipelineCache[@(fmt)] = pso;
                    stored = YES;
                }
            }
            os_unfair_lock_unlock(&gMetalLock);

            if (stored) {
                if (MTSIsDarkActive() || MTSIsGlassNavActive()) {
                    MTSRefreshAllUIOnMain(YES);
                }
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    MTSDismissMetalCoverOnMain(YES);
                });
            } else if (psoErr) {
                NSLog(@"[MTSDarkMode] Failed to create pipeline for format %lu: %@",
                      (unsigned long)fmt, psoErr);
                MTSDismissMetalCoverOnMain(YES);
            }
        }];
    });
}

static void MTSWarmupMetalAsync(id<MTLDevice> device, MTLPixelFormat fmt) {
    if (!device) return;

    BOOL needCompileLib = NO;
    BOOL libAlreadyReady = NO;

    os_unfair_lock_lock(&gMetalLock);
    if (gShaderFailed) {
        os_unfair_lock_unlock(&gMetalLock);
        return;
    }
    if (gCachedDevice != device) {
        gCachedDevice     = device;
        gCachedLibrary    = nil;
        gLibraryCompiling = NO;
        gPipelineCache    = [NSMutableDictionary dictionary];
        gCompilingFormats = [NSMutableSet set];
        gPendingFormats   = [NSMutableSet set];
    }
    if (gCachedLibrary) {
        libAlreadyReady = YES;
    } else {
        if (fmt != MTLPixelFormatInvalid) {
            [gPendingFormats addObject:@(fmt)];
        }
        if (!gLibraryCompiling) {
            gLibraryCompiling = YES;
            needCompileLib = YES;
        }
    }
    os_unfair_lock_unlock(&gMetalLock);

    if (libAlreadyReady) {
        if (fmt != MTLPixelFormatInvalid) {
            MTSCompilePipelineAsync(device, fmt);
        }
        return;
    }
    if (!needCompileLib) return;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        void (^finishLib)(id<MTLLibrary>, NSError *) = ^(id<MTLLibrary> lib, NSError *err) {
            NSArray<NSNumber *> *pending = nil;
            os_unfair_lock_lock(&gMetalLock);
            if (gCachedDevice == device) {
                gLibraryCompiling = NO;
                if (lib) {
                    gCachedLibrary = lib;
                    pending = [gPendingFormats allObjects];
                    [gPendingFormats removeAllObjects];
                } else {
                    gShaderFailed = YES;
                    [gPendingFormats removeAllObjects];
                }
            }
            os_unfair_lock_unlock(&gMetalLock);

            if (lib) {
                for (NSNumber *n in pending) {
                    MTSCompilePipelineAsync(device, (MTLPixelFormat)n.unsignedIntegerValue);
                }
            } else {
                NSLog(@"[MTSDarkMode] Failed to compile Metal shader: %@", err);
                MTSDismissMetalCoverOnMain(YES);
            }
        };

#ifdef MTS_HAS_PRECOMPILED_METALLIB
        NSError *binErr = nil;
        dispatch_data_t libData = dispatch_data_create(kMTSDarkMetalLib,
                                                       sizeof(kMTSDarkMetalLib),
                                                       NULL,
                                                       DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        id<MTLLibrary> precompiled = [device newLibraryWithData:libData error:&binErr];
        if (precompiled) {
            finishLib(precompiled, nil);
            return;
        }
        NSLog(@"[MTSDarkMode] Precompiled metallib warning: %@, compiling MSL source async", binErr);
#endif
        NSString *src = [NSString stringWithUTF8String:kMTSDarkMetalSource];
        if (!src) {
            finishLib(nil, nil);
            return;
        }
        [device newLibraryWithSource:src options:nil completionHandler:finishLib];
    });
}

static void MTSWarmupMetalEarly(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
            if (dev) {
                MTSWarmupMetalAsync(dev, MTLPixelFormatBGRA8Unorm);
#if !TARGET_OS_SIMULATOR
                MTSWarmupMetalAsync(dev, MTLPixelFormatBGRA10_XR);
#endif
            }
        });
    });
}

static id<MTLRenderPipelineState> MTSGetPipelineNonBlocking(id<MTLDevice> device, MTLPixelFormat fmt) {
    if (!device) return nil;

    os_unfair_lock_lock(&gMetalLock);
    if (gShaderFailed) {
        os_unfair_lock_unlock(&gMetalLock);
        return nil;
    }
    id<MTLRenderPipelineState> pso = (gCachedDevice == device) ? gPipelineCache[@(fmt)] : nil;
    os_unfair_lock_unlock(&gMetalLock);

    if (pso) return pso;
    MTSWarmupMetalAsync(device, fmt);
    return nil;
}

static id<MTLTexture> MTSGetScratchTexture(id layer, id<MTLTexture> target) {
    if (!layer || !target) return nil;
    os_unfair_lock_lock(&gMetalLock);
    id<MTLTexture> scratch = objc_getAssociatedObject(layer, kScratchTextureKey);
    if (!scratch ||
        scratch.device != target.device ||
        scratch.width != target.width ||
        scratch.height != target.height ||
        scratch.pixelFormat != target.pixelFormat) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:target.pixelFormat
                                                                                      width:target.width
                                                                                     height:target.height
                                                                                  mipmapped:NO];
        td.storageMode = MTLStorageModePrivate;
        td.usage = MTLTextureUsageShaderRead;
        scratch = [target.device newTextureWithDescriptor:td];
        objc_setAssociatedObject(layer, kScratchTextureKey, scratch, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    os_unfair_lock_unlock(&gMetalLock);
    return scratch;
}

static void (*gOrigFMLSetFramebufferOnly)(id, SEL, BOOL) = NULL;

static void MTSEncodeDarkPass(id drawable, id<MTLCommandBuffer> cmdBuf) {
    BOOL darkOn = MTSIsDarkActive();
    BOOL glassOn = MTSIsGlassNavActive() && (atomic_load_explicit(&gKeyboardVisible, memory_order_relaxed) == 0);
    if ((!darkOn && !glassOn) || !drawable || !cmdBuf) return;
    if (cmdBuf.status >= MTLCommandBufferStatusCommitted) return;

    if (objc_getAssociatedObject(drawable, kDrawableDoneKey) != nil) return;

    SEL selTex = @selector(texture);
    SEL selLayer = @selector(layer);
    if (![drawable respondsToSelector:selTex] || ![drawable respondsToSelector:selLayer]) return;

    @autoreleasepool {
        id<MTLTexture> tex = ((id<MTLTexture> (*)(id, SEL))objc_msgSend)(drawable, selTex);
        id layer = ((id (*)(id, SEL))objc_msgSend)(drawable, selLayer);
        if (!tex || !layer) return;
        if (tex.textureType != MTLTextureType2D || tex.width == 0 || tex.height == 0) return;
        if (tex.storageMode == MTLStorageModeMemoryless) return;
        if ((tex.usage & MTLTextureUsageRenderTarget) == 0) return;
        if ((tex.usage & MTLTextureUsageShaderRead) == 0) {
            if (gOrigFMLSetFramebufferOnly) {
                gOrigFMLSetFramebufferOnly(layer, @selector(setFramebufferOnly:), NO);
            }
            return;
        }

        uint32_t isLinear = 0u;
        if (!MTSIsSupportedPixelFormat(tex.pixelFormat, &isLinear)) return;

        id<MTLRenderPipelineState> pso = MTSGetPipelineNonBlocking(tex.device, tex.pixelFormat);
        if (!pso) return;

        id<MTLTexture> scratch = MTSGetScratchTexture(layer, tex);
        if (!scratch) return;

        id<MTLBlitCommandEncoder> blit = [cmdBuf blitCommandEncoder];
        if (!blit) return;
        blit.label = @"MTSDarkCopy";
        [blit copyFromTexture:tex
                  sourceSlice:0
                  sourceLevel:0
                 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(tex.width, tex.height, 1)
                    toTexture:scratch
             destinationSlice:0
             destinationLevel:0
            destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit endEncoding];

        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = tex;
        rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;

        id<MTLRenderCommandEncoder> enc = [cmdBuf renderCommandEncoderWithDescriptor:rp];
        if (!enc) return;
        enc.label = @"MTSDarkShader";

        float sc = MTSLoadAtomicFloat(&gScaleBits);
        float winW = MTSLoadAtomicFloat(&gWinWidthPtBits);
        if (winW > 100.0f && tex.width > 0) {
            float derived = (float)tex.width / winW;
            if (derived >= 1.0f && derived <= 4.5f) {
                sc = derived;
            }
        }
        if (sc < 1.0f) sc = 2.0f;

        MTSDarkUniforms uniforms;
        uniforms.style        = atomic_load_explicit(&gDarkStyle, memory_order_relaxed);
        uniforms.isLinear     = isLinear;
        uniforms.darkActive   = darkOn ? 1u : 0u;
        uniforms.glassMode    = glassOn ? 1u : 0u;
        uniforms.dimAccents   = (atomic_load_explicit(&gDimAccents, memory_order_relaxed) != 0) ? 1.0f : 0.0f;
        uniforms.scale        = sc;
        uniforms.safeTopPx    = MTSLoadAtomicFloat(&gSafeTopPtBits) * sc;
        uniforms.safeBottomPx = MTSLoadAtomicFloat(&gSafeBotPtBits) * sc;

        [enc setRenderPipelineState:pso];
        [enc setCullMode:MTLCullModeNone];
        [enc setFragmentTexture:scratch atIndex:0];
        [enc setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [enc endEncoding];

        objc_setAssociatedObject(drawable, kDrawableDoneKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

#pragma mark - Safe Swizzle Helper

static IMP MTSSwizzleInstance(Class cls, SEL sel, IMP newIMP) {
    if (!cls || !sel || !newIMP) return NULL;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NULL;
    IMP cur = method_getImplementation(m);
    if (cur == newIMP) return NULL;
    const char *types = method_getTypeEncoding(m);
    if (class_addMethod(cls, sel, newIMP, types)) {
        return cur;
    }
    return method_setImplementation(m, newIMP);
}

static IMP MTSSwizzleClass(Class cls, SEL sel, IMP newIMP) {
    if (!cls) return NULL;
    return MTSSwizzleInstance(object_getClass(cls), sel, newIMP);
}

#pragma mark - Sideload Fix S2: SwiftFlutterSecureStoragePlugin (Pure ObjC, dlopen-safe)

static void (*gOrigFSSHandle)(id, SEL, id, void (^)(id)) = NULL;

static BOOL MTSIsKeychainEntitlementError(id res) {
    if (!res) return NO;
    Class errCls = objc_getClass("FlutterError");
    if (errCls && ![res isKindOfClass:errCls]) return NO;
    if (![res respondsToSelector:@selector(code)]) return NO;

    NSString *code = ((NSString *(*)(id, SEL))objc_msgSend)(res, @selector(code));
    NSString *msg  = [res respondsToSelector:@selector(message)]
                     ? ((NSString *(*)(id, SEL))objc_msgSend)(res, @selector(message))
                     : nil;
    id det         = [res respondsToSelector:@selector(details)]
                     ? ((id (*)(id, SEL))objc_msgSend)(res, @selector(details))
                     : nil;
    NSString *detStr = (det && [det respondsToSelector:@selector(description)]) ? [det description] : nil;

    NSString *parts[3] = { code, msg, detStr };
    for (int i = 0; i < 3; i++) {
        NSString *s = parts[i];
        if ([s isKindOfClass:[NSString class]]) {
            if ([s containsString:@"34018"] ||
                [s rangeOfString:@"entitlement" options:NSCaseInsensitiveSearch].location != NSNotFound) {
                return YES;
            }
        }
    }
    return NO;
}

static id MTSStripGroupIdFromCall(id call) {
    if (!call) return nil;
    if (![call respondsToSelector:@selector(method)] || ![call respondsToSelector:@selector(arguments)]) {
        return nil;
    }
    NSString *method = ((NSString *(*)(id, SEL))objc_msgSend)(call, @selector(method));
    id args = ((id (*)(id, SEL))objc_msgSend)(call, @selector(arguments));
    if (!method || ![args isKindOfClass:[NSDictionary class]]) return nil;

    NSDictionary *dict = (NSDictionary *)args;
    NSMutableDictionary *mut = nil;

    id opts = dict[@"options"];
    if ([opts isKindOfClass:[NSDictionary class]]) {
        id g = ((NSDictionary *)opts)[@"groupId"];
        if (g != nil && g != [NSNull null]) {
            mut = [dict mutableCopy];
            NSMutableDictionary *mutOpts = [(NSDictionary *)opts mutableCopy];
            [mutOpts removeObjectForKey:@"groupId"];
            mut[@"options"] = [mutOpts copy];
        }
    }
    id topGroup = dict[@"groupId"];
    if (topGroup != nil && topGroup != [NSNull null]) {
        if (!mut) mut = [dict mutableCopy];
        [mut removeObjectForKey:@"groupId"];
    }
    if (!mut) return nil;

    Class callCls = objc_getClass("FlutterMethodCall");
    SEL selMake = @selector(methodCallWithMethodName:arguments:);
    if (!callCls || ![callCls respondsToSelector:selMake]) return nil;
    return ((id (*)(id, SEL, NSString *, id))objc_msgSend)(callCls, selMake, method, [mut copy]);
}

static void mts_fss_handleMethodCall(id self, SEL _cmd, id call, void (^result)(id)) {
    if (atomic_load_explicit(&gStripKeychainGroup, memory_order_relaxed) != 0) {
        id stripped = MTSStripGroupIdFromCall(call);
        if (stripped) {
            atomic_fetch_add_explicit(&gKeychainFixCount, 1, memory_order_relaxed);
            gOrigFSSHandle(self, _cmd, stripped, result);
            return;
        }
        gOrigFSSHandle(self, _cmd, call, result);
        return;
    }

    void (^origResult)(id) = [result copy];
    void (^wrappedResult)(id) = ^(id res) {
        if (MTSIsKeychainEntitlementError(res)) {
            id stripped = MTSStripGroupIdFromCall(call);
            if (stripped) {
                atomic_store_explicit(&gStripKeychainGroup, 1, memory_order_relaxed);
                atomic_fetch_add_explicit(&gKeychainFixCount, 1, memory_order_relaxed);
                gOrigFSSHandle(self, _cmd, stripped, origResult);
                return;
            }
        }
        if (origResult) {
            origResult(res);
        }
    };
    gOrigFSSHandle(self, _cmd, call, wrappedResult);
}

#pragma mark - Sideload Fix S3: NSFileManager App Group Container Fallback

static NSURL *(*gOrigFMContainerURL)(id, SEL, NSString *) = NULL;

static NSURL *mts_fm_containerURLForGroup(NSFileManager *self, SEL _cmd, NSString *groupIdentifier) {
    NSURL *orig = gOrigFMContainerURL(self, _cmd, groupIdentifier);
    if (orig || ![groupIdentifier isKindOfClass:[NSString class]] || groupIdentifier.length == 0) {
        return orig;
    }
    NSString *appSupport = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    if (!appSupport) return nil;

    NSCharacterSet *bad = [[NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-"] invertedSet];
    NSString *safeName = [[groupIdentifier componentsSeparatedByCharactersInSet:bad] componentsJoinedByString:@"_"];
    NSString *fallbackPath = [[appSupport stringByAppendingPathComponent:@"MTSGroupFallback"] stringByAppendingPathComponent:safeName];

    NSError *err = nil;
    if ([self createDirectoryAtPath:fallbackPath withIntermediateDirectories:YES attributes:nil error:&err]) {
        atomic_fetch_add_explicit(&gAppGroupFixCount, 1, memory_order_relaxed);
        return [NSURL fileURLWithPath:fallbackPath isDirectory:YES];
    }
    return nil;
}

#pragma mark - Hook A: NSBundle (FLTDisablePartialRepaint = YES only)

static id (*gOrigBundleObjForKey)(id, SEL, NSString *) = NULL;

static id mts_bundle_objectForInfoDictionaryKey(NSBundle *self, SEL _cmd, NSString *key) {
    if (self == gMainBundle &&
        [key isKindOfClass:[NSString class]] &&
        [key isEqualToString:@"FLTDisablePartialRepaint"]) {
        return @YES;
    }
    return gOrigBundleObjForKey(self, _cmd, key);
}

#pragma mark - Hook B: FlutterMetalLayer (Keep framebufferOnly = NO)

static void mts_fml_setFramebufferOnly(id self, SEL _cmd, BOOL flag) {
    (void)flag;
    gOrigFMLSetFramebufferOnly(self, _cmd, NO);
}

#pragma mark - Hook C: FlutterDrawable (flutterPrepareForPresent:)

static void (*gOrigFDPrepareForPresent)(id, SEL, id) = NULL;

static void mts_fd_prepareForPresent(id self, SEL _cmd, id<MTLCommandBuffer> commandBuffer) {
    MTSEncodeDarkPass(self, commandBuffer);
    gOrigFDPrepareForPresent(self, _cmd, commandBuffer);
}

#pragma mark - Hook D: FlutterViewController, Status Bar & Splash

static UIStatusBarStyle (*gOrigFVCStatusBar)(id, SEL) = NULL;
static UIStatusBarStyle (*gOrigFVCGetStatusBarStyle)(id, SEL) = NULL;
static void (*gOrigFVCViewDidLoad)(id, SEL) = NULL;
static void (*gOrigFVCViewWillAppear)(id, SEL, BOOL) = NULL;
static void (*gOrigFVCViewDidAppear)(id, SEL, BOOL) = NULL;
static void (*gOrigFVCTraitChanged)(id, SEL, UITraitCollection *) = NULL;
static UIView *(*gOrigFVCSplashFromSB)(id, SEL, NSString *) = NULL;
static void (*gOrigFVCLoadDefaultSplash)(id, SEL) = NULL;
static BOOL (*gOrigFVCInstallSplash)(id, SEL) = NULL;
static void (*gOrigFVCSetSplash)(id, SEL, UIView *) = NULL;
static void (*gOrigFVCRemoveSplash)(id, SEL, void (^)(void)) = NULL;

static UIStatusBarStyle mts_fvc_preferredStatusBarStyle(UIViewController *self, SEL _cmd) {
    (void)self; (void)_cmd;
    MTSEnsurePreferencesLoaded();
    return MTSIsDarkActive() ? UIStatusBarStyleLightContent : UIStatusBarStyleDarkContent;
}

static UIStatusBarStyle mts_fvc_statusBarStyle(UIViewController *self, SEL _cmd) {
    (void)self; (void)_cmd;
    MTSEnsurePreferencesLoaded();
    return MTSIsDarkActive() ? UIStatusBarStyleLightContent : UIStatusBarStyleDarkContent;
}

static void mts_fvc_setStatusBarStyle(UIViewController *self, SEL _cmd, UIStatusBarStyle style) {
    (void)style;
    MTSEnsurePreferencesLoaded();
    UIStatusBarStyle desired = MTSIsDarkActive() ? UIStatusBarStyleLightContent : UIStatusBarStyleDarkContent;
    gOrigFVCSetStatusBarStyle(self, _cmd, desired);
}

static void mts_fvc_viewDidLoad(UIViewController *self, SEL _cmd) {
    MTSEnsurePreferencesLoaded();
    MTSWarmupMetalEarly();
    gOrigFVCViewDidLoad(self, _cmd);

    os_unfair_lock_lock(&gTrackLock);
    [gFlutterVCs addObject:self];
    os_unfair_lock_unlock(&gTrackLock);

    MTSThemeFlutterVCSplash(self, MTSIsDarkActive());
    [self setNeedsStatusBarAppearanceUpdate];
}

static void mts_fvc_viewWillAppear(UIViewController *self, SEL _cmd, BOOL animated) {
    MTSEnsurePreferencesLoaded();
    gOrigFVCViewWillAppear(self, _cmd, animated);
    MTSThemeFlutterVCSplash(self, MTSIsDarkActive());
    [self setNeedsStatusBarAppearanceUpdate];
}

static void mts_fvc_viewDidAppear(UIViewController *self, SEL _cmd, BOOL animated) {
    gOrigFVCViewDidAppear(self, _cmd, animated);
    MTSEnsurePreferencesLoaded();
    MTSWarmupMetalEarly();
    MTSInstallDeferredHooks();

    os_unfair_lock_lock(&gTrackLock);
    [gFlutterVCs addObject:self];
    os_unfair_lock_unlock(&gTrackLock);

    if (self.view.window) {
        MTSUpdateWindowMetricsOnMain(self.view.window);
        MTSInstallGestureOnWindow(self.view.window);
    }
    MTSRefreshAllUIOnMain(NO);
}

static void mts_fvc_traitCollectionDidChange(UIViewController *self, SEL _cmd, UITraitCollection *prev) {
    gOrigFVCTraitChanged(self, _cmd, prev);
    if (!prev || prev.userInterfaceStyle != self.traitCollection.userInterfaceStyle) {
        MTSRefreshAllUIOnMain(YES);
    }
}

static UIView *mts_fvc_splashFromStoryboard(UIViewController *self, SEL _cmd, NSString *name) {
    MTSEnsurePreferencesLoaded();
    MTSWarmupMetalEarly();
    UIView *v = gOrigFVCSplashFromSB(self, _cmd, name);
    if (v) {
        MTSThemeSplashRecursive(v, MTSIsDarkActive(), 0);
    }
    return v;
}

static void mts_fvc_loadDefaultSplash(UIViewController *self, SEL _cmd) {
    MTSEnsurePreferencesLoaded();
    MTSWarmupMetalEarly();
    gOrigFVCLoadDefaultSplash(self, _cmd);
    MTSThemeFlutterVCSplash(self, MTSIsDarkActive());
}

static BOOL mts_fvc_installSplash(UIViewController *self, SEL _cmd) {
    MTSEnsurePreferencesLoaded();
    MTSWarmupMetalEarly();
    BOOL ok = gOrigFVCInstallSplash(self, _cmd);
    MTSThemeFlutterVCSplash(self, MTSIsDarkActive());
    return ok;
}

static void mts_fvc_setSplashScreenView(UIViewController *self, SEL _cmd, UIView *splash) {
    MTSEnsurePreferencesLoaded();
    MTSWarmupMetalEarly();
    if (splash) {
        MTSThemeSplashRecursive(splash, MTSIsDarkActive(), 0);
    }
    gOrigFVCSetSplash(self, _cmd, splash);
}

static void mts_fvc_removeSplash(UIViewController *self, SEL _cmd, void (^completion)(void)) {
    UIWindow *w = self.view.window ?: MTSKeyWindow();
    if (w) {
        MTSShowMetalCoverIfNeededOnMain(w);
    }
    gOrigFVCRemoveSplash(self, _cmd, completion);
    MTSRevealGearOnMain();
}

static void mts_platform_setOverlayStyle(id self, SEL _cmd, NSDictionary *style) {
    gPlatformPlugin = self;
    if ([style isKindOfClass:[NSDictionary class]]) {
        gLastOrigOverlayDict = [style copy];
        MTSEnsurePreferencesLoaded();
        BOOL dark = MTSIsDarkActive();
        NSMutableDictionary *mut = [style mutableCopy];
        mut[@"statusBarBrightness"]     = dark ? @"Brightness.dark"  : @"Brightness.light";
        mut[@"statusBarIconBrightness"] = dark ? @"Brightness.light" : @"Brightness.dark";
        gOrigPlatformOverlay(self, _cmd, mut);
        return;
    }
    gOrigPlatformOverlay(self, _cmd, style);
}

#pragma mark - Hook E: UIWindow (Gesture, Floating Gear, Metrics, Splash)

static void (*gOrigWindowMakeKey)(id, SEL) = NULL;
static void (*gOrigWindowDidAddSubview)(id, SEL, UIView *) = NULL;
static void (*gOrigWindowLayoutSubviews)(id, SEL) = NULL;

static void mts_window_makeKeyAndVisible(UIWindow *self, SEL _cmd) {
    MTSEnsurePreferencesLoaded();
    MTSWarmupMetalEarly();
    if (MTSIsMainAppWindow(self)) {
        self.backgroundColor = MTSIsDarkActive() ? MTSBaseBgColor() : [UIColor whiteColor];
        MTSUpdateWindowMetricsOnMain(self);
        MTSThemeFlutterVCSplash(self.rootViewController, MTSIsDarkActive());
    }
    gOrigWindowMakeKey(self, _cmd);
    MTSInstallDeferredHooks();
    MTSInstallGestureOnWindow(self);
    MTSRefreshAllUIOnMain(NO);
}

static void mts_window_didAddSubview(UIWindow *self, SEL _cmd, UIView *subview) {
    gOrigWindowDidAddSubview(self, _cmd, subview);
    if (gGearView && gGearView.superview == self && subview != gGearView && !gReorderingGear) {
        MTSBringGearToFront(self);
    }
}

static void mts_window_layoutSubviews(UIWindow *self, SEL _cmd) {
    gOrigWindowLayoutSubviews(self, _cmd);
    if (MTSIsMainAppWindow(self)) {
        MTSUpdateWindowMetricsOnMain(self);
    }
    if (gGearView && gGearView.superview == self && !gGearView.isDragging) {
        if (!CGSizeEqualToSize(self.bounds.size, gGearView.lastSuperSize) ||
            !UIEdgeInsetsEqualToEdgeInsets(self.safeAreaInsets, gGearView.lastSafeInsets)) {
            [gGearView snapToEdgeAnimated:NO];
        }
    }
}

#pragma mark - Hook F: Native MTSMoneyBY.framework ("МТС Деньги")

static UIColor *(*gOrigColorNamedInBundle)(id, SEL, NSString *, NSBundle *, UITraitCollection *) = NULL;
static void (*gOrigVCViewWillAppear)(id, SEL, BOOL) = NULL;

static UIColor *MTSMoneyDarkColor(NSString *name) {
    BOOL oled = (MTSCurrentStyle() == MTSDarkStyleOLED);
    static NSDictionary<NSString *, NSNumber *> *sFixed = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sFixed = @{
            @"MTSTextBlack":                       @(0xF0F2F5),
            @"MTSTextDarkGrey":                    @(0xD2D6DC),
            @"MTSTextGrey":                        @(0x98A2AD),
            @"MTSTextSecondary":                   @(0x98A2AD),
            @"MTSTextTertiary":                    @(0x727C87),
            @"MTSTextLightGrey":                   @(0x68717C),
            @"MTSTextInactiveTabbar":              @(0x7B848E),
            @"MTSGrey":                            @(0x26292E),
            @"MTSBorder":                          @(0x32363D),
            @"MTSSeparator":                       @(0x2A2D33),
            @"MTSControlsInactive":                @(0x2A2E34),
            @"MTSControlsInactiveTabBar":          @(0x7B848E),
            @"MTSButtonPressed":                   @(0xC41628),
            @"MTSSecondaryButtonPressedBackgound": @(0x2F333A),
            @"MTSSecondaryButtonPressedText":      @(0xE5E8EC),
            @"MTSHint":                            @(0x8A949E),
            @"MTSInfoGrey":                        @(0x8E97A1),
            @"MTSNegativeButtonText":              @(0xFF5263),
            @"MTSRed":                             @(0xFF2E43),
            @"MTSBlue":                            @(0x3D95FF),
            @"MTSBlueRedisign":                    @(0x3D95FF),
            @"MTSGreen":                           @(0x38C172),
            @"MTSPurple":                          @(0xA77BFF),
            @"MTSWarningYellow":                   @(0xFFD14D),
        };
    });

    if ([name isEqualToString:@"MTSLightGrey"]) {
        return MTSHex(oled ? 0x141417 : 0x1E2025, 1.0);
    }
    if ([name isEqualToString:@"MTSLoderBackgroundColor"]) {
        return MTSHex(oled ? 0x0A0A0C : 0x16181B, 0.92);
    }
    NSNumber *hex = sFixed[name];
    if (hex) {
        return MTSHex(hex.unsignedIntValue, 1.0);
    }
    return nil;
}

static UIColor *mts_colorNamedInBundle(Class self, SEL _cmd, NSString *name, NSBundle *bundle, UITraitCollection *traits) {
    if (MTSIsDarkActive() && name && bundle) {
        if ([bundle.bundleIdentifier isEqualToString:@"mtsmoneyby.ResourcesTarget.resources"]) {
            UIColor *dark = MTSMoneyDarkColor(name);
            if (dark) return dark;
        }
    }
    return gOrigColorNamedInBundle(self, _cmd, name, bundle, traits);
}

static BOOL MTSIsMoneyVCClass(Class cls) {
    static NSMutableDictionary<NSString *, NSNumber *> *cache = nil;
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    NSString *key = NSStringFromClass(cls);
    if (!key) return NO;

    os_unfair_lock_lock(&lock);
    if (!cache) cache = [NSMutableDictionary dictionary];
    NSNumber *cached = cache[key];
    os_unfair_lock_unlock(&lock);
    if (cached) return cached.boolValue;

    NSBundle *b = [NSBundle bundleForClass:cls];
    BOOL isMoney = ([b.bundlePath containsString:@"MTSMoneyBY.framework"]);

    os_unfair_lock_lock(&lock);
    cache[key] = @(isMoney);
    os_unfair_lock_unlock(&lock);
    return isMoney;
}

static void mts_vc_viewWillAppear(UIViewController *self, SEL _cmd, BOOL animated) {
    gOrigVCViewWillAppear(self, _cmd, animated);
    if (MTSIsMoneyVCClass([self class])) {
        os_unfair_lock_lock(&gTrackLock);
        [gMoneyVCs addObject:self];
        os_unfair_lock_unlock(&gTrackLock);
        MTSApplyMoneyVCTheme(self, MTSIsDarkActive());
    }
}

#pragma mark - Hook G: Native Yandex Maps (YMKMapView)

static void (*gOrigMapDidMoveToWindow)(id, SEL) = NULL;

static void mts_ymk_didMoveToWindow(UIView *self, SEL _cmd) {
    gOrigMapDidMoveToWindow(self, _cmd);
    if (self.window) {
        os_unfair_lock_lock(&gTrackLock);
        [gMapViews addObject:self];
        os_unfair_lock_unlock(&gTrackLock);
        MTSApplyMapViewTheme(self, MTSIsDarkActive());
    }
}

#pragma mark - Hook H: WKWebView (flutter_inappwebview_ios)

static void (*gOrigWKDidMoveToWindow)(id, SEL) = NULL;

static void mts_wk_didMoveToWindow(WKWebView *self, SEL _cmd) {
    gOrigWKDidMoveToWindow(self, _cmd);
    if (self.window) {
        os_unfair_lock_lock(&gTrackLock);
        [gWebViews addObject:self];
        os_unfair_lock_unlock(&gTrackLock);

        if (![objc_getAssociatedObject(self, kWebViewHookedKey) boolValue]) {
            objc_setAssociatedObject(self, kWebViewHookedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            WKUserContentController *ucc = self.configuration.userContentController;
            if (ucc) {
                NSString *bootJS =
                @"(function(){"
                 "try{"
                  "var mq=window.matchMedia&&window.matchMedia('(prefers-color-scheme: dark)');"
                  "var apply=function(on){"
                   "var el=document.getElementById('__mts_dark_css');"
                   "if(on&&!el){"
                    "el=document.createElement('style');el.id='__mts_dark_css';"
                    "el.textContent='html{filter:invert(1) hue-rotate(180deg) !important;background:#101011 !important;color-scheme:dark !important;}img,video,picture,canvas,iframe,[style*=\"background-image\"]{filter:invert(1) hue-rotate(180deg) !important;}';"
                    "(document.head||document.documentElement).appendChild(el);"
                   "}else if(!on&&el&&el.parentNode){"
                    "el.parentNode.removeChild(el);"
                   "}"
                  "};"
                  "apply(mq?mq.matches:false);"
                  "if(mq&&mq.addEventListener){mq.addEventListener('change',function(e){apply(e.matches);});}"
                 "}catch(e){}"
                "})();";
                WKUserScript *us = [[WKUserScript alloc] initWithSource:bootJS
                                                          injectionTime:WKUserScriptInjectionTimeAtDocumentEnd
                                                       forMainFrameOnly:YES];
                [ucc addUserScript:us];
            }
        }
        MTSApplyWebViewTheme(self, MTSIsDarkActive());
    }
}

#pragma mark - Bootstrap

static void MTSInstallCoreHooks(void) {
    if (!gOrigFSSHandle) {
        Class fssCls = objc_getClass("_TtC22flutter_secure_storage31SwiftFlutterSecureStoragePlugin");
        if (fssCls) {
            IMP orig = MTSSwizzleInstance(fssCls, @selector(handleMethodCall:result:), (IMP)mts_fss_handleMethodCall);
            if (orig) gOrigFSSHandle = (void (*)(id, SEL, id, void (^)(id)))orig;
        }
    }

    Class imgCls = objc_getClass("UIImage");
    if (imgCls) {
        if (!gOrigImgNamed) {
            IMP orig = MTSSwizzleClass(imgCls, @selector(imageNamed:), (IMP)mts_img_named);
            if (orig) gOrigImgNamed = (UIImage *(*)(id, SEL, NSString *))orig;
        }
        if (!gOrigImgNamedTraits) {
            IMP orig = MTSSwizzleClass(imgCls, @selector(imageNamed:inBundle:compatibleWithTraitCollection:), (IMP)mts_img_namedTraits);
            if (orig) gOrigImgNamedTraits = (UIImage *(*)(id, SEL, NSString *, NSBundle *, UITraitCollection *))orig;
        }
        if (!gOrigImgNamedCfg) {
            IMP orig = MTSSwizzleClass(imgCls, @selector(imageNamed:inBundle:withConfiguration:), (IMP)mts_img_namedCfg);
            if (orig) gOrigImgNamedCfg = (UIImage *(*)(id, SEL, NSString *, NSBundle *, UIImageConfiguration *))orig;
        }
    }

    if (!gOrigFMLSetFramebufferOnly) {
        Class fmlCls = objc_getClass("FlutterMetalLayer");
        if (fmlCls) {
            IMP orig = MTSSwizzleInstance(fmlCls, @selector(setFramebufferOnly:), (IMP)mts_fml_setFramebufferOnly);
            if (orig) gOrigFMLSetFramebufferOnly = (void (*)(id, SEL, BOOL))orig;
        }
    }

    if (!gOrigFDPrepareForPresent) {
        Class fdCls = objc_getClass("FlutterDrawable");
        if (fdCls) {
            IMP orig = MTSSwizzleInstance(fdCls, @selector(flutterPrepareForPresent:), (IMP)mts_fd_prepareForPresent);
            if (orig) gOrigFDPrepareForPresent = (void (*)(id, SEL, id))orig;
        }
    }

    Class fvcCls = objc_getClass("FlutterViewController");
    if (fvcCls) {
        if (!gOrigFVCStatusBar) {
            IMP orig = MTSSwizzleInstance(fvcCls, @selector(preferredStatusBarStyle), (IMP)mts_fvc_preferredStatusBarStyle);
            if (orig) gOrigFVCStatusBar = (UIStatusBarStyle (*)(id, SEL))orig;
        }
        if (!gOrigFVCGetStatusBarStyle) {
            IMP orig = MTSSwizzleInstance(fvcCls, @selector(statusBarStyle), (IMP)mts_fvc_statusBarStyle);
            if (orig) gOrigFVCGetStatusBarStyle = (UIStatusBarStyle (*)(id, SEL))orig;
        }
        if (!gOrigFVCSetStatusBarStyle) {
            IMP orig = MTSSwizzleInstance(fvcCls, @selector(setStatusBarStyle:), (IMP)mts_fvc_setStatusBarStyle);
            if (orig) gOrigFVCSetStatusBarStyle = (void (*)(id, SEL, UIStatusBarStyle))orig;
        }
        if (!gOrigFVCViewDidLoad) {
            IMP orig = MTSSwizzleInstance(fvcCls, @selector(viewDidLoad), (IMP)mts_fvc_viewDidLoad);
            if (orig) gOrigFVCViewDidLoad = (void (*)(id, SEL))orig;
        }
        if (!gOrigFVCViewWillAppear) {
            IMP orig = MTSSwizzleInstance(fvcCls, @selector(viewWillAppear:), (IMP)mts_fvc_viewWillAppear);
            if (orig) gOrigFVCViewWillAppear = (void (*)(id, SEL, BOOL))orig;
        }
        if (!gOrigFVCViewDidAppear) {
            IMP orig = MTSSwizzleInstance(fvcCls, @selector(viewDidAppear:), (IMP)mts_fvc_viewDidAppear);
            if (orig) gOrigFVCViewDidAppear = (void (*)(id, SEL, BOOL))orig;
        }
        if (!gOrigFVCTraitChanged) {
            IMP orig = MTSSwizzleInstance(fvcCls, @selector(traitCollectionDidChange:), (IMP)mts_fvc_traitCollectionDidChange);
            if (orig) gOrigFVCTraitChanged = (void (*)(id, SEL, UITraitCollection *))orig;
        }
        if (!gOrigFVCSplashFromSB) {
            IMP orig = MTSSwizzleInstance(fvcCls, @selector(splashScreenFromStoryboard:), (IMP)mts_fvc_splashFromStoryboard);
            if (orig) gOrigFVCSplashFromSB = (UIView *(*)(id, SEL, NSString *))orig;
        }
        if (!gOrigFVCLoadDefaultSplash) {
            IMP orig = MTSSwizzleInstance(fvcCls, @selector(loadDefaultSplashScreenView), (IMP)mts_fvc_loadDefaultSplash);
            if (orig) gOrigFVCLoadDefaultSplash = (void (*)(id, SEL))orig;
        }
        if (!gOrigFVCInstallSplash) {
            IMP orig = MTSSwizzleInstance(fvcCls, @selector(installSplashScreenViewIfNecessary), (IMP)mts_fvc_installSplash);
            if (orig) gOrigFVCInstallSplash = (BOOL (*)(id, SEL))orig;
        }
        if (!gOrigFVCSetSplash) {
            IMP orig = MTSSwizzleInstance(fvcCls, @selector(setSplashScreenView:), (IMP)mts_fvc_setSplashScreenView);
            if (orig) gOrigFVCSetSplash = (void (*)(id, SEL, UIView *))orig;
        }
        if (!gOrigFVCRemoveSplash) {
            IMP orig = MTSSwizzleInstance(fvcCls, @selector(removeSplashScreenWithCompletion:), (IMP)mts_fvc_removeSplash);
            if (orig) gOrigFVCRemoveSplash = (void (*)(id, SEL, void (^)(void)))orig;
        }
    }

    if (!gOrigPlatformOverlay) {
        Class fppCls = objc_getClass("FlutterPlatformPlugin");
        if (fppCls) {
            IMP orig = MTSSwizzleInstance(fppCls, @selector(setSystemChromeSystemUIOverlayStyle:), (IMP)mts_platform_setOverlayStyle);
            if (orig) gOrigPlatformOverlay = (void (*)(id, SEL, NSDictionary *))orig;
        }
    }

    Class winCls = objc_getClass("UIWindow");
    if (winCls) {
        if (!gOrigWindowMakeKey) {
            IMP orig = MTSSwizzleInstance(winCls, @selector(makeKeyAndVisible), (IMP)mts_window_makeKeyAndVisible);
            if (orig) gOrigWindowMakeKey = (void (*)(id, SEL))orig;
        }
        if (!gOrigWindowDidAddSubview) {
            IMP orig = MTSSwizzleInstance(winCls, @selector(didAddSubview:), (IMP)mts_window_didAddSubview);
            if (orig) gOrigWindowDidAddSubview = (void (*)(id, SEL, UIView *))orig;
        }
        if (!gOrigWindowLayoutSubviews) {
            IMP orig = MTSSwizzleInstance(winCls, @selector(layoutSubviews), (IMP)mts_window_layoutSubviews);
            if (orig) gOrigWindowLayoutSubviews = (void (*)(id, SEL))orig;
        }
    }
}

static void MTSInstallDeferredHooks(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        MTSInstallCoreHooks();
        MTSRebindSecItemInAppImages();
        MTSWarmupMetalEarly();

        Class colorCls = objc_getClass("UIColor");
        if (colorCls && !gOrigColorNamedInBundle) {
            IMP orig = MTSSwizzleClass(colorCls, @selector(colorNamed:inBundle:compatibleWithTraitCollection:), (IMP)mts_colorNamedInBundle);
            if (orig) gOrigColorNamedInBundle = (UIColor *(*)(id, SEL, NSString *, NSBundle *, UITraitCollection *))orig;
        }

        Class vcCls = objc_getClass("UIViewController");
        if (vcCls && !gOrigVCViewWillAppear) {
            IMP orig = MTSSwizzleInstance(vcCls, @selector(viewWillAppear:), (IMP)mts_vc_viewWillAppear);
            if (orig) gOrigVCViewWillAppear = (void (*)(id, SEL, BOOL))orig;
        }

        Class ymkCls = objc_getClass("YMKMapView");
        if (ymkCls && !gOrigMapDidMoveToWindow) {
            IMP orig = MTSSwizzleInstance(ymkCls, @selector(didMoveToWindow), (IMP)mts_ymk_didMoveToWindow);
            if (orig) gOrigMapDidMoveToWindow = (void (*)(id, SEL))orig;
        }

        Class wkCls = objc_getClass("WKWebView");
        if (wkCls && !gOrigWKDidMoveToWindow) {
            IMP orig = MTSSwizzleInstance(wkCls, @selector(didMoveToWindow), (IMP)mts_wk_didMoveToWindow);
            if (orig) gOrigWKDidMoveToWindow = (void (*)(id, SEL))orig;
        }
    });
}

__attribute__((constructor))
static void MTSDarkModeInit(void) {
    if (getenv("MTS_DARK_MODE_LOADED") != NULL) {
        return;
    }
    setenv("MTS_DARK_MODE_LOADED", "1", 1);

    @autoreleasepool {
        gFlutterVCs = [NSHashTable weakObjectsHashTable];
        gWebViews   = [NSHashTable weakObjectsHashTable];
        gMapViews   = [NSHashTable weakObjectsHashTable];
        gMoneyVCs   = [NSHashTable weakObjectsHashTable];

        gMainBundle = [NSBundle mainBundle];

        Class bundleCls = objc_getClass("NSBundle");
        if (bundleCls) {
            IMP orig = MTSSwizzleInstance(bundleCls, @selector(objectForInfoDictionaryKey:), (IMP)mts_bundle_objectForInfoDictionaryKey);
            if (orig) gOrigBundleObjForKey = (id (*)(id, SEL, NSString *))orig;
        }

        Class fmCls = objc_getClass("NSFileManager");
        if (fmCls) {
            IMP orig = MTSSwizzleInstance(fmCls, @selector(containerURLForSecurityApplicationGroupIdentifier:), (IMP)mts_fm_containerURLForGroup);
            if (orig) gOrigFMContainerURL = (NSURL *(*)(id, SEL, NSString *))orig;
        }

        MTSRebindSecItemInAppImages();
        MTSInstallCoreHooks();

        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserverForName:UIApplicationDidFinishLaunchingNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(__unused NSNotification *note) {
            MTSEnsurePreferencesLoaded();
            MTSInstallDeferredHooks();
            MTSRefreshAllUIOnMain(YES);
        }];
        [nc addObserverForName:UIApplicationDidBecomeActiveNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(__unused NSNotification *note) {
            MTSRefreshAllUIOnMain(NO);
        }];
        [nc addObserverForName:UISceneDidActivateNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(__unused NSNotification *note) {
            MTSRefreshAllUIOnMain(NO);
        }];
        [nc addObserverForName:UIKeyboardWillShowNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(__unused NSNotification *note) {
            atomic_store_explicit(&gKeyboardVisible, 1, memory_order_relaxed);
            if (MTSIsGlassNavActive()) {
                MTSRefreshAllUIOnMain(YES);
            }
        }];
        [nc addObserverForName:UIKeyboardWillHideNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(__unused NSNotification *note) {
            atomic_store_explicit(&gKeyboardVisible, 0, memory_order_relaxed);
            if (MTSIsGlassNavActive()) {
                MTSRefreshAllUIOnMain(YES);
            }
        }];

        NSLog(@"[MTSDarkMode] v4.2.1 initialized (2x 1-finger tap, no-green-flash GPU redraw, light status bar fix, Liquid Glass @3x fix, dark splash)");
    }
}
