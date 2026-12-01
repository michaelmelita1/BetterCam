#include <sys/stat.h>
#import <AVFoundation/AVFoundation.h>
// Two packages from one source: BetterCam64 (A9-A11, arm64, iOS 15-16) and BetterCam64e (A12 and up, arm64e).
// The Makefile builds BetterCam64e with -DBC64E; each build only carries its own phones' rows (kPhones).
#ifdef BC64E
#define BC_NAME "BetterCam64e"
#define BC_ID "com.michaelmelita1.bettercam64e"
#else
#define BC_NAME "BetterCam64"
#define BC_ID "com.michaelmelita1.bettercam64"
#endif
#import <CoreMedia/CoreMedia.h>
#include <os/lock.h>
#include <notify.h>
// BetterCam: iPhone 11-style Camera app and features for older iPhones (iOS 15-18).
// One tweak, per-device feature sets chosen at runtime from the hardware model:
//  - iPhone 6s / SE / 7 / 8 / X (A9-A11, iOS 15-16): the whole iPhone 11 Camera UI (below).
//  - iPhone XS / XS Max / XR (A12, iOS 15-18): they already have the new UI, QuickTake and Live Text
//    (since iOS 14), so only what they lack: exposure slider, zoom dial, automatic Live Photos, Auto
//    Low Light FPS, View Outside the Frame (XS / XS Max, at 2x). Formerly the ExposureControl tweak.
//    Experiment (EXP=NIGHTMODE): Night mode on the XS / XS Max wide camera.
//
// How it works (from reading the iOS 16 CameraUI, AVFCapture and CMCapture code):
//
// 1. Camera app / Settings (client side)
//    -[CAMCaptureCapabilities initWithHostProcess:] builds every Camera feature flag
//    from AVGestalt answers (a per-model table inside AVFCapture). While that one
//    initializer runs, we change a few AVGestalt answers, so CameraUI derives the
//    whole new UI consistently by itself (QuickTake, SF camera font, aspect ratios,
//    exposure slider, control drawer, Live Text, Depth Control, ...). Outside that
//    initializer AVGestalt is untouched, so AVFoundation's own behaviour is Apple's
//    (Settings is the exception: its Camera pane also asks AVGestalt directly).
//
// 2. Camera daemon (mediaserverd)
//    The daemon reads <model>/AVCaptureSession.plist and <model>/CameraSetup.plist
//    through FigCaptureCFCreatePropertyList / ...ForModel. We patch the returned
//    dictionaries in memory (no files are replaced). The daemon caches its parsed
//    AVCaptureSession.plist in com.apple.cameracapture.volatile -> CaptureSourceInfo,
//    so that cache is cleared at daemon start, otherwise the plist is never re-read.
//
//    A10 and older: the new UI's crop preview needs 4:2:0 frames that HD video's
//    stabilisation path doesn't deliver; a converter is added to the daemon's capture
//    graph in front of the preview stitcher (see "Daemon side: preview stitcher").
//
// 3. Live Text: VisionKit decides once per process that it needs a Neural Engine; see
//    EnableLiveText. On these phones text is read from a captured frame (the button
//    stays visible), not detected live in the viewfinder.
//
// Deliberately NOT enabled: automatic Live Photos and live text detection (need a Neural
// Engine), capture-on-touch-down (no effect with QuickTake), responsive shutter, Smart HDR,
// Night mode, Deep Fusion, Photographic Styles (need A12+ hardware and processing).

#import <Foundation/Foundation.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif
#import <CoreFoundation/CoreFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <mach-o/dyld.h>
#import <sys/sysctl.h>
#import <dlfcn.h>
#import <os/log.h>
#import <substrate.h>


#define LOG(fmt, ...) os_log(OS_LOG_DEFAULT, "[" BC_NAME "] " fmt, ##__VA_ARGS__)


#pragma mark - Which features each phone gets

static NSString *HWModel(void) {
	static NSString *model;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		char buf[32] = {0};
		size_t len = sizeof(buf) - 1;
		if (sysctlbyname("hw.model", buf, &len, NULL, 0) == 0) model = [NSString stringWithUTF8String:buf]; // e.g. "D221AP"
		if (!model) model = @"";
	});
	return model;
}

typedef NS_OPTIONS(uint64_t, Feature) {
	FNewCameraUI      = 1 << 0,  // QuickTake, SF camera font, control drawer, aspect ratios (CameraUI's CTM UI)
	FExposureSlider   = 1 << 1,  // adjust exposure without locking
	FZoomDial         = 1 << 2,  // iPhone 11 zoom dial
	FLiveText         = 1 << 3,  // Live Text without a Neural Engine (captured-frame text, button always shown); also Depth Control
	FHDVideoFix       = 1 << 4,  // A9/A10: converter in front of the crop preview's stitcher so 1080p/720p work with the new UI
	F4K60And240       = 1 << 5,  // iPhone 7 / 7 Plus: un-hide 4K60 and 1080p240
	FPortraitRear     = 1 << 6,  // Portrait Lighting (High-Key Mono, strength), rear camera (no live Stage Light: needs the Neural Engine)
	FPortraitFront    = 1 << 7,  //   ... front TrueDepth camera
	FAutoLowLightFPS  = 1 << 8,  // Auto Low Light FPS for 30 fps video
	FLowLightKeys     = 1 << 9,  //   the daemon formats need the low-light keys added (A9-A11; the XS / XR already have them)
	FOverCapture      = 1 << 10, // View Outside the Frame (dual camera, at 2x)
	FLivePhotoAuto    = 1 << 11, // automatic Live Photos (needs a Neural Engine)
	FNoZSL            = 1 << 12, // A11: zero shutter lag off for photos (the new UI's moment capture races it; see PatchCaptureSession)
	FObjectDetection  = 1 << 15, // body / pet / salient-object detection (objectDetectionSupported, 11 Pro / 14 Pro; test on the A12 ISP)
	FVideoZoomSmoothing = 1 << 14, // iPhone 14 smooth video zoom (videoZoomSmoothingSupported; iOS 16+ has the code, A12 runs the VIS node)
	FNightPortrait    = 1 << 18, // iPhone 11 series: Night mode Portrait with the wide + ultra-wide pair (Camera's gestalt answer)
	FProcessorPacks   = 1 << 19, // daemon: load VideoProcessors packs this phone's firmware lacks from the jailbreak folder (see HookProcessorPacks)
	FSmartStyles      = 1 << 20, // iOS 18 Photographic Styles (iPhone 16 "Smart Styles"): the XS / XR / 11 / 12 firmware already ships SmartStyleV1
	FMultiCam4K60     = 1 << 21, // iPhone 11-14 series: 4K60 on the multi-camera devices (lens switching while recording 4K60, as on the 15 Pro)
	FEDR60            = 1 << 16, // XS / XR: Extended Dynamic Range (SIFR) at 60 fps (4K60, 1080p60), as the 11 Pro declares it
	F1080p60Switch    = 1 << 27, // iPhone 11 / 11 Pro: 1080p60 / 720p60 lens switching (the 12 Pro's triple / dual-wide formats aren't "Experimental")
	FNightAllLenses   = 1 << 28, // iPhone 11 / 11 Pro: Night mode on the ultra-wide (and tele) like the 12 Pro (same sensors, 0x0372 / 0x0356)
	FDeepFusionUW     = 1 << 29, // iPhone 11 / 11 Pro: Deep Fusion on the ultra-wide, with the 12 Pro's tuning for the same 0x0372 sensor
	FLensCorrection   = 1 << 30, // iPhone 11 / 11 Pro: ultra-wide / front lens correction (12 Pro's IntelligentDistortionCorrection; needs its V1 pack)
	// Experiments (only in builds made with EXP=...):
	FNightMode        = 1 << 22, // EXP_NIGHTMODE: Night mode on the wide camera
};

#define kA9A11Base (FNewCameraUI | FExposureSlider | FZoomDial | FLiveText | FAutoLowLightFPS | FLowLightKeys)
#define kA12Base   (FExposureSlider | FZoomDial | FAutoLowLightFPS | FLivePhotoAuto | FVideoZoomSmoothing | FObjectDetection | FEDR60 | FSmartStyles)

// One row per phone: hardware models (hw.model), the iOS versions it's made for, and its features.
// Everything BetterCam does on a phone is decided here; the rest of the code only asks Has(feature).
typedef struct { const char *name; const char *models[5]; int minIOS, maxIOS; uint64_t features; } PhoneRow;
static const PhoneRow kPhones[] = {
#ifndef BC64E
	{ "iPhone 6s / 6s Plus",                   { "N71AP", "N71mAP", "N66AP", "N66mAP", NULL }, 15, 16, kA9A11Base | FHDVideoFix },
	{ "iPhone SE / iPod touch 7",                { "N69AP", "N69uAP", "N112AP", NULL },          15, 16, kA9A11Base | FHDVideoFix },
	{ "iPhone 7",                                { "D10AP", "D101AP", NULL },                    15, 16, kA9A11Base | FHDVideoFix | F4K60And240 },
	{ "iPhone 7 Plus",                           { "D11AP", "D111AP", NULL },                    15, 16, kA9A11Base | FHDVideoFix | F4K60And240 | FPortraitRear },
	{ "iPhone 8",                                { "D20AP", "D20AAP", "D201AP", "D201AAP", NULL }, 15, 16, kA9A11Base | FNoZSL | FVideoZoomSmoothing },
	{ "iPhone 8 Plus",                           { "D21AP", "D21AAP", "D211AP", "D211AAP", NULL }, 15, 16, kA9A11Base | FPortraitRear | FNoZSL | FVideoZoomSmoothing },
	{ "iPhone X",                                { "D22AP", "D221AP", NULL },                    15, 16, kA9A11Base | FPortraitRear | FPortraitFront | FNoZSL | FVideoZoomSmoothing },
#else
	// The XS / XR have had the new UI, QuickTake and Live Text since iOS 14, and Portrait Lighting natively.
	{ "iPhone XR",                                { "N841AP", NULL },                            15, 18, kA12Base },
	{ "iPhone XS / XS Max",                       { "D321AP", "D331AP", "D331pAP", NULL },       15, 18, kA12Base | FOverCapture | FNightMode | FProcessorPacks },
	// Backports for newer phones (testing): only the new features, everything else stays stock.
	{ "iPhone 11",                                { "N104AP", NULL },                            15, 27, FNightPortrait | FSmartStyles | FMultiCam4K60 | F1080p60Switch | FNightAllLenses | FDeepFusionUW | FLensCorrection | FProcessorPacks },
	{ "iPhone 11 Pro / 11 Pro Max",               { "D421AP", "D431AP", NULL },                  15, 27, FNightPortrait | FSmartStyles | FMultiCam4K60 | F1080p60Switch | FNightAllLenses | FDeepFusionUW | FLensCorrection | FProcessorPacks },
	{ "iPhone 12 / 12 mini / 12 Pro / 12 Pro Max", { "D52gAP", "D53gAP", "D53pAP", "D54pAP", NULL }, 15, 27, FSmartStyles | FMultiCam4K60 },
	{ "iPhone 13 / 13 mini / 13 Pro / 13 Pro Max", { "D16AP", "D17AP", "D63AP", "D64AP", NULL },    15, 27, FMultiCam4K60 | FSmartStyles },
	{ "iPhone 14 / 14 Plus / 14 Pro / 14 Pro Max", { "D27AP", "D28AP", "D73AP", "D74AP", NULL },    16, 27, FMultiCam4K60 | FSmartStyles },
	{ "iPhone 15 / 15 Plus / 15 Pro / 15 Pro Max", { "D37AP", "D38AP", "D83AP", "D84AP", NULL },    17, 27, FSmartStyles },
#endif
};

// Experiments not compiled into this build are dropped from every row.
#ifdef EXP_NIGHTMODE
#define kBuiltExperimentsMask ((uint64_t)FNightMode)
#else
#define kBuiltExperimentsMask ((uint64_t)0)
#endif
static const uint64_t kBuiltExperiments = kBuiltExperimentsMask;
#define kAllExperiments (FNightMode)


static const PhoneRow *sPhone;
static uint64_t Features(void) {
	static uint64_t features;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		NSString *model = HWModel();
		for (size_t i = 0; i < sizeof(kPhones) / sizeof(kPhones[0]) && !sPhone; i++)
			for (int k = 0; kPhones[i].models[k]; k++)
				if ([model isEqualToString:@(kPhones[i].models[k])]) { sPhone = &kPhones[i]; break; }
		NSInteger ios = [[NSProcessInfo processInfo] operatingSystemVersion].majorVersion;
		if (!sPhone) { LOG("%{public}@ isn't a supported phone; doing nothing", model); return; }
		if (ios < sPhone->minIOS || ios > sPhone->maxIOS) {
			LOG("%{public}s on iOS %ld isn't supported (iOS %d-%d); doing nothing", sPhone->name, (long)ios, sPhone->minIOS, sPhone->maxIOS);
			return;
		}
		features = sPhone->features & (~(uint64_t)kAllExperiments | kBuiltExperiments);
		// Smart Styles off for now: on the 11 Pro with iOS 27.2 every Photo-mode session failed to start (-11800 / -12780,
		// black preview) while Video mode and 4K60 recording worked. Turn back on once the daemon side is understood.
		features &= ~(uint64_t)FSmartStyles;
		LOG("%{public}s (%{public}@), iOS %ld: features 0x%llx", sPhone->name, model, (long)ios, features);
	});
	return features;
}
// Every feature this package can ever use (the union of its phone rows). Has() of anything else is a compile-time NO,
// so the compiler drops that code and the functions only it calls: BetterCam64e carries no A9-A11 code and vice versa.
#ifdef BC64E
#define kVariantFeatures ((uint64_t)(kA12Base | FOverCapture | FNightPortrait | FProcessorPacks | FSmartStyles | FMultiCam4K60 | F1080p60Switch | FNightAllLenses | FDeepFusionUW | FLensCorrection) | kBuiltExperimentsMask)
#else
// View Outside the Frame (and its stitcher fixes) removed from the 7 Plus / 8 Plus / X: too many problems with both cameras running.
#define kVariantFeatures ((uint64_t)(kA9A11Base | FHDVideoFix | F4K60And240 | FPortraitRear | FPortraitFront | FNoZSL | FVideoZoomSmoothing))
#endif
static inline __attribute__((always_inline)) BOOL Has(uint64_t f) { return (f & kVariantFeatures) && (Features() & f & kVariantFeatures) != 0; }


#pragma mark - A11 shutter fix: always zero shutter lag off (the confirmed fix; the Settings choice is gone)
__attribute__((unused)) static NSString *ShutterModeName(void) { return @"ZERO LAG OFF"; }
static BOOL UseResponsiveShutter(void) { return NO; }
static BOOL UseNoZSL(void) { return Has(FNoZSL); }

#pragma mark - Client side: AVGestalt answers during CAMCaptureCapabilities init

static __thread int sCapsInitDepth; // > 0 only while -[CAMCaptureCapabilities initWithHostProcess:] runs
// In Settings the Camera pane also asks AVGestalt directly, so overrides apply to every query there.
static BOOL sAlwaysOverride;

static BOOL (*orig_AVGestaltGetBoolAnswer)(CFStringRef question);
static long long (*orig_AVGestaltGetIntegerAnswerWithDefault)(CFStringRef question, long long defaultValue);

