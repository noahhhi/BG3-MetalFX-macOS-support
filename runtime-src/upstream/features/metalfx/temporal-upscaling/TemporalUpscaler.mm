#import "features/metalfx/temporal-upscaling/TemporalUpscaler.h"
#import "common/gpu/GPUResources.h"
#include <algorithm>
#import "Stability.h"

#include <cmath>
#include <string_view>
namespace {
// A masked player library must use the matching, preprocessed fixed kernel.
// Fail the build instead of shipping an unbound ninth texture. The raw,
// development header still contains #ifdef branches for both kernel layouts.
constexpr std::string_view fixedSamples{kStabilityMSL};
constexpr bool fixedClass5 = fixedSamples.find("texture(8)") != std::string_view::npos &&
                             fixedSamples.find("#ifdef") == std::string_view::npos;
static_assert(fixedClass5, "Class-5 player requires the processed nine-texture sample kernel");
}

// Equal-size targets may be distinct views of one texture. Compare the
// underlying mip and slice, never a GPU address or a shared heap alone.
static bool sameSubresource(id<MTLTexture> a, id<MTLTexture> b) {
    if (a == b) return true;
    NSUInteger levelA = 0, levelB = 0, sliceA = 0, sliceB = 0;
    while (id<MTLTexture> p = a.parentTexture) {
        levelA += a.parentRelativeLevel;
        sliceA += a.parentRelativeSlice;
        a = p;
    }
    while (id<MTLTexture> p = b.parentTexture) {
        levelB += b.parentRelativeLevel;
        sliceB += b.parentRelativeSlice;
        b = p;
    }
    return a == b && levelA == levelB && sliceA == sliceB;
}

@implementation BG3MFXTemporalUpscaler {
    id<MTLDevice> _device;
    id<MTLComputePipelineState> _copyColor;
    BG3MFXPipeline *_scaler;
    BG3MFXTexturePool *_aliasedScene;
    NSUInteger _inputWidth, _inputHeight, _outputWidth, _outputHeight;
    NSLock *_lock;
    id<MTLComputePipelineState> _stabilize, _samplePipeline;
    id<MTLTexture> _integral;
    id<MTLTexture> _emptyClass5;
    BOOL _samplesDisabled;
    id<MTLTexture> _guard[2];
    unsigned _previous;
    BOOL _validHistory, _guardDisabled;
    id<MTLCommandQueue> _lastQueue;
}

- (instancetype)initWithDevice:(id<MTLDevice>)device inputWidth:(NSUInteger)width
                    inputHeight:(NSUInteger)height outputWidth:(NSUInteger)outputWidth
                   outputHeight:(NSUInteger)outputHeight
                          error:(NSError **)error {
    if (!(self = [super init])) return nil;
    // Inputs may be output-sized (a plain 1:1 scaler).
    bool smaller = outputWidth >= width && outputHeight >= height;
    if (!device || !width || !height || !smaller ||
        (double)outputWidth / width > 3.0 || (double)outputHeight / height > 3.0) {
        if (error) *error = [NSError errorWithDomain:@"BG3MFXTemporalUpscaler" code:1
            userInfo:@{NSLocalizedDescriptionKey:@"Unsupported temporal input or output dimensions."}];
        return nil;
    }
    _device = device; _inputWidth = width; _inputHeight = height;
    _outputWidth = outputWidth; _outputHeight = outputHeight; _lock = [NSLock new];

    // PPTAA's Current input is linear HDR. FSR_Tonemap compresses it later,
    // before native FSR; both MetalFX modes take color before it. Preserve
    // HDR at both ends of Temporal for native tone mapping and UI composition.
    // MetalFX reads BG3's RG11B10 color and D32S8 depth directly and writes
    // RG11B10. This kernel copies the output when BG3's destination lacks
    // MetalFX's output usage.
    NSString *source = @"#include <metal_stdlib>\nusing namespace metal;\n"
        "kernel void BG3MFXCopyTemporalColor(texture2d<float,access::read> src [[texture(0)]], "
        "texture2d<float,access::write> dst [[texture(1)]], uint2 p [[thread_position_in_grid]]) {"
        "if(any(p>=uint2(dst.get_width(),dst.get_height()))) return;"
        "float3 c=max(src.read(p).rgb,0.0);"
        "dst.write(float4(c,1.0),p);}\n";
    id<MTLLibrary> library = [device newLibraryWithSource:source options:nil error:error];
    if (!library) return nil;
    _copyColor = [device newComputePipelineStateWithFunction:[library newFunctionWithName:@"BG3MFXCopyTemporalColor"] error:error];
    if (!_copyColor) return nil;
    _scaler = [[BG3MFXPipeline alloc] initWithDevice:device mode:BG3MFXScalingModeTemporal
        colorProcessingMode:MTLFXSpatialScalerColorProcessingModeHDR inputWidth:width inputHeight:height
        outputWidth:outputWidth outputHeight:outputHeight colorFormat:MTLPixelFormatRG11B10Float
        depthFormat:MTLPixelFormatDepth32Float_Stencil8 motionFormat:MTLPixelFormatRG16Float
        outputFormat:MTLPixelFormatRG11B10Float error:error];
    return _scaler ? self : nil;
}

