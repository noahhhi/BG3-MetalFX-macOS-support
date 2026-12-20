// The settings-copy publishing convention is adapted
// from AndrewTriesToCode/bg3mfx, MetalFXOptions.mm (MIT, upstream/LICENSE).
// This code never opens the video menu, writes preferences or invokes Save.
#import "LiveScale.h"
#import "PlayerScale.h"
#import "HDRMapping.h"
#import "ScalePolicy.h"
#include "common/native/SupportedBuild.h"
#import "features/metalfx/MetalFX.h"
#include "Material.h"
#import <QuartzCore/QuartzCore.h>
#import <MetalFX/MetalFX.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <array>
#include <atomic>
#include <cmath>
#include <cstring>
#include <mutex>


namespace liveScale {
namespace {
namespace menu = BG3MFXBuild::Menu::Layout;
namespace temporal = BG3MFXBuild::Temporal::Layout;
namespace cas = BG3MFXBuild::CASRendering;

// Specific to the checked ARM64 UUID. rf::GraphicSettings::SetResolutionUpscaleOff(),
// App::CreateGraphicSettings() and VideoOptionsManager::StartApplyGraphicSettings(bool)
// identify respectively the Off setter, the settings vptr and the two dimensions.
constexpr uintptr_t setOff = 0x10640df20;
constexpr uintptr_t settingsVptr = 0x1087ac210;
constexpr size_t widthOffset = 0x10, heightOffset = 0x14, aaOffset = 0xa0;
// ApplyComboBox(98) dispatches to +0x103290124. As in BG3's own setup,
// write the AA byte in a copied settings object, never the live backing store.
// For native/FSR1 UI, RefreshUIAntiAliasing exposes Off, SMAA, TAA.
constexpr uint8_t taa = 2;
// Kept only while control of AA is owned by MetalFX. A renderer-only
// publication never edits the menu manager instance or writes a preference.
int capturedAA = -1;
static_assert(menu::SettingsStorage + aaOffset == 0x100);
static_assert(aaOffset + 1 == cas::SettingsCASEnabled);
inline bool validAA(int value) { return value >= 0 && value <= taa; }
static_assert(menu::SettingsStorage + temporal::SettingsQuality == menu::NativeQuality);
static_assert(menu::SettingsStorage + cas::SettingsUpscalingType == menu::NativeUpscalingType);
static_assert(menu::SettingsStorage + temporal::SettingsSharpness == menu::UpscaleSharpness);
static_assert(menu::SettingsStorage + menu::PublishedSettingsBytes <= menu::PublishedManagerBytes);
static_assert(cas::SettingsCASEnabled < menu::PublishedSettingsBytes);
using Snapshot = std::array<uint8_t, menu::PublishedSettingsBytes>;
std::atomic<bool> enabled{false};
intptr_t slide = 0;
// The main queue is the sole owner of these three fields. One request may
// be outstanding until the game's dispatcher has applied its settings.
uint64_t generation = 0;
double lastPublish = 0;
struct Target {
    int type = -1, quality = -1, cap = -1, aa = -1;
} pending;

// Sparse GPU receipts may be delivered out of order. Protect just the
// last observed frame, never the publisher, with this small local lock.
std::mutex receiptLock;
struct NativeFrame {
    uint64_t frame = 0;
    uint32_t width = 0, height = 0;
    double encoded = 0, finished = 0;
} witness;
NSString *profileName(ScaleProfile profile) {
    switch (profile) {
    case ScaleProfile::standard:
        return @"standard";
    case ScaleProfile::precision:
        return @"precision";
    case ScaleProfile::nearNative:
        return @"near-native";
    case ScaleProfile::fidelity:
        return @"fidelity";
    case ScaleProfile::nativeAa:
        return @"native-aa";
    case ScaleProfile::efficient:
        return @"efficient";
    }
    return nil;
}

bool allowedProcess() {
    return hdrMapping::requested() && BG3MFXSelectedScalingMode() != 1;
}

// Copy only our own mapped bytes. A missing or stale settings pointer must
// not turn a diagnostic command into a process crash.
bool copyLocal(uintptr_t address, void *out, size_t bytes) {
    mach_vm_size_t copied = 0;
    return address &&
           mach_vm_read_overwrite(mach_task_self(), address, bytes, reinterpret_cast<mach_vm_address_t>(out),
                                  &copied) == KERN_SUCCESS &&
           copied == bytes;
}

template <class T> T field(const uint8_t *p, size_t offset) {
    T value;
    memcpy(&value, p + offset, sizeof(value));
    return value;
}

template <size_t N> bool prefix(uintptr_t pc, const uint32_t (&words)[N]) {
    uint32_t actual[N]{};
    return copyLocal(pc + slide, actual, sizeof(actual)) && !memcmp(actual, words, sizeof(actual));
}

bool matchesBuild() {
    const auto &b = BG3MFXBuild::Active();
    if (&b != &BG3MFXBuild::Steam_4_1_1_7854485)
        return false;
    // Check the actual standard setters and apply entry, independently of the
    // UUID checked by Root. There is no application text patch in this module.
    return prefix(setOff, {0x39425c08, 0x51000909, 0x7100093f, 0x54000143}) &&
           prefix(b.Menu.SetQuality, {0x39426008, 0x39425c09, 0x7100153f, 0x5280002a}) &&
           // Match the AA assignments themselves. The original menu adapter
           // may own the dispatch entry but these two assignment sites remain.
           prefix(0x10329014c, {0x39040008, 0xd65f03c0}) &&
           prefix(0x1032901f8, {0x39040008, 0x71000d1f}) &&
           prefix(b.Menu.PublishSettings, {0xd10483ff, 0xa90c6ffc, 0xa90d67fa, 0xa90e5ff8});
}

NSDictionary *reject(NSString *why) {
    return @{@"state" : @"rejected", @"reason" : why};
}

bool snapshot(Snapshot &out) {
    const auto address = BG3MFXBuild::Active().Temporal.Settings + slide;
    uintptr_t pointer = 0, after = 0;
    Snapshot check{};
    // Copy twice rather than racing a publication or carrying a pointer over
    // to another queue. The game's setter only operates on the local copy.
    return copyLocal(address, &pointer, sizeof(pointer)) && pointer && !(pointer & 7) &&
           copyLocal(pointer, out.data(), out.size()) &&
           field<uintptr_t>(out.data(), 0) == settingsVptr + slide &&
           copyLocal(address, &after, sizeof(after)) && pointer == after &&
           copyLocal(pointer, check.data(), check.size()) && out == check;
}
int limit(const uint8_t *storage) {
    return storage[temporal::SettingsFrameCapEnabled] ? field<uint16_t>(storage, temporal::SettingsFrameCap)
                                                      : 0;
}
void setCap(uint8_t *storage, int cap) {
    if (cap == -1) {
        // The off transition must leave the saved numeric limit alone. Both
        // applied() and readback() interpret an inactive cap as zero.
        storage[temporal::SettingsFrameCapEnabled] = 0;
    } else if (cap > 0) {
        const uint16_t fps = uint16_t(cap);
        storage[temporal::SettingsFrameCapEnabled] = 1;
        memcpy(storage + temporal::SettingsFrameCap, &fps, sizeof(fps));
    }
}

unsigned parsePercent(NSString *name) {
    if ([name isEqualToString:@"percent-100"]) return 100;
    if (name.length != 10 || ![name hasPrefix:@"percent-"])
        return 0;
    const auto a = [name characterAtIndex:8], b = [name characterAtIndex:9];
    if (a < '0' || a > '9' || b < '0' || b > '9')
        return 0;
    const unsigned percent = unsigned((a - '0') * 10 + b - '0');
    return validPercent(percent) ? percent : 0;
}

RenderLimits deviceLimits() {
    // Query the default device once, on the main queue and after startup.
    // Apple Silicon uses the system GPU for this supported game build.
    static const RenderLimits supported = [] {
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        if (!device || ![MTLFXTemporalScalerDescriptor supportsMetal4FX:device])
            return RenderLimits{};
        return RenderLimits{true, [MTLFXTemporalScalerDescriptor supportedInputContentMinScaleForDevice:device],
                                  [MTLFXTemporalScalerDescriptor supportedInputContentMaxScaleForDevice:device]};
    }();
    return supported;
}

bool applied(const uint8_t *storage) {
    return pending.type < 0 ||
           (storage[cas::SettingsUpscalingType] == pending.type &&
            storage[temporal::SettingsQuality] == pending.quality && limit(storage) == pending.cap &&
            storage[aaOffset] == pending.aa);
}
bool nativeReady(const uint8_t *storage) {
    if (BG3MFXSelectedScalingMode() != 0 ||
        storage[cas::SettingsUpscalingType] != 0 || storage[temporal::SettingsQuality] != 4 ||
        storage[aaOffset] != taa || storage[cas::SettingsCASEnabled] || !applied(storage))
        return false;
    std::lock_guard<std::mutex> guard(receiptLock);
    const double now = CACurrentMediaTime();
    return witness.frame && witness.width && witness.height &&
           witness.width == field<uint32_t>(storage, widthOffset) &&
           witness.height == field<uint32_t>(storage, heightOffset) && witness.encoded >= lastPublish + .5 &&
           witness.finished >= witness.encoded && witness.finished <= now && now - witness.finished <= 2.5;
}
NSDictionary *describe(NSString *state, const uint8_t *storage, bool changed) {
    const bool available = tableSwitchable(slide);
    // Read only the already verified GraphicSettings copy on this build.
    // Never substitute the SDK defaults for the loaded calibration.
    static_assert(menu::PublishedSettingsBytes > 0x8e);
    auto number = [&](size_t offset) -> id {
        const float v = field<float>(storage, offset);
        return std::isfinite(v) ? (id) @(v) : (id)NSNull.null;
    };
    return @{
        @"state" : state,
        @"reason" : @"",
        @"generation" : @(generation),
        @"scaleProfile" : profileName(selectedProfile),
        @"renderPercent" : @(activeSelection().percent),
        @"minRenderPercent" : @(deviceLimits().sliderMinimum(field<uint32_t>(storage, widthOffset),
                                                               field<uint32_t>(storage, heightOffset))),
        @"temporalDeviceBounds" : @[ @(deviceLimits().minimum), @(deviceLimits().maximum) ],
        @"profileSwitchable" : @(available),
        @"hdrCalibration" : @{
            @"HDRGamma" : number(0x30),
            @"HDRPaperWhite" : number(0x80),
            @"HDRMinNits" : number(0x84),
            @"HDRMaxNits" : number(0x88),
            @"ShowHDRCalibration" : @(storage[0x8e]),
        },
        @"profileReady" : @(available && nativeReady(storage)),
        @"mode" : @(BG3MFXSelectedScalingMode()),
        @"type" : @(storage[cas::SettingsUpscalingType]),
        @"quality" : @(storage[temporal::SettingsQuality]),
        @"cap" : @(limit(storage)),
        @"aa" : @(storage[aaOffset]),
        @"originalAA" : @(validAA(capturedAA) ? capturedAA : int(storage[aaOffset])),
        @"linkedAA" : @(storage[cas::SettingsUpscalingType] == 1 && storage[aaOffset] == taa),
        @"cas" : @(storage[cas::SettingsCASEnabled]),
        @"sharpness" : @(field<float>(storage, temporal::SettingsSharpness)),
        @"screen" : @[ @(field<uint32_t>(storage, widthOffset)), @(field<uint32_t>(storage, heightOffset)) ],
        @"changed" : @(changed)
    };
}

NSDictionary *perform(int mode, int quality, int cap, bool inspect, NSString *profile, int aa) {
    if (!NSThread.isMainThread || !enabled.load() || !allowedProcess() || !matchesBuild())
        return reject(@"Live scaling unavailable outside the verified build.");
    Snapshot current{};
    if (!snapshot(current))
        return reject(@"Graphic settings unavailable or changing.");
    const auto *source = current.data();
    auto sharpness = field<float>(source, temporal::SettingsSharpness);
    if (!std::isfinite(sharpness))
        return reject(@"Invalid image sharpness.");
    // A manual change in BG3's Video menu must not leave a previously
    // acknowledged request pending forever. Never replay stale values.
    if (pending.type >= 0 && (applied(source) || CACurrentMediaTime() - lastPublish > 4.))
        pending = {};
    if (inspect)
        return describe(applied(source) ? @"observed" : @"pending", source, false);
    if (source[cas::SettingsUpscalingType] > 1 || source[temporal::SettingsQuality] > 4 ||
        !validAA(source[aaOffset]) || !validAA(aa) || (mode == 3 && aa != taa))
        return reject(@"Unsupported AA or renderer setting.");
    if (!applied(source) || (generation && CACurrentMediaTime() - lastPublish < .5))
        return reject(@"Wait for the preceding graphics request to settle.");

    if (profile) {
        ScaleProfile next = ScaleProfile::standard;
        const unsigned percent = parsePercent(profile);
        bool recognized = percent != 0;
        for (ScaleProfile p : {ScaleProfile::standard, ScaleProfile::precision, ScaleProfile::nearNative,
                               ScaleProfile::fidelity, ScaleProfile::efficient, ScaleProfile::nativeAa}) {
            if ([profile isEqual:profileName(p)]) {
                next = p;
                recognized = true;
                break;
            }
        }
        if (!recognized)
            return reject(@"Unrecognized scale profile.");
        if (percent && !deviceLimits().supports(percent, field<uint32_t>(source, widthOffset),
                                                field<uint32_t>(source, heightOffset)))
            return reject(@"MetalFX range or integer resolution does not support this percentage.");
        if (!tableSwitchable(slide))
            return reject(@"Only the startup profile is available on this mapping.");
        Snapshot again{};
        if (!snapshot(again) || again != current || !nativeReady(source))
            return reject(@"Switch to a stable native TAA view before changing scale profiles.");
        const auto before = activeSelection();
        const bool changed = before.profile != next || before.percent != percent;
        if (changed) {
            if (!exchangeTable(slide, before, {next, percent}))
                return reject(@"The active scale table changed.");
            // No current FSR work consumes the table. A later request to
            // re-enable MetalFX resets its histories and resizes the view.
            ++generation;
        }
        return describe(@"published", source, changed);
    }

    if (mode == 3 && quality == 0 && activeSelection().percent &&
        !deviceLimits().supports(activeSelection().percent, field<uint32_t>(source, widthOffset),
                                 field<uint32_t>(source, heightOffset)))
        return reject(@"Render dimensions changed before the custom slot was applied.");

    // StartApplyGraphicSettings copies [0x60,0x108), including two strings
    // by copy construction, and a flag at +0x131. Leave the flag zero. Do
    // not construct, destroy or retain a game-owned string in our code.
    alignas(16) uint8_t manager[menu::PublishedManagerBytes]{};
    uint8_t *storage = manager + menu::SettingsStorage;
    memcpy(storage, source, current.size());
    const auto &api = BG3MFXBuild::Active().Menu;
    if (mode == 0)
        reinterpret_cast<void (*)(void *)>(setOff + slide)(storage);
    else
        reinterpret_cast<void (*)(void *, int)>(api.SetQuality + slide)(storage, quality);
    // The FSR1 setter preserves Off and SMAA on this game build. Explicitly
    // use TAA for temporal inputs and barriers, and restore AA on true Off.
    storage[aaOffset] = uint8_t(aa);
    // Off can enable CAS. FSR1 clears it and resets sharpness on changes.
    storage[cas::SettingsCASEnabled] = 0;
    const float noSharpening = 0.f;
    memcpy(storage + temporal::SettingsSharpness, &noSharpening, sizeof(noSharpening));
    setCap(storage, cap);
    const int nextType = mode == 3 ? 1 : 0;
    const int nextQuality = mode == 3 ? quality : 4;
    if (storage[cas::SettingsUpscalingType] != nextType || storage[temporal::SettingsQuality] != nextQuality)
        return reject(@"Unexpected native setter result.");
    for (size_t i = 0; i < current.size(); ++i) {
        if (i == cas::SettingsUpscalingType || i == temporal::SettingsQuality || i == aaOffset ||
            i == cas::SettingsCASEnabled ||
            (i >= temporal::SettingsSharpness && i < temporal::SettingsSharpness + sizeof(float)))
            continue;
        if ((cap && i == temporal::SettingsFrameCapEnabled) ||
            (cap > 0 && (i == temporal::SettingsFrameCap || i == temporal::SettingsFrameCap + 1)))
            continue;
        if (source[i] != storage[i])
            return reject(@"Native setter changed unrelated graphics settings.");
    }
    Snapshot beforeSubmit{};
    if (!snapshot(beforeSubmit) || beforeSubmit != current)
        return reject(@"Settings changed while preparing the graphics request.");
    const bool changed = memcmp(storage, source, current.size()) != 0;
    const bool rendererChanged = BG3MFXSelectedScalingMode() != mode;
    if (changed || rendererChanged) {
        // The renderer snapshots its mode per command buffer. Invalidate the
        // old view and start the new path with a fresh temporal history.
        material::invalidate();
        if (!playerScale::setRenderer(mode))
            return reject(@"Renderer stopped during settings publication.");
        BG3MFXMetalFXSelectionChanged(rendererChanged);
        if (changed)
            reinterpret_cast<void (*)(void *, bool)>(api.PublishSettings + slide)(manager, false);
        pending = {nextType, nextQuality, limit(storage), aa};
        lastPublish = CACurrentMediaTime();
        ++generation;
    }
    return describe(@"published", storage, changed || rendererChanged);
}

NSDictionary *onMain(int mode, int quality, int cap, bool inspect, NSString *profile = nil, int aa = taa) {
    if (!enabled.load())
        return reject(@"Live scaling has not been initialized.");
    // The upstream startup publisher uses this same main queue. BG3 copies
    // the request into its internal dispatcher before returning. Never call
    // from a render hook or while owning the host's capture mutex.
    __block NSDictionary *result = nil;
    void (^publish)() = ^{
        result = perform(mode, quality, cap, inspect, profile, aa);
    };
    if (NSThread.isMainThread)
        publish();
    else
        dispatch_sync(dispatch_get_main_queue(), publish);
    return result;
}
} // namespace

bool initialize(intptr_t gameSlide) {
    if (enabled.load())
        return gameSlide == slide;
    slide = gameSlide;
    if (!allowedProcess() || !matchesBuild() || BG3MFXSelectedScalingMode() != 3)
        return false;
    enabled = true;
    return true;
}

NSDictionary *request(int mode, int quality, int cap) {
    constexpr int caps[] = {0};
    if ((mode != 0 && mode != 3) || (mode == 3 && (quality < 0 || quality > 3)) ||
        std::find(std::begin(caps), std::end(caps), cap) == std::end(caps))
        return reject(@"Unknown renderer, quality or frame limit.");
    return onMain(mode, quality, cap, false);
}

NSDictionary *disable(int originalAA) {
    if (!validAA(originalAA)) return reject(@"Unrecognized AA mode.");
    if (!NSThread.isMainThread) return reject(@"AA restore must run on main.");
    NSDictionary *result=onMain(0, 4, 0, false, nil, originalAA);
    if ([result[@"state"] isEqual:@"published"]) capturedAA=-1;
    return result;
}

NSDictionary *readback() {
    return onMain(0, 0, 0, true);
}

bool canCustomize() {
    return enabled.load() && activeSelection().profile == ScaleProfile::standard && tableSwitchable(slide);
}

// Keep scalar repair separate from the tier setter. Only enforce TAA
// for linked MetalFX sizing. Otherwise preserve the user's AA selection.
static bool normalizeSharpening(Snapshot &copy) {
    const float strength = field<float>(copy.data(), temporal::SettingsSharpness);
    if (!std::isfinite(strength) || strength < 0 || strength > 1 ||
        copy[cas::SettingsCASEnabled] > 1 || copy[cas::SettingsUpscalingType] > 1 ||
        (!copy[cas::SettingsCASEnabled] && strength == 0))
        return false;
    copy[cas::SettingsCASEnabled] = 0;
    const float zero = 0;
    memcpy(copy.data() + temporal::SettingsSharpness, &zero, sizeof(zero));
    return true;
}

static bool prepareRepair(Snapshot &copy, int mode) {
    const float sharp = field<float>(copy.data(), temporal::SettingsSharpness);
    const int type=copy[cas::SettingsUpscalingType], quality=copy[temporal::SettingsQuality];
    if (!std::isfinite(sharp) || sharp<0 || sharp>1 || copy[cas::SettingsCASEnabled]>1 ||
        !validAA(copy[aaOffset]) || (mode!=0 && mode!=3) ||
        !((type==1 && quality<=3) || (type==0 && quality==4)))
        return false;
    bool changed=normalizeSharpening(copy);
    if (type==1 && mode==3 && copy[aaOffset]!=taa) {
        copy[aaOffset]=taa;
        changed=true;
    }
    return changed;
}

bool clearSharpening() {
    // Main queue only. The FSR1 path needs TAA, including when loaded
    // with a previous SMAA selection. Do not change source size or frame cap.
    static double lastRepair = 0;
    const double now = CACurrentMediaTime();
    if (!NSThread.isMainThread || !enabled.load() || !hdrMapping::requested() ||
        now - lastRepair < .5 || now - lastPublish < .5 || !matchesBuild())
        return false;
    Snapshot source{}, again{};
    if (!snapshot(source) || !applied(source.data()))
        return false;
    Snapshot clean = source;
    if (!prepareRepair(clean,BG3MFXSelectedScalingMode())) return false;
    const bool needsAA=source[aaOffset]!=clean[aaOffset];
    alignas(16) uint8_t manager[menu::PublishedManagerBytes]{};
    memcpy(manager + menu::SettingsStorage, clean.data(), clean.size());
    if (!snapshot(again) || source != again)
        return false;
    const auto &api = BG3MFXBuild::Active().Menu;
    if (needsAA && !validAA(capturedAA)) capturedAA=source[aaOffset];
    lastRepair = now;
    reinterpret_cast<void (*)(void *, bool)>(api.PublishSettings + slide)(manager, false);
    fprintf(stderr, "[BG3 MetalFX] Published temporal AA and sharpening policy, preserving tier and cap.\n");
    return true;
}

void observeNative(unsigned width, unsigned height, double encoded, double finished) {
    if (!enabled.load() || !width || !height || finished < encoded)
        return;
    std::lock_guard<std::mutex> guard(receiptLock);
    if (encoded > witness.encoded)
        witness = {witness.frame + 1, width, height, encoded, finished};
}
NSDictionary *changeProfile(NSString *name) {
    if (![name isKindOfClass:NSString.class] || !name.length || name.length > 32)
        return reject(@"Invalid profile name.");
    return onMain(0, 0, 0, false, [name copy]);
}
} // namespace liveScale