static NSDictionary<NSString *, NSNumber *> *BoolOverrides(void) {
	static NSDictionary *overrides;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		NSMutableDictionary *o = [NSMutableDictionary dictionary];
		// The new Camera UI. In CameraUI this one answer becomes deviceSupportsCTM, which
		// drives QuickTake, the SF camera font, the over-content flip button, the control
		// drawer, aspect-ratio crop, the CTM mode selector and dynamic shutter zoom.
		if (Has(FNewCameraUI)) o[@"AVGQDeviceSupportsMomentCapture"] = @YES;
		// Exposure slider (needs the CTM UI, which the XS / XR have natively).
		if (Has(FExposureSlider)) o[@"AVGQDeviceSupportsExposureBiasWithoutExposureLock"] = @YES;
		// CameraUI enables Live Text (imageAnalysis) and Depth Control (depthEffectAperture) from this answer.
		if (Has(FLiveText)) o[@"AVGQHasAppleNeuralEngine"] = @YES;
		if (Has(FPortraitRear | FPortraitFront)) {
			o[@"AVGQDeviceSupportsPortraitLightEffectFilters"] = @YES;   // Portrait Lighting
			o[@"AVGQDeviceSupportsPortraitIntensityAdjustments"] = @YES; // lighting strength slider; also makes CameraUI use lighting version 2 (High-Key Mono)
			// Not AVGQDeviceSupportsStageLightPortraitPreview: live Stage Light needs the streaming person
			// segmentation network (Neural Engine). On the X it built a Segmentation Node whose
			// StreamingPersonSegmentationMask output never got a format, and mediaserverd threw
			// NSInternalInconsistencyException every time Portrait opened (crash loop).
		}
		if (Has(FPortraitRear)) o[@"AVGQRearFacingCameraStageLightPortraitCaptureCapability"] = @YES;
		if (Has(FPortraitFront)) o[@"AVGQFrontFacingCameraStageLightPortraitCaptureCapability"] = @YES;
		// Auto low-light FPS for 30 fps video (Settings > Camera > Record Video). On A9-A11 the daemon
		// side adds LowLightVideoCaptureSupported/LowLightVideoAEMaxGain to the formats.
		if (Has(FAutoLowLightFPS)) o[@"AVGQDeviceSupportsAutoLowLightVideo"] = @YES;
		// XS-style responsive shutter (test on A11; the daemon side adds ResponsiveShutterSupported).
		if (UseResponsiveShutter()) o[@"AVGQDeviceSupportsResponsiveShutter"] = @YES;
		// View Outside the Frame: the wide camera supplies the area outside a 2x shot. The daemon side
		// adds the matching format keys.
		if (Has(FOverCapture)) o[@"AVGQDeviceSupportsSpatialOverCapture"] = @YES;
		// Automatic Live Photos. The daemon side turns on the Live Photo scoring they rely on (A12 Neural Engine).
		if (Has(FLivePhotoAuto)) o[@"AVGQDeviceSupportsLivePhotoAuto"] = @YES;
		// Experiments.
		// Night mode (moon button). The daemon side adds the capture modes and tuning.
		if (Has(FNightMode)) o[@"AVGQRearFacingLowLightCameraCapability"] = @YES;
		// Night mode Portrait with the wide + ultra-wide ("wide bravo") pair (iPhone 11 series).
		if (Has(FNightPortrait)) o[@"AVGQDeviceSupportsWideBravoPortraitNightMode"] = @YES;
		// Lens correction (Settings > Camera > Lens Correction, ultra-wide / front), as on the 12 Pro.
		if (Has(FLensCorrection)) o[@"AVGQDeviceSupportsContentAwareDistortionCorrection"] = @YES;
		overrides = [o copy];
		LOG("AVGestalt overrides: %{public}@", [[overrides allKeys] componentsJoinedByString:@", "]);
	});
	return overrides;
}

static NSDictionary<NSString *, NSNumber *> *IntegerOverrides(void) {
	static NSDictionary *overrides;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		NSMutableDictionary *o = [NSMutableDictionary dictionary];
		if (Has(F4K60And240)) {
			// Matches the formats the daemon side un-hides on iPhone 7 / 7 Plus.
			o[@"AVGQRearFacingCameraVideoCapture4kMaxFPS"] = @60;
			o[@"AVGQRearFacingCameraHFRVideoCapture1080pMaxFPS"] = @240;
		}
		// Zoom dial focal-length labels (new Camera UI). Apple's table says 26 mm wide for every phone,
		// which is the XS lens; A9-A11 wide cameras are 28 mm (6s / SE: 29 mm). The 7 Plus has no
		// telephoto value on iOS 15; its telephoto is 56 mm. The 8 Plus / X keep Apple's 52 mm.
		if (Has(FNewCameraUI) && sPhone) {
			BOOL is6sOrSE = !strncmp(sPhone->name, "iPhone 6s", 9) || !strncmp(sPhone->name, "iPhone SE", 9);
			o[@"AVGQRearFacingWideCameraFocalLengthIn35mm"] = is6sOrSE ? @29 : @28;
			if (Has(F4K60And240) && Has(FPortraitRear)) o[@"AVGQRearFacingTeleCameraFocalLengthIn35mm"] = @56;
		}
		overrides = [o copy];
	});
	return overrides;
}

static BOOL hook_AVGestaltGetBoolAnswer(CFStringRef question) {
	BOOL answer = orig_AVGestaltGetBoolAnswer(question);
	if ((sCapsInitDepth > 0 || sAlwaysOverride) && question) {
		NSNumber *o = BoolOverrides()[(__bridge NSString *)question];
		if (o) answer = o.boolValue;
	}
	return answer;
}

static long long OverriddenInteger(CFStringRef question, long long answer) {
	if ((sCapsInitDepth > 0 || sAlwaysOverride) && question) {
		NSNumber *o = IntegerOverrides()[(__bridge NSString *)question];
		if (o && o.longLongValue > answer) answer = o.longLongValue;
	}
	return answer;
}

// iOS 16 CameraUI uses ...WithDefault, iOS 15 CameraUI uses the plain getter.
static long long hook_AVGestaltGetIntegerAnswerWithDefault(CFStringRef question, long long defaultValue) {
	return OverriddenInteger(question, orig_AVGestaltGetIntegerAnswerWithDefault(question, defaultValue));
}

static long long (*orig_AVGestaltGetIntegerAnswer)(CFStringRef question);
static long long hook_AVGestaltGetIntegerAnswer(CFStringRef question) {
	return OverriddenInteger(question, orig_AVGestaltGetIntegerAnswer(question));
}

// iOS 15 CameraUI only shows the exposure slider on phones missing from a built-in
// device list, unless Apple's developer preference CAMFeatureDevelopmentForceExposureSlider
// is set. Answer YES to that preference while the capabilities are built.
static Boolean (*orig_CFPreferencesGetAppBooleanValue)(CFStringRef key, CFStringRef app, Boolean *valid);
static Boolean hook_CFPreferencesGetAppBooleanValue(CFStringRef key, CFStringRef app, Boolean *valid) {
	if (sCapsInitDepth > 0 && key && CFEqual(key, CFSTR("CAMFeatureDevelopmentForceExposureSlider"))) {
		if (valid) *valid = true;
		return true;
	}
	return orig_CFPreferencesGetAppBooleanValue(key, app, valid);
}

static void SetBoolIvar(id obj, const char *name, BOOL value) {
	Ivar iv = class_getInstanceVariable(object_getClass(obj), name);
	if (!iv) { LOG("ivar %{public}s not found", name); return; }
	*(BOOL *)((uint8_t *)(__bridge void *)obj + ivar_getOffset(iv)) = value;
}


@interface CAMViewfinderViewController : NSObject // UIViewController; declared minimally so UIKit stays out of the daemon
@end

// Live Text. CameraUI shows the Live Text button from AVGQHasAppleNeuralEngine (above), but
// VisionKit makes its own decision once per process, in a private dispatch_once that checks for
// a Neural Engine, and caches the answer in a private global. +[VKImageAnalyzer
// deviceSupportsImageAnalysis] is a single branch to vk_imageAnalysisSupportedAndSettingsSwitchEnabled,
// whose first byte-load (adrp + ldrb) reads that cached global. After the once has run, set it to YES.
// Text recognition itself then runs without the Neural Engine (VisionKit's own "no ANE" path).
static BOOL sLiveTextPatched; // VisionKit needed the change (no usable Neural Engine)
static void EnableLiveText(void) {
	static BOOL done;
	if (done) return;
	done = YES;
	Class analyzer = objc_getClass("VKImageAnalyzer");
	SEL sel = NSSelectorFromString(@"deviceSupportsImageAnalysis");
	Method m = analyzer ? class_getClassMethod(analyzer, sel) : NULL;
	if (!m) { LOG("live text: VKImageAnalyzer not found"); return; }
	BOOL before = ((BOOL (*)(id, SEL))objc_msgSend)(analyzer, sel); // also runs VisionKit's once
	if (before) { LOG("live text: already supported"); return; }
	uint32_t *imp = (uint32_t *)method_getImplementation(m);
	if ((imp[0] & 0xFC000000) != 0x14000000) { LOG("live text: unexpected code, leaving it"); return; }
	int32_t off = ((int32_t)(imp[0] << 6)) >> 6;
	uint32_t *fn = imp + off;
	for (int k = 0; k < 32; k++) {
		uint32_t a = fn[k], b = fn[k + 1];
		if ((a & 0x9F000000) != 0x90000000) continue;
		uint32_t rd = a & 31;
		if ((b & 0xFFC00000) != 0x39400000 || ((b >> 5) & 31) != rd) continue; // ldrb wN, [xRd, #imm]
		int64_t imm = (int64_t)(((a >> 29) & 3) | (((a >> 5) & 0x7FFFF) << 2));
		if (imm & (1 << 20)) imm -= (1 << 21);
		uint8_t *flag = (uint8_t *)((((uintptr_t)&fn[k]) & ~(uintptr_t)0xfff) + (imm << 12) + ((b >> 10) & 0xfff));
		*flag = 1;
		sLiveTextPatched = YES;
		BOOL after = ((BOOL (*)(id, SEL))objc_msgSend)(analyzer, sel);
		LOG("live text: VisionKit support flag set, deviceSupportsImageAnalysis %d -> %d", before, after);
		return;
	}
	LOG("live text: flag not found, leaving it");
}

%group Capabilities
%hook CAMCaptureCapabilities
- (id)initWithHostProcess:(long long)hostProcess {
	sCapsInitDepth++;
	id me = %orig;
	sCapsInitDepth--;
	// iPhone 11-style zoom dial. CameraUI only enables it with an ultra-wide camera.
	// (Its style, zoomDialStyle, already follows the new UI once QuickTake is on.)
	if (me && Has(FZoomDial)) SetBoolIvar(me, "_zoomPlatterSupported", YES);
	if (Has(FLiveText) && [[[NSProcessInfo processInfo] processName] isEqualToString:@"Camera"]) EnableLiveText();
	// Live text detection in the viewfinder needs the Neural Engine, but Live Text on a captured
	// frame works. Keep the Live Text button visible so it can always be tapped.
	// (The getter below keeps Settings > Camera > Show Detected Text in charge.)
	if (me && sLiveTextPatched) SetBoolIvar(me, "_imageAnalysisButtonAlwaysVisible", YES);
	// Settings may build the capabilities outside the AVGestalt window; set these flags directly too.
	if (me && Has(FAutoLowLightFPS)) SetBoolIvar(me, "_autoLowLightVideoSupported", YES);
	if (me && Has(FNightPortrait)) { // iOS 27 names the ivar with two underscores
		Class cc = object_getClass(me);
		SetBoolIvar(me, class_getInstanceVariable(cc, "__wideDualPortraitNightModeSupported") ? "__wideDualPortraitNightModeSupported" : "_wideDualPortraitNightModeSupported", YES);
	}
	if (me && Has(FSmartStyles) && [[NSProcessInfo processInfo] isOperatingSystemAtLeastVersion:(NSOperatingSystemVersion){18, 0, 0}]) SetBoolIvar(me, "_smartStylesSupported", YES);
	return me;
}
%end

// Single-camera phones get the slider instead of the zoom control the dial lives in,
// because -[CAMCaptureCapabilities isZoomControlSupported] needs a second camera.
// Keep the rest of Apple's condition: not in image-picker mode, or standard controls shown.
%hook CAMViewfinderViewController
- (BOOL)_shouldUseZoomControlInsteadOfSlider {
	BOOL orig = %orig;
	if (orig) return YES;
	BOOL picker = [self respondsToSelector:@selector(isEmulatingImagePicker)] && ((BOOL (*)(id, SEL))objc_msgSend)(self, @selector(isEmulatingImagePicker));
	BOOL standard = [self respondsToSelector:@selector(isShowingStandardControls)] && ((BOOL (*)(id, SEL))objc_msgSend)(self, @selector(isShowingStandardControls));
	return !picker || standard;
}
%end
%end

static BOOL sClientHooked, sGestaltHooked;

static void HookGestaltIfReady(void) {
	if (sGestaltHooked) return;
	void *getBool = dlsym(RTLD_DEFAULT, "AVGestaltGetBoolAnswer");
	if (!getBool) return;
	void *getIntWithDefault = dlsym(RTLD_DEFAULT, "AVGestaltGetIntegerAnswerWithDefault");
	void *getInt = dlsym(RTLD_DEFAULT, "AVGestaltGetIntegerAnswer");
	sGestaltHooked = YES;
	MSHookFunction(getBool, (void *)hook_AVGestaltGetBoolAnswer, (void **)&orig_AVGestaltGetBoolAnswer);
	// Integer answers only change on the iPhone 7 / 7 Plus (4K60, 240 fps): leave the getters alone elsewhere.
	if (IntegerOverrides().count) {
		if (getIntWithDefault) MSHookFunction(getIntWithDefault, (void *)hook_AVGestaltGetIntegerAnswerWithDefault, (void **)&orig_AVGestaltGetIntegerAnswerWithDefault);
		if (getInt) MSHookFunction(getInt, (void *)hook_AVGestaltGetIntegerAnswer, (void **)&orig_AVGestaltGetIntegerAnswer);
	}
	// Only iOS 15 asks this preference. Don't patch CoreFoundation on newer iOS: on the XS with
	// iOS 18 this global hook crashed the Camera (pointer-authentication trap on its capture queue).
	if (![[NSProcessInfo processInfo] isOperatingSystemAtLeastVersion:(NSOperatingSystemVersion){16, 0, 0}])
		MSHookFunction((void *)CFPreferencesGetAppBooleanValue, (void *)hook_CFPreferencesGetAppBooleanValue, (void **)&orig_CFPreferencesGetAppBooleanValue);
	LOG("AVGestalt hooks installed");
}

