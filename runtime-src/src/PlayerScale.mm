// The player receives local AppKit key events only. It never synthesizes
// input, changes graphics files or launches a process. All engine settings
// writes run on the main queue, outside the renderer and panel event tracking.
#import "PlayerScale.h"
#import "PlayerScalePolicy.h"
#import "LiveScale.h"
#import "features/metalfx/MetalFX.h"
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>

#include <atomic>
#include <mutex>
#include <cstdio>

using playerScale::Choice;
using playerScale::Geometry;
using playerScale::Observation;
using playerScale::Step;

namespace {
bool prepared = false;
std::atomic<double> nextWitness{0};
std::atomic<uint64_t> nativeOutput{0};
std::mutex dimensionsLock, snapshotLock;
NSDictionary *menuSnapshot;
void publishMenu(NSDictionary *snapshot) {
    std::lock_guard<std::mutex> lock(snapshotLock);
    menuSnapshot=snapshot;
}
Geometry rendered;

uint64_t packed(unsigned width, unsigned height) {
    return width | (uint64_t(height) << 32);
}

Geometry dimensions() {
    std::lock_guard<std::mutex> lock(dimensionsLock);
    return rendered;
}

void remember(unsigned iw, unsigned ih, unsigned ow, unsigned oh, double when, bool temporal=true) {
    std::lock_guard<std::mutex> lock(dimensionsLock);
    if (rendered.done < when)
        rendered = {iw, ih, ow, oh, when, temporal};
}

NSString *label(Choice c) {
    if (c.percent==100) return @"Native AA";
    if (c.percent) return @"自定义";
    if (c.slot >= 0 && c.slot <= 4) return @[@"超高品质", @"品质", @"平衡", @"性能", @"关闭"][c.slot];
    return @"等待游戏";
}

Choice currentChoice(Observation s) {
    if (s.type == 0 && s.quality == 4) return {4, 0};
    if (s.type == 1 && s.quality >= 0 && s.quality <= 3) return {s.quality, s.quality == 0 ? s.custom : 0};
    return {};
}

NSTextField *line(NSView *parent, NSRect frame, CGFloat size, CGFloat weight) {
    NSTextField *label = [NSTextField labelWithString:@""];
    label.frame = frame;
    label.font = [NSFont monospacedDigitSystemFontOfSize:size weight:weight];
    label.textColor = NSColor.labelColor;
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    label.maximumNumberOfLines = 1;
    label.translatesAutoresizingMaskIntoConstraints=YES;
    label.autoresizingMask=NSViewNotSizable;
    [parent addSubview:label];
    return label;
}

NSWindow *gameWindow() {
    NSWindow *best = nil;
    CGFloat area = 0;
    for (NSWindow *win in NSApp.orderedWindows) {
        if (!win.isVisible || win.isMiniaturized || [win isKindOfClass:NSPanel.class] || !win.screen)
            continue;
        const NSSize size = win.frame.size;
        if (size.width >= 600 && size.height >= 360 && size.width * size.height > area) {
            area = size.width * size.height;
            best = win;
        }
    }
    return best;
}
} // namespace

