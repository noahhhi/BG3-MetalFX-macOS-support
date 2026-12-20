#pragma once
#import <Foundation/Foundation.h>
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>

// Each row lists the four existing FSR1Mode values in game order. Keep
// nominal ratios in double for phase counts (e.g. 1.50 means 18 phases).
enum class ScaleProfile { standard, precision, nearNative, fidelity, efficient, nativeAa };
inline constexpr double scaleFactors[][4] = {
    {1.30, 1.50, 1.70, 2.00},
    {1.08, 1.16, 1.30, 2.00},
    {1.035, 1.08, 1.20, 2.00},
    {1.035, 1.08, 1.16, 2.00},
    {1.065, 1.125, 1.20, 2.00},
    {1.003, 1.010, 1.16, 2.00},
};
inline constexpr double scaleFor(ScaleProfile profile, unsigned quality) {
    return scaleFactors[unsigned(profile)][std::min(quality, 3u)];
}

// Only slot zero is user-adjustable. Quality, Balanced and Performance
// keep their existing geometry. At 100%, use a true 1:1 temporal scaler
// through the same AA/depth/velocity chain. Off remains a separate choice.
struct ScaleSelection {
    ScaleProfile profile;
    unsigned percent; // 0 = original table, 34..100 = custom Ultra Quality
    constexpr double factor(unsigned quality) const {
        return quality == 0 && percent ? 100. / percent : scaleFor(profile, quality);
    }
};

inline constexpr unsigned firstCustomPercent = 34;
inline constexpr bool validPercent(unsigned value) {
    return value >= firstCustomPercent && value <= 100;
}

// MetalFX's descriptor is configured with fixed dimensions, not dynamic
// input bounds. Enable experimental inputs below half scale only if the
// device supports the full 1..3 range and both integer axes are safe even
// after conservative two-texel alignment. No rounding down to 33%.
struct RenderLimits {
    bool temporalMetal4 = false;
    double minimum = 0, maximum = 0;

    bool supports(unsigned percent, unsigned width, unsigned height) const {
        if (!validPercent(percent) || !width || !height)
            return false;
        if (percent == 100)
            return temporalMetal4 && std::isfinite(minimum) && std::isfinite(maximum) &&
                   minimum > 0. && minimum <= 1. && maximum >= 1.;
        if (percent >= 50)
            return true;
        if (!temporalMetal4 || !std::isfinite(minimum) || !std::isfinite(maximum) ||
            minimum <= 0 || minimum > 1 || maximum < 3)
            return false;
        for (unsigned side : {width, height}) {
            const uint64_t pixels = uint64_t(side) * percent / 100;
            if (pixels <= 2 || (pixels - 2) * 3 < side)
                return false;
        }
        return true;
    }

    unsigned sliderMinimum(unsigned width, unsigned height) const {
        for (unsigned pct = firstCustomPercent; pct < 50; ++pct)
            if (supports(pct, width, height))
                return pct;
        return 50;
    }
};

// A read-only view of the very same pointer loaded by the game. No second
// mutable profile index to get out of sync with the engine's scale table.
ScaleSelection activeSelection();
struct ActiveScaleProfile {
    operator ScaleProfile() const { return activeSelection().profile; }
};
inline constexpr ActiveScaleProfile selectedProfile{};
inline double scaleFor(ActiveScaleProfile, unsigned quality) {
    return activeSelection().factor(quality);
}
namespace liveScale {
bool tableSwitchable(intptr_t slide);
bool exchangeTable(intptr_t slide, ScaleSelection from, ScaleSelection to);
} // namespace liveScale

inline unsigned phasesFor(double scale) {
    return unsigned(std::ceil(8.0 * scale * scale));
}

// The four coverage phases of hair must not always see the same X quartile.
// The sequence is a property of the active projection, never of a material.
namespace hairJitter {
inline constexpr bool requested() {
    return true;
}
inline bool enabled(bool temporal, unsigned period) {
    return temporal && period == 32 && requested();
}
inline NSString *label(bool temporal, unsigned period) {
    return enabled(temporal, period) ? @"hair32" : @"halton";
}
// Pairing is essential. A single index selects both Halton coordinates.
inline constexpr unsigned point(uint32_t index, unsigned period, bool reorder) {
    const unsigned i = index % period;
    return reorder && period == 32 ? (i & ~3u) | ((i + (i >> 2)) & 3u) : i;
}
} // namespace hairJitter

// The default follows the nominal scale. Longer cycles are an explicit
// experiment, never inferred from rounded dimensions.
inline std::atomic<unsigned> minimumPhases{0};
inline unsigned activePhasesFor(double scale) {
    const auto current = activeSelection();
    // Native AA keeps the complete four-phase coverage permutation. The
    // actual native TAA path does not call this function for its jitter.
    if (current.percent == 100 && scale == 1.)
        return 32;
    // Other user-defined ratios scale the sample count with rendered area. The
    // preset phase floor remains intact when returning to a fixed tier.
    if (current.percent && std::abs(scale - current.factor(0)) < 1.e-7)
        return phasesFor(scale);
    return std::max(phasesFor(scale), minimumPhases.load(std::memory_order_relaxed));
}
inline double closestScale(unsigned width, unsigned output) {
    const auto current = activeSelection();
    double best = current.factor(0);
    for (unsigned q = 1; q < 4; q++) {
        const double scale = current.factor(q);
        if (std::abs(output / scale - width) < std::abs(output / best - width))
            best = scale;
    }
    return best;
}
BOOL installScaleProfile(intptr_t, ScaleProfile, NSError **);