static void HookFocalLengthLabelImages(void);
static void HookLiveTextButtonPreference(void);
static void HookPortraitDefaultStrength(void);
// 4K60 lens switching (11-14 series): the camera service now offers UHD60 on the dual-wide / triple cameras, but Camera still
// locks the zoom while recording 4K60 on phones Apple didn't ship it on (11 Pro, iOS 27: zoom buttons shown, not tappable).
// CameraUI decides that in -_shouldLimitZoomRangeForRecordingForCurrentConfiguration (then min/maxUIZoomDuringVideoRecording);
// answer NO. Found at runtime in CameraUI's classes, so nothing depends on which class owns it.
static void HookRecordingZoomLimit(void) {
	static BOOL done; if (done) return;
	SEL sel = sel_registerName("_shouldLimitZoomRangeForRecordingForCurrentConfiguration");
	Dl_info info;
	Class anchor = objc_getClass("CAMCaptureCapabilities");
	if (!anchor || !dladdr((__bridge void *)anchor, &info) || !info.dli_fname) return;
	unsigned n = 0;
	const char **names = objc_copyClassNamesForImage(info.dli_fname, &n);
	int hooked = 0;
	for (unsigned i = 0; i < n; i++) {
		Class c = objc_getClass(names[i]);
		Method m = c ? class_getInstanceMethod(c, sel) : NULL;
		if (!m || method_getImplementation(m) == NULL) continue;
		// Only the class that implements it (not subclasses that inherit it).
		unsigned mc = 0; Method *ms = class_copyMethodList(c, &mc); BOOL own = NO;
		for (unsigned k = 0; k < mc && !own; k++) own = method_getName(ms[k]) == sel;
		free(ms);
		if (!own || strcmp(method_getTypeEncoding(m), "B16@0:8")) continue;
		IMP orig = method_getImplementation(m);
		const char *cname = names[i];
		method_setImplementation(m, imp_implementationWithBlock(^BOOL(id me) {
			BOOL o = ((BOOL (*)(id, SEL))orig)(me, sel);
			(void)cname; (void)o;
			return NO;
		}));
		hooked++;
	}
	free(names);
	done = YES;
	LOG("4K60 lens switching: recording zoom limit hooked in %d class(es)", hooked);
}
static void HookClientIfReady(void) {
	// Settings: hook AVGestalt as soon as it's loaded, whether or not CameraUI is.
	if (sAlwaysOverride) {
		HookGestaltIfReady();
	}
	if (sClientHooked || !objc_getClass("CAMCaptureCapabilities")) return;
	HookGestaltIfReady();
	if (!sGestaltHooked) { LOG("AVGestaltGetBoolAnswer not found; leaving Camera untouched"); return; }
	sClientHooked = YES;
	%init(Capabilities);
	if (Has(FNewCameraUI)) HookFocalLengthLabelImages();
	if (Has(FLiveText)) HookLiveTextButtonPreference();
	if (Has(FPortraitRear | FPortraitFront)) HookPortraitDefaultStrength();
	if (Has(FMultiCam4K60)) HookRecordingZoomLimit();
	LOG("client hooks installed");
}

static void ClientImageAdded(const struct mach_header *mh, intptr_t slide) {
	HookClientIfReady(); // Settings loads CameraUI lazily, when the Camera pane opens
}

// Key-value lookup that never throws (CMCapture internals, read for logging and graph edits).
static id V(id obj, NSString *key) {
	if (!obj) return nil;
	@try { return [obj valueForKey:key]; } @catch (NSException *e) { return nil; }
}
@interface BWGraph : NSObject
- (BOOL)connectOutput:(id)output toInput:(id)input pipelineStage:(id)stage;
@end

#pragma mark - Daemon side: AVCaptureSession.plist / CameraSetup.plist

static id MutableDeepCopy(id obj) {
	if ([obj isKindOfClass:[NSDictionary class]]) {
		NSMutableDictionary *m = [NSMutableDictionary dictionaryWithCapacity:[obj count]];
		[(NSDictionary *)obj enumerateKeysAndObjectsUsingBlock:^(id k, id v, BOOL *stop) { m[k] = MutableDeepCopy(v); }];
		return m;
	}
	if ([obj isKindOfClass:[NSArray class]]) {
		NSMutableArray *m = [NSMutableArray arrayWithCapacity:[obj count]];
		for (id v in (NSArray *)obj) [m addObject:MutableDeepCopy(v)];
		return m;
	}
	return obj;
}

static NSMutableDictionary *Dict(id obj) {
	return [obj isKindOfClass:[NSMutableDictionary class]] ? obj : nil;
}

static NSMutableDictionary *FormatsOf(NSMutableDictionary *device) {
	return Dict(Dict(device[@"MultiStream"])[@"AVCaptureDeviceFormats"]);
}

// iOS 15-16 name devices "com.apple.avfoundation.avcapturedevice.built-in_video:N" (uniqueID);
// iOS 18 uses uniqueName instead ("Back Camera", "Back Dual Camera").
static NSMutableDictionary *DeviceWithUniqueIDSuffix(NSMutableArray *devices, NSString *suffix) {
	NSString *name = @{@"built-in_video:0": @"Back Camera", @"built-in_video:3": @"Back Dual Camera", @"built-in_video:1": @"Front Camera"}[suffix];
	for (id d in devices) {
		NSString *uid = Dict(d)[@"uniqueID"], *un = Dict(d)[@"uniqueName"];
		if ([uid isKindOfClass:[NSString class]] && [uid hasSuffix:suffix]) return d;
		if (name && [un isKindOfClass:[NSString class]] && [un isEqualToString:name]) return d;
	}
	return nil;
}


// View Outside the Frame on dual-camera phones. On the 11 Pro this is declared on the multi-camera
// device's 12MP and 1080p30 formats, plus ConfigureForSpatialOverCaptureSupport on the main camera's
// 1080p30. The dual camera's formats are overrides on the wide camera's.
static void AddOverCaptureKeys(NSMutableDictionary *wideFormats, NSMutableDictionary *dualFormats) {
	if (!wideFormats || !dualFormats) {
		LOG("View Outside the Frame: camera formats not found (wide %d, dual %d)", wideFormats != nil, dualFormats != nil);
		return;
	}
	Dict(wideFormats[@"1080p30"])[@"ConfigureForSpatialOverCaptureSupport"] = @YES;
	for (NSString *name in @[@"12MP", @"1080p30"]) {
		NSMutableDictionary *f = Dict(dualFormats[name]);
		if (!f) {
			f = [NSMutableDictionary dictionary];
			id depth = Dict(dualFormats[@"720p30"])[@"SupportedDepthDataFormats"];
			if (depth) f[@"SupportedDepthDataFormats"] = depth;
			dualFormats[name] = f;
		}
		f[@"SpatialOverCaptureSupported"] = @YES;
	}
	LOG("added View Outside the Frame keys to the dual camera");
}

static void PatchCaptureSession(NSMutableDictionary *plist) {
	NSMutableArray *devices = plist[@"AVCaptureDevices"];
	if (![devices isKindOfClass:[NSMutableArray class]]) return;
	NSMutableDictionary *wide = DeviceWithUniqueIDSuffix(devices, @"built-in_video:0"); // Back Camera
	NSMutableDictionary *dual = DeviceWithUniqueIDSuffix(devices, @"built-in_video:3"); // Back Dual Camera
	NSMutableDictionary *wideFormats = FormatsOf(wide), *dualFormats = FormatsOf(dual);

	// XS / XR: Extended Dynamic Range at 60 fps. EDR is SIFR (interleaved short/long sensor readout merged into one frame);
	// the XS turns it on only for its 30 fps streams. The 11 Pro also sets SIFREnabled on Video-60 (4K60) and Video-FES-60
	// (1080p60). Confirmed working at 4K60 on the XS in an earlier experiment (another tweak).
	if (Has(FEDR60)) {
		NSMutableDictionary *streams = Dict(Dict(wide[@"MultiStream"])[@"FigCaptureStreamFormats"]);
		int n = 0;
		for (NSString *name in @[@"Video-60", @"Video-FES-60"]) {
			NSMutableDictionary *f = Dict(streams[name]);
			if (f && ![f[@"SIFREnabled"] boolValue]) { f[@"SIFREnabled"] = @YES; n++; }
		}
		LOG("Extended Dynamic Range at 60 fps: SIFR on %d stream formats", n);
	}

	// iPhone 7 / 7 Plus: un-hide 4K60 and 1080p240 ("Experimental" formats are hidden
	// from apps). The maintainer's working iOS 15 plists also dropped
	// SecondaryScalerUnavailable from these two formats.
	if (Has(F4K60And240)) {
		for (NSString *name in @[@"UHD60", @"1080p240"]) {
			NSMutableDictionary *f = Dict(wideFormats[name]);
			if (f[@"Experimental"] || f[@"SecondaryScalerUnavailable"]) {
				[f removeObjectsForKeys:@[@"Experimental", @"SecondaryScalerUnavailable"]];
				LOG("un-hid back camera format %{public}@", name);
			}
			// 7 Plus: the dual camera's formats are overrides on top of the wide camera's, so it
			// would inherit the un-hidden formats too. Both sensors can't run 4K60/240 at once;
			// keep them hidden on the dual camera, as the X does, so Camera uses the wide camera.
			if (dualFormats) {
				NSMutableDictionary *d = Dict(dualFormats[name]);
				if (!d) { d = [NSMutableDictionary dictionary]; dualFormats[name] = d; }
				d[@"Experimental"] = @YES;
			}
		}
	}

	// A11 Photo-mode shutter. The A11 photo formats declare zero shutter lag (A9/A10 don't; the XS adds
	// ResponsiveShutterSupported). With ZSL the still is taken from the frame buffer the instant
	// beginMomentCapture arrives, so IrisWillBeginCapture / IrisWillCaptureStillImage reach the Camera app
	// before it has registered the photo request (it does that a moment later); AVCapturePhotoOutput drops
	// them and the photo comes back without settings, so Camera discards it. Without ZSL the A11 captures
	// like the A9/A10, whose shutter works. Root-cause fix instead of replaying the dropped notifications.
	if (UseNoZSL()) {
		int n = 0;
		for (id d in devices) {
			NSMutableDictionary *formats = FormatsOf(Dict(d));
			for (NSString *name in [formats allKeys]) {
				NSMutableDictionary *f = Dict(formats[name]);
				if (f[@"ZeroShutterLagSupported"]) { [f removeObjectsForKeys:@[@"ZeroShutterLagSupported", @"ZeroShutterLagRequiresUserInitiatedCaptureRequestTime"]]; n++; }
			}
		}
		LOG("zero shutter lag turned off on %d formats", n);
	}

	// Test: XS-style responsive shutter. The XS photo formats declare ResponsiveShutterSupported next to
	// zero shutter lag; with it the daemon can start a still before the client's settings are resolved
	// (IrisWillBeginCaptureBeforeResolvingSettings) and AVCapturePhotoOutput expects that.
	if (UseResponsiveShutter()) {
		int n = 0;
		for (id d in devices) {
			NSMutableDictionary *formats = FormatsOf(Dict(d));
			for (NSString *name in [formats allKeys]) {
				NSMutableDictionary *f = Dict(formats[name]);
				if (f[@"ZeroShutterLagSupported"]) { f[@"ResponsiveShutterSupported"] = @YES; n++; }
			}
		}
		LOG("responsive shutter added to %d formats", n);
	}

	// View Outside the Frame. Confirmed in the viewfinder at 2x on an XS Max with iOS 18.6.
	if (Has(FOverCapture)) AddOverCaptureKeys(wideFormats, dualFormats);
	// iPhone 14-style smooth video zoom. iOS 16's 14 Pro plist sets videoZoomSmoothingSupported on the two physical
	// base cameras (Back Camera = built-in_video:0, Front Camera = built-in_video:1); the virtual devices inherit it.
	// AVCaptureConnection / CameraUI turn it on from there and the daemon's video stabilisation node (BWVISNode
	// zoomSmoothingEnabled, BWFigVideoCaptureDevice optimizesZoomRampsForVISZoomSmoothing) does the smoothing.
	// The XS / XR iOS 16 daemon has all of that code; only the key is missing.
	if (Has(FVideoZoomSmoothing) && [[NSProcessInfo processInfo] isOperatingSystemAtLeastVersion:(NSOperatingSystemVersion){16, 0, 0}]) {
		int n = 0;
		for (NSString *suffix in @[@"built-in_video:0", @"built-in_video:1"]) {
			NSMutableDictionary *d = DeviceWithUniqueIDSuffix(devices, suffix);
			if (d) { d[@"videoZoomSmoothingSupported"] = @YES; n++; }
		}
		LOG("smooth video zoom: videoZoomSmoothingSupported added to %d cameras", n);
	}

	// Lens switching while recording 4K60 (iPhone 15 Pro behaviour). Camera can only switch lenses mid-recording through
	// the multi-camera device, and 13 / 14 Pro (and the 11 series) hide UHD60 there ("Experimental"). The 15 Pro's Triple
	// Camera exposes it (with medium stabilisation) and caps the idle cameras' standby streams at 3 fps
	// (ElevatedSlaveFrameRate 3 instead of 7), which is likely what keeps two cameras within bandwidth. Do the same on the
	// Triple (Pro models) and Dual Wide cameras of the 11-14 series. Experiment: older chips may not have the bandwidth.
	if (Has(FMultiCam4K60)) {
		int n = 0;
		for (id d in devices) {
			NSString *un = Dict(d)[@"uniqueName"];
			if (![un isKindOfClass:[NSString class]] || !([un isEqualToString:@"Back Triple Camera"] || [un isEqualToString:@"Back Dual Wide Camera"])) continue;
			NSMutableDictionary *f = Dict(FormatsOf(Dict(d))[@"UHD60"]);
			if (!f) continue;
			[f removeObjectForKey:@"Experimental"];
			if (!f[@"VideoStabilizationMaxStrength"]) f[@"VideoStabilizationMaxStrength"] = @"Medium";
			NSMutableDictionary *rates = Dict(Dict(d)[@"synchronizedStreamsSlaveFrameRates"]);
			if (rates[@"NominalSlaveFrameRate"]) rates[@"ElevatedSlaveFrameRate"] = rates[@"NominalSlaveFrameRate"];
			n++;
		}
		LOG("4K60 lens switching: UHD60 un-hidden on %d multi-camera devices", n);
	}

	// 1080p60 / 720p60 lens switching: on the 11 Pro these formats are "Experimental" (hidden) on the Triple and Dual Wide
	// cameras; the 12 Pro (same three sensors) shows them, so Camera keeps the multi-camera device and switches lenses.
	if (Has(F1080p60Switch)) {
		int n = 0;
		for (id d in devices) {
			NSString *un = Dict(d)[@"uniqueName"];
			if (![un isKindOfClass:[NSString class]] || !([un isEqualToString:@"Back Triple Camera"] || [un isEqualToString:@"Back Dual Wide Camera"])) continue;
			for (NSString *name in @[@"1080p60", @"720p60"]) {
				NSMutableDictionary *f = Dict(FormatsOf(Dict(d))[name]);
				if (f[@"Experimental"]) { [f removeObjectForKey:@"Experimental"]; n++; }
			}
		}
		LOG("1080p60 lens switching: %d formats un-hidden", n);
	}

	// Lens correction (12 Pro: IntelligentDistortionCorrection on the 0x0372 ultra-wide and the 0x0514 front camera, the
	// same sensors as the 11 / 11 Pro): the 12MP formats declare it, the common settings name the DC processor version.
	if (Has(FLensCorrection)) {
		NSMutableDictionary *common = Dict(plist[@"AVCaptureDeviceCommonSettings"]);
		if (common && !common[@"DCProcessorVersion"]) common[@"DCProcessorVersion"] = @1;
		int n = 0;
		for (id d in devices) {
			NSString *un = Dict(d)[@"uniqueName"];
			BOOL uw = [un isEqual:@"Back Ultra Wide Camera"], front = [un isEqual:@"Front Camera"];
			if (!uw && !front) continue;
			NSMutableDictionary *f = Dict(FormatsOf(Dict(d))[@"12MP"]);
			if (!f) continue;
			f[@"IntelligentDistortionCorrectionSupported"] = @YES;
			if (uw && !f[@"StillImageGDCSourceMode"]) f[@"StillImageGDCSourceMode"] = @1;
			n++;
		}
		LOG("lens correction: declared on %d cameras", n);
	}

	// Night mode on the ultra-wide / tele: the 11 Pro's 12MP formats say NightModeSupported = NO there; the 12 Pro (same
	// sensors) leaves the key out. Its UBCaptureParameters (night capture tuning) are already there for every back sensor.
	if (Has(FNightAllLenses)) {
		int n = 0;
		for (id d in devices) {
			NSString *un = Dict(d)[@"uniqueName"];
			if (![un isKindOfClass:[NSString class]] || !([un isEqualToString:@"Back Ultra Wide Camera"] || [un isEqualToString:@"Back Telephoto Camera"])) continue;
			[FormatsOf(Dict(d)) enumerateKeysAndObjectsUsingBlock:^(id name, id f, BOOL *stop) {
				if ([Dict(f)[@"NightModeSupported"] isEqual:@NO]) { Dict(f)[@"NightModeSupported"] = @YES; }
			}];
			n++;
		}
		LOG("night mode: allowed on %d more cameras", n);
	}

	// iOS 18 Photographic Styles (Smart Styles, iPhone 16). The 16 Pro Max declares SmartStyleRenderingVersion 1 in the
	// common settings and SmartStyleRenderingSupported on the Back / Front Camera "Common" formats; Camera reads
	// smartStylesSupported from there (no AVGestalt key). iOS 18 on the XS / XR / 11 already ships the SmartStyleV1 pack.
	if (Has(FSmartStyles) && [[NSProcessInfo processInfo] isOperatingSystemAtLeastVersion:(NSOperatingSystemVersion){18, 0, 0}]) {
		NSMutableDictionary *common = Dict(plist[@"AVCaptureDeviceCommonSettings"]);
		if (common) common[@"SmartStyleRenderingVersion"] = @1;
		int n = 0;
		for (NSString *suffix in @[@"built-in_video:0", @"built-in_video:1"]) {
			NSMutableDictionary *c = Dict(FormatsOf(DeviceWithUniqueIDSuffix(devices, suffix))[@"Common"]);
			if (c) { c[@"SmartStyleRenderingSupported"] = @YES; n++; }
		}
		LOG("Smart Styles: rendering version 1, supported on %d cameras", n);
	}

	// Automatic Live Photos: the 11 Pro turns on Live Photo scoring here. The daemon also requires a
	// Neural Engine (+[BWInferenceEngine isNeuralEngineSupported]), which the A12 has.
	if (Has(FLivePhotoAuto)) {
		NSMutableDictionary *common = Dict(plist[@"AVCaptureDeviceCommonSettings"]);
		if (common) common[@"livePhotoVitalityScoringSupported"] = @YES;
	}

	// Body / pet / salient-object detection (test): the 11 Pro and 14 Pro declare objectDetectionSupported in the
	// common settings; the daemon then asks the camera stream (ISP) for more than faces
	// (-[BWFigVideoCaptureStream _captureStreamObjectDetectionConfiguration]) and builds the ObjectDetection pipeline.
	// Whether the A12's ISP detects those objects is what the test finds out (diag: "object detection:").
	if (Has(FObjectDetection) && [[NSProcessInfo processInfo] isOperatingSystemAtLeastVersion:(NSOperatingSystemVersion){16, 0, 0}]) {
		NSMutableDictionary *common = Dict(plist[@"AVCaptureDeviceCommonSettings"]);
		if (common) { common[@"objectDetectionSupported"] = @YES; LOG("object detection: objectDetectionSupported added"); }
	}

	// Auto low-light FPS (A9-A11; the XS / XR formats already declare it): the 11 Pro declares these on
	// its 30 fps video formats, with a low-light gain cap 256/96 = 2.67x its normal AEMaxGain. Use the same ratio.
	if (Has(FLowLightKeys)) {
		double base = [Dict(wideFormats[@"Common"])[@"AEMaxGain"] doubleValue];
		for (NSMutableDictionary *formats in @[wideFormats ?: @{}, dualFormats ?: @{}]) {
			if (base <= 0 || ![formats isKindOfClass:[NSMutableDictionary class]]) continue;
			for (NSString *name in @[@"720p30", @"1080p30", @"UHD30", @"4k30"]) {
				NSMutableDictionary *f = Dict(formats[name]);
				if (!f) continue;
				f[@"LowLightVideoCaptureSupported"] = @YES;
				f[@"LowLightVideoAEMaxGain"] = @(round(base * 256.0 / 96.0));
			}
		}
		LOG("low-light video keys added");
	}

	// Experiments.
	if (Has(FNightMode) && wideFormats) {
		// Night mode ("digital flash"): the 11 Pro declares it on the wide camera's 12MP photo format
		// and configures its 30 fps preview formats for it. The XS already has the Smart HDR burst
		// pipeline, UB-LowLight processing times and NightModeMinGainThreshold; it lacks these keys.
		Dict(wideFormats[@"12MP"])[@"DigitalFlashSupported"] = @YES;
		for (NSString *name in @[@"1080p30", @"720p30"]) Dict(wideFormats[name])[@"ConfigureForDigitalFlashSupport"] = @YES;
		LOG("experiment: Night mode keys added");
	}
}

