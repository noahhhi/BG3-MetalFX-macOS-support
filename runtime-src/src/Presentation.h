#pragma once
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <objc/runtime.h>
#include <atomic>
#include <cmath>
#include <mutex>

// The game uses presentDrawable:afterMinimumDuration:. Never sleep in a render
// hook. Leave absolute deadlines, non-game layers and stand-ins untouched.
namespace cadence {
enum Mode : unsigned { Original=0, Immediate=1, Interval=2, Deadline=3, ZeroInterval=4 };
struct Plan { unsigned mode, rate, buffers, sync; };
inline constexpr unsigned encode(Plan p){return p.mode|(p.rate<<4)|(p.buffers<<12)|(p.sync<<16);}
inline Plan decode(unsigned v){return {v&15,(v>>4)&255,(v>>12)&15,(v>>16)&3};}
inline Plan plan(){return Plan{};}
inline void report(id,unsigned,double,unsigned,double,Plan){}
inline bool eligible(CAMetalLayer *l){
    return l && l.pixelFormat==MTLPixelFormatBGR10A2Unorm && l.drawableSize.width>=1024 && l.drawableSize.height>=540;
}
inline double deadline(CAMetalLayer *layer, unsigned rate){
    static std::mutex m;
    static __weak CAMetalLayer *last;
    static unsigned hz;
    static double next;
    std::lock_guard<std::mutex> guard(m);
    const double now=CACurrentMediaTime(), dt=1./double(rate);
    if(last!=layer || hz!=rate || next<now-.5*dt || next>now+2*dt){
        last=layer; hz=rate; next=now+dt;
    }else next+=dt;
    return next;
}
struct Call {unsigned kind; double argument;};
inline Call choose(id drawable,double duration){
    Plan p=plan();
    unsigned kind=2;
    double value=duration;
    if(p.mode && [drawable respondsToSelector:@selector(layer)] &&
       eligible([(id<CAMetalDrawable>)drawable layer])){
        switch(p.mode){
            case Immediate:kind=0;value=0;break;
            case Interval:value=1./p.rate;break;
            case Deadline:kind=1;value=deadline([(id<CAMetalDrawable>)drawable layer],p.rate);break;
            case ZeroInterval:value=0.;break;
            default:break;
        }
    }
    report(drawable,2,duration,kind,value,p);
    return {kind,value};
}
} // namespace cadence
