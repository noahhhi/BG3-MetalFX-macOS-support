#pragma once
#import <Metal/Metal.h>

@class BG3MFXEncoderState;

// An opt-in correction at the Metal draw boundary. No game resource or game
// instruction is changed. The controller must be idle when changing policy.
namespace liveAO {
bool wants(NSString *fragment);
void reflect(NSString *fragment, id pipeline, MTLRenderPipelineReflection *reflection);
void configure(bool on);
bool enabled();
bool corrected(id<MTLCommandBuffer> buffer);
void begin(id<MTLCommandBuffer> buffer);
void draw(id encoder, BG3MFXEncoderState *state, void (^forward)(void));
} // namespace liveAO
