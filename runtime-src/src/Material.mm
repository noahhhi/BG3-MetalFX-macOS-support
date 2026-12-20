// Local, draw-scoped texture LOD correction. Never write a game resource.
// A virtual page lookup and the final physical-cache filter need compatible
// gradients. Only use the verified, reflected single-tileset layout.
#include "Material.h"
#include "ScalePolicy.h"
#import "Photometry.h"
#import "features/metal-hooks/MetalHooksInternal.h"
#import "features/metalfx/MetalFX.h"
#import <objc/runtime.h>
#include <cmath>
#include <cstring>
#include <algorithm>
#include <array>
#include <mutex>
#include <map>

@interface BG3LabTilePage : NSObject {
  @public
    id<MTLBuffer> shadow;
    __weak id<MTLBuffer> source;
    NSUInteger offset;
    std::array<unsigned char, 8192> populated;
}
@end
@implementation BG3LabTilePage
@end
namespace material {
using namespace metalhooks;
static char samplerKey, cacheKey, pageKey;
static std::atomic<uint64_t> shape{0};
static std::atomic<float> extra{0};
static std::atomic<int> flags{0};
static std::atomic<bool> protectFur{false};
static std::atomic<uint64_t> presented{0}, observed{0}, viewSize{0}, lastView{0};
static std::atomic<unsigned> viewQuality{9};
void invalidate() {
    shape.store(0, std::memory_order_release);
}
void activeView(unsigned quality, uint64_t size, bool enabled) {
    if (!enabled || quality >= 4) {
        invalidate();
        viewQuality = 9;
        return;
    }
    auto oldQuality = viewQuality.exchange(quality);
    auto oldSize = viewSize.exchange(size);
    if (oldQuality != quality || oldSize != size)
        invalidate();

    lastView = presented.load(std::memory_order_relaxed);
}
void present() {
    auto tick = ++presented;
    if (tick - observed.load() > 1 || tick - lastView.load() > 2)
        invalidate();
}
static std::atomic<unsigned long> tileChanges{0}, sampleChanges{0}, tileSkips{0}, eligible{0}, discovered{0},
    tested{0};
static std::atomic<float> lastBias{0}, lastGradient{0};
static std::atomic<unsigned> lastIndex{0};
static uint64_t dims(unsigned x, unsigned y, unsigned X, unsigned Y) {
    return uint64_t(x) | (uint64_t(y) << 16) | (uint64_t(X) << 32) | (uint64_t(Y) << 48);
}
static bool validDimensions(id<MTLTexture> source, id<MTLTexture> dest) {
    return source && dest && source.width && source.height && source.width <= dest.width &&
           source.height <= dest.height && dest.width <= 8192 && dest.height <= 8192;
}
static bool scaleFits(id<MTLTexture> source, id<MTLTexture> dest, double ratio) {
    return std::abs(source.width - dest.width / ratio) <= 2.1 &&
           std::abs(source.height - dest.height / ratio) <= 2.1;
}
// Before a new scaler has produced a frame, the active projection and the
// selected scale table can still confirm a deliberate render-ratio change.
// Do not publish a material binding or touch history at this point.
bool requestedSize(id<MTLTexture> source, id<MTLTexture> dest) {
    const auto q = viewQuality.load();
    const auto view = viewSize.load();
    if (q >= 4 || !validDimensions(source, dest) || source.width != uint32_t(view) ||
        source.height != uint32_t(view >> 32) || presented.load() - lastView.load() > 2)
        return false;
    const auto choice = activeSelection();
    if (q == 0 && choice.percent == 100)
        return source.width == dest.width && source.height == dest.height;
    return source.width < dest.width && source.height < dest.height &&
           scaleFits(source, dest, choice.factor(q));
}
void dimensions(id<MTLTexture> source, id<MTLTexture> dest) {
    // Do not treat an arbitrary full-size auxiliary target as a new main view.
    // At 1:1 we still need the view identity for stable temporal AA, even
    // though neither sampler bias nor VT gradient replacement is appropriate.
    if (!validDimensions(source, dest))
        return;
    unsigned q = viewQuality.load();
    if (q >= 4) {
        invalidate();
        return;
    }
    const auto choice = activeSelection();
    const bool atNative = q == 0 && choice.percent == 100;
    if (source.width == dest.width || source.height == dest.height || atNative) {
        const uint64_t view = viewSize.load(std::memory_order_acquire);
        if (!atNative || source.width != dest.width || source.height != dest.height ||
            source.width != uint32_t(view) || source.height != uint32_t(view >> 32))
            return;
    }
    if (!scaleFits(source, dest, choice.factor(q))) {
        invalidate();
        return;
    }
    shape.store(dims(source.width, source.height, dest.width, dest.height), std::memory_order_release);
    observed = presented.load();
}
bool matchesView(id<MTLTexture> source) {
    uint64_t size = shape.load(std::memory_order_acquire);
    uint64_t view = viewSize.load(std::memory_order_acquire);
    return source && size && uint32_t(view) == source.width && uint32_t(view >> 32) == source.height &&
           (size & 65535) == source.width && ((size >> 16) & 65535) == source.height;
}
void configure(Tuning v) {
    protectFur = v.protectFur;
    extra = v.extra;
    flags = v.channels;
}
Tuning tuning() {
    return {extra.load(), flags.load(), protectFur.load()};
}
// newSamplerStateWithDescriptor: transfers +1 to the game's caller.
// Forward that ownership untouched. ARC only borrows it for the descriptor.
using NewSampler = void *(*)(id, SEL, MTLSamplerDescriptor *);
static void *created(id device, SEL cmd, MTLSamplerDescriptor *desc) {
    auto f = reinterpret_cast<NewSampler>(original(device, cmd));
    void *raw = f(device, cmd, desc);
    if (raw && desc)
        objc_setAssociatedObject((__bridge id)raw, &samplerKey, [desc copy],
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return raw;
}
MTLSamplerDescriptor *descriptor(id state) {
    return objc_getAssociatedObject(state, &samplerKey);
}
void initialize(id<MTLDevice> device) {
    hook(device, "newSamplerStateWithDescriptor:", (IMP)created);
}
bool wants(NSString *name) {
    if ([name isEqual:@"Terrain_PS4"] || [name isEqual:@"TerrainPKEY_PS"])
        return true;
    return name && [name hasSuffix:@"_DEF_fragmentMain"] &&
           ([name hasPrefix:@"Shared_Base_"] || [name hasPrefix:@"Shared_Environment_"] ||
            [name hasPrefix:@"Shared_Characters_"] || [name hasPrefix:@"Shared_Terrain_"] ||
            [name hasPrefix:@"Shared_Rocks_"] || [name hasPrefix:@"Engine_Materials_"] ||
            [name hasPrefix:@"Shared_Atmosphere_"] || [name hasPrefix:@"Shared_InstancePaint_"]);
}
// These families share opacity or pixel-depth sampling with the depth and
// velocity passes. Biasing only the G-buffer sampler breaks that agreement.
// Match a full family boundary even if the driver gave us no reflection.
static bool depthFamily(NSString *name) {
    return [name hasPrefix:@"Shared_Characters_CHAR_Hair_"] ||
           [name hasPrefix:@"Shared_Characters_CHAR_Pubes_"] ||
           [name hasPrefix:@"Shared_Characters_CHAR_LashesShadow_"] ||
           [name hasPrefix:@"Shared_Characters_CHAR_Scalp_"];
}
static std::atomic<unsigned long> depthGuardByName{0}, depthGuardByReflection{0};
unsigned long depthSafePipelines() {
    return depthGuardByName.load(std::memory_order_relaxed)+depthGuardByReflection.load(std::memory_order_relaxed);
}
static Binding preserveDepthSampling(bool byName) {
    (byName ? depthGuardByName : depthGuardByReflection).fetch_add(1, std::memory_order_relaxed);
    // Clear both channels, including any sampler seen before a later hazard.
    return {};
}
Binding reflect(NSString *name, MTLRenderPipelineReflection *r) {
    Binding b{};
    if (!wants(name))
        return b;
    ++tested;
    if (depthFamily(name))
        return preserveDepthSampling(true);
    // A separate family: neither remove nor weaken the existing Hair,
    // Scalp or reflected depth guards. Only opt out of DEF overrides for
    // this material, leaving the DEP/VEL/DEPS resources entirely untouched.
    b.fur = [name hasPrefix:@"Shared_Characters_CHAR_ARM_Fur_HairShading_"];
    bool table = false;
    int slots = 0;
    NSUInteger offset = 0;
    b.fine = [name containsString:@"Hair"] || [name containsString:@"_Fur"] ||
             [name containsString:@"AlphaTest"] || [name containsString:@"Wind_"] ||
             [name containsString:@"Alphatest"] || [name containsString:@"Grass"];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    for (MTLArgument *a in r.fragmentArguments) {
        if (!a.active)
            continue;
        if (a.type == MTLArgumentTypeTexture && [a.name containsString:@"ID_Depth_Root_Alpha"])
            return preserveDepthSampling(false);
        if (a.type == MTLArgumentTypeBuffer && a.bufferDataType == MTLDataTypeStruct &&
            (a.index == 20 || [a.name isEqual:@"CB_MaterialConstants"])) {
            for (MTLStructMember *m in a.bufferStructType.members)
                if ([m.name containsString:@"PixelDepthOffset"])
                    return preserveDepthSampling(false);
        }
        if (a.type == MTLArgumentTypeSampler && a.index == 15 && [a.name isEqual:@"_DefaultWrapSampler"])
            b.wrap = 15;
        if (a.type != MTLArgumentTypeBuffer)
            continue;
        if (a.index == 25 && [a.name isEqual:@"VirtualTexture_TilesetDataBuffer"] &&
            a.bufferDataType == MTLDataTypeStruct && a.bufferDataSize == 128 &&
            a.bufferStructType.members.count == 1) {
            MTLStructMember *m = a.bufferStructType.members.firstObject;
            MTLArrayType *array = m.dataType == MTLDataTypeArray ? m.arrayType : nil;
            table = [m.name isEqual:@"data"] && m.offset == 0 && array.arrayLength == 2 &&
                    array.stride == 64 && array.elementType == MTLDataTypeFloat4x4;
        }
        if (a.index != 21 || a.bufferDataType != MTLDataTypeStruct || ![a.name isEqual:@"CB_EngineParams"])
            continue;
        for (MTLStructMember *member in a.bufferStructType.members)
            if ([member.name isEqual:@"VirtualTexture_TilesetDataIndex"]) {
                ++slots;
                if (member.dataType == MTLDataTypeUInt && member.offset + 4 <= a.bufferDataSize)
                    offset = member.offset;
                else
                    slots += 2;
            }
    }
#pragma clang diagnostic pop
    if (table && slots == 1 && offset < 4096)
        b.indexOffset = uint16_t(offset);
    if (b.valid())
        ++discovered;
    return b;
}
void begin(id<MTLCommandBuffer> cb) {
    if (objc_getAssociatedObject(cb, &pageKey))
        objc_setAssociatedObject(cb, &pageKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
static bool sane(float x) {
    return std::isfinite(x) && x >= 1 && x <= 16777216;
}
static bool patchTile(id enc, BG3MFXEncoderState *s, Binding b, float factor,
                      id<MTLBuffer> __strong &previous, NSUInteger &oldOffset) {
    auto &src = s->constants[StageFragment][25];
    auto &params = s->constants[StageFragment][21];
    const NSUInteger bytes = b.indexOffset + sizeof(uint32_t);
    if (src.hasBytes || !src.buffer || src.buffer.storageMode != MTLStorageModeShared ||
        !s->buffer.retainedReferences)
        return false;
    auto bounded = [](id<MTLBuffer> v, NSUInteger ofs, NSUInteger n) {
        return v && v.storageMode == MTLStorageModeShared && ofs <= v.length && n <= v.length - ofs &&
               v.contents;
    };
    const uint8_t *v = nullptr;
    NSData *owner = nil;
    if (params.hasBytes) {
        owner = s->bytes[@(StageFragment * EncoderSlots + 21)];
        if (owner.length >= bytes)
            v = (const uint8_t *)owner.bytes;
    } else if (bounded(params.buffer, params.offset, bytes))
        v = (const uint8_t *)params.buffer.contents + params.offset;
    if (!v)
        return false;
    uint32_t index;
    memcpy(&index, v + b.indexOffset, sizeof(index));
    if (index >= 8192 || !bounded(src.buffer, src.offset, (size_t(index) + 1) * 128))
        return false;
    const size_t byteIndex = 128ull * index;
    const auto *originalRow = (const uint8_t *)src.buffer.contents + src.offset + byteIndex;
    std::array<float, 32> row;
    memcpy(row.data(), originalRow, 128);
    if (!sane(row[2]) || !sane(row[3]) || !std::isfinite(row[4]) || row[4] <= 0 || row[4] > 16)
        return false;
    // Only fields contributing to page LOD/request and the matching cache gradients.
    // Do not scale page UV, layer, offsets, authored -0.5/floor rounding or clamps.
    row[2] *= factor;
    row[3] *= factor;
    row[4] *= factor;
    static std::mutex pageLock;
    std::lock_guard<std::mutex> tableHold(pageLock);
    auto *pages = (NSMutableDictionary *)objc_getAssociatedObject(s->buffer, &pageKey);
    if (!pages) {
        pages = [NSMutableDictionary new];
        objc_setAssociatedObject(s->buffer, &pageKey, pages, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    NSNumber *key = @(int(std::lround(65536.0 * factor)));
    BG3LabTilePage *page = pages[key];
    if (!page) {
        if (pages.count >= 3)
            return false;
        page = [BG3LabTilePage new];
        page->source = src.buffer;
        page->offset = src.offset;
        page->shadow = [s->buffer.device newBufferWithLength:8192 * 128 options:MTLResourceStorageModeShared];
        if (!page->shadow)
            return false;
        pages[key] = page;
    }
    if (page->source != src.buffer || page->offset != src.offset)
        return false;
    auto *dest = (uint8_t *)page->shadow.contents + byteIndex;
    if (!page->populated[index]) {
        memcpy(dest, row.data(), 128);
        page->populated[index] = 1;
    } else if (memcmp(dest, row.data(), 128))
        return false;
    previous = src.buffer;
    oldOffset = src.offset;
    SEL sel = @selector(setFragmentBuffer:offset:atIndex:);
    ((void (*)(id, SEL, id, NSUInteger, NSUInteger))original(enc, sel))(enc, sel, page->shadow, 0, 25);
    lastIndex = index;
    lastGradient = factor;
    ++tileChanges;
    return true;
}
// The 34–100% slider visits more than 20 quantized biases. Never let
// unrelated diagnostics exhaust the main-view range. Do not evict a sampler
// while an unretained command buffer could still be referring to it.
static bool cacheSlotAvailable(NSDictionary *map, int step) {
    if (step >= -100 && step < 0)
        return true;
    if (step >= 0 || step < -160)
        return false;
    unsigned experimental = 0;
    for (NSNumber *other in map)
        if (other.intValue < -100 && ++experimental >= 20)
            return false;
    return true;
}
static id<MTLSamplerState> biased(id<MTLSamplerState> source, float bias) {
    if (!source || std::lround(bias * 64) == 0)
        return nil;
    MTLSamplerDescriptor *d = descriptor(source);
    if (!d || d.compareFunction != MTLCompareFunctionNever || d.mipFilter != MTLSamplerMipFilterLinear ||
        !d.normalizedCoordinates || d.lodMaxClamp <= 0 || d.lodMinClamp > 0 || d.lodBias != 0)
        return nil;
    static std::mutex samplerLock;
    std::lock_guard<std::mutex> samplerHold(samplerLock);
    NSMutableDictionary *map = objc_getAssociatedObject(source, &cacheKey);
    NSNumber *key = @(int(std::lround(bias * 64)));
    if (map[key])
        return map[key];
    if (!map) {
        map = [NSMutableDictionary new];
        objc_setAssociatedObject(source, &cacheKey, map, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (!cacheSlotAvailable(map, key.intValue))
        return nil;
    MTLSamplerDescriptor *copy = [d copy];
    copy.lodBias = key.intValue / 64.f;
    auto sel = @selector(newSamplerStateWithDescriptor:);
    auto device = source.device;
    auto make = reinterpret_cast<NewSampler>(original(device, sel));
    if (!make)
        return nil;
    id result = (__bridge_transfer id)make(device, sel, copy);
    if (!result || result == source)
        return nil;
    map[key] = result;
    return result;
}
void draw(id enc, BG3MFXEncoderState *s, void (^forward)()) {
    int enable = flags.load(std::memory_order_relaxed);
    auto size = shape.load(std::memory_order_relaxed);
    auto view = viewSize.load(std::memory_order_acquire);
    if (!enable || !size || uint32_t(size) == uint32_t(size >> 32) || uint32_t(view) != (size & 65535) ||
        uint32_t(view >> 32) != ((size >> 16) & 65535) || !s || s->mode != 3 ||
        BG3MFXSelectedScalingMode() != 3 || !s->hasViewport || s->viewport.originX != 0 ||
        s->viewport.originY != 0 || s->viewport.width != (size & 65535) ||
        s->viewport.height != ((size >> 16) & 65535) ||
        s->colorTarget.pixelFormat != MTLPixelFormatRG16Float ||
        s->depthTarget.pixelFormat != MTLPixelFormatDepth32Float_Stencil8 ||
        (s->hasScissor && (s->scissor.x || s->scissor.y || s->scissor.width != s->viewport.width ||
                           s->scissor.height != s->viewport.height)) ||
        s->colorTarget.width != s->viewport.width || s->colorTarget.height != s->viewport.height) {
        forward();
        return;
    }
    ++eligible;
    auto b = s->materialBinding;
    if (b.fur && b.valid()) {
        if (protectFur.load(std::memory_order_relaxed)) {
            forward();
            return;
        }
    }
    float ratio = float(size & 65535) / float((size >> 32) & 65535);
    float bias = std::clamp(std::log2(ratio) + extra.load(std::memory_order_relaxed), -2.5f, 0.f);
    if (b.fine && (enable & 4)) {
        bias = std::max(bias, -.5f);
    }
    lastBias = bias;
    id<MTLBuffer> originalBuffer = nil;
    NSUInteger offset = 0;
    if ((enable & 1) && b.indexOffset != 0xffff &&
        !patchTile(enc, s, b, std::exp2(bias), originalBuffer, offset))
        ++tileSkips;
    SEL setter = @selector(setFragmentSamplerState:atIndex:);
    id saved = nil;
    if ((enable & 2) && b.wrap == 15) {
        id<MTLSamplerState> normal = s->materialSampler;
        id replacement = normal ? biased(normal, bias) : nil;
        if (replacement) {
            saved = normal;
            ((void (*)(id, SEL, id, NSUInteger))original(enc, setter))(enc, setter, replacement, 15);
            ++sampleChanges;
        }
    }
    forward();
    if (saved)
        ((void (*)(id, SEL, id, NSUInteger))original(enc, setter))(enc, setter, saved, 15);
    if (originalBuffer) {
        SEL sel = @selector(setFragmentBuffer:offset:atIndex:);
        ((void (*)(id, SEL, id, NSUInteger, NSUInteger))original(enc, sel))(enc, sel, originalBuffer, offset,
                                                                            25);
    }
}
}
