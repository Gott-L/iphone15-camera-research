#import "PaletteNativeBridge.h"
#import <ImageIO/ImageIO.h>
#import <VideoToolbox/VideoToolbox.h>
#import <CommonCrypto/CommonDigest.h>
#import <math.h>
#import <string.h>
#import <CoreImage/CoreImage.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <stdatomic.h>
#import <QuartzCore/QuartzCore.h>

static NSString *PNISHA(NSData *data) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *text = [NSMutableString string];
    for (NSUInteger i = 0; i < sizeof(digest); i++) [text appendFormat:@"%02x", digest[i]];
    return text;
}

typedef struct { CVPixelBufferRef image; OSStatus status; } PNIDecoded;
static void PNIOutput(void *refcon, void *source, OSStatus status, VTDecodeInfoFlags flags,
                      CVImageBufferRef image, CMTime pts, CMTime duration) {
    PNIDecoded *decoded = refcon;
    decoded->status = status;
    if (image && !decoded->image) decoded->image = CVPixelBufferRetain(image);
}

static NSDictionary *PNIPixelDescription(CVPixelBufferRef image) {
    NSMutableDictionary *result = [@{@"width": @(CVPixelBufferGetWidth(image)),
        @"height": @(CVPixelBufferGetHeight(image)), @"pixelFormat": @(CVPixelBufferGetPixelFormatType(image)),
        @"planeCount": @(CVPixelBufferGetPlaneCount(image))} mutableCopy];
    NSMutableDictionary *color = [NSMutableDictionary dictionary];
    for (NSString *key in @[(id)kCVImageBufferColorPrimariesKey, (id)kCVImageBufferTransferFunctionKey,
                           (id)kCVImageBufferYCbCrMatrixKey]) {
        CFTypeRef value = CVBufferCopyAttachment(image, (__bridge CFStringRef)key, NULL);
        if (value) {
            id object = CFBridgingRelease(value);
            if ([object isKindOfClass:NSString.class] || [object isKindOfClass:NSNumber.class]) color[key] = object;
        }
    }
    result[@"colorAttachments"] = color;
    CVReturn locked = CVPixelBufferLockBaseAddress(image, kCVPixelBufferLock_ReadOnly);
    result[@"lockStatus"] = @(locked);
    if (locked == kCVReturnSuccess) {
        NSMutableArray *planes = [NSMutableArray array];
        size_t count = CVPixelBufferGetPlaneCount(image);
        for (size_t plane = 0; plane < MAX(count, 1); plane++) {
            size_t width = count ? CVPixelBufferGetWidthOfPlane(image, plane) : CVPixelBufferGetWidth(image);
            size_t height = count ? CVPixelBufferGetHeightOfPlane(image, plane) : CVPixelBufferGetHeight(image);
            size_t stride = count ? CVPixelBufferGetBytesPerRowOfPlane(image, plane) : CVPixelBufferGetBytesPerRow(image);
            const void *base = count ? CVPixelBufferGetBaseAddressOfPlane(image, plane) : CVPixelBufferGetBaseAddress(image);
            NSMutableDictionary *p = [@{@"width": @(width), @"height": @(height), @"bytesPerRow": @(stride)} mutableCopy];
            if (base && stride && height <= (64 * 1024 * 1024) / stride) {
                // Hash decoder storage only; never write image planes to disk.
                NSData *bytes = [NSData dataWithBytesNoCopy:(void *)base length:height * stride freeWhenDone:NO];
                p[@"storageSHA256"] = PNISHA(bytes);
            }
            [planes addObject:p];
        }
        result[@"planes"] = planes;
        CVPixelBufferUnlockBaseAddress(image, kCVPixelBufferLock_ReadOnly);
    }
    return result;
}

