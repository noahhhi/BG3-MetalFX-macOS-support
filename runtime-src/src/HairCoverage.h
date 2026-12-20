#pragma once
#import <Metal/Metal.h>
#include <mutex>

// One freshly allocated mask per accepted PPTAA pass. Only the compiled PSO
// is cached. Never reuse a previous frame's classification on a failed read.
namespace hairCoverage {
inline bool requested(id<MTLCommandBuffer>) {
    return true;
}

inline bool eligible(id<MTLCommandBuffer> cb, id<MTLTexture> g, id<MTLTexture> color) {
    return cb && cb.retainedReferences && cb.status == MTLCommandBufferStatusNotEnqueued &&
           g && color && g != color && g.device == cb.device && color.device == cb.device &&
           g.width > 1 && g.height > 1 && g.width == color.width && g.height == color.height &&
           g.pixelFormat == MTLPixelFormatRGBA8Unorm && color.pixelFormat == MTLPixelFormatRG11B10Float &&
           g.textureType == MTLTextureType2D && g.sampleCount == 1 && g.arrayLength == 1 &&
           g.mipmapLevelCount == 1 && (g.usage & MTLTextureUsageShaderRead) &&
           g.storageMode != MTLStorageModeMemoryless && !g.framebufferOnly &&
           g.hazardTrackingMode != MTLHazardTrackingModeUntracked;
}

inline constexpr const char *kClassify = R"CLASSIFY(
#include <metal_stdlib>
using namespace metal;
kernel void readClass5(texture2d<float, access::read> g [[texture(0)]],
                       texture2d<float, access::write> mask [[texture(1)]],
                       uint2 p [[thread_position_in_grid]]) {
    if (p.x >= mask.get_width() || p.y >= mask.get_height()) return;
    uint code = uint(round(g.read(p).a * 255.f));
    mask.write(float4((code & 7u) == 5u ? 1.f : 0.f, 0.f, 0.f, 1.f), p);
}
)CLASSIFY";

inline id<MTLComputePipelineState> pipeline(id<MTLDevice> d) {
    static std::mutex guard;
    static id<MTLComputePipelineState> cached;
    static id<MTLDevice> last;
    std::lock_guard<std::mutex> lock(guard);
    if (d != last) {
        last = d;
        cached = nil;
        NSError *error = nil;
        auto lib = [d newLibraryWithSource:@(kClassify) options:nil error:&error];
        auto fn = [lib newFunctionWithName:@"readClass5"];
        auto pso = fn ? [d newComputePipelineStateWithFunction:fn error:&error] : nil;
        if (pso && pso.maxTotalThreadsPerThreadgroup >= 64)
            cached = pso;
    }
    return cached;
}

inline id<MTLTexture> encode(id<MTLCommandBuffer> cb, id<MTLTexture> g, id<MTLTexture> color) {
    if (!eligible(cb, g, color))
        return nil;
    auto pso = pipeline(cb.device);
    if (!pso)
        return nil;
    auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                                                  width:g.width height:g.height mipmapped:NO];
    desc.usage = MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead;
    desc.storageMode = MTLStorageModePrivate;
    desc.hazardTrackingMode = MTLHazardTrackingModeTracked;
    auto mask = [cb.device newTextureWithDescriptor:desc];
    auto e = mask ? [cb computeCommandEncoder] : nil;
    if (!e)
        return nil;
    [e setComputePipelineState:pso];
    [e setTexture:g atIndex:0];
    [e setTexture:mask atIndex:1];
    [e dispatchThreads:MTLSizeMake(g.width, g.height, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [e endEncoding];
    return mask;
}
} // namespace hairCoverage
