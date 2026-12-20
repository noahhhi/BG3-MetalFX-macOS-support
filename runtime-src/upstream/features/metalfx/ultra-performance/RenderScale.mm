// Adapted from AndrewTriesToCode/bg3mfx (MIT, upstream/LICENSE).
// Root selects the verified ARM64 build before installing the player.
#include "common/native/SupportedBuild.h"
#include "common/native/CodePatch.h"
#import "ScalePolicy.h"
#import "features/metalfx/MetalFX.h"
#include <array>
#include <cstring>
#include <vector>

static const BG3MFXBuild::Build::RenderScaleSites &Native() {
    return BG3MFXBuild::Active().RenderScale;
}

namespace {
// No table is ever edited or reclaimed after a frame has referenced it.
struct alignas(16) RenderTable {
    float entries[4];
    ScaleProfile profile;
    unsigned percent;
};
static_assert(offsetof(RenderTable, entries) == 0 && sizeof(RenderTable::entries) == 16);
constexpr RenderTable makeTable(ScaleProfile p) {
    return {{float(scaleFor(p, 0)), float(scaleFor(p, 1)), float(scaleFor(p, 2)), float(scaleFor(p, 3))}, p, 0};
}
constexpr RenderTable tables[] = {
    makeTable(ScaleProfile::standard),
    makeTable(ScaleProfile::precision),
    makeTable(ScaleProfile::nearNative),
    makeTable(ScaleProfile::fidelity),
    makeTable(ScaleProfile::efficient),
    makeTable(ScaleProfile::nativeAa),
};
constexpr bool valid(ScaleProfile p) {
    return unsigned(p) < std::size(tables) && tables[unsigned(p)].profile == p;
}

// ARM64 ADRP x9, page; LDR x9, [x9, #offset]. The instruction uses
// 4 KiB addressing units even on a host with 16 KiB VM pages.
bool reachable(uintptr_t pc, uintptr_t target) {
    int64_t pages = int64_t(target >> 12) - int64_t(pc >> 12);
    return pages >= -(1 << 20) && pages < (1 << 20) && (target & 7) == 0;
}

using Load = std::array<uint32_t, 2>;
Load loadWords(uintptr_t pc, uintptr_t target) {
    uint32_t pages = uint32_t((target >> 12) - (pc >> 12)) & 0x1fffffu;
    return {0x90000009u | ((pages & 3) << 29) | ((pages >> 2) << 5),
            0xf9400129u | (uint32_t((target & 0xfff) / 8) << 10)};
}

bool nativeTableIntact(intptr_t slide) {
    const auto &sites = Native();
    if (memcmp(reinterpret_cast<const void *>(sites.Table + slide), sites.TableOriginal,
               sizeof sites.TableOriginal))
        return false;
    for (const auto &compare : sites.Compares)
        if (*reinterpret_cast<const uint32_t *>(compare.address + slide) != compare.original)
            return false;
    return true;
}

constexpr auto customTables() {
    std::array<RenderTable, 101 - firstCustomPercent> output{};
    for (unsigned pct = firstCustomPercent; pct <= 100; ++pct) {
        auto row = makeTable(ScaleProfile::standard);
        row.entries[0] = float(100. / pct);
        row.percent = pct;
        output[pct - firstCustomPercent] = row;
    }
    return output;
}
constexpr auto steps = customTables();
static_assert(steps.back().percent == 100 && steps.back().entries[0] == 1.f,
              "Native AA requires exact equality, never an approximate upscale");

const RenderTable *lookup(ScaleSelection state) {
    if (!valid(state.profile))
        return nullptr;
    if (!state.percent)
        return &tables[unsigned(state.profile)];
    return state.profile == ScaleProfile::standard && validPercent(state.percent)
               ? &steps[state.percent - firstCustomPercent] : nullptr;
}

bool validTable(const RenderTable *row) {
    // Check membership before reading through the slot.
    for (const auto &table : tables)
        if (row == &table)
            return true;
    for (const auto &table : steps)
        if (row == &table)
            return true;
    return false;
}

// The only changing value is an aligned pointer in this dylib's writable
// data. Use a plain pointer with atomic builtins so the load sites and C++
// agree on the exact eight-byte layout. All targets are immutable constants.
static_assert(sizeof(void *) == 8 && __atomic_always_lock_free(sizeof(void *), nullptr));
alignas(16) const RenderTable *slot = &tables[0];
const RenderTable *currentTable() {
    return __atomic_load_n(&slot, __ATOMIC_ACQUIRE);
}
uintptr_t slotAddress() {
    return reinterpret_cast<uintptr_t>(&slot);
}
bool wired = false; // Installed before rendering begins and never changed later.
} // namespace

