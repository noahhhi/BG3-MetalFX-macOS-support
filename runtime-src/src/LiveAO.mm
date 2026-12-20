// BG3 macOS 4.1.1.7854485. Both SSAO blur draws can see the last direction
// written to the same dynamic constant buffer on unified memory. The engine
// intends X -> Y (see upstream/features/ssao-blur-fix). Here the intervention
// is local to one draw and remains independent of the upstream binary patch.
#import "LiveAO.h"
#import "features/metal-hooks/MetalHooksInternal.h"
#import <objc/runtime.h>
#include <atomic>
#include <cmath>
#include <cstring>
#include <mutex>

namespace {
using namespace metalhooks;
enum class Pass { Join, Blur };
enum class Phase { Empty, Joined, First, Paired, Rejected };
struct Delta {
    float x, y;
};
struct alignas(8) Blur {
    Delta uv;
    uint8_t padding[8];
};
static_assert(sizeof(Blur) == 16 && offsetof(Blur, uv) == 0);
constexpr auto format = MTLPixelFormatRGB10A2Unorm;
std::atomic<bool> requested{false};
char pipelineKey, frameKey;
} // namespace

// A new pipeline or render size must demonstrate one complete native V -> V
// sequence before any replacement. The producer/consumer edges are checked
// all over again on each draw. Pipeline evidence never retains its textures.
@interface BG3AOLayout : NSObject {
  @public
    Pass pass;
    bool verified;
    std::atomic<uint64_t> duplicateSize;
}
@end
@implementation BG3AOLayout
@end

@interface BG3AOFrame : NSObject {
  @public
    std::mutex mutex;
    bool on;
    Phase phase;
    NSUInteger width, height, joins, draws, changed, restored, skipped;
    uint64_t generation;
    __weak id<MTLTexture> expected;
    BG3AOLayout *blurLayout;
    Delta first, firstAfter, second;
    NSString *reason;
}
@end
@implementation BG3AOFrame
@end