- (BOOL)usesMetal4 { return _scaler.usesMetal4; }
- (NSUInteger)outputHeight { return _outputHeight; }
- (BOOL)matchesOutputOfTexture:(id<MTLTexture>)target {
    return target.device == _device && target.width == _outputWidth && target.height == _outputHeight;
}
- (void (^)(NSError *))gpuFailureHandler { return _scaler.gpuFailureHandler; }
- (void)setGpuFailureHandler:(void (^)(NSError *))handler { _scaler.gpuFailureHandler=handler; }

- (BOOL)prepareStability {
    if (_guard[0] && _guard[1] && _stabilize)
        return YES;
    if (!_stabilize) {
        NSError *error = nil;
        auto lib = [_device newLibraryWithSource:@(kStabilityMSL) options:nil error:&error];
        auto fn = [lib newFunctionWithName:@"preserveDetail"];
        _stabilize = fn ? [_device newComputePipelineStateWithFunction:fn error:&error] : nil;
        if (!_stabilize) {
            fprintf(stderr, "[BG3 MetalFX] Stabilization unavailable: %s\n",
                    error.localizedDescription.UTF8String);
            return NO;
        }
    }
    auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                   width:_outputWidth
                                                                  height:_outputHeight
                                                               mipmapped:NO];
    desc.storageMode = MTLStorageModePrivate;
    desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    for (int i = 0; i != 2; i++)
        _guard[i] = [_device newTextureWithDescriptor:desc];
    _validHistory = NO;
    return _guard[0] && _guard[1];
}

// Compiled only on first opt-in. When a live set is present its pipeline
// was already compiled and checked together with the other kernels.
- (BOOL)prepareSamples {
    if (_device.readWriteTextureSupport < MTLReadWriteTextureTier2)
        return NO;
    if (!_samplePipeline) {
        NSError *error = nil;
        auto lib = [_device newLibraryWithSource:@(kStabilityMSL) options:nil error:&error];
        auto fn = [lib newFunctionWithName:@"preserveSamples"];
        _samplePipeline = fn ? [_device newComputePipelineStateWithFunction:fn error:&error] : nil;
        if (!_samplePipeline || _samplePipeline.maxTotalThreadsPerThreadgroup < 64)
            return NO;
    }
    if (!_integral) {
        auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                       width:_outputWidth
                                                                      height:_outputHeight
                                                                   mipmapped:NO];
        desc.storageMode = MTLStorageModePrivate;
        desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        _integral = [_device newTextureWithDescriptor:desc];
        _validHistory = NO;
    }
    return _integral != nil;
}