static NSDictionary *PNIDecode(NSDictionary *component, CVPixelBufferRef *output) {
    if (output) *output = NULL;
    NSMutableDictionary *result = [@{@"role": component[@"role"] ?: @"unknown", @"decoded": @NO,
        @"itemID": component[@"itemID"] ?: @0} mutableCopy];
    NSData *hvcc = component[@"hvcC"], *encoded = component[@"encodedSample"];
    if (![hvcc isKindOfClass:NSData.class] || ![encoded isKindOfClass:NSData.class] || hvcc.length < 23 || encoded.length == 0 || encoded.length > 1024 * 1024) {
        result[@"reason"] = @"Invalid bounded HEVC fixture"; return result;
    }
    if (![PNISHA(hvcc) isEqual:component[@"hvcCSHA256"]] || ![PNISHA(encoded) isEqual:component[@"sampleSHA256"]]) {
        result[@"reason"] = @"HEVC component hash mismatch"; return result;
    }
    result[@"sampleSHA256"] = component[@"sampleSHA256"];
    const uint8_t *config = hvcc.bytes;
    int lengthSize = (config[21] & 3) + 1;
    const uint8_t *parameterPointers[64]; size_t parameterSizes[64]; size_t parameterCount = 0;
    NSUInteger cursor = 23;
    BOOL valid = config[0] == 1 && lengthSize != 3;
    for (NSUInteger array = 0; valid && array < config[22]; array++) {
        if (cursor + 3 > hvcc.length) { valid = NO; break; }
        uint8_t type = config[cursor++] & 0x3f;
        NSUInteger nals = ((NSUInteger)config[cursor] << 8) | config[cursor + 1]; cursor += 2;
        for (NSUInteger n = 0; n < nals; n++) {
            if (cursor + 2 > hvcc.length) { valid = NO; break; }
            NSUInteger size = ((NSUInteger)config[cursor] << 8) | config[cursor + 1]; cursor += 2;
            if (!size || size > hvcc.length - cursor) { valid = NO; break; }
            if (type == 32 || type == 33 || type == 34) {
                if (parameterCount == 64) { valid = NO; break; }
                parameterPointers[parameterCount] = config + cursor;
                parameterSizes[parameterCount++] = size;
            }
            cursor += size;
        }
    }
    if (!valid || parameterCount < 3 || cursor != hvcc.length) {
        result[@"reason"] = @"Invalid HEVC parameter arrays"; return result;
    }
    const uint8_t *sampleBytes = encoded.bytes;
    cursor = 0;
    while (cursor < encoded.length) {
        if (encoded.length - cursor < lengthSize) { valid = NO; break; }
        NSUInteger size = 0;
        for (int n = 0; n < lengthSize; n++) size = (size << 8) | sampleBytes[cursor++];
        if (size < 2 || size > encoded.length - cursor) { valid = NO; break; }
        cursor += size;
    }
    if (!valid) { result[@"reason"] = @"Invalid HEVC sample NAL boundaries"; return result; }
    CMVideoFormatDescriptionRef format = NULL;
    CMBlockBufferRef block = NULL;
    CMSampleBufferRef sample = NULL;
    VTDecompressionSessionRef session = NULL;
    PNIDecoded decoded = {NULL, -1};
    OSStatus status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(kCFAllocatorDefault,
        parameterCount, parameterPointers, parameterSizes, lengthSize, NULL, &format);
    result[@"formatStatus"] = @(status);
    if (status == noErr) {
        VTDecompressionOutputCallbackRecord callback = {PNIOutput, &decoded};
        // Let Apple's decoder choose its native output format. Do not request
        // RGB conversion or assign guessed color-space/linear attachments.
        status = VTDecompressionSessionCreate(kCFAllocatorDefault, format, NULL, NULL, &callback, &session);
        result[@"sessionStatus"] = @(status);
    }
    if (status == noErr) {
        status = CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, encoded.length,
            kCFAllocatorDefault, NULL, 0, encoded.length, 0, &block);
        if (status == noErr) status = CMBlockBufferReplaceDataBytes(encoded.bytes, block, 0, encoded.length);
        result[@"blockStatus"] = @(status);
    }
    if (status == noErr) {
        size_t size = encoded.length;
        CMSampleTimingInfo timing = {CMTimeMake(1, 30), kCMTimeZero, kCMTimeInvalid};
        status = CMSampleBufferCreateReady(kCFAllocatorDefault, block, format, 1, 1, &timing, 1, &size, &sample);
        result[@"sampleStatus"] = @(status);
    }
    if (status == noErr) {
        VTDecodeInfoFlags flags = 0;
        status = VTDecompressionSessionDecodeFrame(session, sample, 0, NULL, &flags);
        result[@"decodeStatus"] = @(status);
        result[@"finishStatus"] = @(VTDecompressionSessionFinishDelayedFrames(session));
        result[@"waitStatus"] = @(VTDecompressionSessionWaitForAsynchronousFrames(session));
        result[@"callbackStatus"] = @(decoded.status);
        if (status == noErr && decoded.status == noErr && decoded.image) {
            result[@"pixelBuffer"] = PNIPixelDescription(decoded.image);
            BOOL dimensionsMatch = CVPixelBufferGetWidth(decoded.image) == [component[@"width"] unsignedIntegerValue]
                && CVPixelBufferGetHeight(decoded.image) == [component[@"height"] unsignedIntegerValue];
            result[@"dimensionsMatch"] = @(dimensionsMatch);
            result[@"decoded"] = @(dimensionsMatch);
            if (output && dimensionsMatch) *output = CVPixelBufferRetain(decoded.image);
        }
    }
    if (session) { VTDecompressionSessionInvalidate(session); CFRelease(session); }
    if (decoded.image) CVPixelBufferRelease(decoded.image);
    if (sample) CFRelease(sample);
    if (block) CFRelease(block);
    if (format) CFRelease(format);
    return result;
}

