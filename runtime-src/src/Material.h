#pragma once
#import <Metal/Metal.h>
#include <atomic>
@class BG3MFXEncoderState;
namespace material {
struct Binding {
    uint16_t indexOffset = 0xffff;
    uint8_t wrap = 0xff;
    bool fine = false;
    bool fur = false;
    bool valid() const { return indexOffset != 0xffff || wrap != 0xff; }
};
void initialize(id<MTLDevice>);
MTLSamplerDescriptor *descriptor(id);
bool wants(NSString *fragment);
Binding reflect(NSString *name, MTLRenderPipelineReflection *);
void begin(id<MTLCommandBuffer>);
void present();
void invalidate();
bool matchesView(id<MTLTexture>);
bool requestedSize(id<MTLTexture> source, id<MTLTexture> dest);
void activeView(unsigned quality, uint64_t size, bool enabled);
void dimensions(id<MTLTexture>, id<MTLTexture>);
void draw(id encoder, BG3MFXEncoderState *, void (^forward)());
struct Tuning {
    float extra = 0;
    int channels = 0;
    bool protectFur = false;
};
void configure(Tuning);
Tuning tuning();
unsigned long depthSafePipelines();
}