#ifdef EXP_NIGHTMODE
// iPhone 11 Pro wide camera (sensor 0x0503) Night mode tuning from iOS 16.6.1 (identical in 18.6.2):
// UBCaptureParameters {AdaptiveBracketingParameters, DigitalFlash* thresholds} and
// NoiseReductionAndSharpeningParameters/StillImage/LowLightUBParameters.
static NSString *const kNightTuning = @"YnBsaXN0MDDSAQIDGV8QFExvd0xpZ2h0VUJQYXJhbWV0ZXJzXxATVUJDYXB0dXJlUGFyYW1ldGVyc9QEBQYHCBYXGF8QJElTUE11bHRpQmFuZE5vaXNlUmVkdWN0aW9uUGFyYW1ldGVyc18QIExvY2FsQ29udHJhc3RFbmhhbmNlbWVudFN0cmVuZ3RoXxAWUmF3Tm9pc2VGaWx0ZXJTdHJlbmd0aF8QEVNoYXJwZW5pbmdDb250cm9s1AkKCwwNDhMNXxAXQ2hyb21hUHJvY2Vzc2luZ0VuYWJsZWRfEBhDaHJvbWFQcm9jZXNzaW5nU3RyZW5ndGhfEBZMdW1hUHJvY2Vzc2luZ1N0cmVuZ3RoXxAQTXVsdGlCYW5kRW5hYmxlZAmlDxAREhIQChAeEHgQgqUPFBQVERAyEEYQARAtEFDVGhscHR4ft7i5uV8QHEFkYXB0aXZlQnJhY2tldGluZ1BhcmFtZXRlcnNfEDZEaWdpdGFsRmxhc2hBdmFpbGFibGVFZmZlY3RpdmVJbnRlZ3JhdGlvblRpbWVUaHJlc2hvbGRfEC1EaWdpdGFsRmxhc2hSZWNvbW1lbmRSZWd1bGFyRmxhc2hTTlJUaHJlc2hvbGRfEDhEaWdpdGFsRmxhc2hSZWNvbW1lbmRlZEVmZmVjdGl2ZUludGVncmF0aW9uVGltZVRocmVzaG9sZF8QQlN0YXRpb25hcnlEaWdpdGFsRmxhc2hSZWNvbW1lbmRlZEVmZmVjdGl2ZUludGVncmF0aW9uVGltZVRocmVzaG9sZNQgISIjDySJtl8QIEZpcnN0R3JvdXBNYXhOdW1iZXJPZkZyYW1lc0NvdW50V01heE1vZGVXTWluTW9kZV8QH05leHRHcm91cE1heE51bWJlck9mRnJhbWVzQ291bnTfEA8lJicoKSorLC0uLzAxMjM0NV9iaGlqbW5vD3BucXJfECJEeW5hbWljUmFuZ2VDbGlwcGluZ1JhdGlvVGhyZXNob2xkWEhhbmRoZWxkXxAbTGVuc1NoYWRpbmdDb3JyZWN0aW9uQ2VudHJlXxAhTGVuc1NoYWRpbmdDb3JyZWN0aW9uQ29lZmZpY2llbnRzXxASTWF4SW50ZWdyYXRpb25UaW1lXxAfTWF4Tm9taW5hbEVWWmVyb0ludGVncmF0aW9uVGltZVZNaW5BR0Nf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";

static void AddNightModeTuning(NSMutableDictionary *plist) {
	NSData *data = [[NSData alloc] initWithBase64EncodedString:kNightTuning options:0];
	NSDictionary *night = data ? [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListMutableContainersAndLeaves format:NULL error:NULL] : nil;
	NSMutableDictionary *back = Dict(Dict(plist[@"TuningParameters"])[@"PortTypeBack"]);
	if (!night || !back) return;
	[back enumerateKeysAndObjectsUsingBlock:^(id sensorID, id sensor, BOOL *stop) {
		NSMutableDictionary *ub = Dict(Dict(sensor)[@"UBCaptureParameters"]);
		if (ub) [(NSDictionary *)night[@"UBCaptureParameters"] enumerateKeysAndObjectsUsingBlock:^(id k, id v, BOOL *s2) { if (!ub[k]) ub[k] = v; }];
		NSMutableDictionary *still = Dict(Dict(Dict(sensor)[@"NoiseReductionAndSharpeningParameters"])[@"StillImage"]);
		if (still && !still[@"LowLightUBParameters"]) still[@"LowLightUBParameters"] = night[@"LowLightUBParameters"];
		LOG("experiment: Night mode tuning added for back sensor %{public}@", sensorID);
	}];
}
#endif

