#pragma once
// Output probe for the Steam player. The explicit HDR option also
// initializes the compositor for subsequent native PQ drawables.
#import "HDRMapping.h"
#import "SafeScreen.h"
#import "AdaptivePresent.h"
#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <atomic>
#include <cmath>
#include <cstdio>

namespace displayOutput {
struct Texture {
    NSUInteger format = 0, width = 0, height = 0, usage = 0;
    bool framebufferOnly = false;
};
inline Texture describe(id drawable) {
    id<MTLTexture> t =
        [drawable respondsToSelector:@selector(texture)] ? [(id<CAMetalDrawable>)drawable texture] : nil;
    return {t.pixelFormat, t.width, t.height, t.usage, bool(t.framebufferOnly)};
}

// Only on the main queue. Do not substitute the key window, the menu-bar
// display, or the screen reporting the greatest headroom.
inline NSWindow *owner(CAMetalLayer *layer) {
    for (CALayer *p = layer; p; p = p.superlayer) {
        id delegate = p.delegate;
        if ([delegate isKindOfClass:NSView.class] && [(NSView *)delegate window])
            return [(NSView *)delegate window];
        for (NSWindow *w in NSApp.windows)
            if (p == w.contentView.layer || p == w.contentView.superview.layer)
                return w;
    }
    return nil;
}

inline double finite(double value) {
    return std::isfinite(value) ? value : 0.;
}

// The old kCGColorSpaceITUR_2020_PQ_EOTF and ITUR_2020_PQ constants
// are deprecated. Some versions canonicalize both to ITUR_2100_PQ.
inline bool pq2020(NSString *name) {
    return [name isEqualToString:(__bridge NSString *)kCGColorSpaceITUR_2100_PQ] ||
           [name isEqualToString:@"kCGColorSpaceITUR_2020_PQ_EOTF"] ||
           [name isEqualToString:@"kCGColorSpaceITUR_2020_PQ"] ||
           [name isEqualToString:@"kCGColorSpaceITUR_2100_PQ"];
}

inline NSDictionary *snapshot(CAMetalLayer *layer, Texture t, unsigned index, double requested) {
    if (!NSThread.isMainThread || !layer)
        return nil;
    NSWindow *window = owner(layer);
    NSScreen *screen = window.screen;
    const unsigned display = screen.CGDirectDisplayID;
    const bool visible = window && window.visible && (window.occlusionState & NSWindowOcclusionStateVisible);
    const double current = finite(screen.maximumExtendedDynamicRangeColorComponentValue);
    const double potential = finite(screen.maximumPotentialExtendedDynamicRangeColorComponentValue);
    const double reference = finite(screen.maximumReferenceExtendedDynamicRangeColorComponentValue);
    const CGSize size = layer.drawableSize;
    const NSUInteger fmt = layer.pixelFormat;
    const BOOL wants = layer.wantsExtendedDynamicRangeContent;
    CGColorSpaceRef cs = layer.colorspace;
    NSString *name = cs ? (__bridge NSString *)CGColorSpaceGetName(cs) : nil;
    const bool recPQ = cs && pq2020(name);
    const bool pq = cs && (recPQ || CGColorSpaceIsPQBased(cs));
    const bool hlg = cs && CGColorSpaceIsHLGBased(cs);
    const bool extended = cs && CGColorSpaceUsesExtendedRange(cs);
    const bool linear = [name isEqualToString:(__bridge NSString *)kCGColorSpaceLinearSRGB] ||
                        [name isEqualToString:(__bridge NSString *)kCGColorSpaceLinearDisplayP3] ||
                        [name isEqualToString:(__bridge NSString *)kCGColorSpaceLinearITUR_2020] ||
                        [name isEqualToString:(__bridge NSString *)kCGColorSpaceExtendedLinearSRGB] ||
                        [name isEqualToString:(__bridge NSString *)kCGColorSpaceExtendedLinearDisplayP3] ||
                        [name isEqualToString:(__bridge NSString *)kCGColorSpaceExtendedLinearITUR_2020];
    NSString *transfer = !cs        ? @"unmanaged"
                         : pq       ? @"pq"
                         : hlg      ? @"hlg"
                         : linear   ? (extended ? @"extended-linear" : @"linear")
                         : extended ? @"extended"
                                    : @"other";
    const double delay = CACurrentMediaTime() - requested;
    // This verdict is deliberately scoped to the supported BG3 build's
    // HDR output. PQ code values are normalized. Headroom belongs to the
    // screen, not the code values. --hdr also requires the actual mapping.
    const bool route = wants && recPQ && fmt == MTLPixelFormatBGR10A2Unorm && t.format == fmt && t.width &&
                       t.height && size.width == t.width && size.height == t.height;
    const bool opted = hdrMapping::requested();
    const bool managed=false;
    const bool readyMapping=opted && display && visible &&
        hdrMapping::ensureHighPQ(layer,route && potential>1.,requested);
    const hdrMapping::Mastering m = opted ? hdrMapping::mastering() : hdrMapping::Mastering{};
    return @{
        @"geometry":safeScreen::snapshot(layer,window),
        @"layer" : @(index),
        @"displayID" : @(display),
        @"visible" : @(visible),
        @"screenEDR" : @(current),
        @"screenPotentialEDR" : @(potential),
        @"screenReferenceEDR" : @(reference),
        @"layerPixelFormat" : @(fmt),
        @"texturePixelFormat" : @(t.format),
        @"drawableSize" : @[ @(finite(size.width)), @(finite(size.height)) ],
        @"textureSize" : @[ @(t.width), @(t.height) ],
        @"textureUsage" : @(t.usage),
        @"framebufferOnly" : @(t.framebufferOnly),
        @"wantsEDR" : @(wants),
        @"edrMetadata" : @(layer.EDRMetadata != nil),
        @"colorSpace" : name ?: @"",
        @"transfer" : transfer,
        @"bt2020PQ" : @(recPQ),
        @"extendedRange" : @(extended),
        @"delayMs" : @(finite(delay * 1000.)),
        @"hdrRoute" : @(route),
        @"mappingRequested" : @(opted),
        @"mappingVerified" : @(managed),
        @"highPQVerified":@(readyMapping),
        @"profile":@"high",
        @"preferredRange" : layer.preferredDynamicRange ?: @"",
        @"toneMapMode" : layer.toneMapMode ?: @"",
        @"contentsHeadroom" : @(finite(layer.contentsHeadroom)),
        @"masteringMin" : @(opted ? m.low : 0.f),
        @"masteringMax" : @(opted ? m.high : 0.f),
        @"ready" : @(route && (!opted || readyMapping) && display != 0 && visible && current > 1. &&
                     potential > 1. && delay >= 0. && delay <= .20)
    };
}

inline bool sameRoute(NSDictionary *a, NSDictionary *b) {
    static NSArray<NSString *> *const keys = @[
        @"layer", @"displayID", @"layerPixelFormat", @"texturePixelFormat", @"textureSize", @"drawableSize",
        @"colorSpace", @"wantsEDR", @"edrMetadata", @"mappingRequested", @"mappingVerified",
        @"preferredRange", @"toneMapMode", @"contentsHeadroom", @"masteringMin", @"masteringMax"
    ];
    for (NSString *key in keys)
        if (![a[key] isEqual:b[key]])
            return false;
    return true;
}
struct Track {
    NSDictionary *last = nil;
    unsigned samples = 0, ready = 0;
    bool coherent = true;
    double firstTime = 0., lastTime = 0.;
    void include(NSDictionary *value, double time) {
        if (!value)
            return;
        if (last && !sameRoute(last, value))
            coherent = false;
        if (!samples)
            firstTime = time;
        lastTime = time;
        last = value;
        ++samples;
        ready += [value[@"ready"] boolValue];
    }
    NSDictionary *report(unsigned layer, bool complete) const {
        NSMutableDictionary *d = last ? [last mutableCopy] : [NSMutableDictionary new];
        d[@"layer"] = @(layer);
        d[@"samples"] = @(samples);
        d[@"readySamples"] = @(ready);
        d[@"firstRequest"] = @(firstTime);
        d[@"lastRequest"] = @(lastTime);
        d[@"consistent"] = @(coherent && samples >= 2);
        d[@"complete"] = @(complete);
        d[@"verified"] = @(layer && complete && coherent && samples >= 2 && ready == samples);
        return d;
    }
};

// Sample at most twice
// per second. Only publish after two real presentations on the same layer.
inline void observePlayer(id drawable) {
    static std::atomic<double> next{0.};
    const double now = CACurrentMediaTime();
    double old = next.load(std::memory_order_relaxed);
    if (now < old || !next.compare_exchange_strong(old, now + .5, std::memory_order_relaxed))
        return;
    if (![drawable respondsToSelector:@selector(layer)] ||
        ![drawable respondsToSelector:@selector(addPresentedHandler:)])
        return;
    CAMetalLayer *layer = [(id<CAMetalDrawable>)drawable layer];
    if (![layer isKindOfClass:CAMetalLayer.class])
        return;
    Texture texture = describe(drawable);
    __weak CAMetalLayer *observed = layer;
    [(id<MTLDrawable>)drawable addPresentedHandler:^(id<MTLDrawable> done) {
        if (!(done.presentedTime > 0))
            return;
        dispatch_async(dispatch_get_main_queue(), ^{
            @autoreleasepool {
                CAMetalLayer *layer = observed;
                if (!layer)
                    return;
                static __weak CAMetalLayer *previous;
                static unsigned index;
                static Track track;
                static NSDictionary *reported;
                // Emit a few startup refreshes so a menu receipt can be
                // distinguished from one after the actual level loaded.
                static const double started = now;
                static double lastReport = 0;
                if (track.last && track.lastTime >= now)
                    return;
                if (layer != previous) {
                    previous = layer;
                    ++index;
                    track = {};
                }
                NSDictionary *info = snapshot(layer, texture, index, now);
                if (track.last &&
                    (!sameRoute(track.last, info) || ![track.last[@"ready"] isEqual:info[@"ready"]] ||
                     now - track.lastTime > 1.5))
                    track = {};
                adaptivePresent::observe(layer,owner(layer),info);
                track.include(info, now);
                const bool refresh = now - started < 120. && now - lastReport >= 10.;
                if (track.samples < 2 || (!refresh && reported && sameRoute(reported, info) &&
                                          [reported[@"ready"] isEqual:info[@"ready"]]))
                    return;
                lastReport = now;
                reported = track.report(index, true);
                NSData *json = [NSJSONSerialization dataWithJSONObject:reported options:0 error:nil];
                if (json.length)
                    fprintf(stderr, "[BG3 MetalFX] Display HDR %.*s\n", int(json.length),
                            (const char *)json.bytes);
            }
        });
    }];
}
} // namespace displayOutput