static IMP PNIMetalOriginal, PNIEngineOriginal;
static atomic_uint PNIMetalCalls, PNIEngineCalls, PNINativeFailures;
static int PNIMetalTrace(id object, SEL selector) {
    atomic_fetch_add(&PNIMetalCalls, 1);
    int status = ((int (*)(id, SEL))PNIMetalOriginal)(object, selector);
    if (status) atomic_fetch_add(&PNINativeFailures, 1);
    return status;
}
static int PNIEngineTrace(id object, SEL selector) {
    atomic_fetch_add(&PNIEngineCalls, 1);
    int status = ((int (*)(id, SEL))PNIEngineOriginal)(object, selector);
    if (status) atomic_fetch_add(&PNINativeFailures, 1);
    return status;
}
static BOOL PNITraceABI(Method method) {
    if (!method || method_getNumberOfArguments(method) != 2) return NO;
    char type[32]; method_getReturnType(method, type, sizeof(type));
    return strcmp(type, "i") == 0;
}
static CIImage *PNIScaled(CIImage *image, CGRect target) {
    CGRect extent = image.extent;
    if (CGRectIsEmpty(extent) || CGRectIsInfinite(extent)) return nil;
    image = [image imageByApplyingTransform:CGAffineTransformMakeTranslation(-extent.origin.x, -extent.origin.y)];
    return [image imageByApplyingTransform:CGAffineTransformMakeScale(target.size.width / extent.size.width, target.size.height / extent.size.height)];
}