namespace playerScale {
bool prepare(intptr_t slide) {
    prepared = liveScale::initialize(slide);
    return prepared;
}

void firstBuffer() {
    // Called from the first command-buffer creation. Never publish settings
    // directly from a Metal callback, even when BG3 happens to use main.
    static std::atomic<bool> queued{false};
    if (!prepared || queued.load(std::memory_order_relaxed) || queued.exchange(true))
        return;
    dispatch_async(dispatch_get_main_queue(), ^{ liveScale::clearSharpening(); });
}

void completed(unsigned iw, unsigned ih, unsigned ow, unsigned oh) {
    if (!prepared || BG3MFXSelectedScalingMode() != 3)
        return;
    // Startup settings may become available only after the first buffer.
    // Recheck on first real view and shape changes independently of the UI.
    static std::atomic<uint64_t> last{0};
    const uint64_t shape=packed(iw,ih);
    if (last.load(std::memory_order_relaxed)!=shape && last.exchange(shape)!=shape)
        dispatch_async(dispatch_get_main_queue(), ^{ liveScale::clearSharpening(); });
    remember(iw, ih, ow, oh, CACurrentMediaTime());
}

void nativeSubmitted(id<MTLCommandBuffer> buffer, unsigned width, unsigned height) {
    // No wait or readback. Only arm this path while a native confirmation is
    // needed. Ignore portrait, inventory and lower-resolution TAA targets.
    const auto target = nativeOutput.load(std::memory_order_relaxed);
    if (!target || target != packed(width, height))
        return;
    const double began = CACurrentMediaTime();
    double next = nextWitness.load(std::memory_order_relaxed);
    if (began < next || !nextWitness.compare_exchange_strong(next, began + .12))
        return;
    [buffer addCompletedHandler:^(id<MTLCommandBuffer> b) {
        if (b.status != MTLCommandBufferStatusCompleted || BG3MFXSelectedScalingMode() != 0 ||
            nativeOutput.load(std::memory_order_relaxed) != target)
            return;
        const double done = CACurrentMediaTime();
        liveScale::observeNative(width, height, began, done);
        remember(width, height, width, height, done,false);
    }];
}
} // namespace playerScale

// The numeric readout draws a fixed, non-empty line directly. It does
// not depend on intrinsic size, font fallback of an empty NSTextField, or
// delayed style propagation from a system control in a full-screen child.
@interface BG3RenderValue : NSView
@property(nonatomic,copy) NSString *stringValue;
@property(nonatomic) BOOL geometry;
@end
@implementation BG3RenderValue
@synthesize stringValue=_stringValue;
- (void)setStringValue:(NSString *)value {
    if ([_stringValue isEqual:value]) return;
    _stringValue=[value copy];
    self.needsDisplay=YES;
    [self setAccessibilityLabel:value];
}
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    if (!_geometry) {
        [[NSColor colorWithSRGBRed:.18 green:.15 blue:.10 alpha:1.] setFill];
        [[NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:7 yRadius:7] fill];
    }
    NSDictionary *style=@{NSFontAttributeName:[NSFont monospacedDigitSystemFontOfSize:_geometry?13:22
        weight:_geometry?NSFontWeightMedium:NSFontWeightSemibold],
        NSForegroundColorAttributeName:_geometry ? NSColor.whiteColor :
            [NSColor colorWithSRGBRed:1.0 green:.85 blue:.56 alpha:1.]};
    NSSize size=[_stringValue sizeWithAttributes:style];
    NSPoint pt={_geometry ? 0. : std::floor((self.bounds.size.width-size.width)*.5),
        std::floor((self.bounds.size.height-size.height)*.5)};
    [_stringValue drawAtPoint:pt withAttributes:style];
}
@end

// A nonactivating child keeps the game as key window. The standard NSSlider
// handles drag tracking and accessibility without a custom click interceptor.
@interface BG3RenderPercentPanel : NSPanel
@end
@implementation BG3RenderPercentPanel
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

@interface BG3RenderPercentControls : NSObject {
    BG3RenderPercentPanel *_panel;
    NSTextField *_heading, *_status;
    BG3RenderValue *_value, *_geometry;
    NSSlider *_slider;
    NSSegmentedControl *_presets;
    id _monitor;
    NSTimer *_timer;
    Choice _target, _previous, _lastActive;
    playerScale::AAHistory _aaHistory;
    NSDictionary *_menuState;
    double _changed, _deadline, _notBefore, _hideAt, _nextPoll;
    bool _pinned, _awaitNative, _usedKeys[128];
    NSString *_notice;
}
- (void)start;
- (void)tick;
- (void)choose:(Choice)c;
- (BOOL)requestChoice:(Choice)c oldAA:(int)oldAA;
- (NSDictionary *)currentMenu;
- (BOOL)toggleMetal:(BOOL)on oldAA:(int)oldAA;
@end

