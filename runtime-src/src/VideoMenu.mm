// Native menu ABI and translated-string registration adapted from bg3mfx
// CustomMenu.mm, Copyright (c) 2026 AndrewTriesToCode. See upstream/LICENSE.
#import "VideoMenu.h"
#import "PlayerScale.h"
#include "PlayerScalePolicy.h"
#include "common/native/SupportedBuild.h"
#include <mach/mach.h>
#include <algorithm>
#include <cstdio>
#include <mutex>

namespace videoMenu {
namespace {
namespace L = BG3MFXBuild::Menu::Layout;
using playerScale::Choice;
using Callback = void (*)(void *, const void *);
using Builder = void (*)(void *);
constexpr uint16_t AntiAlias = 98, Type = 99, Preset = 100, Scale = 101;
// OptionStyle collapses these two non-video enum values. VideoOptionsManager
// has no tick/slider action for either. Its ID map is independent of the
// ordered display list, which must own both CAS items through destruction.
constexpr uint16_t HiddenTick = 75, HiddenSlider = 32;
constexpr uint8_t Combo = 3, Tick = 4, Slider = 5;
constexpr size_t Name = 0x0c, Help = 0x1c, ShowNumber = 0x90, Minimum = 0x94, Maximum = 0x98;
constexpr size_t ManagerAA = 0x100, ManagerCAS = 0x101;
constexpr size_t ResetSlot = 5, ApplySliderSlot = 9;
constexpr uintptr_t Reset = 0x10328ed6c, ApplySlider = 0x1032903e8, AssignText = 0x106545f54;
constexpr char UUID[] = "C3C09FA4-EDA7-31AB-9165-9EFD0288CBB6";
constexpr int Custom = 4; // UI-only entry. Custom sizing uses engine slot zero.
intptr_t slide;
bool installed;
bool canCollapse;
thread_local bool updating;
const auto &native() { return BG3MFXBuild::Active().Menu; }
template<class T> T at(uintptr_t address) { return reinterpret_cast<T>(address + slide); }
template<class T> T &field(const void *p, size_t offset) {
    return *reinterpret_cast<T *>(static_cast<char *>(const_cast<void *>(p)) + offset);
}

struct Updating {
    bool previous = updating;
    Updating() { updating = true; }
    ~Updating() { updating = previous; }
};

// Owners of these 16-byte objects are either this scope or the game's own
// list. Assign through TranslatedString::operator= to retain string handles.
struct View { const char *data; uint32_t size, pad; };
struct Handle { uint32_t id; uint16_t version, pad; };
struct Text { Handle primary, arguments; };
static_assert(sizeof(Text) == 16 && alignof(Text) == 4);
NSString *resolved(const Text &text) {
    View v = at<View (*)(const Text *, uint32_t, uint32_t)>(native().ResolveText)(&text, 0, 0);
    if (!v.data || !v.size || v.size > 4096) return @"";
    return [[NSString alloc] initWithBytes:v.data length:v.size encoding:NSUTF8StringEncoding] ?: @"";
}

struct Translation {
    Text text{};
    bool live = false;
    ~Translation() { if (live) at<void (*)(Text *)>(native().DestroyText)(&text); }
    bool make(unsigned id, const char *literal) {
        void *repository = *at<void **>(native().TranslationRepository);
        void *map = repository ? field<void *>(repository, L::TranslationMap) : nullptr;
        if (!map) return false;
        char key[38];
        if (std::snprintf(key, sizeof(key), "h00000000g0000g0000g0000g00000000%04x", id) != 37) return false;
        Handle input{}, output{};
        View name{key, 37, 0};
        at<void (*)(Handle *, const View *, uint16_t)>(native().MakeHandle)(&input, &name, 1);
        // The game consumes input. Our output is retained by MakeText.
        at<void (*)(Handle *, void *, Handle *, const char *, uint32_t, void *, uint32_t)>
            (native().AddTranslatedString)(&output, repository, &input, literal, uint32_t(strlen(literal)), map, 0);
        at<void (*)(Text *, const Handle *)>(native().MakeText)(&text, &output);
        live = true;
        at<void (*)(Handle *)>(native().DestroyHandle)(&output);
        return [resolved(text) isEqualToString:[NSString stringWithUTF8String:literal]];
    }
    void assign(void *item, size_t offset) const {
        at<Text &(*)(Text *, const Text *)>(AssignText)(&field<Text>(item, offset), &text);
    }
};

// These observers belong to the current list only. Never retain an item or
// post a block containing it: Noesis destroys the view on a page change.
template<class... Args> void notify(void *item, size_t list, size_t count, Args... args) {
    char *entries = field<char *>(item, list);
    uint32_t n = field<uint32_t>(item, count);
    if (!entries || n > 256) return;
    for (uint32_t i = 0; i < n; ++i) {
        char *entry = entries + i * L::ObserverStride;
        void **table = field<void **>(entry, L::VTable);
        if (table && *table)
            reinterpret_cast<void (*)(void *, Args...)>(*table)(entry + L::ObserverContext, args...);
    }
}

void enable(void *item, bool on) {
    if (!item || field<uint8_t>(item, L::ItemEnabled) == on) return;
    field<uint8_t>(item, L::ItemEnabled) = on;
    notify(item, L::EnabledObservers, L::EnabledObserverCount);
}
int &selection(void *item) { return field<int32_t>(item, L::ComboSelection); }
float &number(void *item) { return field<float>(item, L::SliderValue); }
void select(void *item, int value, bool force = false) {
    if (!force && selection(item) == value) return;
    selection(item) = value;
    notify(item, L::SelectionObservers, L::SelectionObserverCount, value);
}
void itemsChanged(void *item) {
    notify(item, L::ComboItemsObservers, L::ComboItemsObserverCount);
}
void showNumber(void *item, float value) {
    if (number(item) == value) return;
    number(item) = value;
    notify(item, L::SliderObservers, L::SliderObserverCount, value);
}
void *entry(void *item, int index) {
    return field<char *>(item, L::ComboItems) + index * L::ComboItemStride;
}
bool consecutive(void *item, unsigned count) {
    if (!item || field<unsigned>(item, L::ComboCount) != count || !field<char *>(item, L::ComboItems)) return false;
    for (unsigned i = 0; i < count; ++i)
        if (field<unsigned>(entry(item, i), L::ComboItemValue) != i) return false;
    return true;
}

void changed(void *storage, const void *item);
void ignoreSharpness(void *, const void *) {}
struct Rows {
    void *manager, *aa = nullptr, *type = nullptr, *preset = nullptr, *scale = nullptr;
    void *cas = nullptr, *casLevel = nullptr;
    int typeIndex = -1, presetIndex = -1, scaleIndex = -1;
    bool aliasConflict = false;
    explicit Rows(void *m) : manager(m) {
        if (!m) return;
        auto **list = field<void **>(m, L::Items);
        unsigned count = field<unsigned>(m, L::ItemCount);
        if (!list || count > 256) return;
        for (unsigned i = 0; i < count; ++i) {
            void *item = list[i];
            if (!item) continue;
            auto kind = field<uint8_t>(item, L::ItemType);
            if (kind != Combo && kind != Slider && kind != Tick) continue;
            auto id = field<uint16_t>(item, L::ItemID);
            if (kind == Combo && id == AntiAlias) aa = item;
            if (kind == Combo && id == Type) { type = item; typeIndex = i; }
            if (kind == Combo && id == Preset) { preset = item; presetIndex = i; }
            if (kind == Slider && id == Scale) { scale = item; scaleIndex = i; }
            if (kind == Tick && id == BG3MFXBuild::CASRendering::TickBoxID) cas = item;
            if (kind == Slider && id == BG3MFXBuild::CASRendering::SliderID) casLevel = item;
            if (id == HiddenTick || id == HiddenSlider) {
                if (field<Callback>(item, L::SelectionCallback) != ignoreSharpness) aliasConflict = true;
                else if (kind == Tick && id == HiddenTick) cas = item;
                else if (kind == Slider && id == HiddenSlider) casLevel = item;
            }
        }
    }
    bool attached() const {
        return type && scale && preset && aa &&
               field<Callback>(type, L::SelectionCallback) == changed &&
               field<Callback>(scale, L::SelectionCallback) == changed &&
               field<Callback>(preset, L::SelectionCallback) == changed;
    }
    bool valid() const {
        if (!scale || !consecutive(type, 2) || !consecutive(aa, 3) ||
            !(consecutive(preset, 1) || consecutive(preset, 4) || consecutive(preset, 5))) return false;
        for (void *obj : {type, preset, scale}) {
            if (field<void *>(obj, L::CapturedManager) != manager || !field<Callback>(obj, L::SelectionCallback))
                return false;
        }
        return field<float>(scale, Maximum) == 100.f && field<float>(scale, Minimum) >= 0.f &&
               field<float>(scale, Minimum) <= 50.f && field<uint8_t>(manager, ManagerAA) <= 2;
    }
    void order() {
        if (typeIndex + 1 == presetIndex && presetIndex + 1 == scaleIndex) {
            auto **list = field<void **>(manager, L::Items);
            std::swap(list[presetIndex], list[scaleIndex]);
            std::swap(presetIndex, scaleIndex);
        }
        if (canCollapse && !aliasConflict) {
            for (void *item : {cas, casLevel}) {
                if (!item) continue;
                field<Callback>(item, L::SelectionCallback) = ignoreSharpness;
                field<uint16_t>(item, L::ItemID) = item == cas ? HiddenTick : HiddenSlider;
            }
        }
    }
};

enum Label : int {
    Mode, On, ModeHelp, Ratio, RatioHelp, Quality, QualityHelp, Ultra, High, Balanced, Performance, Manual,
    AAHelp, AATitle, OffHelp, OnHelp, UltraHelp, HighHelp, BalancedHelp, PerformanceHelp, ManualHelp,
    LabelCount
};
constexpr const char *labels[LabelCount][2] = {
    {"Upscaling", "上采样"},
    {"MetalFX", "MetalFX"},
    {"MetalFX uses the TAA path for temporal reconstruction. Off restores your anti-aliasing choice.",
     "MetalFX 使用 TAA 通道进行时域重建。关闭后恢复原有抗锯齿设置。"},
    {"MetalFX render scale (%)", "MetalFX 渲染比例 (%)"},
    {"Set the input resolution as a percentage of the output. At 100% MetalFX runs at native resolution.",
     "按比例调整输入分辨率。100% 使用 MetalFX 原生抗锯齿。"},
    {"MetalFX preset", "MetalFX 预设"},
    {"Choose a preset or adjust the render scale above for a custom percentage.",
     "选择预设，或拖动上方滑块自定义渲染比例。"},
    {"Ultra Quality", "超高品质"}, {"Quality", "品质"}, {"Balanced", "平衡"},
    {"Performance", "性能"}, {"Custom", "自定义"},
    {"MetalFX controls anti-aliasing while enabled. Turn it off to choose another method.",
     "启用 MetalFX 后，抗锯齿由 MetalFX 接管。关闭后可自行选择抗锯齿方式。"},
    {"Anti-aliasing (locked by MetalFX)", "抗锯齿（启用 MetalFX 时锁定）"},
    {"Render at native resolution with your selected anti-aliasing.", "使用原生分辨率和你选择的抗锯齿方式。"},
    {"Reconstruct the image using depth, motion and previous frames.", "结合深度、运动信息和历史帧重建画面。"},
    {"76.9% render scale (1.3×).", "以 76.9% 的分辨率渲染，放大 1.3 倍。"},
    {"66.7% render scale (1.5×).", "以 66.7% 的分辨率渲染，放大 1.5 倍。"},
    {"58.8% render scale (1.7×).", "以 58.8% 的分辨率渲染，放大 1.7 倍。"},
    {"50% render scale (2×).", "以 50% 的分辨率渲染，放大 2 倍。"},
    {"Use the exact percentage on the slider.", "使用滑块显示的整数百分比。"}
};
bool chinese(const Rows &r) {
    NSCharacterSet *han = [NSCharacterSet characterSetWithRange:NSMakeRange(0x3400, 0x9fff - 0x3400 + 1)];
    for (void *item : {r.type, r.aa, r.scale, entry(r.type, 0)}) {
        size_t offset = item == entry(r.type, 0) ? 0 : Name;
        if ([resolved(field<Text>(item, offset)) rangeOfCharacterFromSet:han].location != NSNotFound) return true;
    }
    return false;
}
bool make(Translation &translation, int index, bool zh) {
    return translation.make(0xe900u + (zh ? 0x40u : 0u) + unsigned(index), labels[index][zh]);
}
bool rename(const Rows &r) {
    Translation strings[LabelCount];
    bool zh = chinese(r);
    for (int i = 0; i < LabelCount; ++i)
        if (!make(strings[i], i, zh)) return false;
    // The off-state menu initially has a single disabled preset. Its value
    // is zero. Keep its storage and let the game grow the vector itself.
    for (unsigned i = field<unsigned>(r.preset, L::ComboCount); i <= Custom; ++i) {
        at<void (*)(void *, int, const Text *, const Text *)>(native().AppendComboValue)
            (r.preset, int(i), &strings[Ultra + i].text, &strings[QualityHelp].text);
    }
    if (!consecutive(r.preset, Custom + 1)) return false;
    strings[Mode].assign(r.type, Name);
    strings[ModeHelp].assign(r.type, Help);
    strings[On].assign(entry(r.type, 1), 0);
    for (int i : {0, 1}) strings[OffHelp + i].assign(entry(r.type, i), sizeof(Text));
    strings[Ratio].assign(r.scale, Name);
    strings[RatioHelp].assign(r.scale, Help);
    strings[Quality].assign(r.preset, Name);
    strings[QualityHelp].assign(r.preset, Help);
    for (int i = 0; i <= Custom; ++i) {
        strings[Ultra + i].assign(entry(r.preset, i), 0);
        strings[UltraHelp + i].assign(entry(r.preset, i), sizeof(Text));
    }
    // Rebuilding a live Noesis dropdown to rename TAA invalidates its
    // displayed selection even when the enum and engine readbacks agree.
    // Keep the original three AA entries and indicate the lock in the row.
    strings[AATitle].assign(r.aa, Name);
    strings[AAHelp].assign(r.aa, Help);
    return true;
}

struct Model {
    bool on;
    Choice ratio;
    int previousAA, minimum;
    Model(const Rows &r, NSDictionary *state) {
        bool ready = [state[@"available"] boolValue];
        int engineSlot = field<uint8_t>(r.manager, L::NativeQuality);
        on = ready ? [state[@"enabled"] boolValue] : field<uint8_t>(r.manager, L::NativeUpscalingType) == 1;
        previousAA = ready && on && state[@"previousAA"] ? [state[@"previousAA"] intValue] : selection(r.aa);
        if (previousAA < 0 || previousAA > 2) previousAA = 2;
        minimum = ready && state[@"minPercent"] ? std::clamp([state[@"minPercent"] intValue], 34, 50) : 34;
        int slot = ready ? [state[@"ratioSlot"] ?: state[@"slot"] intValue] : engineSlot;
        unsigned percent = ready ? [state[@"customPercent"] unsignedIntValue] : 0;
        ratio = Choice{slot, percent};
        if (!ratio.valid() || ratio.native() || (percent && int(percent) < minimum)) ratio = Choice{1, 0};
    }
    void show(const Rows &r, bool refresh=false) const {
        Updating guard;
        int aa = on ? 2 : previousAA;
        // Stage the choice in the open menu's local copy. Other stock
        // controls (notably changing AA after turning MetalFX off) publish
        // this copy directly. Keep them from reviving the previous mode.
        // This is not the rendering settings object or an Apply request.
        field<uint8_t>(r.manager, L::NativeUpscalingType) = on ? 1 : 0;
        field<uint8_t>(r.manager, L::NativeQuality) = on ? ratio.slot : 4;
        field<uint8_t>(r.manager, ManagerAA) = aa;
        field<float>(r.manager, L::UpscaleSharpness) = 0;
        field<uint8_t>(r.manager, ManagerCAS) = 0;
        field<uint8_t>(r.scale, ShowNumber) = 1;
        field<float>(r.scale, Minimum) = float(minimum);
        field<float>(r.scale, Maximum) = 100.f;
        if (refresh) { itemsChanged(r.type); itemsChanged(r.preset); }
        select(r.type, int(on), refresh);
        select(r.preset, ratio.percent ? Custom : ratio.slot, refresh);
        showNumber(r.scale, float(ratio.rounded()));
        if (!on) enable(r.aa, true);
        select(r.aa, aa);
        if (on) enable(r.aa, false);
        enable(r.preset, on);
        enable(r.scale, on);
        if (r.cas && field<uint8_t>(r.cas, L::CheckboxValue)) {
            field<uint8_t>(r.cas, L::CheckboxValue) = 0;
            notify(r.cas, L::CheckboxObservers, L::CheckboxObserverCount, false);
        }
        enable(r.cas, false);
        enable(r.casLevel, false);
    }
};

void observe(const Rows &, NSString *, NSString *) {}

// Engine settings are published by PlayerScale, including the native TAA
// barrier before retabling slot zero. Never publish a requested slot early
// just because closing the UI runs a second Apply over its entire list.
void apply(void *manager, const void *item, bool slider) {
    auto original = at<Callback>(slider ? ApplySlider : native().ApplyCombo);
    if (!item) return original(manager, item);
    auto id = field<uint16_t>(item, L::ItemID);
    if (slider ? id != Scale : id != Type && id != Preset && id != AntiAlias)
        return original(manager, item);
    Rows rows(manager);
    if (!rows.attached()) return original(manager, item);
    @autoreleasepool {
        NSDictionary *state = playerScale::menuState();
        bool pending = [state[@"pending"] boolValue];
        bool active = [state[@"available"] boolValue];
        int type = [state[@"appliedType"] intValue], quality = [state[@"appliedSlot"] intValue];
        if (active && ((type == 0 && quality == 4) || (type == 1 && quality >= 0 && quality <= 3))) {
            field<uint8_t>(manager, L::NativeUpscalingType) = type;
            field<uint8_t>(manager, L::NativeQuality) = quality;
        }
        bool locked = active ? [state[@"enabled"] boolValue] : selection(rows.type) == 1;
        if (active && pending) {
            int aa = [state[@"aa"] intValue];
            if (aa >= 0 && aa <= 2) field<uint8_t>(manager, ManagerAA) = aa;
        } else if (locked) {
            field<uint8_t>(manager, ManagerAA) = 2;
        } else if (id == AntiAlias) {
            original(manager, item);
        }
        field<float>(manager, L::UpscaleSharpness) = 0.f;
        field<uint8_t>(manager, ManagerCAS) = 0;
    }
}
void applyCombo(void *manager, const void *item) { apply(manager, item, false); }
void applySlider(void *manager, const void *item) { apply(manager, item, true); }

struct Request {
    uint16_t row;
    bool on;
    int oldAA;
    Choice choice;
    bool send() const {
        if (row == Type) return playerScale::setMetalFX(on, oldAA);
        return choice.percent ? playerScale::setPercent(choice.percent) :
                                playerScale::setPreset(unsigned(choice.slot));
    }
};

void changed(void *storage, const void *item) {
    if (updating || !storage || !item) return;
    @autoreleasepool {
        Rows r(field<void *>(storage, L::CallbackManager));
        if (!r.attached() || (item != r.type && item != r.scale && item != r.preset)) return;
        auto row = field<uint16_t>(item, L::ItemID);
        NSDictionary *state = playerScale::menuState();
        Model previous(r, state), next = previous;
        int oldAA = -1;
        bool valid = field<uint8_t>(item, L::ItemEnabled) != 0 &&
                     (!state[@"available"] || [state[@"available"] boolValue]);
        if (row == Type) {
            int mode = selection(r.type);
            valid &= mode == 0 || mode == 1;
            next.on = mode == 1;
            if (next.on && !previous.on) {
                oldAA = selection(r.aa);
                valid &= oldAA >= 0 && oldAA <= 2;
                next.previousAA = oldAA;
            }
        } else {
            next.on = selection(r.type) == 1;
            valid &= next.on;
            if (row == Scale || selection(r.preset) == Custom) {
                float value = number(r.scale);
                if (!std::isfinite(value) || value < next.minimum || value > 100.f) valid = false;
                else next.ratio = Choice::fromSlider(unsigned(std::lround(value)));
            } else {
                next.ratio = Choice{selection(r.preset), 0};
                valid &= next.ratio.valid() && !next.ratio.native();
            }
        }
        // ValueChanged also runs when a Noesis template first binds or
        // re-enters the viewport. An echo of the rounded preset value
        // must not convert e.g. exact 1.5x into a custom 67% request.
        if (valid && [state[@"available"] boolValue] && previous.on == next.on &&
            ((row == Type) || (row == Scale && previous.ratio.rounded() == next.ratio.rounded()) ||
             (row == Preset && previous.ratio.slot == next.ratio.slot &&
                               previous.ratio.percent == next.ratio.percent)))
            return;
        Request request{row, next.on, oldAA, next.ratio};
        bool queued = !NSThread.isMainThread;
        if (valid && queued) {
            // Only immutable scalar values cross the thread boundary.
            dispatch_async(dispatch_get_main_queue(), ^{ request.send(); });
        } else if (valid) valid = request.send();
        (valid ? next : previous).show(r);
        observe(r, row == Scale ? @"slider" : row == Preset ? @"preset" : @"toggle",
                !valid ? @"rejected" : queued ? @"queued" : @"accepted");
    }
}

void configure(void *manager, NSString *event) {
    @autoreleasepool {
        Updating guard;
        Rows r(manager);
        if (!r.type) return;
        if (!r.valid()) {
            observe(r, event, @"unexpected-controls");
            fprintf(stderr, "[BG3 MetalFX] Unexpected Video menu layout. Keeping game controls.\n");
            return;
        }
        if (!rename(r)) {
            observe(r, event, @"translation-failed");
            fprintf(stderr, "[BG3 MetalFX] Video menu translation unavailable.\n");
            return;
        }
        r.order();
        for (void *item : {r.type, r.scale, r.preset}) field<Callback>(item, L::SelectionCallback) = changed;
        Model(r, playerScale::menuState()).show(r, true);
        observe(r, event, @"ready");
    }
}
void initMenu(void *manager) {
    Updating guard;
    at<Builder>(native().Init)(manager);
    configure(manager, @"init");
}
void resetMenu(void *manager) {
    Updating guard;
    at<Builder>(Reset)(manager);
    configure(manager, @"reset");
}
} // namespace

bool install(intptr_t imageSlide, NSError **error) {
    auto fail = [error](NSString *reason) {
        if (error) *error = [NSError errorWithDomain:@"BG3MetalFXVideoMenu" code:1
            userInfo:@{NSLocalizedDescriptionKey:reason}];
        return false;
    };
    if (installed) return imageSlide == slide;
    if (strcmp(BG3MFXBuild::Active().ARM64UUID, UUID) || native().Callbacks != 0x1087ac1a0)
        return fail(@"Unsupported VideoOptionsManager version.");
    slide = imageSlide;
    auto **table = at<void **>(native().Callbacks);
    struct Slot { size_t index; uintptr_t address; void *replacement; };
    const Slot slots[] = {
        {L::InitSlot, native().Init, reinterpret_cast<void *>(initMenu)},
        {ResetSlot, Reset, reinterpret_cast<void *>(resetMenu)},
        {L::ApplyComboSlot, native().ApplyCombo, reinterpret_cast<void *>(applyCombo)},
        {ApplySliderSlot, ApplySlider, reinterpret_cast<void *>(applySlider)}
    };
    for (auto slot : slots) if (table[slot.index] != at<void *>(slot.address))
        return fail(@"Video menu callbacks do not match the Steam executable.");
    // Guard the four OptionType entries before applying a presentation
    // alias. On a mismatch the stock CAS rows remain disabled and visible.
    canCollapse = *at<const char **>(0x1087a4e28) == at<const char *>(0x10789ffee) && // UIScaling
                  *at<const char **>(0x1087a4f80) == at<const char *>(0x107c3c085) && // HOLD_TO_END_TURN
                  *at<const char **>(0x1087a5070) == at<const char *>(0x107c3c44d) && // CAS
                  *at<const char **>(0x1087a5078) == at<const char *>(0x107c3c451);   // CAS_SHARPNESS_VALUE
    uintptr_t page = reinterpret_cast<uintptr_t>(table) & ~(uintptr_t(vm_page_size) - 1);
    if (vm_protect(mach_task_self(), page, vm_page_size, FALSE,
                   VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) != KERN_SUCCESS)
        return fail(@"Cannot update Video menu callbacks.");
    for (auto slot : slots) table[slot.index] = slot.replacement;
    if (vm_protect(mach_task_self(), page, vm_page_size, FALSE, VM_PROT_READ) != KERN_SUCCESS) {
        for (auto slot : slots) table[slot.index] = at<void *>(slot.address);
        vm_protect(mach_task_self(), page, vm_page_size, FALSE, VM_PROT_READ);
        return fail(@"Cannot restore Video menu page protection.");
    }
    installed = true;
    return true;
}

} // namespace videoMenu