static BOOL sPreviewDefaultGuard; // set when HookPreviewPipelineDefaultStrength is in (see there)
// iPhone 12 Pro (iOS 27.2.1) DeepFusionParameters for the 0x0372 ultra-wide (the 11 / 11 Pro use the same sensor), reshaped to the 11 Pro's
// Deep Fusion layout (its own wide-camera parameter set as the template; keys only the 12 Pro's newer version has were left out).
static NSString *const kDeepFusionUW0372 = @"YnBsaXN0MDDUAAEAAgADAAQABQJ5A1EDXV8QEkRlZmVycmVkUHJvY2Vzc2luZ18QFERlbm9pc2VBbmRTaGFycGVuaW5nWk5vaXNlTW9kZWxbVG9uZU1hcHBpbmfWAAYABwAIAAkACgALAAwADQAQABEBbQDiXxAlRGVuc2VSZWdpc3RyYXRpb25Nb3Rpb25TY29yZVRocmVzaG9sZF8QEEVWMEJsdXJUaHJlc2hvbGRfEBNGaWx0ZXJlZENocm9tYUFscGhhXE1vZGVsSGlnaEVJVFtNb2RlbExvd0VJVF8QF01vZGVsU3dpdGNoRUlUVGhyZXNob2xkIz+3Cj1wo9cKogAOAA8QARBkogAOAA7YABIAEwAUABUAFgAXABgAGQAaAGAAlQCrALQBLwE9AUtfEBFBZGRCYWNrTW9kdWxhdGlvbltDaHJvbWFCb29zdF8QE0RhcmtFZGdlU3VwcHJlc3Npb25cRGVzYXR1cmF0aW9uVkZ1c2lvbl8QD0hhbG9TdXBwcmVzc2lvbl8QD0hpZ2hsaWdodFR1bmluZ1tOb2lzZVR1bmluZ9EAGwAcVUJhbmRzpAAdAEQATgBX3AAeAB8AIAAhACIAIwAkACUAJgAnACgAKQAqACwAMQAzADQANQA2ADgAOQA7ADwAPl8QFERlZ2hvc3RpbmdVVk1pblZhbHVlXxATRGVnaG9zdGluZ1lNaW5WYWx1ZVtTa2luVVZTbG9wZVpTa2luWVNsb3BlXFNreUx1bWFTbG9wZV8QHFRleHR1cmVDbGlwcGluZ1RocmVzaG9sZEhpZ2hfEBtUZXh0dXJlQ2xpcHBpbmdUaHJlc2hvbGRMb3dfEBhUZXh0dXJlRmxhdG5lc3NUaHJlc2hvbGRfECVUZXh0dXJlU2hhZGluZ1N1cHByZXNzaW9uSW52ZXJzZVBvd2VyV1VWQWxwaGFWWUFscGhhVllTbG9wZaIAKwArIz/wAAAAAAAApgArAC0ALgAtAC8AMCM/yZmZmZmZmhAIEBAQAKIAKwAyIwAAAAAAAAAAogArADKiACsAMKIAKwArogArADcjP+ZmZmZmZmaiACsAMKIAKwA6I0AAAAAAAAAAogArADKiACsAPSM/4AAAAAAAAKoAKwA/AC4APwAvAEAAQQBAAEIAQxAGEAQQIBBgEALYAB4AHwAgACEAIgAnACgAKQBFAEYARwBIAEkASgBLAEyiACsAK6IAKwArogArADKiACsAMqIAKwAwogArADKiACsAPaIAKwBNI0CQAAAAAAAA2AAeAB8AIAAhACIAJwAoACkATwBQAFEAUgBTAFQAVQBWogArACuiACsAK6IAKwAyogArADKiACsAMKIAKwAyogArADKiACsATdgAHgAfACAAIQAiACcAKAApAFgAWQBaAFsAXABdAF4AX6IAKwArogArACuiACsAMqIAKwAyogArADCiACsAMqIAKwAyogArAE3SAGEAYgBjAH9WU0xfRVYwW1NMX0VWMF9MT05H0QAbAGSkAGUAcAB1AHrUAGYAZwBoAGkAagBsAG4Ab18QFkNvbG9yTWF0Y2hUaHJlc2hvbGRFbmRfEBhDb2xvck1hdGNoVGhyZXNob2xkU3RhcnRfEBVFZGdlTWF0Y2hUaHJlc2hvbGRFbmRfEBdFZGdlTWF0Y2hUaHJlc2hvbGRTdGFydKIADgBrIz+0euFHrhR7ogAOAG0jP6R64UeuFHuiAA4Aa6IADgBt1ABmAGcAaABpAHEAcgBzAHSiAA4Aa6IADgBtogAOAGuiAA4AbdQAZgBnAGgAaQB2AHcAeAB5ogAOAGuiAA4AbaIADgBrogAOAG3UAGYAZwBoAGkAewB8AH0AfqIADgBrogAOAG2iAA4Aa6IADgBt0QAbAICkAIEAhgCLAJDUAGYAZwBoAGkAggCDAIQAhaIADgBrogAOAG2iAA4Aa6IADgBt1ABmAGcAaABpAIcAiACJAIqiAA4Aa6IADgBtogAOAGuiAA4AbdQAZgBnAGgAaQCMAI0AjgCPogAOAGuiAA4AbaIADgBrogAOAG3UAGYAZwBoAGkAkQCSAJMAlKIADgBrogAOAG2iAA4Aa6IADgBt0QAbAJakAJcAnwCjAKfTAJgAmQCaAJsAnACeXxAkRGFya0VkZ2VTdXBwcmVzc2lvbkx1bWFEaWZmVGhyZXNob2xkXxAkRGFya0VkZ2VTdXBwcmVzc2lvbkx1bWFUaHJlc2hvbGRIaWdoXxAjRGFya0VkZ2VTdXBwcmVzc2lvbkx1bWFUaHJlc2hvbGRMb3eiACsAK6IAKwCdIz8aNuLrHEMtogArAJ3TAJgAmQCaAKAAoQCiogArACuiACsAnaIAKwCd0wCYAJkAmgCkAKUApqIAKwArogArAJ2iACsAndMAmACZAJoAqACpAKqiACsAK6IAKwCdogArAJ3TAKwArQCuAK8AsQCyVVNpZ21hWFN0cmVuZ3RoV1lUaHJlc2iiAA4AsCM/Kjbi6xxDLaIADgA3ogAOALMjP564UeuFHrjSAGEAYgC1APjTALYAtwC4AC0AuQDYXxAXRVZNX0VWMF9tb3Rpb25UaHJlc2hvbGRbTm9TSUZSQmFuZHNZU0lGUkJhbmRzpAC6AMYAzADS1QC7ALwAvQC+AL8AwADBAMMAxADFXENocm9tYUdsb2JhbFZMU0NBbXBZTFNDT2Zmc2V0V0x1bWFNaWRZTHVtYVNsb3BlogArACuiACsAwiNABgAAAAAAAKIAKwArogArAC2iACsAD9UAuwC8AL0AvgC/AMcAyADJAMoAy6IAKwArogArAMKiACsAK6IAKwAtogArAA/VALsAvAC9AL4AvwDNAM4AzwDQANGiACsAK6IAKwDCogArACuiACsALaIAKwAP1QC7ALwAvQC+AL8A0wDUANUA1gDXogArACuiACsAwqIAKwArogArAC2iACsAD6QA2QDjAOoA8dYAuwDaALwAvQC+AL8A2wDcAN0A3gDfAOFfEBRIaWdobGlnaHRGdXNpb25BbHBoYaIAKwArogAOAC2iACsAwqIAKwArogArAOAjP6mZmZmZmZqiACsA4iNAaQAAAAAAANYAuwDaALwAvQC+AL8A5ADlAOYA5wDoAOmiACsAK6IADgAtogArAMKiACsAK6IAKwDgogArAOLWALsA2gC8AL0AvgC/AOsA7ADtAO4A7wDwogArACuiAA4ALaIAKwDCogArACuiACsA4KIAKwDi1gC7ANoAvAC9AL4AvwDyAPMA9AD1APYA96IAKwArogAOAC2iACsAwqIAKwArogArAOCiACsA4tMAtgC3ALgALQD5ARKkAPoBAAEGAQzVALsAvAC9AL4AvwD7APwA/QD+AP+iACsAK6IAKwDCogArACuiACsALaIAKwAP1QC7ALwAvQC+AL8BAQECAQMBBAEFogArACuiACsAwqIAKwArogArAC2iACsAD9UAuwC8AL0AvgC/AQcBCAEJAQoBC6IAKwArogArAMKiACsAK6IAKwAtogArAA/VALsAvAC9AL4AvwENAQ4BDwEQARGiACsAK6IAKwDCogArACuiACsALaIAKwAPpAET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DgA3ogAOALPSAGEAYgHmAh7TALYAtwC4AC0B5wIApAHoAe4B9AH61QC7ALwAvQC+AL8B6QHqAesB7AHtogArACuiACsAwqIAKwArogArAC2iACsAD9UAuwC8AL0AvgC/Ae8B8AHxAfIB86IAKwArogArAMKiACsAK6IAKwAtogArAA/VALsAvAC9AL4AvwH1AfYB9wH4AfmiACsAK6IAKwDCogArACuiACsALaIAKwAP1QC7ALwAvQC+AL8B+wH8Af0B/gH/ogArACuiACsAwqIAKwArogArAC2iACsAD6QCAQIJAhACF9YAuwDaALwAvQC+AL8CAgIDAgUCBgIHAgiiACsAK6IADgIEIz+5mZmZmZmaogArAMKiACsAK6IAKwDgogArAOLWALsA2gC8AL0AvgC/AgoCCwIMAg0CDgIPogArACuiAA4ALaIAKwDCogArACuiACsA4KIAKwDi1gC7ANoAvAC9AL4AvwIRAhICEwIUAhUCFqIAKwArogAOAC2iACsAwqIAKwArogArAOCiACsA4tYAuwDaALwAvQC+AL8CGAIZAhoCGwIcAh2iACsAK6IADgAtogArAMKiACsAK6IAKwDgogArAOLTALYAtwC4Ah8CIAI5Iz/R64UeuFHspAIhAicCLQIz1QC7ALwAvQC+AL8CIgIjAiQCJQImogArACuiACsAwqIAKwArogArAC2iACsAD9UAuwC8AL0AvgC/AigCKQIqAisCLKIAKwArogArAMKiACsAK6IAKwAtogArAA/VALsAvAC9AL4AvwIuAi8CMAIxAjKiACsAK6IAKwDCogArACuiACsALaIAKwAP1QC7ALwAvQC+AL8CNAI1AjYCNwI4ogArACuiACsAwqIAKwArogArAC2iACsAD6QCOgJCAkkCUNYAuwDaALwAvQC+AL8COwI8Aj0CPwJAAkGiACsAK6IADgIEogArAj4jQBQAAAAAAACiACsAK6IAKwIEogArAOLWALsA2gC8AL0AvgC/AkMCRAJFAkYCRwJIogArACuiAA4ALaIAKwI+ogArACuiACsCBKIAKwDi1gC7ANoAvAC9AL4AvwJKAksCTAJNAk4CT6IAKwArogAOAC2iACsCPqIAKwArogArAgSiACsA4tYAuwDaALwAvQC+AL8CUQJSAlMCVAJVAlaiACsAK6IADgAtogArAj6iACsAK6IAKwIEogArAOLRABsCWKQCWQJbAl0CX9EBMgJaogArADLRATICXKYAKwArATYAOgE3ATjRATICXqIAKwAy0QEyAmCiACsAMtgBPgE/AUABQQFCAUMBRAFFAA4BRgFHAUgBSQAOAUoAD9IAYQBiAmMCbtYBTQFOAU8BUAFRAVICZAJlAmYCZwJoAmuiACsBVKIAKwArogArAD2iAA4AQ9IBWQFaAmkCaqYADgA6AEMAOgFcAV2iAA4ADtIBWQFaAmwCbaIAKwFKogAOAA7WAU0BTgFPAVABUQFSAm8CcAJxAnICcwJ2ogArAVSiACsAK6IAKwA9ogAOAEPSAVkBWgJ0AnWiAA4APaIADgAO0gFZAVoCdwJ4ogArAUqiAA4ADtECegJ7XxARRGVmYXVsdFBhcmFtZXRlcnPdAnwCfQJ+An8CgAKBAoICgwKEAoUChgKHAogCiQKPAA4ADgAOApIADgAOAA4AKwA9AC4Ck1pCbHVlbmVzc0NiWkJsdWVuZXNzQ3JfEBlFbmFibGVCaWxhdGVyYWxSZWdyZXNzaW9uXxAdRW5hYmxlQ2hyb21hRGVub2lzZVNoYXJwZW5pbmdeRW5hYmxlR0RLZXJuZWxfEBBFbmFibGVHZEZsYXRuZXNzXxAPRW5hYmxlTG9HT2Zmc2V0XxAWRW5hYmxlTG93VmFyU2hhcnBlbmluZ18QG0VuYWJsZUx1bWFEZW5vaXNlU2hhcnBlbmluZ11HREZpbHRlclNpZ21hXxATR0RGbGF0bmVzc1RocmVzaG9sZFhHRE51bURpcl8QEFR1bmluZ1BhcmFtZXRlcnPTAooCiwKMAo0A4AKOU2VuZFZtYXJnaW5Vc3RhcnQjP+Vwo9cKPXEjP+MzMzMzMzPTAooCiwKMApAA4AKRIz/cKPXCj1wpIz/Sj1wo9cKPCdYAGwKUApUClgKXApgCmQNJA00DTgNPA1BfEBRFVjBGcmFtZURlbm9pc2VCb29zdF8QD0xlbnNTaGFkZUZhY3Rvcl8QEUxvR09mZnNldFJhbmdlTWF4XkxvR09mZnNldFNjYWxlXxAWU2hvcnRGcmFtZURlbm9pc2VCb29zdKQCmgLmAwsDKt8QHgE+ApsCnAKdAp4CnwKgAqECogKjAqQCpQKmAqcCqAKpAqoCqwKsAq0CrgKvArACsQKyArMCtAK1ArYCtwK4ArkCugK7ArwCwQLEAsUCxgLHAsgCygLLAswCzQLQAtIC1ALWAtgC2QLbAtwC3QLeAt8C4QLiAuMC5F8QIENocm9tYURlbm9pc2VDaHJvbWFUaHJlc2hvbGRHYWluXxAeQ2hyb21hRGVub2lzZUx1bWFUaHJlc2hvbGRHYWluXxAYQ2hyb21hRGVub2lzZU1peGluZ0NvZWZmXUZsYXRuZXNzQm9vc3RfEBFGbGF0bmVzc1RocmVzaG9sZF8QGEdkRmxhdG5lc3NCb29zdEhpZ2hsaWdodF8QFkdkRmxhdG5lc3NCb29zdE1pZHRvbmVfEBVHZEZsYXRuZXNzQm9vc3RTaGFkb3dfEBZHZEZsYXRuZXNzTWlkdG9uZVZhbHVlXxAaR2RUZXh0dXJlbmVzc1NoYWRpbmdGYWN0b3JfEBpHZFRleHR1cmVuZXNzVGhyZXNob2xkSGlnaF8QGUdkVGV4dHVyZW5lc3NUaHJlc2hvbGRMb3dfEBlMdW1hM3gzU2hhcnBlbmluZ1N0cmVuZ3RoXxAWTHVtYURlbm9pc2VNaXhpbmdDb2VmZl8QIUx1bWFEZW5vaXNlTWl4aW5nQ29lZmZTdGF0aWNTY2VuZV8QGEx1bWFEZW5vaXNlVGhyZXNob2xkR2Fpbl8QI0x1bWFEZW5vaXNlVGhyZXNob2xkR2FpblN0YXRpY1NjZW5lXxAaTHVtYURlbm9pc2luZ1NjYWxpbmdPblNraW5fEBlMdW1hRGVub2lzaW5nU2NhbGluZ09uU2t5XxAWTHVtYUxvd1ZhckRldGFpbHNMZXZlbF8QIUx1bWFMb3dWYXJEZXRhaWxzTGV2ZWxTdGF0aWNTY2VuZV8QHEx1bWFMb3dWYXJTaGFycGVuaW5nU3RyZW5ndGhfECdMdW1hTG93VmFyU2hhcnBlbmluZ1N0cmVuZ3RoU3RhdGljU2NlbmVfEBtMdW1hU2hhcnBlbmluZ1NjYWxpbmdPbkZsYXRfEBtMdW1hU2hhcnBlbmluZ1NjYWxpbmdPblNraW5fECZMdW1hU2hhcnBlbmluZ1NjYWxpbmdPblNraW5TdGF0aWNTY2VuZV8QGkx1bWFTaGFycGVuaW5nU2NhbGluZ09uU2t5XxATUmFkaWFsRmxhdG5lc3NCb29zdF8QFFJhZGlhbFNoYXJwbmVzc0Jvb3N0ogAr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dFJlZE1lZGlhbldlaWdodF5HbG9iYWxMaW1pdFN0cl1HbG9iYWxMaW1pdFQwXUdsb2JhbExpbWl0VDFdR2xvYmFsTGltaXRUMl1HbG9iYWxMaW1pdFQzXUhSQm9vc3RNb2RlbEFdSFJCb29zdE1vZGVsQllIYXplTWF4VDBZSGF6ZU1heFQxXxAPTG9jYWxFeHRyYUJvb3N0XUxvY2FsTGltaXRTdHJcTG9jYWxMaW1pdFQwXExvY2FsTGltaXRUMV5MdW1hU2lnbWFNYXNrQ15MdW1hU2lnbWFNYXNrTV8QGU1heFByb2ZpbGVGYWNlT3JpZW50YXRpb25fEBZNYXhXaGl0ZVBvaW50Tm9uU2tpblQwXxAWTWF4V2hpdGVQb2ludE5vblNraW5UMV8QFk1heFdoaXRlUG9pbnRTa2luUmVkVDBfEBZNYXhXaGl0ZVBvaW50U2tpblJlZFQxXU1pbkZhY2VTaXplVDBfEBZNaW5GYWNlU2l6ZVQwTGFuZG1hcmtzXU1pbkZhY2VTaXplVDFfEBZNaW5GYWNlU2l6ZVQxTGFuZG1hcmtzXFBlcnNvbk1hc2tUMFxQZXJzb25NYXNrVDFdU2F0dXJhdGlvblN0clxTYXR1cmF0aW9uVDBcU2F0dXJhdGlvblQxXxATU2tpbk1hc2tEZWZpbml0ZWx5VF5Ta2luTWFza01heWJlVCM/25ubm5u3NAgjP9QUFBQUDo8jP9fX19fX4uIjP8QUFBQUDo8jP8aWlpaWbTIjP9aWlpaWs5AjP9kZGRkZEjMjP++uFHrhR64jP+GRkZGRjL0jP+LS0tLS3z4jP+aWlpaWkGEjP+kZGRkZEjMjP6llllllpKUjP7MMMMMMO3zYBAkECgQLBAwEDQQOBA8EEAQRBBIBjgAyAD0AMAQTAj5aRWRnZU1hc2tUMFpFZGdlTWFza1QxXkV4dHJhTWFza0FscGhhW0dsb2JhbEFscGhhWkxvY2FsQWxwaGFYTWFza1R5cGVdVGhyZXNob2xkTWFza18QFVRocmVzaG9sZE51bU1hc2tUaWxlcxAyEDwQlgAIABkALgBFAFAAXAB1AJ0AsADGANMA3wD5AQIBBwEJAQsBEAExAUUBUQFnAXQBewGNAZ8BqwGwAbYBvwHwAgcCHQIpAjQCQQJgAn4CmQLBAskC0ALXAtwC5QLyAvsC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";
static void AddDeepFusionUltraWide(NSMutableDictionary *plist) {
	NSMutableDictionary *uw = Dict(Dict(Dict(plist[@"TuningParameters"])[@"PortTypeBackSuperWide"])[@"0x0372"]);
	if (!uw || uw[@"DeepFusionParameters"]) return;
	NSData *data = [[NSData alloc] initWithBase64EncodedString:kDeepFusionUW0372 options:0];
	id df = data ? [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListMutableContainersAndLeaves format:NULL error:NULL] : nil;
	if (![df isKindOfClass:[NSDictionary class]]) { LOG("deep fusion UW: bad tuning data"); return; }
	uw[@"DeepFusionParameters"] = df;
	LOG("deep fusion UW: tuning added for the 0x0372 ultra-wide");
}
// iPhone 12 Pro (iOS 27.2.1) lens correction tuning: IntelligentDistortionCorrectionParameters for the 0x0372 ultra-wide and the
// 0x0514 front camera, and Common/DistortionCorrectionParameters (Version 1).
static NSString *const kLensCorrection12Pro = @"YnBsaXN0MDDTAQIDBAdTVkNvbW1vblVGcm9udFJVV9EFBldWZXJzaW9uEAHRCAlfECFJbnRlbGxpZ2VudERpc3RvcnRpb25Db3JyZWN0aW9uVjHUCgsMDQ4aJkRaY2xhc3NpZmllcl8QGGNvbnRlbnRQcmVzZXJ2aW5nV2FycGluZ1pkaXN0b3J0aW9uXGxpbmVEZXRlY3RvctYPEBESExQVFhcYGQZfEBNjZW50ZXJNYXNrVGhyZXNob2xkXxARY2VudGVyUmFkaXVzU2NhbGVfEBVjZW50ZXJSYWRpdXNUaHJlc2hvbGRfEBNtYXNrR2F0aW5nVGhyZXNob2xkXxAdbWF4aW11bUZhY2VSZWN0YW5nbGVUaHJlc2hvbGRfEB1taW5pbXVtRmFjZVJlY3RhbmdsZVRocmVzaG9sZBAyIz/kzMzMzMzNEBQQBhAo1hscHR4fIAYhIiMkJVhlZFdlaWdodFhlbFdlaWdodFllc1dlaWdodDFZZXNXZWlnaHQyXxAQcGFyZURvd25Db25zdGFudF8QHXNlZ21lbnRhdGlvbk1hc2tFcm9zaW9uUmFkaXVzEA0QCBAeEAoQANQnKCkqKzg5Ol8QD2NsYXNzaWZpY2F0aW9uc15jdXJ2ZUZhbGxvZmZNdV8QEWN1cnZlRmFsbG9mZlNpZ21hVmN1cnZlc6QsMTQ10y0uLyUlMFtjdXJ2ZU9wdGlvbl8QEGRpc3RvcnRpb25UYXJnZXRVZ2F0ZWQJ0y0uLyUyMxP/////////8QjTLS4vBjIz0y0uLzY3MxACE//////////2EQFtEQFeozs9QqclJTwlJSUlI8AKJ30YXI1epyU+P0BBJSUjP+dPD0Dsw1MjwA851Gr4YskjQA66+3lux60jv/uIHjvpT2mnJSVDJSUlJSO//xryiXvEvdpFRkdISUpLTE1ONk9QBlEkUlEXUV8QEmFuY2hvclNjYW5JbnRlcnZhbF8QD2Rvd25zY2FsZUZhY3Rvcl8QGmdyYWRpZW50TWFnbml0dWRlVGhyZXNob2xkXxAbZ3JhZGllbnROb3JtYWxpemF0aW9uUmFkaXVzXxAVbGluZUZpdEVycm9yVGhyZXNob2xkXxAUbGluZUZpdEluaXRpYWxMZW5ndGhfEBtsaW5lTWVyZ2VEZXZpYXRpb25UaHJlc2hvbGRfEBpsaW5lTWVyZ2VEaXN0YW5jZVRocmVzaG9sZF8QEW1pbmltdW1MaW5lTGVuZ3RoXxAec2VnbWVudGF0aW9uTWFza0RpbGF0aW9uUmFkaXVzEAQjP8mZmZmZmZoQAyM/pHrhR64Ue9JUCFVYXxAUQ2FwdHVyZUNvbmZpZ3VyYXRpb27RVldfEBVJRENNYXhab29tU2NhbGVGYWN0b3IjP/5mZmZmZmbUCgsMDVlaXGbWDxAREhMUFRYXJBkG1hscHR4fIAZbJBkkJRAP1CcoKSpdODlipF5fYGHTLS4vJSUw0y0uLyUyM9MtLi8GMjPTLS4vNjczo2NkZaclJTwlJSUlpyU+P0BBJSWnJSVDJSUlJdpFRkdISUpLTE1ONk9QBlEkUlEXUQAIAA8AFgAcAB8AIgAqACwALwBTAFwAZwCCAI0AmgCnAL0A0QDpAP8BHwE/AUEBSgFMAU4BUAFdAWYBbwF5AYMBlgG2AbgBugG8Ab4BwAHJAdsB6gH+AgUCCgIRAh0CMAI2AjcCPgJHAkgCTwJWAlgCYQJkAmcCawJzAnwChAKNApYCnwKoArACuQLOAuMC9QMSAzADSANfA30DmgOuA88D0QPaA9wD5QPqBAEEBAQcBCUELgQ7BEgESgRTBFgEXwRmBG0EdAR4BIAEiASQAAAAAAAAAgEAAAAAAAAAZwAAAAAAAAAAAAAAAAAABKU=";
static void AddLensCorrection(NSMutableDictionary *plist) {
	NSMutableDictionary *tuning = Dict(plist[@"TuningParameters"]);
	NSData *data = [[NSData alloc] initWithBase64EncodedString:kLensCorrection12Pro options:0];
	NSDictionary *src = data ? [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListMutableContainersAndLeaves format:NULL error:NULL] : nil;
	if (!tuning || ![src isKindOfClass:[NSDictionary class]]) { LOG("lens correction: bad tuning data"); return; }
	int n = 0;
	NSMutableDictionary *uw = Dict(Dict(tuning[@"PortTypeBackSuperWide"])[@"0x0372"]), *front = Dict(Dict(tuning[@"PortTypeFront"])[@"0x0514"]);
	if (uw && !uw[@"IntelligentDistortionCorrectionParameters"]) { uw[@"IntelligentDistortionCorrectionParameters"] = src[@"UW"]; n++; }
	if (front && !front[@"IntelligentDistortionCorrectionParameters"]) { front[@"IntelligentDistortionCorrectionParameters"] = src[@"Front"]; n++; }
	NSMutableDictionary *common = Dict(tuning[@"Common"]);
	if (common && !common[@"DistortionCorrectionParameters"]) common[@"DistortionCorrectionParameters"] = src[@"Common"];
	LOG("lens correction: tuning added for %d sensors", n);
}
static void PatchCameraSetup(NSMutableDictionary *plist) {
	if (Has(FDeepFusionUW)) AddDeepFusionUltraWide(plist);
	if (Has(FLensCorrection)) AddLensCorrection(plist);
#ifdef EXP_NIGHTMODE
	if (Has(FNightMode)) AddNightModeTuning(plist);
#endif
	// Portrait phones only (the XS / XS Max have Depth Control and lighting strength natively).
	if (!Has(FPortraitRear | FPortraitFront)) return;
	// Depth Control and Portrait Lighting strength are tuning parameters. On the
	// iPhone X the synthetic lens model (SLM) has a 0-0 aperture range and there are
	// no PortraitLightingParameters; the 11 Pro uses f/1.4-f/16 and 0-1.
	NSMutableDictionary *tuning = Dict(plist[@"TuningParameters"]);
	[tuning enumerateKeysAndObjectsUsingBlock:^(NSString *port, id portDict, BOOL *stop) {
		if (![port hasPrefix:@"PortType"] || !Dict(portDict)) return;
		[(NSDictionary *)portDict enumerateKeysAndObjectsUsingBlock:^(id sensorID, id sensor, BOOL *stop2) {
			NSMutableDictionary *sdof = Dict(Dict(sensor)[@"SDOFRenderingParameters"]);
			if (!sdof) return;
			NSMutableDictionary *slm = Dict(sdof[@"SLM"]);
			if (slm && [slm[@"maximumSimulatedAperture"] doubleValue] <= 0) {
				slm[@"minimumSimulatedAperture"] = @1.4;
				slm[@"maximumSimulatedAperture"] = @16.0;
				if ([slm[@"simulatedAperture"] doubleValue] <= 0) slm[@"simulatedAperture"] = @4.5;
				LOG("enabled simulated aperture range for %{public}@ %{public}@", port, sensorID);
			}
			if (!Dict(sensor)[@"PortraitLightingParameters"]) {
				// No effectStrength: it becomes the format's DefaultPortraitLightingEffectStrength, and
				// -[FigCapturePreviewSinkPipeline _appendFilteredPreviewPipeline:...] builds a streaming person
				// "Segmentation Node" (Neural Engine) whenever that default is set and depth filter rendering is on.
				// On A10/A11 that node never gets a format and mediaserverd crash-loops in Portrait. min/max keep
				// the strength slider; the client still sends its own strength.
				NSMutableDictionary *plp = [@{ @"minEffectStrength": @0.0, @"maxEffectStrength": @1.0 } mutableCopy];
				if (sPreviewDefaultGuard) plp[@"effectStrength"] = @0.5; // safe: hidden from the preview builder
				Dict(sensor)[@"PortraitLightingParameters"] = plp;
				LOG("added portrait lighting strength for %{public}@ %{public}@", port, sensorID);
			}
		}];
	}];
}