- (BOOL)encodeColor:(id<MTLTexture>)color deviceDepth:(id<MTLTexture>)deviceDepth
             motion:(id<MTLTexture>)motion parameters:(BG3MFXFrameParameters)parameters
        destination:(id<MTLTexture>)destination commandBuffer:(id<MTLCommandBuffer>)buffer
              error:(NSError **)error {
    return [self encodeColor:color deviceDepth:deviceDepth motion:motion parameters:parameters
                 destination:destination commandBuffer:buffer classMask:nil error:error];
}
- (BOOL)encodeColor:(id<MTLTexture>)color deviceDepth:(id<MTLTexture>)deviceDepth
             motion:(id<MTLTexture>)motion parameters:(BG3MFXFrameParameters)parameters
        destination:(id<MTLTexture>)destination commandBuffer:(id<MTLCommandBuffer>)buffer
          classMask:(id<MTLTexture>)mask error:(NSError **)error {
    BOOL valid = color && deviceDepth && motion && destination && buffer &&
        buffer.device == _device && buffer.status == MTLCommandBufferStatusNotEnqueued && buffer.retainedReferences &&
        color.device == _device && deviceDepth.device == _device && motion.device == _device && destination.device == _device &&
        color.width == _inputWidth && color.height == _inputHeight && color.pixelFormat == MTLPixelFormatRG11B10Float &&
        deviceDepth.width == _inputWidth && deviceDepth.height == _inputHeight &&
        deviceDepth.pixelFormat == MTLPixelFormatDepth32Float_Stencil8 &&
        motion.width == _inputWidth && motion.height == _inputHeight && motion.pixelFormat == MTLPixelFormatRG16Float &&
        destination.width == _outputWidth && destination.height == _outputHeight &&
        destination.pixelFormat == MTLPixelFormatRG11B10Float &&
        color.textureType == MTLTextureType2D && deviceDepth.textureType == MTLTextureType2D &&
        motion.textureType == MTLTextureType2D && destination.textureType == MTLTextureType2D &&
        color.sampleCount == 1 && deviceDepth.sampleCount == 1 && motion.sampleCount == 1 && destination.sampleCount == 1 &&
        (color.usage & MTLTextureUsageShaderRead) && (deviceDepth.usage & MTLTextureUsageShaderRead) &&
        (motion.usage & MTLTextureUsageShaderRead) && (destination.usage & MTLTextureUsageShaderWrite) &&
        !color.framebufferOnly && !deviceDepth.framebufferOnly && !motion.framebufferOnly && !destination.framebufferOnly &&
        color.storageMode != MTLStorageModeMemoryless && deviceDepth.storageMode != MTLStorageModeMemoryless &&
        motion.storageMode != MTLStorageModeMemoryless && destination.storageMode != MTLStorageModeMemoryless &&
        color.hazardTrackingMode != MTLHazardTrackingModeUntracked &&
        deviceDepth.hazardTrackingMode != MTLHazardTrackingModeUntracked &&
        motion.hazardTrackingMode != MTLHazardTrackingModeUntracked &&
        destination.hazardTrackingMode != MTLHazardTrackingModeUntracked &&
        std::isfinite(parameters.jitterX) && std::isfinite(parameters.jitterY) &&
        std::isfinite(parameters.motionScaleX) && std::isfinite(parameters.motionScaleY) &&
        parameters.motionScaleX != 0 && parameters.motionScaleY != 0;
    if (!valid) {
        if (error) *error = [NSError errorWithDomain:@"BG3MFXTemporalUpscaler" code:2
            userInfo:@{NSLocalizedDescriptionKey:@"BG3 temporal color, depth, motion, or output resources do not match the validated MetalFX path."}];
        [self resetHistory];
        return NO;
    }

    [_lock lock];
    id<MTLComputeCommandEncoder> encoder = nil;
    {
        // Write straight into BG3's destination when it allows MetalFX's output
        // usage; otherwise use a pooled output and one copy.
        MTLTextureUsage required = _scaler.outputTextureUsage;
        float strength = bg3Stability.load(std::memory_order_relaxed);
        float resolve = bg3ResolveWeight.load(std::memory_order_relaxed);
        if (!std::isfinite(resolve))
            resolve = 0;
        // With exact 1:1 sizing the game may recycle the source as the
        // final target. Keep MetalFX and the history kernel out-of-place.
        // A pooled blit preserves the packed HDR bits and stays on the same
        // command buffer without a CPU wait. Distinct textures cost nothing.
        _sourceAliased = _inputWidth == _outputWidth && _inputHeight == _outputHeight &&
                          sameSubresource(color, destination);
        if (_sourceAliased) {
            if (!_aliasedScene) {
                auto descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:color.pixelFormat
                          width:color.width height:color.height mipmapped:NO];
                descriptor.storageMode=MTLStorageModePrivate;
                descriptor.usage=MTLTextureUsageShaderRead;
                _aliasedScene=[[BG3MFXTexturePool alloc] initWithDevice:_device descriptor:descriptor];
            }
            id<MTLTexture> snapshot=[_aliasedScene acquire];
            if (!snapshot) goto encoderFailure;
            [_aliasedScene relinquish:snapshot afterCommandBuffer:buffer];
            id<MTLBlitCommandEncoder> blit=[buffer blitCommandEncoder];
            if (!blit) goto encoderFailure;
            [blit copyFromTexture:color sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
                       sourceSize:MTLSizeMake(color.width,color.height,1) toTexture:snapshot
                 destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0,0,0)];
            [blit endEncoding];
            color=snapshot;
        }
        resolve = std::clamp(resolve, 0.f, 1.f);
        if (_lastQueue && _lastQueue != buffer.commandQueue) {
            [_scaler resetHistory];
            _guard[0] = _guard[1] = nil;
            _integral = nil;
            _validHistory = NO;
        }
        _lastQueue = buffer.commandQueue;
        _appliedClass5 = NO;
        const bool class5Requested = true;
        id<MTLTexture> class5 = nil;
        if (class5Requested && resolve > 0) {
            if (mask && mask.device == _device && mask.textureType == MTLTextureType2D &&
                mask.pixelFormat == MTLPixelFormatR8Unorm && mask.width == _inputWidth &&
                mask.height == _inputHeight && mask.sampleCount == 1 && mask.arrayLength == 1 &&
                mask.mipmapLevelCount == 1 && (mask.usage & MTLTextureUsageShaderRead) &&
                mask.storageMode != MTLStorageModeMemoryless && !mask.framebufferOnly &&
                mask.hazardTrackingMode != MTLHazardTrackingModeUntracked)
                class5 = mask;
            if (!class5 && !_emptyClass5) {
                auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                                                               width:1 height:1 mipmapped:NO];
                desc.storageMode = MTLStorageModeShared;
                desc.usage = MTLTextureUsageShaderRead;
                _emptyClass5 = [_device newTextureWithDescriptor:desc];
                const uint8_t off = 0;
                [_emptyClass5 replaceRegion:MTLRegionMake2D(0,0,1,1) mipmapLevel:0 withBytes:&off bytesPerRow:1];
            }
            if (!class5) class5 = _emptyClass5;
            if (!class5) resolve = 0;
        }
        if (resolve > 0 && !_guardDisabled && !_samplesDisabled && ![self prepareSamples]) {
            _samplesDisabled = YES;
            fprintf(stderr, "[BG3 MetalFX] Optional sample integration unavailable.\n");
        }
        if (_samplesDisabled || _guardDisabled)
            resolve = 0;
        BOOL stabilize = (strength > 0 || resolve > 0) && !_guardDisabled;
        if (stabilize && ![self prepareStability]) {
            _guard[0] = _guard[1] = nil;
            _guardDisabled = YES;
            _validHistory = NO;
            stabilize = NO;
            resolve = 0;
            fprintf(stderr, "[BG3 MetalFX] Disabling optional stabilization on this scaler.\n");
        }
        if (!resolve)
            _integral = nil;
        if (!stabilize) {
            _guard[0] = _guard[1] = nil;
            _validHistory = NO;
        }
        // A new integration weight must not inherit an old integral. A
        // queue change also allocates disjoint textures above because work
        // from the previous queue may still be running.
        if (resolve != _appliedResolve || (resolve > 0 && strength != _appliedStability)) {
            [_scaler resetHistory];
            _validHistory = NO;
        }
        _appliedResolve = resolve;
        _appliedStability = stabilize ? strength : 0;
        BOOL direct = !stabilize && (destination.usage & required) == required;
        _directOutput = direct;
        BG3MFXFrame *frame = [_scaler encodeColor:color depth:deviceDepth motion:motion parameters:parameters
            output:direct ? destination : nil commandBuffer:buffer error:error];
        if (!frame) { [_lock unlock]; return NO; }
        if (!direct) {
            encoder = [buffer computeCommandEncoder];
            if (!encoder) goto encoderFailure;
            [encoder setComputePipelineState:resolve > 0 ? _samplePipeline
                                             : stabilize ? _stabilize
                                                         : _copyColor];
            if (stabilize) {
                const bool reset =
                    _scaler.effectiveReset || !_validHistory || _lastQueue != buffer.commandQueue;
                struct Tuning {
                    float mx, my, weight;
                    uint32_t reset;
                } tune = {parameters.motionScaleX * float(_outputWidth) / _inputWidth,
                          parameters.motionScaleY * float(_outputHeight) / _inputHeight, strength,
                          reset ? 1u : 0u};
                [encoder setTexture:deviceDepth atIndex:2];
                [encoder setTexture:motion atIndex:3];
                [encoder setTexture:_guard[_previous] atIndex:4];
                [encoder setTexture:_guard[_previous ^ 1] atIndex:5];
                if (resolve > 0) {
                    struct SampleTuning {
                        Tuning stability;
                        float jitterX, jitterY, resolve, maxSpeed;
                    } sample = {tune, parameters.jitterX, parameters.jitterY, resolve, .055f};
                    static_assert(sizeof(Tuning) == 16 && sizeof(SampleTuning) == 32);
                    [encoder setTexture:color atIndex:6];
                    [encoder setTexture:_integral atIndex:7];
                    if (class5Requested) {
                        [encoder setTexture:class5 atIndex:8];
                        _appliedClass5 = (class5 == mask && mask != nil);
                    }
                    [encoder setBytes:&sample length:sizeof(sample) atIndex:0];
                } else {
                    [encoder setBytes:&tune length:sizeof(tune) atIndex:0];
                }
            }
            [encoder setTexture:frame.rendered atIndex:0]; [encoder setTexture:destination atIndex:1];
            [encoder dispatchThreads:MTLSizeMake(_outputWidth,_outputHeight,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
            [encoder endEncoding];
        }
        _validHistory = stabilize;
        if (stabilize) {
            _previous ^= 1;
            _lastQueue = buffer.commandQueue;
        }
        BG3MFXTemporalUpscaler *keepAlive = self;
        [buffer addCompletedHandler:^(id<MTLCommandBuffer>) { (void)keepAlive; (void)frame; }];
    }
    [_lock unlock];
    return YES;

encoderFailure:
    if (error) *error = [NSError errorWithDomain:@"BG3MFXTemporalUpscaler" code:4
        userInfo:@{NSLocalizedDescriptionKey:@"Could not create a Metal encoder for temporal upscaling."}];
    [_scaler resetHistory];
    [_lock unlock];
    return NO;
}

- (BOOL)effectiveReset {
    return _scaler.effectiveReset;
}
- (NSUInteger)historyEpoch {
    return _scaler.historyEpoch;
}
- (NSUInteger)scalerID {
    return _scaler.scalerID;
}
- (void)resetHistory {
    [_lock lock];
    [_scaler resetHistory];
    [_lock unlock];
}

- (void)releaseIdleResources {
    [_lock lock];
    _guard[0] = _guard[1] = nil;
    _integral = nil;
    _aliasedScene = nil;
    _lastQueue = nil;
    _validHistory = NO;
    [_scaler resetHistory];
    [_scaler releaseIdleResources];
    [_lock unlock];
}
@end