namespace liveAO {
namespace {
bool textureBinding(id<MTLBinding> b, NSString *name, MTLTextureType type) {
    if (b.type != MTLBindingTypeTexture || ![b.name isEqual:name])
        return false;
    auto t = (id<MTLTextureBinding>)b;
    return t.textureType == type && t.textureDataType == MTLDataTypeFloat && !t.depthTexture &&
           t.access == MTLBindingAccessReadOnly;
}

bool blurBinding(id<MTLBinding> b) {
    if (b.type != MTLBindingTypeBuffer || ![b.name isEqual:@"blur"] || b.access != MTLBindingAccessReadOnly)
        return false;
    auto c = (id<MTLBufferBinding>)b;
    if (c.bufferDataSize != sizeof(Blur) || c.bufferDataType != MTLDataTypeStruct)
        return false;
    MTLStructMember *member = [c.bufferStructType memberByName:@"DeltaUV"];
    return member && member.offset == 0 && member.dataType == MTLDataTypeFloat2;
}

bool validLayout(Pass pass, MTLRenderPipelineReflection *reflection) {
    bool source = false, secondary = false;
    for (id<MTLBinding> b in reflection.fragmentBindings) {
        if (!b.used)
            continue;
        if (b.type == MTLBindingTypeTexture && b.index == 0)
            source =
                textureBinding(b, pass == Pass::Join ? @"DepthTexture" : @"AODepthTexture", MTLTextureType2D);
        if (pass == Pass::Join && b.type == MTLBindingTypeTexture && b.index == 1)
            secondary = textureBinding(b, @"AOTexture", MTLTextureType2DArray);
        if (pass == Pass::Blur && b.type == MTLBindingTypeBuffer && b.index == 0)
            secondary = blurBinding(b);
    }
    return source && secondary;
}

bool texture(id<MTLTexture> t, MTLPixelFormat pixelFormat, NSUInteger width, NSUInteger height,
             NSUInteger layers = 1) {
    return t && t.textureType == (layers == 1 ? MTLTextureType2D : MTLTextureType2DArray) &&
           t.pixelFormat == pixelFormat && t.width == width && t.height == height &&
           t.arrayLength == layers && t.mipmapLevelCount == 1 && t.sampleCount == 1 && !t.framebufferOnly &&
           t.storageMode != MTLStorageModeMemoryless;
}

// Two distinct texture objects count as the same image only for exact views
// of the same subresource. A matching size, heap or address is insufficient.
id<MTLTexture> owner(id<MTLTexture> t) {
    for (unsigned i = 0; t && i < 4; ++i) {
        id<MTLTexture> parent = t.parentTexture;
        if (!parent)
            return t;
        if (t.parentRelativeLevel || t.parentRelativeSlice || parent.pixelFormat != t.pixelFormat)
            return nil;
        t = parent;
    }
    return nil;
}

bool fullDraw(BG3MFXEncoderState *s, NSUInteger w, NSUInteger h) {
    return w >= 256 && h >= 128 && w <= 8192 && h <= 8192 && s->buffer.retainedReferences &&
           s->bufferGeneration && s->hasViewport && !s->viewport.originX && !s->viewport.originY &&
           s->viewport.width == w && s->viewport.height == h &&
           (!s->hasScissor ||
            (!s->scissor.x && !s->scissor.y && s->scissor.width == w && s->scissor.height == h)) &&
           texture(s->colorTarget, format, w, h);
}

bool horizontal(Delta d, NSUInteger w) {
    return d.y == 0.f && std::isfinite(d.x) && std::fabs(d.x * float(w) - 1.f) < 1.e-5f;
}

bool vertical(Delta d, NSUInteger h) {
    return d.x == 0.f && std::isfinite(d.y) && std::fabs(d.y * float(h) - 1.f) < 1.e-5f;
}

bool reject(BG3AOFrame *f, NSString *why) {
    if (f->phase != Phase::Rejected)
        f->reason = why;
    f->phase = Phase::Rejected;
    f->expected = nil;
    ++f->skipped;
    return false;
}

// Only a real join producer can arm the first blur. The second blur must
// consume the first blur's output, within this same command buffer.
bool inspect(id enc, BG3MFXEncoderState *s, BG3AOFrame *f, Blur &originalValue) {
    BG3AOLayout *layout = objc_getAssociatedObject(s->pipeline, &pipelineKey);
    if (!layout || !layout->verified)
        return reject(f, @"reflection");
    const auto w = s->colorTarget.width, h = s->colorTarget.height;
    if (!fullDraw(s, w, h))
        return reject(f, @"target-or-viewport");
    id<MTLTexture> source = s->textures[0], dst = owner(s->colorTarget);
    if (layout->pass == Pass::Join) {
        ++f->joins;
        if (f->phase != Phase::Empty || !dst || !texture(source, MTLPixelFormatR32Float, w, h) ||
            !texture(s->textures[1], MTLPixelFormatR8Unorm, (w + 1) / 2, (h + 1) / 2, 4))
            return reject(f, @"reinterleave");
        f->width = w;
        f->height = h;
        f->expected = dst;
        f->generation = s->bufferGeneration;
        f->phase = Phase::Joined;
        return false;
    }

    ++f->draws;
    if ((f->phase != Phase::Joined && f->phase != Phase::First) || f->generation != s->bufferGeneration ||
        f->width != w || f->height != h)
        return reject(f, @"sequence");
    id<MTLTexture> input = owner(source);
    if (!dst || !input || input == dst || !texture(source, format, w, h) || input != f->expected)
        return reject(f, @"producer");
    const auto &slot = s->constants[StageFragment][0];
    if (slot.hasBytes && slot.length != sizeof(Blur))
        return reject(f, @"byte-binding");
    NSData *bytes = constantBytes(enc, StageFragment, 0, sizeof(Blur));
    if (bytes.length != sizeof(Blur))
        return reject(f, @"unreadable-direction");
    memcpy(&originalValue, bytes.bytes, sizeof(Blur));
    const Delta d = originalValue.uv;
    const bool x = horizontal(d, w), y = vertical(d, h);
    if (!x && !y)
        return reject(f, @"unexpected-direction");
    const uint64_t size = (uint64_t(h) << 32) | w;
    if (f->phase == Phase::First) {
        if (layout != f->blurLayout || !y) {
            f->blurLayout->duplicateSize.store(0);
            return reject(f, @"second-pass");
        }
        f->second = d;
        f->phase = Phase::Paired;
        f->expected = nil;
        layout->duplicateSize.store(vertical(f->first, h) ? size : 0);
        return false;
    }
    f->blurLayout = layout;
    f->expected = dst;
    f->first = f->firstAfter = d;
    f->phase = Phase::First;
    if (x || !f->on)
        return false;
    // Consume the previous witness. A missing or rejected second draw cannot
    // leave this pair armed for another frame.
    if (layout->duplicateSize.exchange(0) != size) {
        f->reason = @"observing-native-pair";
        return false;
    }
    return true;
}
} // namespace

bool wants(NSString *fragment) {
    return [fragment isEqual:@"PPSAO_Reinterleave_PS"] || [fragment isEqual:@"PPSAO_Blur_PS"];
}

void reflect(NSString *fragment, id pipeline, MTLRenderPipelineReflection *reflection) {
    if (!pipeline || !wants(fragment))
        return;
    auto layout = [BG3AOLayout new];
    layout->pass = [fragment isEqual:@"PPSAO_Blur_PS"] ? Pass::Blur : Pass::Join;
    layout->verified = validLayout(layout->pass, reflection);
    layout->duplicateSize.store(0);
    objc_setAssociatedObject(pipeline, &pipelineKey, layout, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

void configure(bool on) {
    requested.store(on);
}
bool enabled() {
    return requested.load();
}

void begin(id<MTLCommandBuffer> buffer) {
    if (!buffer)
        return;
    BG3AOFrame *frame = nil;
    const bool on = enabled();
    if (on)
        frame = [BG3AOFrame new];
    if (frame)
        frame->on = on;
    objc_setAssociatedObject(buffer, &frameKey, frame, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

void draw(id enc, BG3MFXEncoderState *s, void (^forward)(void)) {
    BG3AOFrame *f = s && s->buffer ? objc_getAssociatedObject(s->buffer, &frameKey) : nil;
    if (!f) {
        forward();
        return;
    }
    Blur value{};
    bool change;
    {
        std::lock_guard<std::mutex> lock(f->mutex);
        change = inspect(enc, s, f, value);
    }
    if (!change) {
        forward();
        return;
    }

    // Call the underlying setters, not the observer layer. Its binding table
    // must continue to describe exactly the engine's original state.
    const ConstantBinding saved = s->constants[StageFragment][0];
    id<MTLBuffer> originalBuffer = saved.buffer;
    Blur replacement = value;
    replacement.uv = {1.f / float(f->width), 0.f};
    using SetBytes = void (*)(id, SEL, const void *, NSUInteger, NSUInteger);
    using SetBuffer = void (*)(id, SEL, id<MTLBuffer>, NSUInteger, NSUInteger);
    const SEL bytes = @selector(setFragmentBytes:length:atIndex:);
    const SEL bind = @selector(setFragmentBuffer:offset:atIndex:);
    const auto setBytes = reinterpret_cast<SetBytes>(originalOrCurrent(enc, bytes));
    const auto setBuffer = reinterpret_cast<SetBuffer>(originalOrCurrent(enc, bind));
    if (!setBytes || (!saved.hasBytes && (!originalBuffer || !setBuffer))) {
        {
            std::lock_guard<std::mutex> lock(f->mutex);
            reject(f, @"restore-unavailable");
        }
        forward();
        return;
    }
    setBytes(enc, bytes, &replacement, sizeof(replacement), 0);
    @try {
        forward();
    } @finally {
        if (saved.hasBytes)
            setBytes(enc, bytes, &value, sizeof(value), 0);
        else
            setBuffer(enc, bind, originalBuffer, saved.offset, 0);
        std::lock_guard<std::mutex> lock(f->mutex);
        f->firstAfter = replacement.uv;
        ++f->changed;
        ++f->restored;
    }
}

bool corrected(id<MTLCommandBuffer> buffer) {
    BG3AOFrame *f = buffer ? objc_getAssociatedObject(buffer, &frameKey) : nil;
    if (!f)
        return false;
    std::lock_guard<std::mutex> lock(f->mutex);
    return f->on && f->phase == Phase::Paired && f->joins == 1 && f->draws == 2 && f->changed == 1 &&
           f->restored == 1 && !f->skipped && horizontal(f->firstAfter, f->width) &&
           vertical(f->second, f->height);
}
} // namespace liveAO
