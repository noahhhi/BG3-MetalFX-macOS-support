#import "Photometry.h"
#import "common/gpu/GPUResources.h"
#import <objc/runtime.h>
#include <mutex>
static const char *kernel = R"METAL(
#include <metal_stdlib>
using namespace metal;
float energy(float3 c) {
    // Luminance response from the antialiasing pass. Saturating rolloff
    // limits the leverage of small bright sprites on adjacent materials.
    float y=dot(max(float3(0),c),float3(.25f,.5f,.25f));
    return y/(1.f+y);
}
kernel void localMeter(texture2d<float,access::read> original [[texture(0)]],
                       texture2d<float,access::read> aa [[texture(1)]],
                       texture2d<float,access::write> ratio [[texture(2)]],
                       device float4 *report [[buffer(0)]],
                       uint2 cell [[threadgroup_position_in_grid]],
                       uint2 p [[thread_position_in_grid]],
                       uint i [[thread_index_in_threadgroup]]) {
    threadgroup float4 sums[256];
    float4 data=0;
    if (p.x<original.get_width() && p.y<original.get_height()) {
        float a=energy(original.read(p).rgb), b=energy(aa.read(p).rgb);
        float trust=1-smoothstep(.08f,.4f,abs(a-b));
        data=float4(a,b,a*trust,b*trust);
    }
    sums[i]=data;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (uint step=128;step>0;step>>=1) {
        if(i<step)sums[i]+=sums[i+step];
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
    if(i==0) {
        float4 total=sums[0];
        // A uniform input produces unity. No correction for divergent or dark cells.
        float g=(total.w+1.f)/(total.z+1.f);
        float c=1-smoothstep(.07f,.20f,abs(g-1.f));
        float k=1+c*clamp(g-1.f,-.06f,.06f);
        if (!isfinite(k)||total.z<1.f)k=1;
        ratio.write(float4(k),cell);
        report[cell.y*ratio.get_width()+cell.x]=float4(total.xy,k,total.z);
    }
}
kernel void applyMeter(texture2d<float,access::read> original [[texture(0)]],
                       texture2d<float,access::sample> ratio [[texture(1)]],
                       texture2d<float,access::write> dst [[texture(2)]],
                       constant float &amount [[buffer(0)]],uint2 p [[thread_position_in_grid]]){
    if (p.x>=original.get_width() || p.y>=original.get_height())return;
    constexpr sampler s(coord::pixel,filter::linear,address::clamp_to_edge);
    float k=ratio.sample(s,(float2(p)+.5f)/16.f,level(0)).x;
    dst.write(float4(original.read(p).rgb*mix(1.f,k,amount),1),p);
}
)METAL";
namespace photometry {
bool encode(id<MTLCommandBuffer> cb, id<MTLTexture> raw, id<MTLTexture> aa, id<MTLTexture> __strong &result,
            bool apply) {
    auto d = cb.device;
    if (!raw || !aa || !cb.retainedReferences || raw == aa || raw.width != aa.width ||
        raw.height != aa.height || !(raw.usage & MTLTextureUsageShaderRead) ||
        !(aa.usage & MTLTextureUsageShaderRead) || raw.pixelFormat != MTLPixelFormatRG11B10Float ||
        aa.pixelFormat != raw.pixelFormat || raw.width < 256 || raw.height < 128 ||
        raw.storageMode == MTLStorageModeMemoryless || aa.storageMode == MTLStorageModeMemoryless)
        return false;
    static std::mutex guard;
    std::lock_guard<std::mutex> hold(guard);
    static id<MTLComputePipelineState> builtinMeter, builtinCorrect;
    static BG3MFXTexturePool *pool;
    static bool failed = false;
    id<MTLComputePipelineState> meter = builtinMeter, correct = builtinCorrect;
    if (!meter) {
        if (failed)
            return false;
        NSError *err = nil;
        auto lib = [d newLibraryWithSource:@(kernel) options:nil error:&err];
        if (lib) {
            meter = [d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"localMeter"]
                                                     error:&err];
            correct = [d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"applyMeter"]
                                                       error:&err];
        }
        if (!meter || !correct || meter.maxTotalThreadsPerThreadgroup < 256) {
            failed = true;
            fprintf(stderr, "[BG3 MetalFX] Luminance probe unavailable: %s\n",
                    err.localizedDescription.UTF8String);
            return false;
        }
        builtinMeter = meter;
        builtinCorrect = correct;
    }
    if (meter.device != d)
        return false;
    auto W = (raw.width + 15) / 16, H = (raw.height + 15) / 16;
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR16Float
                                                                                  width:W
                                                                                 height:H
                                                                              mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    auto gain = [d newTextureWithDescriptor:td];
    auto stats = [d newBufferWithLength:W * H * 16 options:MTLResourceStorageModeShared];
    if (!gain || !stats)
        return false;
    auto cmd = [cb computeCommandEncoder];
    if (!cmd)
        return false;
    [cmd setComputePipelineState:meter];
    [cmd setTexture:raw atIndex:0];
    [cmd setTexture:aa atIndex:1];
    [cmd setTexture:gain atIndex:2];
    [cmd setBuffer:stats offset:0 atIndex:0];
    [cmd dispatchThreadgroups:MTLSizeMake(W, H, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    [cmd endEncoding];
    float weight = amount.load();
    if (!apply || weight <= 0)
        return true;
    if (![pool matchesWidth:raw.width height:raw.height format:raw.pixelFormat]) {
        td.width = raw.width;
        td.height = raw.height;
        td.pixelFormat = raw.pixelFormat;
        pool = [[BG3MFXTexturePool alloc] initWithDevice:d descriptor:td];
    }
    id<MTLTexture> temp = [pool acquire];
    if (!temp)
        return false;
    [pool relinquish:temp afterCommandBuffer:cb];
    cmd = [cb computeCommandEncoder];
    if (!cmd)
        return false;
    [cmd setComputePipelineState:correct];
    [cmd setTexture:raw atIndex:0];
    [cmd setTexture:gain atIndex:1];
    [cmd setTexture:temp atIndex:2];
    [cmd setBytes:&weight length:4 atIndex:0];
    [cmd dispatchThreads:MTLSizeMake(raw.width, raw.height, 1) threadsPerThreadgroup:MTLSizeMake(16, 8, 1)];
    [cmd endEncoding];
    result = temp;
    return true;
}
}
