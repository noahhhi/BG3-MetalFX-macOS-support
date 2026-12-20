#pragma once
#import <Metal/Metal.h>
#include <atomic>
#include <mutex>

namespace noSharpen {
// FSR_RCAS consumes compressed HDR. A plain copy would lose the game's
// inverse tone transform. The fallback kernel has no neighbourhood reads.
inline constexpr const char *source = R"MSL(
#include <metal_stdlib>
using namespace metal;
kernel void inverseOnly(texture2d<float,access::read> input [[texture(0)]],
                        texture2d<float,access::write> output [[texture(2)]],
                        uint2 pos [[thread_position_in_grid]]) {
    if (any(pos >= uint2(output.get_width(), output.get_height()))) return;
    float3 compressed = max(input.read(pos).rgb, 0.f);
    float denominator = max(1.f - max3(compressed.x,compressed.y,compressed.z), 1.f/65504.f);
    float3 linear = min(compressed / denominator, float3(65024.f,65024.f,64512.f));
    output.write(float4(linear,1.f),pos);
}
kernel void unchangedColor(texture2d<float,access::read> input [[texture(0)]],
                           texture2d<float,access::write> output [[texture(1)]],
                           uint2 pos [[thread_position_in_grid]]) {
    if (any(pos >= uint2(output.get_width(),output.get_height()))) return;
    output.write(input.read(pos),pos);
}
)MSL";

inline id<MTLComputePipelineState> kernel(id<MTLDevice> device, bool compressed) {
    static std::mutex gate;
    static id<MTLComputePipelineState> states[2];
    std::lock_guard<std::mutex> guard(gate);
    unsigned i=compressed ? 1 : 0;
    if (states[i] && states[i].device==device) return states[i];
    NSError *error=nil;
    auto library=[device newLibraryWithSource:@(source) options:nil error:&error];
    auto fn=[library newFunctionWithName:compressed ? @"inverseOnly" : @"unchangedColor"];
    states[i]=fn ? [device newComputePipelineStateWithFunction:fn error:&error] : nil;
    if (!states[i]) NSLog(@"[BG3 MetalFX] Color-only fallback unavailable: %@",error);
    return states[i];
}

inline bool matches(id<MTLTexture> input,id<MTLTexture> output,bool compressed) {
    if (!input || !output || input==output || input.device!=output.device ||
        input.width!=output.width || input.height!=output.height ||
        input.textureType!=MTLTextureType2D || output.textureType!=MTLTextureType2D ||
        input.sampleCount!=1 || output.sampleCount!=1 || input.pixelFormat!=output.pixelFormat ||
        !(input.usage & MTLTextureUsageShaderRead) || !(output.usage & MTLTextureUsageShaderWrite)) return false;
    if (input.pixelFormat==MTLPixelFormatRG11B10Float) return true;
    return !compressed && (input.pixelFormat==MTLPixelFormatRGB10A2Unorm ||
            input.pixelFormat==MTLPixelFormatRGBA16Float || input.pixelFormat==MTLPixelFormatBGR10A2Unorm ||
            input.pixelFormat==MTLPixelFormatBGRA8Unorm || input.pixelFormat==MTLPixelFormatRGBA8Unorm);
}

} // namespace noSharpen