// Takes ownership of `pl` (+1) and returns a +1 object.
static CFPropertyListRef PatchedPlist(CFStringRef name, CFPropertyListRef pl) {
	if (!pl || !name) return pl;
	BOOL session = CFEqual(name, CFSTR("AVCaptureSession.plist"));
	BOOL setup = CFEqual(name, CFSTR("CameraSetup.plist"));
	if (!session && !setup) return pl;
	@try {
		id copy = MutableDeepCopy((__bridge id)pl);
		if (![copy isKindOfClass:[NSMutableDictionary class]]) return pl;
		if (session) PatchCaptureSession(copy); else PatchCameraSetup(copy);
		CFRelease(pl);
		return CFBridgingRetain(copy);
	} @catch (NSException *e) {
		LOG("patching %{public}@ failed: %{public}@", (__bridge NSString *)name, e);
		return pl;
	}
}

static CFPropertyListRef (*orig_FigCaptureCFCreatePropertyList)(CFStringRef name);
static CFPropertyListRef hook_FigCaptureCFCreatePropertyList(CFStringRef name) {
	return PatchedPlist(name, orig_FigCaptureCFCreatePropertyList(name));
}

static CFPropertyListRef (*orig_FigCaptureCFCreatePropertyListForModel)(CFStringRef name, CFStringRef model, int flags);
static CFPropertyListRef hook_FigCaptureCFCreatePropertyListForModel(CFStringRef name, CFStringRef model, int flags) {
	return PatchedPlist(name, orig_FigCaptureCFCreatePropertyListForModel(name, model, flags));
}

// iOS 27: FigCaptureCFCreatePropertyListForModel is a 3-instruction thunk (cmp w2, #0; cset w2, ne; b <shared loader>),
// and the loader it reaches is another thunk (mov w3, #0; mov x4, #0; b <core>). Hooking a thunk crash-looped
// cameracaptured: the hook's copy of the original instructions ran the relocated "b" to the wrong address (crash logs show
// the call landing in unrelated libraries). So follow such thunks to the real function and hook that instead. Every
// FigCaptureCFCreatePropertyList* variant ends in the same core loader (name in x0); forward all argument registers.
typedef CFPropertyListRef (*PlistCore)(void *, void *, void *, void *, void *, void *, void *, void *);
static PlistCore orig_PlistCore;
static CFPropertyListRef hook_PlistCore(void *a0, void *a1, void *a2, void *a3, void *a4, void *a5, void *a6, void *a7) {
	return PatchedPlist((CFStringRef)a0, orig_PlistCore(a0, a1, a2, a3, a4, a5, a6, a7));
}
static uint32_t *CodeOf(void *fn) {
#if __has_feature(ptrauth_calls)
	return (uint32_t *)ptrauth_strip(fn, ptrauth_key_asia);
#else
	return (uint32_t *)fn;
#endif
}
static void *FnFromCode(uint32_t *code) {
#if __has_feature(ptrauth_calls)
	return ptrauth_sign_unauthenticated((void *)code, ptrauth_key_asia, 0);
#else
	return (void *)code;
#endif
}
static uint32_t *BranchTarget(uint32_t *at) { // unconditional "b" at *at, else NULL
	uint32_t ins = *at;
	if ((ins & 0xFC000000) != 0x14000000) return NULL;
	int32_t imm = ((int32_t)(ins << 6)) >> 6;
	return at + imm;
}
static BOOL IsThunkPrefix(uint32_t ins) { // register-only moves / compares that can come before the thunk's "b"
	return (ins & 0x7F800000) == 0x52800000   // movz (mov wN/xN, #imm)
	    || (ins & 0x7FE0FFE0) == 0x2A0003E0   // orr (mov wN/xN, wM)
	    || (ins & 0x7F80001F) == 0x7100001F   // subs #imm with zr destination (cmp)
	    || (ins & 0x7FE00C00) == 0x1A800400;  // csinc (cset)
}
static uint32_t *FollowThunks(uint32_t *code) {
	for (int hops = 0; hops < 4 && code; hops++) {
		uint32_t *next = NULL;
		for (int k = 0; k < 4; k++) {
			if ((next = BranchTarget(code + k))) break;
			if (!IsThunkPrefix(code[k])) return code;
		}
		if (!next) return code;
		code = next;
	}
	return code;
}
static BOOL TailCallsInto(uint32_t *code, uint32_t *target) { // "b target" in the first 48 instructions
	for (int k = 0; k < 48; k++) if (BranchTarget(code + k) == target) return YES;
	return NO;
}

#pragma mark - Daemon side: preview stitcher input format on A10 and older

// With QuickTake on, CameraUI uses AVSpatialOverCaptureVideoPreviewLayer (the 4:3/16:9/1:1
// crop preview), so mediaserverd puts a BWPreviewStitcherNode in the preview branch. That node
// takes 420v/420f/x420/x422/p422 only. On A10 and older, HD video (FES, cinematic stabilisation)
// runs the ISP-strip VIS, which needs the camera to deliver packed 4:2:2 'yuvs'. The preview and
// movie branches share that buffer through a pass-through fan-out, so no common format exists,
// -[BWNodeConnection resolveCommonBufferFormat] fails and -[BWGraph _resolveFormats:] returns
// -666. Apple never ships this pairing (their A11+ VIS pipelines deliver 4:2:0).
// Fix: give the stitcher what it takes by putting a pixel-transfer node (the same converter
// Apple uses elsewhere in these graphs) in front of it, with no fixed output format. It passes buffers
// straight through when they're already acceptable, so photo, 4K and everything else that
// already worked is unchanged.

@interface BWPixelTransferNode : NSObject
@end

%group DaemonGraph
%hook BWGraph
- (BOOL)connectOutput:(id)output toInput:(id)input pipelineStage:(id)stage {
	id toNode = V(input, @"node");
	Class stitcher = objc_getClass("BWPreviewStitcherNode"), transfer = objc_getClass("BWPixelTransferNode");
	if (Has(FHDVideoFix) && stitcher && transfer && [toNode isKindOfClass:stitcher] && ![V(output, @"node") isKindOfClass:transfer]) {
		id conv = [[transfer alloc] init];
		NSError *err = nil;
		// No fixed output format: the converter's output agrees a format with the stitcher (one of
		// its 4:2:0/x422 formats) and its input with the camera. When those already match (photo
		// mode delivers 420f) it passes buffers straight through; only HD's 'yuvs' gets converted.
		if ([conv respondsToSelector:@selector(setPassesBuffersThroughWhenPossible:)])
			((void (*)(id, SEL, BOOL))objc_msgSend)(conv, @selector(setPassesBuffersThroughWhenPossible:), YES);
		((void (*)(id, SEL, id))objc_msgSend)(conv, @selector(setName:), @BC_NAME " Preview Stitcher Format Converter");
		BOOL added = conv && ((BOOL (*)(id, SEL, id, NSError **))objc_msgSend)(self, @selector(addNode:error:), conv, &err);
		if (added) {
			BOOL ok = [self connectOutput:output toInput:V(conv, @"input") pipelineStage:stage] &&
			          [self connectOutput:V(conv, @"output") toInput:input pipelineStage:stage];
			LOG("inserted format converter before the preview stitcher: %d", ok);
			return ok;
		}
		LOG("couldn't add preview converter: %{public}@", err);
	}
	BOOL ok = %orig;
	return ok;
}
%end
%end