@implementation PaletteNativeInputProbe
+ (NSDictionary<NSString *, id> *)renderWithLog:(void (^)(NSDictionary<NSString *, id> *))eventLogger {
    NSString *runID = NSUUID.UUID.UUIDString;
    NSMutableDictionary *result = [@{@"stage": @"native_render_result", @"runID": runID,
        @"nativeRenderVerified": @NO, @"linearInterpretationVerified": @NO, @"liveCaptureVerified": @NO,
        @"scope": @"Offline native PhotoImaging style-engine diagnostic; SDR output, original primary may already contain a style"} mutableCopy];
    void (^step)(NSString *) = ^(NSString *name) {
        result[@"lastStep"] = name;
        eventLogger(@{@"stage": @"native_render_step", @"runID": runID, @"step": name});
    };
    CVPixelBufferRef buffers[4] = {NULL, NULL, NULL, NULL};
    Method metalMethod = NULL, engineMethod = NULL;
    BOOL tracing = NO;
    CGColorSpaceRef linearP3 = NULL, outputSpace = NULL;
    @try {
        step(@"validate_fixed_render_inputs");
        NSURL *root = [[[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject URLByAppendingPathComponent:@"NativeInputLab"];
        NSData *source = [NSData dataWithContentsOfURL:[root URLByAppendingPathComponent:@"reference.heic"]];
        NSData *fixtureData = [NSData dataWithContentsOfURL:[root URLByAppendingPathComponent:@"fixture.plist"]];
        if (source.length != 1121480 || fixtureData.length != 126204 ||
            ![PNISHA(source) isEqual:@"fd31ada6e66c3176fb3acf7e5639459c5ad2cfff88ce69e9b09d081a6d3d6a5e"] ||
            ![PNISHA(fixtureData) isEqual:@"663e443060282604f6768c67d3262406d7d8203ccd95c560fb28d15466d514cd"]) {
            result[@"reason"] = @"Fixed render fixture unavailable or changed"; return result;
        }
        NSDictionary *fixture = [NSPropertyListSerialization propertyListWithData:fixtureData options:0 format:NULL error:NULL];
        NSDictionary *styles = [NSPropertyListSerialization propertyListWithData:fixture[@"stylesData"] options:0 format:NULL error:NULL];
        result[@"sourceSHA256"] = PNISHA(source);
        result[@"stylesSHA256"] = PNISHA(fixture[@"stylesData"]);
        step(@"decode_original_auxiliaries_for_render");
        NSMutableDictionary *images = [NSMutableDictionary dictionary];
        NSArray *components = fixture[@"components"];
        if (components.count != 4) { result[@"reason"] = @"Expected four source auxiliaries"; return result; }
        for (NSUInteger i = 0; i < 4; i++) {
            NSDictionary *decoded = PNIDecode(components[i], &buffers[i]);
            if (!buffers[i] || ![decoded[@"decoded"] boolValue]) {
                result[@"reason"] = @"A genuine auxiliary failed to decode"; result[@"failedComponent"] = decoded; return result;
            }
            images[components[i][@"role"]] = [CIImage imageWithCVPixelBuffer:buffers[i] options:@{kCIImageColorSpace: NSNull.null}];
        }
        step(@"load_native_photoimaging");
        static void *photoHandle, *imagingHandle;
        if (!photoHandle) photoHandle = dlopen("/System/Library/PrivateFrameworks/PhotoImaging.framework/PhotoImaging", RTLD_LAZY | RTLD_LOCAL);
        if (!imagingHandle) imagingHandle = dlopen("/System/Library/PrivateFrameworks/CMImaging.framework/CMImaging", RTLD_LAZY | RTLD_LOCAL);
        Class filterClass = NSClassFromString(@"PISemanticStyleFilter");
        if (!photoHandle || !imagingHandle || ![filterClass isSubclassOfClass:CIFilter.class]) {
            result[@"reason"] = @"Native PhotoImaging semantic filter unavailable"; return result;
        }
        NSMutableDictionary *signatures = [NSMutableDictionary dictionary];
        NSArray *objectKeys = @[@"inputImage", @"inputSubjectMatteImage", @"inputSkinMatteImage", @"inputSkyMatteImage", @"inputLinearThumbnailImage", @"inputGainMapImage", @"inputCast", @"inputSceneType", @"inputStatistics", @"inputExtendedStatistics", @"inputTRCData", @"inputSRLCurveParameter", @"inputLightMapData", @"inputLinearLightMapData", @"inputLightMapWidth", @"inputLightMapHeight", @"brightnessValue", @"baseGain", @"faceBasedGlobalExposureBoostRatio"];
        BOOL abi = YES;
        for (NSString *key in [objectKeys arrayByAddingObjectsFromArray:@[@"inputToneBias", @"inputColorBias", @"inputIntensity", @"inputBaselineExposure", @"useStyleEngine"]]) {
            NSString *setter = [NSString stringWithFormat:@"set%@%@:", [[key substringToIndex:1] uppercaseString], [key substringFromIndex:1]];
            Method method = class_getInstanceMethod(filterClass, NSSelectorFromString(setter));
            signatures[setter] = method ? @(method_getTypeEncoding(method)) : @"missing";
            NSMethodSignature *signature = method ? [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)] : nil;
            const char *expected = [key isEqual:@"useStyleEngine"] ? "B" : ([objectKeys containsObject:key] ? "@" : "d");
            abi &= signature && signature.numberOfArguments == 3 && strcmp(signature.methodReturnType, "v") == 0;
            if (signature && signature.numberOfArguments == 3) abi &= strcmp([signature getArgumentTypeAtIndex:2], expected) == 0;
        }
        result[@"filterMethods"] = signatures;
        metalMethod = class_getInstanceMethod(NSClassFromString(@"CMISmartStyleMetalRendererV1"), @selector(process));
        engineMethod = class_getInstanceMethod(NSClassFromString(@"CMIStyleEngineProcessor"), @selector(process));
        result[@"traceABIValidated"] = @(PNITraceABI(metalMethod) && PNITraceABI(engineMethod));
        if (!abi || !PNITraceABI(metalMethod) || !PNITraceABI(engineMethod)) {
            result[@"reason"] = @"Unexpected native filter or process ABI; no rendering attempted"; return result;
        }
        linearP3 = CGColorSpaceCreateWithName(kCGColorSpaceLinearDisplayP3);
        outputSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CIContext *context = [CIContext contextWithMTLDevice:MTLCreateSystemDefaultDevice()
            options:@{kCIContextWorkingColorSpace: (__bridge id)linearP3, kCIContextOutputColorSpace: (__bridge id)outputSpace}];
        CIImage *primary = [CIImage imageWithData:source options:@{kCIImageApplyOrientationProperty: @NO}];
        result[@"primaryExtent"] = NSStringFromCGRect(primary.extent);
        if (!primary || fabs(primary.extent.size.width / primary.extent.size.height - 4.0 / 3.0) > 0.001) {
            result[@"reason"] = @"Unexpected primary orientation/aspect; refusing to misalign source masks"; return result;
        }
        CGRect bounds = CGRectMake(0, 0, 1024, 768);
        primary = PNIScaled(primary, bounds);
        NSDictionary *encoding = styles[@"i"];
        double gain = [encoding[@"Gain"] doubleValue];
        double rangeMin = [encoding[@"OriginalRangeMin"] doubleValue], rangeMax = [encoding[@"OriginalRangeMax"] doubleValue];
        if (!isfinite(gain) || gain <= 0 || !isfinite(rangeMin) || !isfinite(rangeMax) || rangeMax <= rangeMin) {
            result[@"reason"] = @"Missing genuine encoded-linear range/gain"; return result;
        }
        result[@"linearEncodingMetadata"] = encoding;
        result[@"linearPreprocessingEvidence"] = @"D37 PISemanticStyleRenderNode 0x1c7ee2fd0-0x1c7ee3218: optional CIAppleLogToLinear, divide by Gain, clamp original range, linear-P3 matching";
        result[@"gainMapMode"] = @"Native SDR render-node black map, matching 0x1c7ee36a0-0x1c7ee3704; HDR equivalence untested";
        PNIMetalOriginal = method_setImplementation(metalMethod, (IMP)PNIMetalTrace);
        PNIEngineOriginal = method_setImplementation(engineMethod, (IMP)PNIEngineTrace);
        tracing = YES;
        NSMutableArray *variants = [NSMutableArray array];
        BOOL anyVerified = NO;
        for (NSString *variant in @[@"storedLinear", @"appleLogInverse"]) {
            step([@"render_" stringByAppendingString:variant]);
            CIImage *linear = images[@"linearThumbnail"];
            if ([variant isEqual:@"appleLogInverse"]) linear = [linear imageByApplyingFilter:@"CIAppleLogToLinear"];
            if (!linear) { [variants addObject:@{@"variant": variant, @"reason": @"Native linear decoder filter unavailable"}]; continue; }
            linear = [linear imageByApplyingFilter:@"CIColorMatrix" withInputParameters:@{
                @"inputRVector": [CIVector vectorWithX:1/gain Y:0 Z:0 W:0],
                @"inputGVector": [CIVector vectorWithX:0 Y:1/gain Z:0 W:0],
                @"inputBVector": [CIVector vectorWithX:0 Y:0 Z:1/gain W:0],
                @"inputAVector": [CIVector vectorWithX:0 Y:0 Z:0 W:1]}];
            linear = [linear imageByApplyingFilter:@"CIColorClamp" withInputParameters:@{
                @"inputMinComponents": [CIVector vectorWithX:rangeMin Y:rangeMin Z:rangeMin W:0],
                @"inputMaxComponents": [CIVector vectorWithX:rangeMax Y:rangeMax Z:rangeMax W:1]}];
            linear = [linear imageByColorMatchingColorSpaceToWorkingSpace:linearP3];
            NSMutableArray *runs = [NSMutableArray array]; NSMutableArray<NSData *> *pixels = [NSMutableArray array];
            BOOL allNative = YES;
            for (NSUInteger index = 0; index < 3; index++) {
                @autoreleasepool {
                    BOOL altered = index == 1;
                    CIFilter *filter = [[filterClass alloc] init];
                    NSDictionary *values = @{@"inputImage": primary,
                        @"inputSubjectMatteImage": PNIScaled(images[@"personMatte"], bounds),
                        @"inputSkinMatteImage": PNIScaled(images[@"skinMatte"], bounds),
                        @"inputSkyMatteImage": PNIScaled(images[@"skyMatte"], bounds),
                        @"inputLinearThumbnailImage": PNIScaled(linear, bounds),
                        @"inputGainMapImage": [[CIImage imageWithColor:CIColor.blackColor] imageByCroppingToRect:bounds],
                        @"inputSceneType": styles[@"5"], @"inputStatistics": styles[@"6"], @"inputExtendedStatistics": styles[@"7"],
                        @"inputBaselineExposure": styles[@"4"], @"inputTRCData": styles[@"3"],
                        @"inputLightMapData": styles[@"c"], @"inputLinearLightMapData": styles[@"d"],
                        @"inputLightMapWidth": styles[@"e"], @"inputLightMapHeight": styles[@"f"],
                        @"baseGain": styles[@"h"], @"faceBasedGlobalExposureBoostRatio": styles[@"j"],
                        @"inputToneBias": altered ? @0.75 : @0, @"inputColorBias": altered ? @-0.75 : @0,
                        @"inputIntensity": @1, @"useStyleEngine": @YES};
                    for (NSString *key in values) [filter setValue:values[key] forKey:key];
                    void *castPointer = dlsym(imagingHandle, altered ? "CMISmartStyleCastTypeWarmAuthentic" : "CMISmartStyleCastTypeStandard");
                    NSString *cast = castPointer ? *((id __unsafe_unretained *)castPointer) : nil;
                    if (!cast) { result[@"reason"] = @"Native cast constant missing"; return result; }
                    [filter setValue:cast forKey:@"inputCast"];
                    if (styles[@"8"]) [filter setValue:styles[@"8"] forKey:@"inputSRLCurveParameter"];
                    [context clearCaches];
                    atomic_store(&PNIMetalCalls, 0); atomic_store(&PNIEngineCalls, 0); atomic_store(&PNINativeFailures, 0);
                    CFTimeInterval started = CACurrentMediaTime();
                    CIImage *output = filter.outputImage;
                    NSMutableData *data = [NSMutableData dataWithLength:1024 * 768 * 4];
                    memset(data.mutableBytes, 0xa5, data.length);
                    if (output) [context render:output toBitmap:data.mutableBytes rowBytes:1024 * 4 bounds:bounds format:kCIFormatRGBA8 colorSpace:outputSpace];
                    unsigned metal = atomic_load(&PNIMetalCalls), engine = atomic_load(&PNIEngineCalls), failures = atomic_load(&PNINativeFailures);
                    uint8_t minimum = 255, maximum = 0; size_t sentinel = 0;
                    const uint8_t *b = data.bytes;
                    for (NSUInteger p = 0; p < data.length; p += 4) {
                        for (NSUInteger c = 0; c < 3; c++) { minimum = MIN(minimum, b[p+c]); maximum = MAX(maximum, b[p+c]); }
                        sentinel += b[p] == 0xa5 && b[p+1] == 0xa5 && b[p+2] == 0xa5 && b[p+3] == 0xa5;
                    }
                    BOOL verified = output && metal > 0 && engine > 0 && failures == 0 && maximum > minimum && sentinel == 0;
                    NSDictionary *record = @{@"variant": variant, @"index": @(index), @"tone": altered ? @0.75 : @0,
                        @"color": altered ? @-0.75 : @0, @"cast": cast, @"useStyleEngine": [filter valueForKey:@"useStyleEngine"],
                        @"milliseconds": @((CACurrentMediaTime() - started) * 1000), @"metalProcessCalls": @(metal),
                        @"styleEngineProcessCalls": @(engine), @"nativeFailures": @(failures), @"pixelSHA256": PNISHA(data),
                        @"minimumRGB": @(minimum), @"maximumRGB": @(maximum), @"sentinelPixels": @(sentinel), @"verified": @(verified)};
                    allNative &= verified; [runs addObject:record]; [pixels addObject:data];
                    eventLogger(@{@"stage": @"native_render_output", @"runID": runID, @"output": record});
                }
            }
            size_t changed = 0, repeatedChanged = 0; double absolute = 0, repeatedAbsolute = 0;
            if (pixels.count == 3) {
                const uint8_t *a = pixels[0].bytes, *b = pixels[1].bytes;
                const uint8_t *repeat = pixels[2].bytes;
                for (NSUInteger p = 0; p < pixels[0].length; p += 4) {
                    BOOL differs = NO, repeatedDiffers = NO;
                    for (NSUInteger c = 0; c < 3; c++) {
                        int delta = abs((int)a[p+c] - (int)b[p+c]); absolute += delta; differs |= delta != 0;
                        int control = abs((int)a[p+c] - (int)repeat[p+c]); repeatedAbsolute += control; repeatedDiffers |= control != 0;
                    }
                    changed += differs;
                    repeatedChanged += repeatedDiffers;
                }
            }
            double mean = absolute / (1024.0 * 768 * 3), noise = repeatedAbsolute / (1024.0 * 768 * 3);
            BOOL verified = allNative && pixels.count == 3 && changed > 1024 * 768 / 100 && mean > MAX(0.25, noise * 3 + 0.05);
            anyVerified |= verified;
            [variants addObject:@{@"variant": variant, @"outputs": runs, @"changedPixels": @(changed),
                @"meanAbsoluteRGBDifference": @(mean), @"repeatedBaselineMeanAbsoluteDifference": @(noise),
                @"repeatedBaselineChangedPixels": @(repeatedChanged), @"nativeParameterResponseVerified": @(verified)}];
        }
        result[@"variants"] = variants;
        result[@"nativeRenderVerified"] = @(anyVerified);
        result[@"reason"] = anyVerified ? @"Observed native engine and Metal processing with real pixel differences; linear variant correctness, HDR, original-style reversal and live capture remain unverified"
            : @"Native rendering or parameter-response evidence incomplete; inspect trace counts and output records";
    } @catch (NSException *exception) {
        result[@"exception"] = exception.name; result[@"reason"] = exception.reason ?: @"Native render exception";
    } @finally {
        if (tracing) { method_setImplementation(metalMethod, PNIMetalOriginal); method_setImplementation(engineMethod, PNIEngineOriginal); }
        result[@"traceRestored"] = @YES;
        for (NSUInteger i = 0; i < 4; i++) if (buffers[i]) CVPixelBufferRelease(buffers[i]);
        if (linearP3) CGColorSpaceRelease(linearP3);
        if (outputSpace) CGColorSpaceRelease(outputSpace);
    }
    return result;
}
+ (NSDictionary<NSString *, id> *)runWithLog:(void (^)(NSDictionary<NSString *, id> *))eventLogger {
    NSString *runID = NSUUID.UUID.UUIDString;
    NSMutableDictionary *result = [@{@"stage": @"native_input_result", @"runID": runID,
        @"inputDecodingVerified": @NO, @"renderingTested": @NO, @"linearInterpretationVerified": @NO,
        @"scope": @"Unmodified reference HEIC and auxiliary decoding; no native style process call"} mutableCopy];
    void (^step)(NSString *) = ^(NSString *name) {
        result[@"lastStep"] = name;
        eventLogger(@{@"stage": @"native_input_step", @"runID": runID, @"step": name});
    };
    @try {
        step(@"validate_reference_files");
        NSURL *root = [[[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject URLByAppendingPathComponent:@"NativeInputLab" isDirectory:YES];
        NSData *sourceData = [NSData dataWithContentsOfURL:[root URLByAppendingPathComponent:@"reference.heic"] options:NSDataReadingMappedIfSafe error:NULL];
        NSData *fixtureData = [NSData dataWithContentsOfURL:[root URLByAppendingPathComponent:@"fixture.plist"] options:NSDataReadingMappedIfSafe error:NULL];
        if (sourceData.length != 1121480 || fixtureData.length != 126204) {
            result[@"reason"] = @"Reference fixture not installed; transfer the fixed files through USB"; return result;
        }
        result[@"sourceSHA256"] = PNISHA(sourceData); result[@"fixtureSHA256"] = PNISHA(fixtureData);
        if (![result[@"sourceSHA256"] isEqual:@"fd31ada6e66c3176fb3acf7e5639459c5ad2cfff88ce69e9b09d081a6d3d6a5e"] ||
            ![result[@"fixtureSHA256"] isEqual:@"663e443060282604f6768c67d3262406d7d8203ccd95c560fb28d15466d514cd"]) {
            result[@"reason"] = @"Fixed fixture hash mismatch; no decoding attempted"; return result;
        }
        NSDictionary *fixture = [NSPropertyListSerialization propertyListWithData:fixtureData options:NSPropertyListImmutable format:NULL error:NULL];
        NSDictionary *styles = [NSPropertyListSerialization propertyListWithData:fixture[@"stylesData"] options:NSPropertyListImmutable format:NULL error:NULL];
        if (![fixture isKindOfClass:NSDictionary.class] || ![styles isKindOfClass:NSDictionary.class]) {
            result[@"reason"] = @"Native style record unavailable"; return result;
        }
        step(@"inspect_original_style_metadata");
        NSData *curve = styles[@"3"];
        uint16_t curveCount = 0;
        if ([curve isKindOfClass:NSData.class] && curve.length >= 2) { memcpy(&curveCount, curve.bytes, 2); curveCount = CFSwapInt16LittleToHost(curveCount); }
        result[@"metadata"] = @{@"stylesSHA256": PNISHA(fixture[@"stylesData"]), @"curveSHA256": PNISHA(curve),
            @"curveBytes": @(curve.length), @"curveCount": @(curveCount),
            @"storedLinearBaseGain": styles[@"h"] ?: NSNull.null,
            @"storedBaselineExposure": styles[@"4"] ?: NSNull.null,
            @"linearEncodingMetadata": styles[@"i"] ?: @{}, @"curveWasModified": @NO};
        BOOL curveValid = curveCount == 257 && curve.length == 2 + curveCount * 2;
        result[@"curveStructureVerified"] = @(curveValid);
        step(@"inspect_imageio_auxiliary_decoding");
        CGImageSourceRef imageSource = CGImageSourceCreateWithData((__bridge CFDataRef)sourceData, NULL);
        if (imageSource) {
            NSMutableArray *imageIO = [NSMutableArray array];
            for (NSDictionary *component in fixture[@"components"]) {
                NSString *uri = component[@"auxURI"];
                CFDictionaryRef raw = CGImageSourceCopyAuxiliaryDataInfoAtIndex(imageSource, 0, (__bridge CFStringRef)uri);
                NSMutableDictionary *entry = [@{@"role": component[@"role"], @"available": @(raw != NULL)} mutableCopy];
                if (raw) {
                    NSDictionary *aux = CFBridgingRelease(raw);
                    id data = aux[(id)kCGImageAuxiliaryDataInfoData];
                    if ([data isKindOfClass:NSData.class]) entry[@"dataBytes"] = @([data length]);
                    id description = aux[(id)kCGImageAuxiliaryDataInfoDataDescription];
                    if ([description isKindOfClass:NSDictionary.class]) {
                        NSMutableDictionary *dimensions = [NSMutableDictionary dictionary];
                        for (NSString *key in @[@"Width", @"Height", @"BytesPerRow", @"PixelFormat"]) {
                            if ([description[key] isKindOfClass:NSNumber.class]) dimensions[key] = description[key];
                        }
                        entry[@"description"] = dimensions;
                    }
                }
                [imageIO addObject:entry];
            }
            result[@"imageIOAuxiliaries"] = imageIO;
            CFRelease(imageSource);
        }
        NSMutableArray *decoded = [NSMutableArray array]; BOOL allDecoded = YES;
        for (NSDictionary *component in fixture[@"components"]) {
            step([@"decode_" stringByAppendingString:component[@"role"]]);
            NSDictionary *entry = PNIDecode(component, NULL);
            allDecoded &= [entry[@"decoded"] boolValue];
            [decoded addObject:entry];
            eventLogger(@{@"stage": @"native_input_component", @"runID": runID, @"component": entry});
        }
        result[@"components"] = decoded;
        result[@"inputDecodingVerified"] = @(allDecoded && decoded.count == 4 && curveValid);
        result[@"reason"] = allDecoded && curveValid ? @"Native auxiliary decoding completed; encoded-linear interpretation and style rendering still unverified"
            : @"One or more native input decodes or metadata checks failed";
    } @catch (NSException *exception) {
        result[@"exception"] = exception.name; result[@"reason"] = exception.reason ?: @"Native input exception";
    }
    return result;
}
@end
