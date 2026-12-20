#pragma once
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>

// Only a forecast. The host owns the single present call and the original
// unmodified selector on fallback. All times are CACurrentMediaTime seconds.
namespace adaptivePresent {
struct Surface {
    double granularity = 0, fastest = 0, slowest = 0;
    bool valid() const {
        return std::isfinite(granularity) && std::isfinite(fastest) && std::isfinite(slowest) &&
               granularity > 0 && fastest >= granularity && slowest > fastest && slowest < .15;
    }
};
// Settings are expressed in hardware-reported time quanta, never in FPS.
// The original constants and arithmetic remain the default control.
struct Tuning {
    double advanceTicks = .10;
    double marginTicks = .80;
    unsigned strategy = 0;
    bool valid() const {
        return std::isfinite(advanceTicks) && std::isfinite(marginTicks) &&
               advanceTicks>=.10 && advanceTicks<=.85 &&
               marginTicks>=.80 && marginTicks<=1.70 && strategy<=2;
    }
    bool baseline() const { return strategy==0 && advanceTicks==.10 && marginTicks==.80; }
};
struct Decision {
    double hint = 0, forecast = 0, period = 0, budget = 0;
    unsigned ahead = 0;
    double slot = 0, actualAdvanceTicks = 0;
    bool shortRecovery = false;
    const char *reason = "warming";
};

class Predictor {
    struct Sample { uint64_t serial = 0; double at = 0; };
    Sample gpu{}, screen{};
    unsigned count = 0;
    double step = 0, deviation = 0, model = 0, lastRequest = 0, lastHint = 0;
    uint64_t modelIndex = 0;
    double lastSlot = 0;
    uint64_t slotIndex = 0;
public:
    void reset() { *this = {}; }
    void finish(uint64_t serial, double timestamp) {
        if (!std::isfinite(timestamp) || timestamp <= 0 || !serial) { reset(); return; }
        if (serial <= gpu.serial) return; // late handler; do not turn time backwards
        const double dt = timestamp - gpu.at;
        if (gpu.serial && serial == gpu.serial + 1 && dt > 0 && dt < .15 &&
            (!step || std::abs(dt-step) < .30*step)) {
            if (!step) step=dt;
            deviation += .22*(std::abs(dt-step)-deviation);
            step += .22*(dt-step);
            count=std::min(1000u,count+1);
        } else {
            step=deviation=model=lastHint=0;
            count=0;
        }
        gpu={serial,timestamp};
    }
    void shown(uint64_t serial, double timestamp) {
        if (serial <= screen.serial) return;
        if (!serial || !std::isfinite(timestamp) || timestamp <= screen.at) { reset(); return; }
        screen={serial,timestamp};
    }
    Decision predict(uint64_t serial, double now, Surface s, Tuning cfg = {}) {
        Decision d;
        if (!std::isfinite(now) || now <= 0 || !s.valid() || !cfg.valid() ||
            (lastRequest && (now<=lastRequest || now-lastRequest>.15))) {
            reset(); d.reason="clock"; return d;
        }
        lastRequest=now;
        if (count<8 || !step || !gpu.serial || !screen.serial) return d;
        if (serial<=gpu.serial || serial-gpu.serial>3 || serial<=screen.serial || serial-screen.serial>4 ||
            now<gpu.at || now<screen.at || now-gpu.at>1.5*step || now-screen.at>2*step) {
            d.reason="stale"; return d;
        }
        const auto lead=unsigned(serial-gpu.serial);
        d.ahead=lead;
        d.period=step;
        const double g=s.granularity;
        if (step<s.fastest || step>s.slowest || deviation>std::min(.10*step,.32*g)) {
            d.reason="unstable"; model=0; return d;
        }
        // Every prediction is anchored to a real GPU completion. The last
        // estimate only contributes a bounded, decaying phase correction.
        const double raw=gpu.at+lead*step;
        const double error=model+step-raw;
        const double keep=cfg.strategy==0 ? .60 : .40;
        model=(model>0 && modelIndex+1==serial && std::abs(error)<g) ? raw+keep*error : raw;
        modelIndex=serial;
        d.forecast=model;
        const bool original=cfg.baseline();
        const double uncertainty=cfg.strategy==0 ? std::min(.30*g,deviation*1.5)
                                                  : std::min(.10*g,deviation*.5);
        d.budget=cfg.marginTicks*g+uncertainty;
        double slot=screen.at+g*std::ceil((model+d.budget-screen.at)/g);
        double advance=cfg.advanceTicks;
        // All late slots in the two training pans followed a short interval.
        // The previous frame is usually still pending. Use only its planned
        // slot, and only if the actual earlier display timestamp is known.
        // Generalize 3->4 cells to (N-1)->N for the local GPU period. Never
        // clamp the cadence to four cells or accumulate previous deadlines.
        const double cells=std::round(step/g);
        const bool recovery=cfg.strategy==2 && slotIndex+1==serial && screen.serial+2==serial &&
              cells>=3. && std::abs((lastSlot-screen.at)/g-(cells-1.))<.03 &&
              std::abs((slot-lastSlot)/g-cells)<.03;
        if (recovery) {
            d.shortRecovery=true;
            d.budget=std::max(d.budget,1.60*g);
            slot=screen.at+g*std::ceil((model+d.budget-screen.at)/g);
            advance=std::min(.85,advance+.15);
        }
        double target=slot-advance*g;
        if (!original) {
            // Guard the same API horizon as previous laboratory receipts.
            // If the grid crosses its phase boundary, move the hint earlier
            // within the very same cell. Do not silently skip to a later one.
            target=std::min(target,model+2.09*g);
        }
        d.slot=slot;
        d.actualAdvanceTicks=(slot-target)/g;
        const bool bounds=original ?
            (slot-raw>2.3*g || target-raw<.25*g) :
            (target<model || target-raw<.10*g || target-raw>2.34*g || d.actualAdvanceTicks>.90);
        if (model<=now || target<=now || bounds ||
            target-now>3*step+2*g || (lastHint>0 && target-lastHint<s.fastest*.90)) {
            d.reason="bound"; return d;
        }
        lastSlot=slot;
        slotIndex=serial;
        d.hint=target;
        d.reason="timed";
        lastHint=target;
        return d;
    }
};
} // namespace adaptivePresent