static BOOL sDaemonHooked;

// A9-A11 have no Neural Engine, so the streaming person segmentation network can't run. If anything
// still asks the daemon for it (Portrait on the X built a Segmentation Node whose output never got a
// format and mediaserverd crash-looped), answer NO from the capture configuration objects.
#define SGLOG(fmt, ...) LOG(fmt, ##__VA_ARGS__)
// The two getters that turn it on (found on the X by scanning CMCapture for person/streaming segmentation getters;
// the scan always hooked exactly these): hook them by name, BOOL getters only.
static void HookNoPersonSegmentation(void) {
	static const char *targets[][2] = {
		{ "BWMultiStreamCameraSourceNodeConfiguration", "streamingForegroundSegmentationEnabled" },
		{ "FigCaptureMovieFileRecordingSettings", "personSegmentationRenderingEnabled" },
	};
	int hooked = 0;
	for (size_t i = 0; i < sizeof(targets) / sizeof(targets[0]); i++) {
		Class c = objc_getClass(targets[i][0]);
		SEL s = sel_registerName(targets[i][1]);
		Method m = c ? class_getInstanceMethod(c, s) : NULL;
		const char *enc = m ? method_getTypeEncoding(m) : NULL;
		if (!m || !enc || !(enc[0] == 'B' || enc[0] == 'c') || method_getNumberOfArguments(m) != 2) {
			SGLOG("no segmentation: -[%s %s] not found (or not a BOOL getter)", targets[i][0], targets[i][1]);
			continue;
		}
		IMP orig = method_getImplementation(m);
		const char *cls = targets[i][0], *name = targets[i][1];
		__block BOOL logged = NO;
		method_setImplementation(m, imp_implementationWithBlock(^BOOL(id self) {
			BOOL o = ((BOOL (*)(id, SEL))orig)(self, s);
			if (o && !logged) { logged = YES; SGLOG("no segmentation: -[%s %s] was YES -> NO", cls, name); }
			return NO;
		}));
		hooked++;
	}
	SGLOG("no segmentation: %d getters forced off", hooked);
}

// Portrait Lighting strength in photos. The daemon decides "strength adjustable" for the still pipeline from
// the format's default strength (-[FigCaptureStillImageUnifiedBracketingSinkPipelineConfiguration
// setAdjustablePortraitLightingEffectStrengthSupported: defaultStrength is not NaN]); there is no default in
// the daemon on A10/A11 (it would build the Neural Engine segmentation), so say YES here instead.
// Portrait Lighting default strength without the crash. The daemon reads the format's default strength in
// three places; only one is bad on A10/A11: -[FigCapturePreviewSinkPipeline _appendFilteredPreviewPipeline:...]
// builds the Neural Engine streaming person segmentation ("Segmentation Node") when a default is set, and
// mediaserverd crash-loops. The others need it (buildGraph: setAdjustablePortraitLightingEffectStrengthSupported:,
// i.e. the strength slider applies to photos and Photos can edit it). So keep the default in CameraSetup, and
// answer NaN only while a preview sink pipeline is being built (its public init runs the private builder).
static __thread int sBuildingPreviewPipeline;
static void HookPreviewPipelineDefaultStrength(void) {
	Class pp = objc_getClass("FigCapturePreviewSinkPipeline"), fmt = objc_getClass("FigCaptureSourceVideoFormat");
	SEL initSel = sel_registerName("initWithConfiguration:sourcePreviewOutput:imageQueueSinkNode:graph:name:inferenceScheduler:captureDevice:previewTapDelegate:");
	SEL defSel = sel_registerName("defaultPortraitLightingEffectStrength");
	Method im = pp ? class_getInstanceMethod(pp, initSel) : NULL, dm = fmt ? class_getInstanceMethod(fmt, defSel) : NULL;
	const char *enc = im ? method_getTypeEncoding(im) : NULL;
	// Only with the exact shape we expect (8 object arguments), so the wrapper passes everything through.
	if (!im || !dm || !enc || strncmp(enc, "@", 1) || strstr(enc, "@0:8@16@24@32@40@48@56@64@72") == NULL) {
		LOG("portrait: preview default guard not installed (%s)", enc ?: "missing");
		return;
	}
	IMP iorig = method_getImplementation(im), dorig = method_getImplementation(dm);
	method_setImplementation(im, imp_implementationWithBlock(^id(id me, id a, id b, id c, id d, id e, id f, id g, id h) {
		sBuildingPreviewPipeline++;
		id r = ((id (*)(id, SEL, id, id, id, id, id, id, id, id))iorig)(me, initSel, a, b, c, d, e, f, g, h);
		sBuildingPreviewPipeline--;
		return r;
	}));
	method_setImplementation(dm, imp_implementationWithBlock(^float(id me) {
		if (sBuildingPreviewPipeline > 0) return NAN;
		return ((float (*)(id, SEL))dorig)(me, defSel);
	}));
	sPreviewDefaultGuard = YES;
	LOG("portrait: preview default guard installed");
}

static void HookStillStrengthAdjustable(void) {
	Class c = objc_getClass("FigCaptureStillImageUnifiedBracketingSinkPipelineConfiguration");
	SEL sel = sel_registerName("setAdjustablePortraitLightingEffectStrengthSupported:");
	Method m = c ? class_getInstanceMethod(c, sel) : NULL;
	if (!m) { LOG("portrait: still strength flag not found"); return; }
	IMP orig = method_getImplementation(m);
	method_setImplementation(m, imp_implementationWithBlock(^(id me, BOOL v) {
		((void (*)(id, SEL, BOOL))orig)(me, sel, YES);
	}));
	LOG("portrait: still pipeline strength adjustable forced on");
}

// Called at load and again for every image dyld adds: the property-list hooks go in as soon as the function exists;
// the class hooks wait until CMCapture's classes are there (on iOS 15 CMCapture can load after us).
static BOOL sDaemonClassesHooked;
// Dark photos on A9-A11 with the new interface: moment capture always asks for the normal-exposure frame "pre-bracketed",
// but on these ISPs it never reaches the GNR (dark fusion) node, which only needs it to build the "original" photo
// (Keep Normal Photo). When a capture resolves to dark fusion and also asks for the original, GNR fails it with -12780.
// So for dark fusion captures (type 6) drop the original: the fused photo is still made, HDR shots keep their normal photo.
static void HookDarkOriginalFix(void) {
	static BOOL done; if (done) return;
	Class c = objc_getClass("BWStillImageCaptureSettings");
	SEL sel = sel_registerName("initWithSettingsID:captureType:captureFlags:sceneFlags:frameStatisticsByPortType:deliverOriginalImage:deliverSushiRaw:captureStreamSettings:");
	Method m = c ? class_getInstanceMethod(c, sel) : NULL;
	if (!m) { LOG("dark original fix: init not found"); return; }
	static const char want[] = { 'q', 'i', 'Q', 'Q', '@', 'B', 'B', '@' };
	BOOL ok = method_getNumberOfArguments(m) == 10;
	for (unsigned i = 0; ok && i < 8; i++) { char t[8] = {0}; method_getArgumentType(m, i + 2, t, sizeof t); if (t[0] != want[i] && !(want[i] == 'q' && t[0] == 'Q') && !(want[i] == 'B' && t[0] == 'c')) ok = NO; }
	if (!ok) { LOG("dark original fix: unexpected signature %{public}s", method_getTypeEncoding(m)); return; }
	done = YES;
	IMP o = method_getImplementation(m);
	method_setImplementation(m, imp_implementationWithBlock(^id(id me, long long sid, int type, unsigned long long cf, unsigned long long sf, id stats, BOOL original, BOOL raw, id ss) {
		BOOL drop = original && type == 6;
		return ((id (*)(id, SEL, long long, int, unsigned long long, unsigned long long, id, BOOL, BOOL, id))o)(me, sel, sid, type, cf, sf, stats, drop ? NO : original, raw, ss);
	}));
	LOG("dark original fix: hooked");
}

// Processing packs (/System/Library/VideoProcessors/<Name>.bundle: GPU kernels, some with code) that this phone's firmware
// doesn't ship, e.g. Night mode packs on the XS. The camera daemon
// finds them by path, so when a path under /System/Library/VideoProcessors doesn't exist, use the same path under
// /var/jb/Library/BetterCam/VideoProcessors instead (packs must come from the same iOS build as the phone).
#define kSysProcessors "/System/Library/VideoProcessors/"
#define kJBProcessors "/var/jb/Library/BetterCam/VideoProcessors/"
static NSString *ProcessorRedirect(NSString *path) {
	if (![path isKindOfClass:[NSString class]] || ![path hasPrefix:@kSysProcessors]) return nil;
	static NSMutableDictionary *cache; static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
	os_unfair_lock_lock(&lock);
	if (!cache) cache = [NSMutableDictionary dictionary];
	id hit = cache[path];
	os_unfair_lock_unlock(&lock);
	if (hit) return hit == [NSNull null] ? nil : hit;
	NSString *alt = nil;
	if (access(path.fileSystemRepresentation, F_OK) != 0) {
		NSString *cand = [@kJBProcessors stringByAppendingString:[path substringFromIndex:strlen(kSysProcessors)]];
		if (access(cand.fileSystemRepresentation, F_OK) == 0) alt = cand;
		LOG("processor pack %{public}@ missing on this phone: %{public}s", path, alt ? "using BetterCam's copy" : "no copy installed");
	}
	os_unfair_lock_lock(&lock);
	cache[path] = alt ?: [NSNull null];
	os_unfair_lock_unlock(&lock);
	return alt;
}
static CFBundleRef (*orig_CFBundleCreate)(CFAllocatorRef, CFURLRef);
static CFBundleRef hook_CFBundleCreate(CFAllocatorRef a, CFURLRef url) {
	if (url) {
		NSString *alt = ProcessorRedirect([(__bridge NSURL *)url path]);
		if (alt) return orig_CFBundleCreate(a, (__bridge CFURLRef)[NSURL fileURLWithPath:alt]);
	}
	return orig_CFBundleCreate(a, url);
}
static void *(*orig_dlopen)(const char *, int);
static void *hook_dlopen(const char *p, int mode) {
	if (p && !strncmp(p, kSysProcessors, strlen(kSysProcessors))) {
		NSString *alt = ProcessorRedirect(@(p));
		if (alt) return orig_dlopen(alt.fileSystemRepresentation, mode);
	}
	return orig_dlopen(p, mode);
}
static void HookProcessorPacks(void) {
	static BOOL done; if (done) return; done = YES;
	MSHookFunction((void *)CFBundleCreate, (void *)hook_CFBundleCreate, (void **)&orig_CFBundleCreate);
	MSHookFunction(dlsym(RTLD_DEFAULT, "dlopen"), (void *)hook_dlopen, (void **)&orig_dlopen);
	SEL sel = @selector(initWithPath:);
	Method m = class_getInstanceMethod([NSBundle class], sel);
	if (m) {
		IMP o = method_getImplementation(m);
		method_setImplementation(m, imp_implementationWithBlock(^id(id me, NSString *path) {
			NSString *alt = ProcessorRedirect(path);
			return ((id (*)(id, SEL, NSString *))o)(me, sel, alt ?: path);
		}));
	}
	LOG("processor packs: redirect installed (%s)", kJBProcessors);
}

static void HookDaemonIfReady(void) {
	if (!sDaemonHooked) {
		void *create = dlsym(RTLD_DEFAULT, "FigCaptureCFCreatePropertyList");
		void *createForModel = dlsym(RTLD_DEFAULT, "FigCaptureCFCreatePropertyListForModel");
		if (create || createForModel) {
			sDaemonHooked = YES;
			uint32_t *core = createForModel ? FollowThunks(CodeOf(createForModel)) : NULL;
			if (core && core != CodeOf(createForModel)) {
				// Thunk (iOS 27): hook the shared loader once; skip FigCaptureCFCreatePropertyList if it ends there too.
				MSHookFunction(FnFromCode(core), (void *)hook_PlistCore, (void **)&orig_PlistCore);
				BOOL createToo = create && !TailCallsInto(CodeOf(create), core);
				if (createToo) MSHookFunction(create, (void *)hook_FigCaptureCFCreatePropertyList, (void **)&orig_FigCaptureCFCreatePropertyList);
				LOG("daemon hooks installed: plist loader behind the ForModel thunk at %p (CreatePropertyList hooked separately %d)", core, createToo);
			} else {
				if (create) MSHookFunction(create, (void *)hook_FigCaptureCFCreatePropertyList, (void **)&orig_FigCaptureCFCreatePropertyList);
				if (createForModel) MSHookFunction(createForModel, (void *)hook_FigCaptureCFCreatePropertyListForModel, (void **)&orig_FigCaptureCFCreatePropertyListForModel);
				LOG("daemon hooks installed (%d/%d)", create != NULL, createForModel != NULL);
			}
		}
	}
	if (sDaemonClassesHooked || !sDaemonHooked || !objc_getClass("BWGraph") || !objc_getClass("BWPreviewStitcherNode")) return;
	sDaemonClassesHooked = YES;
	if (Has(FHDVideoFix)) %init(DaemonGraph);
	if (Has(FPortraitRear | FPortraitFront)) HookNoPersonSegmentation();
	if (Has(FPortraitRear | FPortraitFront)) HookPreviewPipelineDefaultStrength();
	if (Has(FPortraitRear | FPortraitFront) && !sPreviewDefaultGuard) HookStillStrengthAdjustable();
	if (Has(FNewCameraUI)) HookDarkOriginalFix();
}

static void DaemonImageAdded(const struct mach_header *mh, intptr_t slide) {
	HookDaemonIfReady();
}

