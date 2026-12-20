#pragma once
// All AppKit coordinates are lower-left global points; *Pixels are local
// to this display's upper-left corner. No display mode changes or UI input.
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#include <cmath>
#include <algorithm>
#include <atomic>
#include <vector>
#import <IOKit/graphics/IOGraphicsTypes.h>
#import <objc/runtime.h>

namespace safeScreen {
inline NSNumber *unit(CGFloat x) { return @(std::isfinite(x) ? x : 0.); }
inline NSArray *rect(NSRect r) {
    return @[unit(r.origin.x),unit(r.origin.y),unit(r.size.width),unit(r.size.height)];
}
inline NSArray *insets(NSEdgeInsets e) { return @[unit(e.top),unit(e.left),unit(e.bottom),unit(e.right)]; }
inline NSRect safeFrame(NSScreen *s) {
    auto r=s.frame;
    const auto a=s.safeAreaInsets;
    return NSMakeRect(NSMinX(r)+a.left,NSMinY(r)+a.bottom,
                      std::max<CGFloat>(0,NSWidth(r)-a.left-a.right),
                      std::max<CGFloat>(0,NSHeight(r)-a.top-a.bottom));
}
inline NSRect pixels(NSScreen *s,NSRect desktop) {
    NSRect f=[s convertRectToBacking:s.frame], r=[s convertRectToBacking:desktop];
    return NSMakeRect(NSMinX(r)-NSMinX(f),NSMaxY(f)-NSMaxY(r),NSWidth(r),NSHeight(r));
}
inline NSRect global(NSView *v,NSRect local) {
    return [v.window convertRectToScreen:[v convertRect:local toView:nil]];
}
inline NSMutableDictionary *screenInfo(NSScreen *s) {
    if (!s || !NSThread.isMainThread) return [NSMutableDictionary new];
    CGDirectDisplayID d=s.CGDirectDisplayID;
    NSRect r=safeFrame(s);
    return [@{@"displayID":@(d),@"builtin":@(CGDisplayIsBuiltin(d)!=0),
              @"screenPoints":rect(s.frame),@"screenPixels":rect(pixels(s,s.frame)),
              @"safePoints":rect(r),@"safePixels":rect(pixels(s,r)),
              @"screenInsetsTLBR":insets(s.safeAreaInsets),
              @"topLeftPoints":rect(s.auxiliaryTopLeftArea),@"topRightPoints":rect(s.auxiliaryTopRightArea),
              @"screenScale":unit(s.backingScaleFactor),@"visiblePoints":rect(s.visibleFrame),
              @"cgDesktopPoints":rect(CGDisplayBounds(d))} mutableCopy];
}
// The public display mode list can include oversampled modes larger than the
// physical display. The native flag, not the largest dimensions, identifies it.
struct Mode {
    int id=-1;
    unsigned width=0,height=0;
    double hz=0, scale=0;
    bool native=false, usable=true;
};
struct Layout {
    Mode full, target;
    unsigned exactSafeHeight=0;
    bool notched=false;
    const char *reason="unknown";
};
inline bool sameAspect(Mode a,Mode b) {
    if (!a.width || !b.width) return false;
    return std::abs(double(a.height)*b.width - double(b.height)*a.width)
        <= 2.*std::max(a.width,b.width);
}
inline Layout choose(Mode active,bool builtin,double fullPoints,double reserve,
                     const std::vector<Mode>& modes) {
    if (!active.width || !active.height || !std::isfinite(fullPoints) || fullPoints<1) return {};
    Layout result{active,active,active.height,false,"full-current"};
    if (!builtin || !std::isfinite(reserve) || reserve<=0 || reserve>=fullPoints*.25) return result;
    result.notched=true;
    const auto compatible=[&](Mode m){
        return m.usable && m.width && m.height && m.hz>=0 && std::isfinite(m.hz) &&
               (m.hz==0 || active.hz==0 || m.hz+.001>=active.hz);
    };
    const auto better=[&](Mode m,Mode a) {
        const double dm=std::abs(m.scale-active.scale),da=std::abs(a.scale-active.scale);
        if (dm!=da) return dm<da;
        if (m.hz!=a.hz) return std::abs(m.hz-active.hz)<std::abs(a.hz-active.hz);
        return m.id==active.id;
    };
    // Avoid applying a notch twice to a mode already fitting below it.
    Mode native{};
    for(const auto m:modes)
        if(m.native && compatible(m) && (!native.width || better(m,native))) native=m;
    if (native.width && !sameAspect(active,native)) {
        result.reason="already-alternate-mode";
        return result;
    }
    if (native.width) result.full=native;
    const Mode full=result.full;
    result.exactSafeHeight=unsigned(std::floor(full.height*(1.-reserve/fullPoints)+1.e-7));
    Mode best{};
    for (Mode m:modes) {
        if (!compatible(m) || m.width!=full.width || m.height>result.exactSafeHeight ||
            m.height<result.exactSafeHeight*.98) continue;
        if (m.height>best.height || (m.height==best.height && better(m,best))) best=m;
    }
    if (best.width) {
        result.reason="below-camera-mode";
        result.target=best;
    } else {
        result.reason="below-camera-safe-area";
        result.target={-1,full.width,result.exactSafeHeight,full.hz,full.scale,false,true};
    }
    return result;
}
inline Mode mode(CGDisplayModeRef m) {
    if (!m) return {};
    const uint32_t flags=CGDisplayModeGetIOFlags(m);
    const unsigned width=unsigned(CGDisplayModeGetPixelWidth(m));
    const auto points=CGDisplayModeGetWidth(m);
    return {int(CGDisplayModeGetIODisplayModeID(m)),width,unsigned(CGDisplayModeGetPixelHeight(m)),
            CGDisplayModeGetRefreshRate(m),points?width/double(points):1.,
            bool(flags&kDisplayModeNativeFlag),CGDisplayModeIsUsableForDesktopGUI(m) &&
            !(flags&(kDisplayModeStretchedFlag|kDisplayModeInterlacedFlag))};
}
inline CGFloat topReservation(NSScreen *s) {
    if(!CGDisplayIsBuiltin(s.CGDirectDisplayID)) return 0.;
    const NSRect full=s.frame, a=s.auxiliaryTopLeftArea,b=s.auxiliaryTopRightArea;
    CGFloat amount=s.safeAreaInsets.top;
    // A compatibility-scaled application can observe a zero safe inset while
    // the camera's two side rectangles still describe the physical housing.
    if(!NSIsEmptyRect(a) && !NSIsEmptyRect(b) && NSMaxX(a)<NSMinX(b) &&
       std::abs(NSMaxY(full)-NSMaxY(a))<.5 && std::abs(NSMaxY(full)-NSMaxY(b))<.5 &&
       NSContainsRect(full,a) && NSContainsRect(full,b))
        amount=std::max(amount,NSMaxY(full)-std::min(NSMinY(a),NSMinY(b)));
    return amount>0 && amount<NSHeight(full)*.25 ? amount:0.;
}
inline NSDictionary *selection(NSScreen *s) {
    if (!NSThread.isMainThread || !s) return @{};
    const auto d=s.CGDirectDisplayID;
    if (!d || !CGDisplayIsOnline(d))return @{};
    CGDisplayModeRef current=CGDisplayCopyDisplayMode(d);
    if (!current) return @{};
    Mode active=mode(current);
    CGDisplayModeRelease(current);
    if (!active.width || !active.height) return @{};
    const double reserve=topReservation(s);
    const auto f=s.frame;
    // No mutable global target. Recompute for an attached window on every
    // display/mode/backing/obstruction transition. AppKit calls are main only.
    // Cache only mode enumeration. The Dock, menu bar and auxiliary areas
    // can change within one mode and should always reflect the current Space.
    static Layout cached{};
    static NSArray *last=nil;
    const bool builtin=CGDisplayIsBuiltin(d);
    NSArray *key=@[@(d),@(active.id),@(active.width),@(active.height),@(reserve),
                   @(active.hz),@(active.scale),@(s.backingScaleFactor),rect(f),@(builtin)];
    if (![key isEqual:last]) {
        std::vector<Mode> modes;
        if (builtin && reserve>0) {
            NSArray *all=CFBridgingRelease(CGDisplayCopyAllDisplayModes(d,(__bridge CFDictionaryRef)
                @{(__bridge NSString*)kCGDisplayShowDuplicateLowResolutionModes:@YES}));
            for(id x in all) modes.push_back(mode((__bridge CGDisplayModeRef)x));
        }
        cached=choose(active,builtin,NSHeight(f),reserve,modes);
        last=key;
    }
    const auto result=cached;
    if(!result.target.width || !result.target.height) return @{};
    auto record=screenInfo(s);
    [record addEntriesFromDictionary:@{
        @"notched":@(result.notched),@"topReservationPoints":@(reserve),
        @"activeModeID":@(active.id),@"activePixels":@[@(active.width),@(active.height)],
        @"activeHz":unit(active.hz),@"fullPixels":@[@(result.full.width),@(result.full.height)],
        @"exactSafePixels":@[@(result.full.width),@(result.exactSafeHeight)],
        @"targetPixels":@[@(result.target.width),@(result.target.height)],
        @"targetModeID":@(result.target.id),@"targetModeHz":unit(result.target.hz),
        @"targetReason":@(result.reason), @"targetScale":unit(result.target.scale)
    }];
    return [record copy];
}
// Read once, on the launching process' main thread, before creating any
// window. Serialize the returned value if the game is a separate process.
// Never persist this across launches or use the launching screen by default.
inline NSArray<NSDictionary *> *preflight() {
    if (!NSThread.isMainThread) return @[];
    NSMutableArray *out=[NSMutableArray new];
    for (NSScreen *screen in NSScreen.screens) {
        NSDictionary *info=selection(screen);
        if (info.count) [out addObject:info];
    }
    return [out copy];
}
// Re-derive a launch snapshot's recommendation only for the same built-in
// display and unchanged backing mode. Do not trust external dimensions or
// revive a previous screen's cutout after a move, rotation or mode switch.
inline NSDictionary *launchMatch(NSDictionary *now,NSArray<NSDictionary *> *before) {
    if(!now.count || [now[@"notched"] boolValue] || ![now[@"builtin"] boolValue] ||
       ![before isKindOfClass:NSArray.class] || !before.count || before.count>64) return nil;
    NSDictionary *match=nil;
    for(id prior in before) {
        if (![prior isKindOfClass:NSDictionary.class]) return nil;
        bool same=true;
        for(NSString *field in @[@"displayID",@"activeModeID",@"activePixels",@"activeHz",
                                @"screenScale",@"screenPixels",@"builtin"])
            same&=[now[field] isEqual:prior[field]];
        if(!same) continue;
        if (match) return nil;
        match=prior;
    }
    if(![match[@"notched"] isEqual:@YES] ||
       ![match[@"topReservationPoints"] isKindOfClass:NSNumber.class]) return nil;
    return match;
}
inline NSDictionary *selectForWindow(NSScreen *s,NSArray<NSDictionary *> *before) {
    NSDictionary *now=selection(s);
    NSDictionary *match=launchMatch(now,before);
    if (!match) return now;
    const double reserve=[match[@"topReservationPoints"] doubleValue];
    if(!std::isfinite(reserve) || reserve<=0 || reserve>=NSHeight(s.frame)*.25) return now;
    const auto display=s.CGDirectDisplayID;
    CGDisplayModeRef current=CGDisplayCopyDisplayMode(display);
    if (!current) return now;
    Mode active=mode(current);
    CGDisplayModeRelease(current);
    if (active.id!=[now[@"activeModeID"] intValue] ||
        ![now[@"activePixels"] isEqual:@[@(active.width),@(active.height)]] ||
        active.hz!=[now[@"activeHz"] doubleValue]) return now;
    NSArray *all=CFBridgingRelease(CGDisplayCopyAllDisplayModes(display,(__bridge CFDictionaryRef)
        @{(__bridge NSString*)kCGDisplayShowDuplicateLowResolutionModes:@YES}));
    std::vector<Mode> modes;
    for(id obj in all) modes.push_back(mode((__bridge CGDisplayModeRef)obj));
    const auto measured=choose(active,true,NSHeight(s.frame),reserve,modes);
    if(!measured.notched || measured.target.height>=measured.full.height ||
       ![match[@"targetPixels"] isEqual:@[@(measured.target.width),@(measured.target.height)]]) return now;
    NSMutableDictionary *result=[now mutableCopy];
    result[@"observedSafeAreaHidden"]=@YES;
    result[@"launchSelection"]=match;
    result[@"targetPixels"]=match[@"targetPixels"];
    result[@"targetReason"]=@"same-display-launch-reservation";
    result[@"fullPixels"]=@[@(measured.full.width),@(measured.full.height)];
    result[@"exactSafePixels"]=@[@(measured.full.width),@(measured.exactSafeHeight)];
    result[@"targetModeID"]=@(measured.target.id);
    result[@"targetModeHz"]=unit(measured.target.hz);
    result[@"targetScale"]=unit(measured.target.scale);
    result[@"notched"]=@YES;
    result[@"topReservationPoints"]=@(reserve);
    return [result copy];
}
inline NSArray *launchScreens() {
    static NSArray *screens=[]() -> NSArray * {
        NSString *value=NSProcessInfo.processInfo.environment[@"BG3_SCREEN_PREFLIGHT"];
        if(!value.length || value.length>65536) return @[];
        id item=[NSJSONSerialization JSONObjectWithData:[value dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
        return [item isKindOfClass:NSArray.class] ? item : @[];
    }();
    return screens;
}
inline CGSize targetPixels(NSScreen *s) {
    NSArray *values=selection(s)[@"targetPixels"];
    if(values.count!=2) return CGSizeZero;
    return CGSizeMake([values[0] doubleValue],[values[1] doubleValue]);
}
// A CAMetalLayer can be the backing layer or a sublayer inside the game view.
// Use AppKit for the actual layer-to-view and window transformations.
inline NSView *backingOwner(CAMetalLayer *l, NSWindow *w) {
    for(CALayer *p=l;p;p=p.superlayer) {
        id v=p.delegate;
        if ([v isKindOfClass:NSView.class] && [(NSView *)v window]==w && [(NSView *)v layer]==p)
            return (NSView *)v;
        if(p==w.contentView.layer) return w.contentView;
    }
    return nil;
}
// Use the same NSView for display and hit testing. The full-screen window
// remains under AppKit ownership. Restrict the adjustment to BG3's own
// borderless Metal view. Never change the desktop display mode or its Hz.
inline char savedFrame;
inline NSRect targetRect(NSRect frame, double scale, unsigned full, unsigned usable) {
    if (!full || !usable || usable>=full || !std::isfinite(scale) || scale<=0)
        return frame;
    frame.size.height=std::floor(NSHeight(frame)*scale*usable/full+.00001)/scale;
    return frame;
}
inline void fitView(CAMetalLayer *layer,NSWindow *window,NSView *view,NSMutableDictionary *d,bool enabled) {
    NSScreen *screen=window.screen;
    NSView *parent=view.superview;
    if(!parent || view.window!=window || !screen || !layer || !view ||
       ![NSStringFromClass(view.class) isEqual:@"LSMTLView"] ||
       ![NSBundle.mainBundle.bundleIdentifier isEqual:@"com.larian.bg3"]) return;
    NSRect screenBox=screen.frame;
    NSRect desktop=global(view,view.bounds);
    NSDictionary *saved=objc_getAssociatedObject(view,&savedFrame);
    NSArray *full=d[@"fullPixels"],*target=d[@"targetPixels"];
    const bool identity=full.count==2 && target.count==2 && [full[0] isEqual:target[0]];
    bool fit=enabled && [d[@"notched"] boolValue] && [d[@"builtin"] boolValue] && identity &&
        (window.styleMask&NSWindowStyleMaskFullScreen) && NSEqualRects(window.frame,screenBox) &&
        [full[1] doubleValue]>[target[1] doubleValue] && layer.opaque &&
        layer.drawableSize.width==[target[0] doubleValue] && layer.drawableSize.height==[target[1] doubleValue] &&
        window.backingScaleFactor==screen.backingScaleFactor;
    NSRect wanted=fit?targetRect(screenBox,screen.backingScaleFactor,[full[1] unsignedIntValue],
                                  [target[1] unsignedIntValue]):screenBox;
    auto local=[&](NSRect b){return [parent convertRect:[window convertRectFromScreen:b] fromView:nil];};
    if(saved && (!fit || ![saved[@"display"] isEqual:d[@"displayID"]] ||
                 !NSEqualRects([saved[@"screen"] rectValue],screenBox) ||
                 !NSEqualRects([saved[@"wanted"] rectValue],wanted))) {
        if(NSEqualRects(view.frame,[saved[@"applied"] rectValue])) {
            if((window.styleMask&NSWindowStyleMaskFullScreen) && NSEqualRects(window.frame,screenBox))
                view.frame=local(screenBox);
            else if(NSEqualRects([saved[@"window"] rectValue],window.frame))
                view.frame=[saved[@"old"] rectValue];
        }
        objc_setAssociatedObject(view,&savedFrame,nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        d[@"viewAdjustment"]=@"restored";
        return;
    }
    if(!fit) { d[@"viewAdjustment"]=@"none";return; }
    d[@"requestedViewPoints"]=rect(wanted);
    if(NSEqualRects(desktop,wanted)){
        if(saved && [saved[@"attempts"] intValue]) {
            NSMutableDictionary *ok=[saved mutableCopy];
            ok[@"attempts"]=@0;
            objc_setAssociatedObject(view,&savedFrame,[ok copy],OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        d[@"viewAdjustment"]=saved?@"fitted":@"already-safe";return;
    }
    if(!NSEqualRects(desktop,screenBox) || !NSApp.active || !window.visible ||
        NSIsEmptyRect(wanted) || !NSContainsRect(screenBox,wanted) ||
        !(window.occlusionState&NSWindowOcclusionStateVisible)) {
        d[@"viewAdjustment"]=@"owner-layout";return;
    }
    const auto dest=local(wanted);
    if(saved && [saved[@"attempts"] intValue]>=3 && CACurrentMediaTime()-[saved[@"lastTry"] doubleValue]<1.) {
        d[@"viewAdjustment"]=@"layout-conflict";return;
    }
    NSDictionary *rec=@{@"display":d[@"displayID"],@"screen":[NSValue valueWithRect:screenBox],
                         @"window":[NSValue valueWithRect:window.frame],@"wanted":[NSValue valueWithRect:wanted],
                         @"old":[NSValue valueWithRect:view.frame],@"applied":[NSValue valueWithRect:dest],
                         @"attempts":@([saved[@"attempts"] intValue]+1),@"lastTry":@(CACurrentMediaTime())};
    objc_setAssociatedObject(view,&savedFrame,rec,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [CATransaction begin];[CATransaction setDisableActions:YES];
    view.frame=dest;
    [CATransaction commit];
    d[@"viewAdjustment"]=@"requested";
}

inline NSDictionary *snapshot(CAMetalLayer *l,NSWindow *w) {
    if(!NSThread.isMainThread || !l || !w || !w.screen) return @{@"measured":@NO};
    NSScreen *s=w.screen;
    NSMutableDictionary *a=[selectForWindow(s,launchScreens()) mutableCopy];
    NSView *v=backingOwner(l,w), *content=w.contentView;
    a[@"isContentView"]=@(v && v==content);
    a[@"parentClass"]=v.superview ? NSStringFromClass(v.superview.class):@"";
    fitView(l,w,v,a,launchScreens().count>0);
    const auto ds=l.drawableSize;
    [a addEntriesFromDictionary:@{
        @"measured":@(v!=nil && content!=nil), @"windowID":@(w.windowNumber),
        @"windowPixels":rect(pixels(s,w.frame)),@"windowPoints":rect(w.frame),
        @"windowScale":unit(w.backingScaleFactor),@"style":@(w.styleMask),
        @"windowLevel":@(w.level),@"nativeFullscreen":@((w.styleMask&NSWindowStyleMaskFullScreen)!=0),
        @"contentPixels":rect(pixels(s,global(content,content.bounds))),
        @"contentLayoutPixels":rect(pixels(s,[w convertRectToScreen:w.contentLayoutRect])),
        @"contentSafePixels":rect(pixels(s,global(content,content.safeAreaRect))),
        @"contentInsetsTLBR":insets(content.safeAreaInsets),
        @"layerFrame":rect(l.frame),@"layerBounds":rect(l.bounds),
        @"drawable":@[unit(ds.width),unit(ds.height)],@"layerContentsScale":unit(l.contentsScale),
        @"layerGravity":l.contentsGravity?:@"",@"layerContentsRect":rect(l.contentsRect),
        @"layerFlipped":@(l.geometryFlipped),@"identityTransform":@(CATransform3DIsIdentity(l.transform)),
        @"layerMasks":@(l.masksToBounds),@"layerOpaque":@(l.opaque),
        @"compatibilityPlist":[NSBundle.mainBundle objectForInfoDictionaryKey:@"NSPrefersDisplaySafeAreaCompatibilityMode"]?:NSNull.null
    }];
    if(!v) return a;
    NSRect loc=l==v.layer ? l.bounds : [l convertRect:l.bounds toLayer:v.layer];
    NSRect layerOnScreen=global(v,[v convertRectFromLayer:loc]);
    NSRect device=pixels(s,layerOnScreen);
    NSRect clipped=NSIntersectionRect(NSIntersectionRect(layerOnScreen,global(v,v.visibleRect)),w.frame);
    [a addEntriesFromDictionary:@{
        @"viewClass":NSStringFromClass(v.class),@"viewFrame":rect(v.frame),@"viewBounds":rect(v.bounds),
        @"viewFlipped":@(v.flipped),@"viewInsetsTLBR":insets(v.safeAreaInsets),
        @"viewPixels":rect(pixels(s,global(v,v.bounds))),
        @"viewSafePixels":rect(pixels(s,global(v,v.safeAreaRect))),
        @"viewVisiblePixels":rect(pixels(s,global(v,v.visibleRect))),
        @"layerPixels":rect(device),@"clippedPixels":rect(pixels(s,clipped)),
        @"sourceScaleXY":@[unit(ds.width>0?device.size.width/ds.width:0),
                           unit(ds.height>0?device.size.height/ds.height:0)]
    }];
    return a;
}
} // namespace safeScreen
