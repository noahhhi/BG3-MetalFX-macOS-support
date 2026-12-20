#pragma once
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#include <cmath>

// The game generates display-referred Rec.2020 PQ in a normalized ten-bit
// drawable. Preserve that encoding. Only --hdr asks for compositor mapping.
namespace hdrMapping {
struct Mastering {
    float low = .001f, high = 1000.f;
    bool valid = true;
};
inline bool explicitlyRequested(NSArray<NSString *> *arguments) {
    for (NSUInteger i = 1; i + 1 < arguments.count; ++i)
        if ([arguments[i] isEqual:@"-HDR"] && [arguments[i + 1] isEqual:@"YES"])
            return true;
    return false;
}
inline bool requested() {
    static const bool enabled = [NSBundle.mainBundle.bundleIdentifier isEqual:@"com.larian.bg3"] &&
                                explicitlyRequested(NSProcessInfo.processInfo.arguments);
    return enabled;
}
inline Mastering readMastering(NSString *filename) {
    Mastering m;
    NSError *error = nil;
    NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:filename error:&error];
    if (!attrs) {
        if ([error.domain isEqual:NSCocoaErrorDomain] &&
            (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError))
            return m;
        return {0, 0, false};
    }
    if (![attrs.fileType isEqual:NSFileTypeRegular] || attrs.fileSize > 1024 * 1024)
        return {0, 0, false};
    NSData *raw = [NSData dataWithContentsOfFile:filename];
    if (!raw.length || raw.length > 1024 * 1024)
        return {0, 0, false};
    NSString *xml = [[NSString alloc] initWithData:raw encoding:NSUTF8StringEncoding];
    if (!xml || [xml containsString:@"<!DOCTYPE"] || [xml containsString:@"<!ENTITY"])
        return {0, 0, false};
    NSXMLDocument *doc = [[NSXMLDocument alloc] initWithData:raw
                                                     options:NSXMLNodeLoadExternalEntitiesNever
                                                       error:nil];
    NSArray *nodes =
        [doc nodesForXPath:@"/save/region[@id='Config']/node[@id='root']/children/node[@id='ConfigEntry']"
                     error:nil];
    if (!nodes.count)
        return {0, 0, false};
    bool haveMin = false, haveMax = false;
    for (NSXMLElement *entry in nodes) {
        NSString *name = nil, *value = nil;
        for (NSXMLElement *a in [entry elementsForName:@"attribute"]) {
            NSString *key = [a attributeForName:@"id"].stringValue;
            if ([key isEqual:@"MapKey"])
                name = [a attributeForName:@"value"].stringValue;
            if ([key isEqual:@"Value"])
                value = [a attributeForName:@"value"].stringValue;
        }
        bool high = [name isEqual:@"HDRMaxNits"];
        if (!high && ![name isEqual:@"HDRMinNits"])
            continue;
        if (!value.length || (high ? haveMax : haveMin))
            return {0, 0, false};
        NSScanner *scanner = [NSScanner scannerWithString:value];
        scanner.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        float number = 0;
        if (![scanner scanFloat:&number] || !scanner.atEnd || !std::isfinite(number))
            return {0, 0, false};
        if (high) {
            m.high = number;
            haveMax = true;
        } else {
            m.low = number;
            haveMin = true;
        }
    }
    m.valid = m.low >= 0.f && m.low < 100.f && m.high > 100.f && m.high <= 10000.f;
    return m;
}
inline Mastering mastering() {
    // Read once for this launch. Never write the profile or system defaults.
    static const Mastering value = readMastering([NSHomeDirectory()
        stringByAppendingPathComponent:@"Documents/Larian Studios/Baldur's Gate 3/graphicSettings.lsx"]);
    return value;
}
inline bool matches(CAMetalLayer *layer, Mastering m) {
    return m.valid && layer.EDRMetadata && [layer.preferredDynamicRange isEqual:CADynamicRangeHigh] &&
           [layer.toneMapMode isEqual:CAToneMapModeIfSupported] &&
           std::abs(layer.contentsHeadroom - m.high / 100.) < .0001;
}
// Same high-only branch as the isolated high-PQ measurement. The game owns
// its PQ signal, and the system chooses how to display it. Adding HDR10
// metadata or forcing a tonemap mode changes direct-display eligibility.
inline bool ensureHighPQ(CAMetalLayer *layer, bool nativePQ, double requestedAt) {
    if (!NSThread.isMainThread || !layer || !requested()) return false;
    static char key;
    NSDictionary *ours=objc_getAssociatedObject(layer,&key);
    if (!nativePQ) {
        if(ours && [layer.preferredDynamicRange isEqual:CADynamicRangeHigh])
            layer.preferredDynamicRange=ours[@"range"];
        objc_setAssociatedObject(layer,&key,nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return false;
    }
    if(!layer.wantsExtendedDynamicRangeContent || layer.pixelFormat!=MTLPixelFormatBGR10A2Unorm ||
       layer.EDRMetadata || ![layer.toneMapMode isEqual:CAToneMapModeAutomatic] ||
       !std::isfinite(layer.contentsHeadroom) || std::abs(layer.contentsHeadroom)>.0001) return false;
    if (ours && [layer.preferredDynamicRange isEqual:CADynamicRangeHigh])
        return requestedAt>=[ours[@"after"] doubleValue];
    if (!layer.preferredDynamicRange) return false;
    NSDictionary *record=@{@"range":ours[@"range"]?:layer.preferredDynamicRange,
                           @"after":@(CACurrentMediaTime()+.40)};
    [CATransaction begin];[CATransaction setDisableActions:YES];
    layer.preferredDynamicRange=CADynamicRangeHigh;
    [CATransaction commit];
    objc_setAssociatedObject(layer,&key,record,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return false;
}
// Only on the main queue, only for a confirmed BG3 surface. Return false
// until _subsequent_ drawables can have used the requested settings.
// Do not modify layer colorspace, pixel format, brightness or drawable pool.
inline bool ensure(CAMetalLayer *layer, bool nativePQ, double requestedAt) {
    if (!NSThread.isMainThread || !layer || !requested())
        return false;
    static char key;
    NSDictionary *ours = objc_getAssociatedObject(layer, &key);
    if (!nativePQ) {
        if (ours && layer.EDRMetadata == ours[@"metadata"]) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            layer.EDRMetadata = nil;
            layer.preferredDynamicRange = ours[@"range"];
            layer.contentsHeadroom = [ours[@"headroom"] doubleValue];
            layer.toneMapMode = ours[@"tone"];
            [CATransaction commit];
        }
        objc_setAssociatedObject(layer, &key, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return false;
    }
    const Mastering m = mastering();
    if (!m.valid)
        return false;
    if (ours && layer.EDRMetadata == ours[@"metadata"] && matches(layer, m))
        return requestedAt >= [ours[@"after"] doubleValue];
    // Never replace unrelated HDR metadata owned by another component.
    if (layer.EDRMetadata && layer.EDRMetadata != ours[@"metadata"])
        return false;
    CAEDRMetadata *meta = [CAEDRMetadata HDR10MetadataWithMinLuminance:m.low
                                                          maxLuminance:m.high
                                                    opticalOutputScale:10000.f];
    if (!meta)
        return false;
    NSDictionary *record = @{
        @"metadata" : meta,
        @"range" : ours[@"range"] ?: layer.preferredDynamicRange,
        @"headroom" : ours[@"headroom"] ?: @(layer.contentsHeadroom),
        @"tone" : ours[@"tone"] ?: layer.toneMapMode,
        @"after" : @(CACurrentMediaTime() + .40)
    };
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    layer.preferredDynamicRange = CADynamicRangeHigh;
    layer.contentsHeadroom = m.high / 100.;
    layer.EDRMetadata = meta;
    layer.toneMapMode = CAToneMapModeIfSupported;
    [CATransaction commit];
    objc_setAssociatedObject(layer, &key, record, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return false;
}
} // namespace hdrMapping