@implementation BG3RenderPercentControls
- (void)build {
    if (_panel) return;
    constexpr CGFloat extra = 0;
    _panel = [[BG3RenderPercentPanel alloc]
         initWithContentRect:NSMakeRect(0, 0, 384, 210 + extra)
                   styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                     backing:NSBackingStoreBuffered defer:NO];
    _panel.title = @"MetalFX 渲染比例";
    _panel.releasedWhenClosed = NO;
    _panel.hidesOnDeactivate = YES;
    _panel.opaque = NO;
    _panel.backgroundColor = NSColor.clearColor;
    _panel.hasShadow = YES;
    _panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    _panel.collectionBehavior = NSWindowCollectionBehaviorFullScreenAuxiliary |
                                NSWindowCollectionBehaviorTransient | NSWindowCollectionBehaviorIgnoresCycle;
    NSView *box = [[NSView alloc] initWithFrame:NSMakeRect(0,0,384,210 + extra)];
    box.wantsLayer = YES;
    box.layer.backgroundColor = [NSColor colorWithSRGBRed:.075 green:.085 blue:.10 alpha:.965].CGColor;
    box.layer.cornerRadius = 15;
    _panel.contentView = box;

    _heading = line(box,NSMakeRect(20,167 + extra,204,24),16,NSFontWeightSemibold);
    _value = [[BG3RenderValue alloc] initWithFrame:NSMakeRect(211,160+extra,112,38)];
    [_value setAccessibilityElement:YES];
    [_value setAccessibilityRole:NSAccessibilityStaticTextRole];
    _value.stringValue=@"—";
    [box addSubview:_value];
    NSButton *dismiss = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:@"xmark.circle.fill"
                                                        accessibilityDescription:@"关闭"] target:self action:@selector(hide)];
    dismiss.frame = NSMakeRect(332,166 + extra,32,28);
    dismiss.bordered = NO;
    [box addSubview:dismiss];

    _slider = [NSSlider sliderWithValue:67 minValue:50 maxValue:100 target:self action:@selector(slide:)];
    _slider.continuous = YES;
    _slider.altIncrementValue = 1;
    _slider.frame = NSMakeRect(18,128 + extra,348,29);
    [_slider setAccessibilityLabel:@"MetalFX 渲染比例百分比"];
    [box addSubview:_slider];
    _presets = [NSSegmentedControl segmentedControlWithLabels:@[@"性能", @"平衡", @"品质", @"超高品质", @"关闭"]
        trackingMode:NSSegmentSwitchTrackingSelectOne target:self action:@selector(preset:)];
    _presets.frame = NSMakeRect(17,91 + extra,350,32);
    _presets.segmentStyle = NSSegmentStyleRounded;
    for (NSInteger i=0;i<5;++i) [_presets setWidth:i==3?81:63 forSegment:i];
    [box addSubview:_presets];
    _geometry = [[BG3RenderValue alloc] initWithFrame:NSMakeRect(20,60+extra,344,21)];
    _geometry.geometry=YES;
    [_geometry setAccessibilityElement:YES];
    [_geometry setAccessibilityRole:NSAccessibilityStaticTextRole];
    [box addSubview:_geometry];
    _status = line(box,NSMakeRect(20,36 + extra,344,21),12,NSFontWeightRegular);
    _status.textColor = NSColor.secondaryLabelColor;
    NSTextField *footer = line(box,NSMakeRect(20,11,344,20),11,NSFontWeightRegular);
    footer.stringValue = @"⌥⌘ [ / ]  调整 1%        ⌥⌘ M  面板        Esc  关闭";
    footer.textColor = NSColor.secondaryLabelColor;
}

- (void)hide {
    [_panel orderOut:nil];
    [_panel.parentWindow removeChildWindow:_panel];
    _pinned = false;
    _hideAt = 0;
}