#ifdef __OBJC__
#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <atomic>
#include <mutex>
#include <vector>

namespace adaptivePresent {
namespace detail {
constexpr size_t capacity = 768;
struct Row {
    uint64_t serial=0, epoch=0, drawable=0;
    double request=0, gpuEnd=0, gpuCallback=0, shown=0, callback=0;
    Decision decision{};
};
struct State {
    std::mutex lock;
    std::atomic<bool> wanted{false};
    __weak CAMetalLayer *owner=nil;
    unsigned display=0, width=0, height=0;
    uint64_t epoch=0, profile=0, serial=0, targeted=0, skipped=0, invalid=0;
    double lease=0;
    Predictor predictor;
    Tuning tuning;
    Surface surface{};
    std::array<Row,capacity> ring{};
    void clear() {
        ++epoch;
        predictor.reset();
        lease=0;
        owner=nil;
    }
};
inline State &state() {
    static auto *s=new State;
    return *s;
}
inline void finish(uint64_t index, uint64_t epoch, double stamp, double callback, bool shown) {
    auto &s=state();
    std::lock_guard<std::mutex> guard(s.lock);
    auto &row=s.ring[index%capacity];
    if (row.serial!=index || row.epoch!=epoch) return;
    const bool good=std::isfinite(stamp) && stamp>0 && stamp>=row.request &&
                    stamp<=callback+.002 && callback-row.request<.30;
    if (shown) {
        row.shown=good ? stamp : 0;
        row.callback=callback;
    } else {
        row.gpuEnd=good ? stamp : 0;
        row.gpuCallback=callback;
    }
    if (s.epoch!=epoch || !s.wanted) return;
    if (!good) {
        if (shown) ++s.skipped;
        else ++s.invalid;
        s.predictor.reset();
        return;
    }
    if (shown) s.predictor.shown(index,stamp);
    else s.predictor.finish(index,stamp);
}
} // namespace detail

inline bool enabled() { return detail::state().wanted.load(std::memory_order_relaxed); }
inline bool configure(double advanceTicks, double marginTicks, unsigned strategy) {
    Tuning proposed{advanceTicks,marginTicks,strategy};
    if (!proposed.valid()) return false;
    auto &s=detail::state();
    std::lock_guard<std::mutex> guard(s.lock);
    if (s.wanted) return false;
    s.clear();
    s.tuning=proposed;
    return true;
}
inline void setEnabled(bool on) {
    auto &s=detail::state();
    std::lock_guard<std::mutex> guard(s.lock);
    if(s.wanted.exchange(on)!=on)s.clear();
}

// Called from the existing displayOutput snapshot, never from an acquisition
// hook. A display, resolution, epoch or route change discards all predictions.
inline void observe(CAMetalLayer *layer, NSWindow *window, NSDictionary *info) {
    if (!enabled() || !NSThread.isMainThread || !layer) return;
    NSScreen *screen=window.screen;
    Surface surface{screen.displayUpdateGranularity, screen.minimumRefreshInterval,
                    screen.maximumRefreshInterval};
    const auto screenID=screen.CGDirectDisplayID;
    const auto size=layer.drawableSize;
    const auto profile=[info[@"profileEpoch"] unsignedLongLongValue];
    const bool ok=window && screen && NSApp.active && surface.valid() && screenID &&
        [info[@"displayID"] unsignedIntValue]==screenID && [info[@"ready"] boolValue] &&
        [info[@"visible"] boolValue] && [info[@"bt2020PQ"] boolValue] &&
        [info[@"screenEDR"] doubleValue]>1 && ![info[@"auxiliaryWindows"] unsignedIntValue] &&
        (window.styleMask&NSWindowStyleMaskFullScreen) && NSEqualRects(window.frame,screen.frame) &&
        layer.opaque && layer.wantsExtendedDynamicRangeContent && layer.displaySyncEnabled &&
        layer.maximumDrawableCount==3 && !layer.presentsWithTransaction &&
        layer.pixelFormat==MTLPixelFormatBGR10A2Unorm &&
        size.width>0 && size.height>0 && size.width<=16384 && size.height<=16384;
    auto &s=detail::state();
    const auto now=CACurrentMediaTime();
    std::lock_guard<std::mutex> guard(s.lock);
    if(!s.wanted) return;
    if(!ok) {
        if (layer==s.owner) s.clear();
        return;
    }
    if (s.owner!=layer || s.display!=screenID || s.profile!=profile ||
        s.width!=size.width || s.height!=size.height || s.lease<now ||
        s.surface.granularity!=surface.granularity || s.surface.fastest!=surface.fastest ||
        s.surface.slowest!=surface.slowest) s.clear();
    s.owner=layer;
    s.display=screenID;
    s.profile=profile;
    s.width=unsigned(size.width);
    s.height=unsigned(size.height);
    s.surface=surface;
    s.lease=now+1.;
}

// Zero preserves the original selector and argument. Only call for the
// game's ordinary duration-based present, after excluding link drawables.
inline double target(id<MTLCommandBuffer> buffer, id drawable) {
    if (!enabled() || !buffer || ![drawable respondsToSelector:@selector(layer)] ||
        ![drawable respondsToSelector:@selector(addPresentedHandler:)]) return 0;
    id<CAMetalDrawable> d=drawable;
    CAMetalLayer *layer=d.layer;
    if (!layer || !layer.displaySyncEnabled || layer.maximumDrawableCount!=3 ||
        layer.presentsWithTransaction || layer.pixelFormat!=MTLPixelFormatBGR10A2Unorm ||
        layer.device!=buffer.device || buffer.status>=MTLCommandBufferStatusCommitted) return 0;
    auto &s=detail::state();
    const auto size=layer.drawableSize;
    const uint64_t did=d.drawableID;
    const double now=CACurrentMediaTime();
    uint64_t index=0,epoch=0;
    double result=0;
    {
        std::lock_guard<std::mutex> guard(s.lock);
        if (!s.wanted || s.owner!=layer || now>s.lease ||
            s.width!=size.width || s.height!=size.height) return 0;
        index=++s.serial;
        epoch=s.epoch;
        auto &row=s.ring[index%detail::capacity];
        row={};
        row.serial=index;
        row.epoch=epoch;
        row.request=now;
        row.drawable=did;
        row.decision=s.predictor.predict(index,now,s.surface,s.tuning);
        result=row.decision.hint;
        if (result>0) ++s.targeted;
    }
    // Completion handlers never capture a drawable, command buffer or layer.
    [buffer addCompletedHandler:^(id<MTLCommandBuffer> cb) {
        const double when=CACurrentMediaTime();
        const double stamp=cb.status==MTLCommandBufferStatusCompleted ? cb.GPUEndTime : 0.;
        detail::finish(index,epoch,stamp,when,false);
    }];
    [d addPresentedHandler:^(id<MTLDrawable> done) {
        detail::finish(index,epoch,done.presentedTime,CACurrentMediaTime(),true);
    }];
    if (result>0 && result<=CACurrentMediaTime()+.00025) {
        std::lock_guard<std::mutex> guard(s.lock);
        auto &v=s.ring[index%detail::capacity];
        if(v.serial==index && v.epoch==epoch) {
            v.decision.hint=0;
            v.decision.reason="late";
            --s.targeted;
        }
        return 0;
    }
    return result;
}

inline NSDictionary *snapshot() {
    auto &s=detail::state();
    NSMutableDictionary *status;
    std::vector<detail::Row> rows;
    {
        std::lock_guard<std::mutex> guard(s.lock);
        status=[@{@"enabled":@(bool(s.wanted)), @"eligible":@(s.lease>CACurrentMediaTime() && s.owner!=nil),
                  @"advanceTicks":@(s.tuning.advanceTicks), @"marginTicks":@(s.tuning.marginTicks),
                  @"strategy":@(s.tuning.strategy),
                  @"generation":@(s.epoch), @"serial":@(s.serial), @"timed":@(s.targeted),
                  @"skipped":@(s.skipped), @"invalid":@(s.invalid), @"displayID":@(s.display),
                  @"profileEpoch":@(s.profile), @"step":@(s.surface.granularity)} mutableCopy];
    }
    NSMutableArray *events=[NSMutableArray arrayWithCapacity:rows.size()];
    for(const auto &v:rows) {
        const auto &d=v.decision;
        [events addObject:@{@"serial":@(v.serial),@"generation":@(v.epoch),@"drawableID":@(v.drawable),
                            @"requested":@(v.request),@"gpuEnd":@(v.gpuEnd),@"gpuCallback":@(v.gpuCallback),
                            @"presented":@(v.shown),@"callback":@(v.callback),@"target":@(d.hint),
                            @"forecast":@(d.forecast),@"period":@(d.period),@"budget":@(d.budget),
                            @"slot":@(d.slot),@"effectiveAdvanceTicks":@(d.actualAdvanceTicks),
                            @"shortRecovery":@(d.shortRecovery),
                            @"ahead":@(d.ahead),@"reason":@(d.reason)}];
    }
    status[@"events"]=events;
    return status;
}
} // namespace adaptivePresent
#endif
