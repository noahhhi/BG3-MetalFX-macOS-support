// Player entry point. The optional percentage panel uses only in-app
// events.
#include "common/Feature.h"
#include "common/Notice.h"
#include "common/native/SupportedBuild.h"
#import "features/metalfx/MetalFX.h"
#import "features/metalfx/ultra-performance/UltraPerformance.h"
#include <atomic>
#import "Material.h"
#import "features/improved-shadows/DuplicateShadowFix.h"
#import "features/custom-render-stages/CustomRenderStages.h"
#import "LiveAO.h"
#import "Photometry.h"
#import "ScalePolicy.h"
#import "PlayerScale.h"
#import "VideoMenu.h"
#import "ScreenInit.h"
#import "Stability.h"
#import "HDRMapping.h"
#import "AdaptivePresent.h"
#include <cstdio>


static std::atomic<int> selection{3};
bool playerScale::setRenderer(int mode) {
    int previous = selection.load();
    while (previous == 0 || previous == 3) {
        if (selection.compare_exchange_weak(previous, mode))
            return true;
    }
    return false; // Never override a permanent renderer failure.
}
int BG3MFXSelectedScalingMode() {
    return selection.load();
}
BOOL BG3MFXFrameGenerationEnabled() {
    return NO;
}
BOOL BG3MFXFallBackToFSR() {
    selection = 1;
    liveAO::configure(false);
    material::invalidate();
    fprintf(stderr, "[BG3 MetalFX] Temporal disabled. Restart normally through Steam to restore the original "
                    "scale table.\n");
    return NO;
}
void BG3MFXPublishStartupSettings() {
    playerScale::firstBuffer();
}
void BG3MFXUltraPerformanceActive(bool) {}
float BG3MFXUltraPerformanceScale() {
    return 1.f;
}
void BG3MFXFail(NSString *reason, NSString *, NSString *) {
    fprintf(stderr, "[BG3 MetalFX] %s\n", reason.UTF8String);
    fflush(stderr);
}

static BOOL install(const BG3MFXFeatureContext &context, NSError **error) {
    unsetenv("DYLD_INSERT_LIBRARIES");
    unsetenv("BG3MFX_FEATURE_PLAYER");
    unsetenv("BG3MFX_ENABLE");
    const auto &supported = BG3MFXBuild::Steam_4_1_1_7854485;
    if (strcmp(BG3MFXBuild::Active().ARM64UUID, supported.ARM64UUID)) {
        BG3MFXFail(@"Unrecognized BG3 ARM64 build. Keeping the game's original rendering.", nil, nil);
        return NO;
    }
    NSString *profile = getenv("BG3MFX_RENDER_PROFILE") ? @(getenv("BG3MFX_RENDER_PROFILE")) : @"standard";
    unsetenv("BG3MFX_RENDER_PROFILE");
    if (!hdrMapping::requested() ||
        ![@[ @"standard", @"native-aa" ] containsObject:profile]) {
        BG3MFXFail(@"Player requires the HDR launch path and a supported scale profile.", nil, nil);
        return NO;
    }
    // Keep engine AO unchanged and
    // adjust material sampling for the measured view dimensions.
    material::configure({0.f, 7});
    bg3Stability = .72f;
    photometry::amount = -1.f;
    liveAO::configure(false);
    minimumPhases = 32;
    bg3ResolveWeight = 1.f;
    ScaleProfile preset = [profile isEqual:@"native-aa"] ? ScaleProfile::nativeAa : ScaleProfile::standard;
    if (!installScaleProfile(context.slide, preset, error))
        return NO;
    if (!playerScale::prepare(context.slide))
        fprintf(stderr, "[BG3 MetalFX] Scale overlay unavailable. Keeping fixed presets.\n");
    if (!BG3MFXInstallTemporalJitter(context.slide, error) || !BG3MFXInstallMetalFXRenderer(error))
        return NO;
    unsetenv("BG3MFX_SINGLE_SHADOW");
    if (!videoMenu::install(context.slide,error) || !screenInit::install(context.slide,error))return NO;
    return BG3MFXInstallDuplicateShadowFix(error);
}

static BOOL activate(const BG3MFXFeatureContext &, NSError **) {
    if (!adaptivePresent::configure(.70,1.55,1)) return NO;
    adaptivePresent::setEnabled(true);
    if (BG3MFXStageListRequested())
        fprintf(stderr, "[BG3 MetalFX] Single cascade pass enabled for this process.\n");
    playerScale::activate();
    // The shared layer's optional drawable substitution is only for generated frames.
    fprintf(stderr, "[BG3 MetalFX] Temporal renderer installed. Waiting for an eligible GPU frame.\n");
    fflush(stderr);
    return YES;
}
static const char *const requirements[] = {"metal-hooks", "custom-render-stages", nullptr};
BG3MFX_FEATURE(player, {"player", requirements, true, install, activate});