- (bool)show:(bool)pin {
    if (!NSApp.isActive) return false;
    NSWindow *window=gameWindow();
    if (!window) return false;
    [self build];
    NSRect area=NSIntersectionRect(window.frame,window.screen.visibleFrame);
    if (area.size.width < _panel.frame.size.width + 36 || area.size.height < _panel.frame.size.height + 44)
        area=window.frame;
    if (_panel.parentWindow != window) {
        [_panel.parentWindow removeChildWindow:_panel];
        _panel.level = window.level;
        [window addChildWindow:_panel ordered:NSWindowAbove];
    }
    [_panel setFrameTopLeftPoint:NSMakePoint(NSMaxX(area)-_panel.frame.size.width-18,NSMaxY(area)-22)];
    [_panel orderFront:nil];
    _pinned = pin || _pinned;
    _hideAt = CACurrentMediaTime()+3.;
    _nextPoll = 0;
    return true;
}

- (NSDictionary *)currentMenu {
    if (!NSThread.isMainThread || !NSApp.isActive) return @{};
    _nextPoll=0;
    [self tick];
    return _menuState?:@{};
}

- (BOOL)requestChoice:(Choice)c oldAA:(int)aa {
    if (!NSThread.isMainThread || !NSApp.isActive || !c.valid() || aa < -1 || aa > 2)
        return NO;
    NSDictionary *state=[self currentMenu];
    if (![state[@"available"] boolValue] ||
        (c.percent && c.percent<[state[@"minPercent"] unsignedIntValue])) return NO;
    if (!c.native()) _aaHistory.enableFromMenu(aa,[state[@"enabled"] boolValue]);
    [self choose:c];
    return YES;
}

- (BOOL)toggleMetal:(BOOL)on oldAA:(int)aa {
    if (!NSThread.isMainThread || !NSApp.isActive) return NO;
    [self currentMenu];
    Choice resume=_lastActive.valid() ? _lastActive : Choice{1,0};
    return [self requestChoice:on ? resume : Choice{4,0} oldAA:aa];
}

- (void)choose:(Choice)choice {
    if (!choice.valid()) return;
    const double now=CACurrentMediaTime();
    if (!_target.valid()) {
        _previous = {};
        _awaitNative = false;
    }
    _target=choice;
    _notice=nil;
    _deadline=now+9.;
    _notBefore=now+.19;
    _hideAt=now+3.;
    _nextPoll=0;
    [self tick];
}

- (void)slide:(NSSlider *)slider {
    unsigned p = unsigned(std::lround(slider.doubleValue));
    slider.doubleValue=p;
    _pinned=true;
    [self choose:Choice::fromSlider(p)];
}

- (void)preset:(NSSegmentedControl *)buttons {
    constexpr int slots[] = {3,2,1,0,4};
    const NSInteger i=buttons.selectedSegment;
    if (i<0 || i>=5) return;
    _pinned=true;
    [self choose:Choice{slots[i],0}];
}


- (NSEvent *)filter:(NSEvent *)event {
    unsigned key=event.keyCode;
    if (key>=128) return event;
    if (event.type==NSEventTypeKeyUp) {
        bool consumed=_usedKeys[key];
        _usedKeys[key]=false;
        return consumed ? nil : event;
    }
    if (!NSApp.isActive) return event;
    const NSUInteger modifiers=event.modifierFlags &
        (NSEventModifierFlagControl|NSEventModifierFlagOption|NSEventModifierFlagCommand|NSEventModifierFlagShift);
    if (!modifiers && key==53 && _panel.visible) {
        [self hide];
    } else {
        if (modifiers != (NSEventModifierFlagOption|NSEventModifierFlagCommand) ||
            (key!=33 && key!=30 && key!=46)) return event;
        if (key==46) {
            if (!event.isARepeat) {
                if (_panel.visible && _pinned) [self hide];
                else if ([self show:true]) [self tick];
                else return event;
            }
        } else {
            if (!liveScale::canCustomize() || ![self show:false]) return event;
            [self tick];
            int p = _target.valid() ? _target.rounded() : int(std::lround(_slider.doubleValue));
            [self choose:Choice::fromSlider(unsigned(std::clamp(p+(key==30 ? 1 : -1),
                                                                  int(_slider.minValue),100)))];
        }
    }
    _usedKeys[key]=true;
    return nil;
}