ScaleSelection activeSelection() {
    // A single atomic read provides both the menu preset and custom slot.
    const auto *row = currentTable();
    return {row->profile, row->percent};
}

bool liveScale::tableSwitchable(intptr_t slide) {
    if (!wired || !nativeTableIntact(slide))
        return false;
    for (const auto &load : Native().Loads) {
        const uintptr_t pc = load.address + slide;
        const auto expected = loadWords(pc, slotAddress());
        if (!reachable(pc, slotAddress()) ||
            memcmp(reinterpret_cast<const void *>(pc), expected.data(), sizeof expected))
            return false;
    }
    return validTable(currentTable());
}

bool liveScale::exchangeTable(intptr_t slide, ScaleSelection from, ScaleSelection to) {
    // The main-queue publisher additionally verifies a settled native GPU
    // frame, current settings and no active FSR view before calling here.
    const auto *expected = lookup(from);
    const auto *next = lookup(to);
    if (!expected || !next || BG3MFXSelectedScalingMode() != 0 || !tableSwitchable(slide))
        return false;
    return __atomic_compare_exchange_n(&slot, &expected, next, false, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE);
}

BOOL installScaleProfile(intptr_t slide, ScaleProfile profile, NSError **error) {
    auto fail = [&](NSString *message) {
        if (error)
            *error = [NSError errorWithDomain:@"BG3MFXRenderScale"
                                         code:1
                                     userInfo:@{NSLocalizedDescriptionKey : message}];
        return NO;
    };
    if (!valid(profile))
        return fail(@"Unknown render scale profile.");
    const uintptr_t island = BG3MFXBuild::HeaderPadding + slide + BG3MFXBuild::Islands::RenderScale.offset;
    uintptr_t target = island;
    // If ASLR separates the two images by more than ADRP can span, retain
    // the fixed player installation. Do not allocate new executable code.
    bool canWire = true;
    for (const auto &load : Native().Loads)
        canWire &= reachable(load.address + slide, slotAddress());
    if (canWire)
        target = slotAddress();
    const bool fixed = target == island;
    if (fixed && profile == ScaleProfile::standard)
        return YES;
    if (!nativeTableIntact(slide))
        return fail(@"Unsupported render scale settings.");
    std::vector<std::pair<uintptr_t, size_t>> ranges;
    if (fixed) {
        static_assert(BG3MFXBuild::Islands::RenderScale.bytes == sizeof(uintptr_t));
        for (size_t i = 0; i < BG3MFXBuild::Islands::RenderScale.bytes; ++i)
            if (*reinterpret_cast<const uint8_t *>(island + i))
                return fail(@"Render scale island space is in use.");
        ranges.push_back({island, sizeof(uintptr_t)});
    }
    for (const auto &load : Native().Loads) {
        const uintptr_t pc = load.address + slide;
        const Load expected = {load.adrp, Native().AddTable};
        if (memcmp(reinterpret_cast<const void *>(pc), expected.data(), sizeof expected))
            return fail(@"Unsupported render scale table load.");
        if (!reachable(pc, target))
            return fail(@"Render scale pointer is out of range.");
        ranges.push_back({pc, sizeof expected});
    }
    const RenderTable *initial = &tables[unsigned(profile)];
    // One-time installation only. Runtime profile changes never enter this code.
    auto result = BG3MFXPatchCode(ranges, [&] {
        __atomic_store_n(&slot, initial, __ATOMIC_RELEASE);
        if (fixed)
            memcpy(reinterpret_cast<void *>(island), &initial, sizeof initial);
        for (const auto &load : Native().Loads) {
            const uintptr_t pc = load.address + slide;
            const auto words = loadWords(pc, target);
            memcpy(reinterpret_cast<void *>(pc), words.data(), sizeof words);
        }
    });
    if (result != BG3MFXCodePatchResult::Patched)
        return fail(@"Could not install render scale settings.");
    wired = !fixed;
    return YES;
}
