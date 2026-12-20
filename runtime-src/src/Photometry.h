#pragma once
#import <Metal/Metal.h>
#include <atomic>
namespace photometry {
// Difference between the engine's antialiasing response and the current
// low-resolution frame. Only a scalar 16-pixel radiance field can be fed
// back. No prior CPU capture, reference image, resolution or scene constant.
inline std::atomic<float> amount{-1};
bool encode(id<MTLCommandBuffer>, id<MTLTexture> raw, id<MTLTexture> aa, id<MTLTexture> __strong &result,
            bool apply);
}