- (void)tick {
    const double now=CACurrentMediaTime();
    if (!NSApp.isActive) {
        if (_panel.visible) [self hide];
        nativeOutput=0;
        return;
    }
    if (_panel.visible && !_pinned && !_target.valid() && now>_hideAt) [self hide];
    if (now<_nextPoll) return;
    _nextPoll=now+((_target.valid() || _panel.visible) ? .09 : .75);
    NSDictionary *state=liveScale::readback();
    if ([state[@"state"] isEqual:@"rejected"] || ![state[@"screen"] isKindOfClass:NSArray.class]) {
        if (_panel.visible) {
            _heading.stringValue=@"MetalFX";
            _slider.enabled = NO;
            _presets.enabled = NO;
            _value.stringValue=@"—";
            _geometry.stringValue=@"尚未确认场景";
            _status.stringValue=@"等待游戏图形设置就绪";
        }
        _menuState=@{};
        publishMenu(_menuState);
        if (_target.valid() && now>=_deadline) _target={};
        return;
    }
    unsigned width=[state[@"screen"][0] unsignedIntValue],height=[state[@"screen"][1] unsignedIntValue];
    Observation obs;
    obs.mode=[state[@"mode"] intValue];
    obs.type=[state[@"type"] intValue];
    obs.quality=[state[@"quality"] intValue];
    obs.custom=[state[@"renderPercent"] unsignedIntValue];
    obs.applied=[state[@"state"] isEqual:@"observed"];
    obs.nativeReady=[state[@"profileReady"] boolValue];
    obs.clean=![state[@"cas"] boolValue] && [state[@"sharpness"] doubleValue]==0.;
    const Choice actual=currentChoice(obs);
    obs.aa=[state[@"aa"] intValue];
    if (obs.applied && obs.aa>=0 && obs.aa<=2) {
        _aaHistory.observe([state[@"originalAA"] intValue],
                           !_target.valid() && actual.native() && obs.mode==0);
        if (!_target.valid() && actual.valid() && !actual.native()) _lastActive=actual;
    }
    obs.previousAA=_aaHistory.previous(obs.aa);
    obs.available=actual.valid() && obs.aa>=0 && obs.aa<=2 && [state[@"profileSwitchable"] boolValue] &&
        [state[@"scaleProfile"] isEqual:@"standard"] && (obs.mode==0 || obs.mode==3);
    const Geometry gpu=dimensions();
    obs.gpuReady=gpu.matches(actual,width,height,_changed,now) && obs.mode==(actual.native()?0:3);
    nativeOutput=(obs.mode==0 && (_panel.visible || _target.valid())) ? packed(width,height) : 0;
    if (!_target.valid() && obs.applied) {
        // Repair automatic sharpness resets even with the panel closed.
        if (!obs.clean || (obs.type==1 && obs.aa!=2))
            liveScale::clearSharpening();
        // If the user re-enables the FSR1 path in the stock menu after
        // native TAA, mirror the already applied mode. Never set a tier.
        if (obs.available && obs.type == 1 && obs.mode == 0 && playerScale::setRenderer(3))
            BG3MFXMetalFXSelectionChanged(true);
        if (obs.available && obs.type == 0 && obs.mode == 3)
            liveScale::disable(obs.aa==2 ? obs.previousAA : obs.aa);
    }
    if (_target.valid() && now>=_notBefore) {
        if (!_previous.valid() && obs.applied) _previous=actual;
        const auto op=playerScale::next(_target,obs);
        if (op==Step::Done) {
            _notice=@"已生效";
            if (!_target.native()) _lastActive=_target;
            _target={};
            _hideAt=now+2.;
        } else if (now>=_deadline || op==Step::Reject) {
            // Do not retry in a loop or replace a manual menu edit.
            if (_awaitNative && obs.available && obs.applied && actual.native() && _previous.valid()) {
                // Only put back a previous custom slot if its own scale
                // table is still in effect, or can be restored safely.
                if (_previous.native()) {
                    if (obs.aa!=obs.previousAA) liveScale::disable(obs.previousAA);
                } else {
                    bool ready=_previous.slot!=0 || obs.custom==_previous.percent;
                    if (!ready && obs.nativeReady) {
                        NSString *name=_previous.percent ?
                            [NSString stringWithFormat:@"percent-%u",_previous.percent] : @"standard";
                        ready=[liveScale::changeProfile(name)[@"state"] isEqual:@"published"];
                    }
                    if (ready) liveScale::request(3,_previous.slot);
                }
            }
            _target={};
            _notice=@"未确认切换，请检查图形设置";
            _hideAt=now+4.;
        } else if (op!=Step::Wait) {
            NSDictionary *answer;
            if (op==Step::Table) {
                NSString *profile=_target.percent ? [NSString stringWithFormat:@"percent-%u",_target.percent]
                                                   : @"standard";
                answer=liveScale::changeProfile(profile);
            } else {
                const bool off=op==Step::Native;
                answer=off && _target.native() ? liveScale::disable(obs.previousAA)
                    : liveScale::request(off ? 0 : 3,off ? 4 : _target.slot);
                if ([answer[@"state"] isEqual:@"published"]) _awaitNative=off && !_target.native();
            }
            if ([answer[@"state"] isEqual:@"published"]) {
                _changed=now;
                _notBefore=now+(op==Step::Table ? .03 : .5);
            }
        }
    }
    const Choice shown=_target.valid() ? _target : actual;
    const Choice ratio=shown.valid() && !shown.native() ? shown :
        (_lastActive.valid() ? _lastActive : Choice{1,0});
    NSString *number=ratio.percent ? [NSString stringWithFormat:@"%u%%",ratio.percent]
                                  : [NSString stringWithFormat:@"%.1f%%",100./ratio.factor()];
    const bool confirmed=obs.gpuReady && obs.available && obs.applied && !_target.valid() && obs.aa==2;
    NSString *geometry=confirmed ?
        [NSString stringWithFormat:@"实际输入  %u × %u   →   %u × %u",gpu.iw,gpu.ih,gpu.ow,gpu.oh] :
        [NSString stringWithFormat:@"输出  %u × %u%@",width,height,shown.native()?@"":@"    等待 GPU 确认输入"];
    NSString *status=_target.valid()?@"正在切换":shown.native()?@"关闭 · 独立抗锯齿":
        (obs.aa==2?@"TAA 由 MetalFX 接管":@"等待 TAA 联动");
    _menuState=@{@"enabled":@(shown.valid() && !shown.native()),@"available":@(obs.available),
        @"percent":@(ratio.rounded()),@"customPercent":@(ratio.percent),
        @"minPercent":state[@"minRenderPercent"],@"aa":@(obs.aa),@"previousAA":@(obs.previousAA),
        @"linkedAA":@(obs.type==1 && obs.aa==2 && obs.mode==3),@"slot":@(shown.slot),
        @"appliedType":@(obs.type),@"appliedSlot":@(obs.quality),@"ratioSlot":@(ratio.slot),
        @"pending":@(_target.valid() || !obs.applied),@"valueText":number,@"status":status,
        @"input":confirmed ? @[@(gpu.iw),@(gpu.ih)] : @[],@"output":@[@(width),@(height)],
        @"inputConfirmed":@(confirmed),@"geometry":geometry};
    publishMenu(_menuState);
    if (!_panel.visible) return;
    // The pacing switch can still be used with a fixed or unsupported
    // graphics profile. Do not show a standard percentage for those modes.
    const auto display=obs.available ? (_target.valid() ? _target : actual) : Choice{};
    _heading.stringValue=display.valid() ? [NSString stringWithFormat:@"MetalFX  ·  %@",label(display)] : @"MetalFX";
    _value.stringValue=!display.valid() ? @"—" : display.native() ? @"关闭" : number;
    _slider.minValue = [state[@"minRenderPercent"] intValue];
    if (display.valid()) _slider.doubleValue=ratio.rounded();
    _slider.enabled=obs.available;
    _presets.enabled=obs.available;
    _presets.selectedSegment=display.percent || !display.valid() ? -1 : display.native() ? 4 : 3-display.slot;
    _geometry.stringValue=geometry;
    if (!obs.available) {
        _status.stringValue=@"当前画质配置不可调节";
    } else if (_target.valid()) {
        _status.stringValue=_awaitNative ? @"等待原生帧完成以切换渲染比例…" : @"正在切换渲染比例…";
    } else if (_notice.length && ![_notice isEqual:@"已生效"]) {
        _status.stringValue=_notice;
    } else if (actual.native()) {
        _status.stringValue=[NSString stringWithFormat:@"已关闭 · 抗锯齿可独立选择 · %@",@[@"关闭",@"SMAA",@"TAA"][obs.aa]];
    } else if (confirmed) {
        unsigned count=activePhasesFor(actual.factor());
        if (actual.percent && actual.percent < 50)
            _status.stringValue=[NSString stringWithFormat:@"低比例 · 细节减少   ·   %u 相   ·   输入像素 %.1f%%",
                                  count,100.*gpu.iw*gpu.ih/(double(gpu.ow)*gpu.oh)];
        else
            _status.stringValue=[NSString stringWithFormat:@"TAA 由 MetalFX 接管  ·  %u 相  ·  无锐化",count];
    } else {
        _status.stringValue=@"等待场景稳定";
    }
}


