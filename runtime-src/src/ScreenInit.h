#pragma once
#import "SafeScreen.h"
#include "common/native/SupportedBuild.h"
#include <mach/mach.h>
#include <cstdint>
#include <cstdio>
#include <cstring>

// Opt-in at the call site. With no launcher preflight, install is a no-op.
// Steam ARM64 4.1.1.7854485 only. BG3's MetalAPI validates the requested
// mode and may write the accepted resolution to its own graphics settings.
namespace screenInit {
namespace detail {
using Load = bool (*)(void *, void *);
inline Load original = nullptr;
inline intptr_t imageSlide = 0;
constexpr uintptr_t LoadSlot = 0x1086a52d0, LoadMethod = 0x100c608a0;
constexpr uintptr_t Settings = 0x108af4118, SettingsVptr = 0x1087ac210;
constexpr size_t InitWidth = 0x18, InitHeight = 0x1c, InitMode = 0x28;
constexpr size_t Width = 0x10, Height = 0x14, Mode = 0x0c, Monitor = 0x24;

template<class T> inline T read(const void *p, size_t offset) {
    T value;
    memcpy(&value, static_cast<const uint8_t *>(p) + offset, sizeof(value));
    return value;
}
struct Size {
    uint32_t w=0, h=0;
    bool valid() const { return w > 0 && h > 0 && w <= 16384 && h <= 16384; }
    bool operator==(const Size &other) const { return w == other.w && h == other.h; }
};
inline Size sizeOf(id pair) {
    if (![pair isKindOfClass:NSArray.class] || [pair count] != 2) return {};
    for (id n in pair) {
        if (![n isKindOfClass:NSNumber.class]) return {};
        double d = [n doubleValue];
        if (!std::isfinite(d) || d < 1 || d > 16384 || std::floor(d) != d) return {};
    }
    return {[pair[0] unsignedIntValue], [pair[1] unsignedIntValue]};
}

// The game indexes NSScreen.screens using GraphicSettings::Monitor. Never
// use CG enumeration order as a substitute for AppKit's screen order.
inline NSDictionary *match(NSArray *before, CGDirectDisplayID display) {
    if (!display || !before.count || before.count > 64) return nil;
    NSDictionary *found = nil;
    for (id item in before) {
        if (![item isKindOfClass:NSDictionary.class] ||
            ![item[@"displayID"] isKindOfClass:NSNumber.class]) return nil;
        if (![item[@"displayID"] isEqual:@(display)]) continue;
        if (found) return nil;
        found = item;
    }
    return found;
}
inline Size validated(NSDictionary *row, safeScreen::Mode current, bool builtin,
                      const std::vector<safeScreen::Mode> &modes) {
    Size active{current.width, current.height};
    if (![row[@"builtin"] isEqual:@(builtin)] || ![row[@"activeModeID"] isEqual:@(current.id)] ||
        ![row[@"activeHz"] isEqual:@(current.hz)] || !active.valid() ||
        !(active == sizeOf(row[@"activePixels"]))) return {};
    Size target = sizeOf(row[@"targetPixels"]);
    if (!target.valid()) return {};
    if (!builtin || ![row[@"notched"] isEqual:@YES]) return active == target ? active : Size{};
    // A full-screen app can lose its camera inset. Use the launch value
    // only for the same display and mode, and recompute from current modes.
    NSNumber *reserve = row[@"topReservationPoints"];
    NSArray *points = row[@"screenPoints"];
    if (![reserve isKindOfClass:NSNumber.class] || ![points isKindOfClass:NSArray.class] ||
        points.count != 4 || ![points[3] isKindOfClass:NSNumber.class]) return {};
    const auto layout = safeScreen::choose(current, true, [points[3] doubleValue], reserve.doubleValue, modes);
    if (!layout.notched || !(target == Size{layout.target.width, layout.target.height})) return {};
    return target;
}
inline Size liveTarget(NSArray *before, int32_t monitor, CGDirectDisplayID &display) {
    CGDirectDisplayID active[64]{};
    uint32_t count = 0;
    if (CGGetActiveDisplayList(64, active, &count) != kCGErrorSuccess ||
        count == 0 || count > 64 || count != before.count || monitor < 0) return {};
    if (count == 1) {
        // Same fallback as MetalAPI::Init if a prior monitor disappeared.
        display = active[0];
    } else {
        if (!NSThread.isMainThread || unsigned(monitor) >= count) return {};
        NSArray<NSScreen *> *screens = NSScreen.screens;
        if (screens.count != count) return {};
        display = screens[monitor].CGDirectDisplayID;
    }
    NSDictionary *row = match(before, display);
    if (!row || !CGDisplayIsActive(display) || !CGDisplayIsOnline(display) ||
        CGDisplayIsInMirrorSet(display)) return {};
    CGDisplayModeRef selected = CGDisplayCopyDisplayMode(display);
    if (!selected) return {};
    auto current = safeScreen::mode(selected);
    CGDisplayModeRelease(selected);
    const bool builtin = CGDisplayIsBuiltin(display);
    std::vector<safeScreen::Mode> modes;
    if (builtin && [row[@"notched"] isEqual:@YES]) {
        NSArray *all = CFBridgingRelease(CGDisplayCopyAllDisplayModes(display, (__bridge CFDictionaryRef)
            @{(__bridge NSString *)kCGDisplayShowDuplicateLowResolutionModes:@YES}));
        if (!all.count) return {};
        for (id obj in all) modes.push_back(safeScreen::mode((__bridge CGDisplayModeRef)obj));
    }
    return validated(row, current, builtin, modes);
}

inline bool borderless(const void *init, const void *settings) {
    // The first byte means exclusive full screen. The next means borderless.
    return init && settings && read<uint16_t>(init, InitMode) == 0x0100 &&
           read<uint16_t>(settings, Mode) == 0x0100 &&
           read<uint32_t>(init, InitWidth) == read<uint32_t>(settings, Width) &&
           read<uint32_t>(init, InitHeight) == read<uint32_t>(settings, Height);
}
inline bool apply(void *init, const void *settings, Size target) {
    if (!target.valid() || !borderless(init, settings)) return false;
    if (target == Size{read<uint32_t>(init, InitWidth), read<uint32_t>(init, InitHeight)}) return false;
    // BaseApp::Start copies these into InitAPIStruct immediately on return.
    // Leave its refresh numerator/denominator (+0x20/+0x24) untouched.
    memcpy(static_cast<uint8_t *>(init) + InitWidth, &target.w, sizeof(target.w));
    memcpy(static_cast<uint8_t *>(init) + InitHeight, &target.h, sizeof(target.h));
    return true;
}

inline bool load(void *app, void *init) {
    const bool result = original(app, init);
    if (!result || !init || !app || read<uint8_t>(app, 0x170)) return result;
    @autoreleasepool {
        void *settings = *reinterpret_cast<void **>(Settings + imageSlide);
        if (!settings || read<uintptr_t>(settings, 0) != SettingsVptr + imageSlide ||
            !borderless(init, settings)) return result;
        CGDirectDisplayID display = 0;
        auto target = liveTarget(safeScreen::launchScreens(), read<int32_t>(settings, Monitor), display);
        const bool changed = apply(init, settings, target);
        fprintf(stderr, "[BG3 MetalFX] ScreenInit display=%u current=%ux%u target=%ux%u changed=%d\n",
                display, read<uint32_t>(settings, Width), read<uint32_t>(settings, Height),
                target.w, target.h, int(changed));
    }
    return result;
}
inline bool matches(intptr_t slide) {
    const auto &build = BG3MFXBuild::Active();
    if (&build != &BG3MFXBuild::Steam_4_1_1_7854485 || build.Temporal.Settings != Settings ||
        strcmp(build.ARM64UUID, "C3C09FA4-EDA7-31AB-9165-9EFD0288CBB6") != 0) return false;
    auto method = [slide](uintptr_t slot, uintptr_t expected) {
        return *reinterpret_cast<const uintptr_t *>(slot + slide) == expected + slide;
    };
    auto words = [slide](uintptr_t address, const uint32_t (&signature)[4]) {
        return !memcmp(reinterpret_cast<const void *>(address + slide), signature, sizeof(signature));
    };
    return method(LoadSlot, LoadMethod) && method(LoadSlot+8, 0x100c608b8) &&
           method(0x1086a5398, 0x105d184ac) && method(0x108886180, 0x106445d48) &&
           words(LoadMethod, {0xa9bf7bfd, 0x910003fd, 0x9542be79, 0x52800020}) &&
           words(0x105d0da40, {0xf940c508, 0xaa1303e0, 0xaa1503e1, 0xd63f0100}) &&
           words(0x105d11db4, {0x3dc00540, 0x3c818260, 0x79401948, 0x79005268}) &&
           words(0x106446000, {0x29435a75, 0x29165bf5, 0x29446a68, 0x29176be8});
}
} // namespace detail

inline bool install(intptr_t slide, NSError **error) {
    using namespace detail;
    auto fail = [error](NSString *why) {
        if (error) *error = [NSError errorWithDomain:@"BG3MetalFXScreenInit" code:1
            userInfo:@{NSLocalizedDescriptionKey:why}];
        return false;
    };
    if (!safeScreen::launchScreens().count) return true;
    auto *slot = reinterpret_cast<Load *>(LoadSlot + slide);
    if (original) return imageSlide == slide && *slot == load;
    if (!matches(slide)) return fail(@"Unsupported BG3 display initialization path.");
    uintptr_t page = reinterpret_cast<uintptr_t>(slot) & ~(uintptr_t(vm_page_size) - 1);
    if (vm_protect(mach_task_self(), page, vm_page_size, FALSE,
                   VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) != KERN_SUCCESS)
        return fail(@"Cannot register the display initialization callback.");
    imageSlide = slide;
    original = *slot;
    *slot = load;
    if (vm_protect(mach_task_self(), page, vm_page_size, FALSE, VM_PROT_READ) != KERN_SUCCESS) {
        *slot = original;
        original = nullptr;
        vm_protect(mach_task_self(), page, vm_page_size, FALSE, VM_PROT_READ);
        return fail(@"Cannot restore the display initialization callback page.");
    }
    return true;
}
} // namespace screenInit