static void ClearCaptureSourceCache(void) {
	// The daemon reuses its parsed AVCaptureSession.plist from here while the model,
	// build and attribute version are unchanged, which would skip our patch.
	CFPreferencesSetValue(CFSTR("CaptureSourceInfo"), NULL, CFSTR("com.apple.cameracapture.volatile"), kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
	CFPreferencesSynchronize(CFSTR("com.apple.cameracapture.volatile"), kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
}

#pragma mark -

%ctor {
	@autoreleasepool {
		if (!Features()) return; // unsupported phone or iOS version: leave everything alone
		NSString *process = [[NSProcessInfo processInfo] processName];
		if ([process isEqualToString:@"mediaserverd"] || [process isEqualToString:@"cameracaptured"]) {
			ClearCaptureSourceCache();
			if (Has(FProcessorPacks)) HookProcessorPacks();
			HookDaemonIfReady();
			if (!sDaemonClassesHooked) _dyld_register_func_for_add_image(DaemonImageAdded);
		} else {
			// Loaded into every UIKit app (BetterCam.plist) so apps that embed the camera (Messages, photo pickers) get
			// the changes too. Nothing is hooked until CameraUI is loaded. Never in SpringBoard.
			if ([process isEqualToString:@"SpringBoard"]) return;
			sAlwaysOverride = [process isEqualToString:@"Preferences"];
			HookClientIfReady();
			if (!sClientHooked || !sGestaltHooked) _dyld_register_func_for_add_image(ClientImageAdded);
		}
	}
}



#pragma mark - Zoom dial focal-length labels (new Camera UI)
// The labels are images in CameraUI's Assets.car named "<n>mm" and "<n>mm-landscape" (gray+alpha, template).
// iOS 16 has 13/26/52/65/77 mm (both) and 14/28 mm (landscape only); A9-A11 need 28 (X / 8 / 7 / 8 Plus /
// 7 Plus), 29 (6s / SE) and 56 (7 Plus tele). When CameraUI asks for one that's missing:
//  - portrait "28mm": Apple's "28mm-landscape" scaled to the portrait size (ratio taken from the 26 mm pair);
//  - otherwise: built from Apple's own digit glyphs and "mm" (a 9 is the 6 turned over), so it matches.
typedef struct { int w, h; uint8_t *a; } FLMask;
static id (*sImageNamedOrig)(id, SEL, NSString *, NSBundle *);
static SEL sImageNamedSel;

static id FLImage(NSString *name, NSBundle *bundle) { return sImageNamedOrig ? sImageNamedOrig(objc_getClass("UIImage"), sImageNamedSel, name, bundle) : nil; }
static CGFloat FLScale(id img) { return ((CGFloat (*)(id, SEL))objc_msgSend)(img, sel_registerName("scale")); }
static CGImageRef FLCG(id img) { return ((CGImageRef (*)(id, SEL))objc_msgSend)(img, sel_registerName("CGImage")); }

static BOOL FLMaskFrom(id img, FLMask *m) {
	CGImageRef cg = img ? FLCG(img) : NULL;
	if (!cg) return NO;
	m->w = (int)CGImageGetWidth(cg); m->h = (int)CGImageGetHeight(cg);
	m->a = calloc((size_t)m->w * m->h, 1);
	CGContextRef c = CGBitmapContextCreate(m->a, m->w, m->h, 8, m->w, NULL, (CGBitmapInfo)kCGImageAlphaOnly);
	if (!c) { free(m->a); m->a = NULL; return NO; }
	CGContextDrawImage(c, CGRectMake(0, 0, m->w, m->h), cg); // rows end up top-down in memory
	CGContextRelease(c);
	return YES;
}
// Glyph runs: column ranges with ink, split by fully empty columns.
static int FLRuns(FLMask *m, int runs[][2], int max) {
	int n = 0, in = 0;
	for (int x = 0; x <= m->w; x++) {
		BOOL ink = NO;
		if (x < m->w) for (int y = 0; y < m->h; y++) if (m->a[y * m->w + x] > 24) { ink = YES; break; }
		if (ink && !in) { if (n < max) runs[n][0] = x; in = 1; }
		else if (!ink && in) { if (n < max) runs[n][1] = x; n++; in = 0; }
	}
	return n < max ? n : max;
}
static int FLBottom(FLMask *m, int x0, int x1) {
	for (int y = m->h - 1; y >= 0; y--) for (int x = x0; x < x1; x++) if (m->a[y * m->w + x] > 24) return y;
	return m->h - 1;
}
static id FLImageFromMask(FLMask *m, CGFloat scale) {
	uint8_t *rgba = calloc((size_t)m->w * m->h * 4, 1);
	for (int i = 0; i < m->w * m->h; i++) { uint8_t a = m->a[i]; rgba[i * 4] = rgba[i * 4 + 1] = rgba[i * 4 + 2] = a; rgba[i * 4 + 3] = a; }
	CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
	CGContextRef c = CGBitmapContextCreate(rgba, m->w, m->h, 8, m->w * 4, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
	CGImageRef cg = c ? CGBitmapContextCreateImage(c) : NULL;
	if (c) CGContextRelease(c);
	CGColorSpaceRelease(cs); free(rgba);
	if (!cg) return nil;
	id img = ((id (*)(id, SEL, CGImageRef, CGFloat, NSInteger))objc_msgSend)(objc_getClass("UIImage"), sel_registerName("imageWithCGImage:scale:orientation:"), cg, scale, 0);
	CGImageRelease(cg);
	return img;
}

// Portrait label from the landscape one, scaled by the 26 mm portrait/landscape size ratio.
static id FLScaledFromLandscape(long n, NSBundle *bundle) {
	id land = FLImage([NSString stringWithFormat:@"%ldmm-landscape", n], bundle);
	id p26 = FLImage(@"26mm", bundle), l26 = FLImage(@"26mm-landscape", bundle);
	FLMask L = {0}, P = {0}, Q = {0};
	if (!FLMaskFrom(land, &L) || !FLMaskFrom(p26, &P) || !FLMaskFrom(l26, &Q)) { free(L.a); free(P.a); free(Q.a); return nil; }
	FLMask out = { (int)lround(L.w * (double)P.w / Q.w), P.h, NULL };
	out.a = calloc((size_t)out.w * out.h, 1);
	CGContextRef c = CGBitmapContextCreate(out.a, out.w, out.h, 8, out.w, NULL, (CGBitmapInfo)kCGImageAlphaOnly);
	if (c) {
		CGContextSetInterpolationQuality(c, kCGInterpolationHigh);
		CGContextDrawImage(c, CGRectMake(0, 0, out.w, out.h), FLCG(land));
		CGContextRelease(c);
	}
	id r = c ? FLImageFromMask(&out, FLScale(p26)) : nil;
	free(L.a); free(P.a); free(Q.a); free(out.a);
	return r;
}

// One digit glyph from Apple's labels: source label, run index, turned over (9 from 6).
static BOOL FLDigitSource(char d, BOOL landscape, long *label, int *run, BOOL *flip) {
	*flip = NO;
	switch (d) {
		case '1': *label = 13; *run = 0; return YES;
		case '2': *label = 26; *run = 0; return YES;
		case '3': *label = 13; *run = 1; return YES;
		case '4': if (!landscape) return NO; *label = 14; *run = 1; return YES;
		case '5': *label = 52; *run = 0; return YES;
		case '6': *label = 26; *run = 1; return YES;
		case '7': *label = 77; *run = 0; return YES;
		case '8': if (!landscape) return NO; *label = 28; *run = 1; return YES;
		case '9': *label = 26; *run = 1; *flip = YES; return YES;
	}
	return NO;
}

static id FLComposed(long n, BOOL landscape, NSBundle *bundle) {
	NSString *digits = [NSString stringWithFormat:@"%ld", n];
	if (digits.length != 2) return nil;
	NSString *suffix = landscape ? @"mm-landscape" : @"mm";
	id ref = FLImage([@"26" stringByAppendingString:suffix], bundle);
	FLMask R = {0};
	if (!FLMaskFrom(ref, &R)) return nil;
	int rr[8][2]; int rn = FLRuns(&R, rr, 8);
	if (rn < 3) { free(R.a); return nil; }
	int base = FLBottom(&R, rr[0][0], rr[0][1]);
	int gap01 = rr[1][0] - rr[0][1], gap12 = rr[2][0] - rr[1][1];
	int lead = rr[0][0], sufW = R.w - rr[2][0];
	FLMask g[2] = {{0}, {0}}; int gw[2] = {0}, gb[2] = {0}; BOOL ok = YES;
	for (int i = 0; i < 2 && ok; i++) {
		long label; int run; BOOL flip;
		if (!FLDigitSource((char)[digits characterAtIndex:i], landscape, &label, &run, &flip)) { ok = NO; break; }
		FLMask S = {0};
		if (!FLMaskFrom(FLImage([NSString stringWithFormat:@"%ld%@", label, suffix], bundle), &S)) { ok = NO; break; }
		int sr[8][2]; int sn = FLRuns(&S, sr, 8);
		if (sn <= run) { free(S.a); ok = NO; break; }
		int x0 = sr[run][0], x1 = sr[run][1];
		// Crop the glyph's ink box.
		int top = S.h, bot = -1;
		for (int y = 0; y < S.h; y++) for (int x = x0; x < x1; x++) if (S.a[y * S.w + x] > 24) { if (y < top) top = y; bot = y; }
		if (bot < 0) { free(S.a); ok = NO; break; }
		g[i].w = x1 - x0; g[i].h = bot - top + 1; g[i].a = calloc((size_t)g[i].w * g[i].h, 1);
		for (int y = 0; y < g[i].h; y++) for (int x = 0; x < g[i].w; x++) {
			int sy = flip ? bot - y : top + y, sx = flip ? x1 - 1 - x : x0 + x;
			g[i].a[y * g[i].w + x] = S.a[sy * S.w + sx];
		}
		gw[i] = g[i].w; gb[i] = g[i].h; free(S.a);
	}
	id result = nil;
	if (ok) {
		FLMask out = { lead + gw[0] + gap01 + gw[1] + gap12 + sufW, R.h, NULL };
		out.a = calloc((size_t)out.w * out.h, 1);
		int x = lead;
		for (int i = 0; i < 2; i++) {
			int y0 = base - gb[i] + 1;
			for (int y = 0; y < g[i].h; y++) for (int xx = 0; xx < g[i].w; xx++) {
				int oy = y0 + y; if (oy < 0 || oy >= out.h) continue;
				out.a[oy * out.w + x + xx] = g[i].a[y * g[i].w + xx];
			}
			x += gw[i] + (i == 0 ? gap01 : gap12);
		}
		for (int y = 0; y < R.h; y++) memcpy(out.a + y * out.w + x, R.a + y * R.w + rr[2][0], sufW);
		result = FLImageFromMask(&out, FLScale(ref));
		free(out.a);
	}
	free(g[0].a); free(g[1].a); free(R.a);
	return result;
}

static void HookFocalLengthLabelImages(void) {
	static BOOL done;
	Class ui = done ? Nil : objc_getClass("UIImage");
	if (!ui) return;
	sImageNamedSel = sel_registerName("imageNamed:inBundle:");
	Method m = class_getClassMethod(ui, sImageNamedSel);
	if (!m) { LOG("focal labels: imageNamed:inBundle: not found"); return; }
	done = YES;
	sImageNamedOrig = (id (*)(id, SEL, NSString *, NSBundle *))method_getImplementation(m);
	static NSMutableDictionary *cache;
	cache = [NSMutableDictionary dictionary];
	// iOS 15 doesn't use the capabilities' focal values: the dial hardcodes 26 mm at 1x and 52 mm at 2x
	// (labels only on phones with a telephoto or ultra-wide). Swap them for the real lenses there.
	static NSDictionary *remap;
	if ([[NSProcessInfo processInfo] operatingSystemVersion].majorVersion <= 15 && Has(FPortraitRear)) {
		NSMutableDictionary *mm = [NSMutableDictionary dictionary];
		mm[@"26mm"] = @"28mm"; mm[@"26mm-landscape"] = @"28mm-landscape";
		if (Has(F4K60And240)) { mm[@"52mm"] = @"56mm"; mm[@"52mm-landscape"] = @"56mm-landscape"; } // 7 Plus telephoto
		remap = [mm copy];
	}
	method_setImplementation(m, imp_implementationWithBlock(^id(id cls, NSString *name, NSBundle *bundle) {
		if ([name isKindOfClass:[NSString class]] && remap[name]) {
			name = remap[name];
		}
		id r = sImageNamedOrig(cls, sImageNamedSel, name, bundle);
		if (r || ![name isKindOfClass:[NSString class]] || name.length < 3 || name.length > 16) return r;
		BOOL landscape = [name hasSuffix:@"mm-landscape"];
		if (!landscape && ![name hasSuffix:@"mm"]) return r;
		NSString *num = [name substringToIndex:name.length - (landscape ? 12 : 2)];
		if (!num.length || [num rangeOfCharacterFromSet:[[NSCharacterSet decimalDigitCharacterSet] invertedSet]].location != NSNotFound) return r;
		@synchronized (cache) { if (cache[name]) return cache[name] == [NSNull null] ? nil : cache[name]; }
		long n = num.longLongValue;
		id made = landscape ? nil : FLScaledFromLandscape(n, bundle);
		__attribute__((unused)) NSString *how = made ? @"scaled from landscape" : nil;
		if (!made) { made = FLComposed(n, landscape, bundle); if (made) how = @"built from Apple digits"; }
		@synchronized (cache) { cache[name] = made ?: [NSNull null]; }
		return made;
	}));
	LOG("focal labels: hooked");
}


#pragma mark - Live Text button follows Settings > Camera > Show Detected Text
// The button is kept visible with _imageAnalysisButtonAlwaysVisible (no live detection without a Neural
// Engine), and -[CAMViewfinderViewController _shouldShowImageAnalysisButtonForGraphConfiguration:] shows it
// whenever isImageAnalysisButtonAlwaysVisible is YES, bypassing the user's Show Detected Text switch
// (CAMUserPreferenceShowImageAnalysis -> -[CAMUserPreferences isImageAnalysisEnabled]). Answer YES only
// while that switch is on.


static void HookLiveTextButtonPreference(void) {
	Class caps = objc_getClass("CAMCaptureCapabilities"), prefsCls = objc_getClass("CAMUserPreferences");
	SEL sel = sel_registerName("isImageAnalysisButtonAlwaysVisible");
	Method m = caps ? class_getInstanceMethod(caps, sel) : NULL;
	if (!m || !prefsCls) { LOG("live text: always-visible getter or CAMUserPreferences not found"); return; }
	IMP orig = method_getImplementation(m);
	method_setImplementation(m, imp_implementationWithBlock(^BOOL(id me) {
		BOOL r = ((BOOL (*)(id, SEL))orig)(me, sel);
		if (!r) return NO;
		id prefs = nil;
		if ([prefsCls respondsToSelector:sel_registerName("preferences")]) prefs = ((id (*)(id, SEL))objc_msgSend)(prefsCls, sel_registerName("preferences"));
		else if ([prefsCls respondsToSelector:sel_registerName("sharedPreferences")]) prefs = ((id (*)(id, SEL))objc_msgSend)(prefsCls, sel_registerName("sharedPreferences"));
		SEL en = sel_registerName("isImageAnalysisEnabled");
		if (prefs && [prefs respondsToSelector:en]) return ((BOOL (*)(id, SEL))objc_msgSend)(prefs, en);
		return r;
	}));
	LOG("live text: button follows Show Detected Text");
}


#pragma mark - Portrait Lighting strength default (Camera app only)
// The daemon gets only the strength range (no PortraitLightingParameters.effectStrength), because a default
// there makes it build the Neural Engine person segmentation and crash-loop on A10/A11. The Camera app still
// wants a default for the slider: answer it on the client side only, like the old BetterCam (0.0.x) did with
// AVCaptureDeviceFormat getter hooks.
static void HookPortraitDefaultStrength(void) {
	Class f = objc_getClass("AVCaptureDeviceFormat");
	SEL ds = sel_registerName("defaultPortraitLightingEffectStrength"), mins = sel_registerName("minPortraitLightingEffectStrength"), maxs = sel_registerName("maxPortraitLightingEffectStrength");
	Method m = f ? class_getInstanceMethod(f, ds) : NULL;
	if (!m) { LOG("portrait: defaultPortraitLightingEffectStrength not found"); return; }
	IMP orig = method_getImplementation(m);
	method_setImplementation(m, imp_implementationWithBlock(^float(id me) {
		float v = ((float (*)(id, SEL))orig)(me, ds);
		if (!isnan(v)) return v;
		float lo = [me respondsToSelector:mins] ? ((float (*)(id, SEL))objc_msgSend)(me, mins) : NAN;
		float hi = [me respondsToSelector:maxs] ? ((float (*)(id, SEL))objc_msgSend)(me, maxs) : NAN;
		if (isnan(lo) || isnan(hi) || hi <= lo) return v; // no strength range on this format: leave it alone
		return lo + (hi - lo) * 0.5f;
	}));
	LOG("portrait: client default lighting strength = middle of the range");
}
