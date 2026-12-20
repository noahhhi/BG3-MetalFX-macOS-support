#pragma once
#include "ScalePolicy.h"

// State changes are evaluated from a fresh engine snapshot on the main
// queue. Use the custom FSR-sized slot for 34..100%, including MetalFX 1:1.
// Only the separate Off command returns to the user’s native AA.
namespace playerScale {
struct Choice {
    int slot = -1;
    unsigned percent = 0;
    static Choice fromSlider(unsigned p) {
        return validPercent(p) ? Choice{0, p} : Choice{};
    }
    bool valid() const {
        return slot >= 0 && slot <= 4 && (!percent || (slot == 0 && validPercent(percent)));
    }
    bool native() const { return slot == 4; }
    double factor() const {
        return native() ? 1. : ScaleSelection{ScaleProfile::standard, percent}.factor(unsigned(slot));
    }
    int rounded() const { return int(std::lround(100. / factor())); }
};

struct Geometry {
    unsigned iw = 0, ih = 0, ow = 0, oh = 0;
    double done = 0;
    bool temporal = true;
    bool matches(Choice choice, unsigned width, unsigned height, double after, double now) const {
        if (!choice.valid() || !width || !height || !iw || !ih || ow != width || oh != height ||
            !(done >= after && done <= now && now - done < 2.0))
            return false;
        if (choice.native()) return !temporal && iw == ow && ih == oh;
        if (!temporal) return false;
        if (choice.percent == 100) return iw == ow && ih == oh;
        return iw < ow && ih < oh && std::abs(iw - ow / choice.factor()) <= 2.1 &&
               std::abs(ih - oh / choice.factor()) <= 2.1;
    }
};

// A custom table exchange temporarily uses native TAA. That transition
// must never replace the user's Off/SMAA choice for the next real Off.
struct AAHistory {
    int value = -1;
    static bool valid(int aa) { return 0 <= aa && aa <= 2; }
    void observe(int original, bool settledOff) {
        if (valid(original) && (!valid(value) || settledOff))
            value = original;
    }
    void enableFromMenu(int selected, bool wasEnabled) {
        if (!wasEnabled && valid(selected)) value = selected;
    }
    int previous(int fallback) const { return valid(value) ? value : fallback; }
};

struct Observation {
    int mode = -1, type = -1, quality = -1;
    unsigned custom = 0;
    bool available = false, applied = false, clean = false;
    bool nativeReady = false, gpuReady = false;
    int aa = 2, previousAA = 2;
};

enum class Step { Wait, Reject, Native, Table, Tier, Done };
inline Step next(Choice target, Observation state) {
    if (!target.valid() || !state.available)
        return Step::Reject;
    if (!state.applied)
        return Step::Wait;
    const bool off = state.mode == 0 && state.type == 0 && state.quality == 4 && state.clean;
    if (target.native()) {
        if (!off || state.aa != state.previousAA) return Step::Native;
        // Off and SMAA do not submit a TAA pass. Confirm the settings receipt,
        // never label it a MetalFX or native TAA GPU completion.
        return state.aa != 2 || state.nativeReady ? Step::Done : Step::Wait;
    }
    if (target.slot == 0 && target.percent != state.custom)
        return !off || state.aa != 2 ? Step::Native : state.nativeReady ? Step::Table : Step::Wait;
    if (state.aa != 2 || state.mode != 3 || state.type != 1 || state.quality != target.slot || !state.clean)
        return Step::Tier;
    return state.gpuReady ? Step::Done : Step::Wait;
}
} // namespace playerScale