- (void)start {
    __weak BG3RenderPercentControls *weakSelf=self;
    bool listenKeys = !_monitor;
    listenKeys &= liveScale::canCustomize();
    if (listenKeys)
        _monitor=[NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown|NSEventMaskKeyUp
        handler:^NSEvent *(NSEvent *event) {
            BG3RenderPercentControls *selfRef=weakSelf;
            return selfRef ? [selfRef filter:event] : event;
        }];
    // Default run-loop mode avoids submitting intermediate sizes while a
    // thumb is dragged. Key repeats coalesce into the most recent choice.
    if (_timer) return;
    _timer=[NSTimer scheduledTimerWithTimeInterval:.1 repeats:YES block:^(NSTimer *) {
        [weakSelf tick];
    }];
    _timer.tolerance=.022;
}
@end

namespace playerScale {
static BG3RenderPercentControls *controls;
static BG3RenderPercentControls *instance() {
    if (!NSThread.isMainThread) return nil;
    if (!controls) controls=[BG3RenderPercentControls new];
    return controls;
}
bool setPercent(unsigned percent) {
    return [instance() requestChoice:Choice::fromSlider(percent) oldAA:-1];
}
bool setPreset(unsigned quality) {
    if (quality>4) return false;
    return [instance() requestChoice:Choice{int(quality),0} oldAA:-1];
}
bool setMetalFX(bool value,int oldAA) {
    return [instance() toggleMetal:value oldAA:oldAA];
}
NSDictionary *menuState() {
    // A Noesis callback can hold a render or settings lock. Never dispatch
    // synchronously into the publisher or touch AppKit while sampling it.
    std::lock_guard<std::mutex> lock(snapshotLock);
    return menuSnapshot?:@{};
}
void activate() {
    if (!prepared) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [instance() start];
        if (liveScale::canCustomize())
            fprintf(stderr,"[BG3 MetalFX] Option+Command+M: render scale, Option+Command+[/]: 1%%.\n");
    });
}
} // namespace playerScale
